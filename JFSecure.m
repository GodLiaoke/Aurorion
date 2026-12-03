//
//  JFu7c.m
//  卡密环境防护层实现
//
//  重要认知（写代码之前先认清楚，不然后面全是自欺欺人）：
//    · 客户端检测永远可以被绕过。Frida 一条 Interceptor.replace 就能把下面任何一个函数
//      改成 return 0。所以本层的定位是「提高破解成本 + 留证据给服务端踢人」，
//      真正的判决权在服务端（心跳里带上 risk/evidence）。
//    · 因此这里所有检测都设计成**互相交叉**：单点被 hook 不掉整个结论，
//      并且 e0x7 用服务端密钥复算，客户端改不了结论。
//    · 不做"检测到就杀进程"这种一拍两散的事（除非你自己决定），默认只上报。
//

#import "JFSecure.h"

#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/task.h>
#include <mach/thread_info.h>
#include <mach/mach_port.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/vm_region.h>
#include <sys/sysctl.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <stdint.h>
#include <stdio.h>
#include <errno.h>
#include <pthread.h>
#include <limits.h>

#ifndef P_TRACED
#define P_TRACED 0x00080000
#endif
#include <CommonCrypto/CommonDigest.h>
#include <CommonCrypto/CommonHMAC.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif

#if TARGET_OS_IPHONE
#include <sys/utsname.h>
#endif

#pragma mark - 通用小工具

static NSData *jfSHA256(NSData *d) {
    uint8_t out[CC_SHA256_DIGEST_LENGTH] = {0};
    CC_SHA256(d.bytes, (CC_LONG)d.length, out);
    return [NSData dataWithBytes:out length:sizeof(out)];
}

static NSString *jfHexStr(const uint8_t *b, size_t n) {
    static const char *t = "0123456789abcdef";
    char *s = (char *)malloc(n * 2 + 1);
    if (!s) return @"";
    for (size_t i = 0; i < n; i++) { s[i * 2] = t[b[i] >> 4]; s[i * 2 + 1] = t[b[i] & 15]; }
    s[n * 2] = 0;
    NSString *r = [NSString stringWithUTF8String:s];
    free(s);
    return r ?: @"";
}

/// 快哈希：FNV-1a 64。给代码段做"抽一点字节算一次"的指纹，够灵敏且不吃 CPU
static uint64_t jfFNV(const uint8_t *p, size_t n, uint64_t seed) {
    uint64_t h = seed ?: 0xcbf29ce484222325ULL;
    for (size_t i = 0; i < n; i++) {
        h ^= (uint64_t)p[i];
        h *= 0x100000001b3ULL;
    }
    return h;
}

#pragma mark - 取自己的 __TEXT,__text 范围

// 直接在 load command 里翻，不用 getsectiondata（那个 API 在新 SDK 上到处 deprecate）
static BOOL jfTextRange(const uint8_t **outBase, size_t *outSize, uint32_t *outFileOff) {
    const struct mach_header_64 *h =
        (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!h || h->magic != MH_MAGIC_64) return NO;

    const uint8_t *p = (const uint8_t *)h + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmdsize < sizeof(struct load_command)) break;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            const struct section_64 *s =
                (const struct section_64 *)((const uint8_t *)seg + sizeof(struct segment_command_64));
            for (uint32_t j = 0; j < seg->nsects; j++) {
                if (strncmp(s[j].sectname, "__text", 16) == 0 &&
                    strncmp(s[j].segname, "__TEXT", 16) == 0) {
                    // 主可执行文件里 __TEXT 段从文件偏移 0 开始映射，
                    // 所以 内存地址 = 头指针 + 文件偏移 是成立的（其它段不保证）
                    *outBase = (const uint8_t *)h + s[j].offset;
                    *outSize = (size_t)s[j].size;
                    if (outFileOff) *outFileOff = (uint32_t)s[j].offset;
                    return YES;
                }
            }
        }
        p += lc->cmdsize;
    }
    return NO;
}

#pragma mark - 反调试

static BOOL jfDebuggerAttached(void) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    struct kinfo_proc info;
    size_t sz = sizeof(info);
    memset(&info, 0, sizeof(info));
    if (sysctl(mib, 4, &info, &sz, NULL, 0) != 0) return NO;
    return (info.kp_proc.p_flag & P_TRACED) ? YES : NO;
}

static BOOL jfCSDebugged(void) {
#if TARGET_OS_IPHONE && defined(SYS_csops)
    uint32_t flags = 0;
    // CS_OPS_STATUS = 0，CS_DEBUGGED = 0x10000000
    if (syscall(SYS_csops, getpid(), 0, &flags, sizeof(flags)) != 0) return NO;
    return (flags & 0x10000000u) ? YES : NO;
#else
    return NO;
#endif
}

static int jfExceptionPortCount(void) {
    mach_port_t task = mach_task_self();
    exception_mask_t masks[EXC_TYPES_COUNT];
    mach_port_t ports[EXC_TYPES_COUNT];
    exception_behavior_t behaviors[EXC_TYPES_COUNT];
    thread_state_flavor_t flavors[EXC_TYPES_COUNT];
    mach_msg_type_number_t cnt = EXC_TYPES_COUNT;
    kern_return_t kr = task_get_exception_ports(task, EXC_MASK_ALL, masks, &cnt,
                                                ports, behaviors, flavors);
    if (kr != KERN_SUCCESS) return -1;
    int n = 0;
    for (mach_msg_type_number_t i = 0; i < cnt; i++) {
        if (MACH_PORT_VALID(ports[i])) n++;
        if (MACH_PORT_VALID(ports[i])) mach_port_deallocate(task, ports[i]);
    }
    return n;
}

/// PT_DENY_ATTACH 直调系统调用，绕开 libsystem 里可能被 hook 的 ptrace 包装
static BOOL jfDenyAttach(void) {
#if defined(SYS_ptrace)
    int r = (int)syscall(SYS_ptrace, 31 /* PT_DENY_ATTACH */, 0, 0, 0);
    return r == 0;
#else
    return NO;
#endif
}


#pragma mark - 关键词表（XOR 混淆：strings 里看不到 frida / gum / substrate 这些字）

static const uint8_t kJFThreadKwB[] = {
    0x0C, 0x19, 0x00, 0x43, 0x05, 0x03, 0x5C, 0x1E, 0x1C, 0x1B, 0x05, 0x76,
    0x10, 0x0D, 0x14, 0x57, 0x1C, 0x1F, 0x7D, 0x19, 0x0A, 0xED, 0xAC, 0xE5,
    0xEE, 0xE5, 0xEC, 0xE8, 0x87, 0xF8, 0xE6, 0xE5, 0xE7, 0xA1, 0xEB, 0xFC,
    0xE6, 0xF4, 0xF0, 0x92, 0xF5, 0xE6, 0xFC, 0xF2, 0xF6, 0x98, 0xFE, 0xF7,
    0xFA, 0xF5, 0xF3, 0x9E, 0xF8, 0xC4, 0xC3, 0xD7, 0xD0, 0xA4, 0xC2, 0xD3,
    0xCA, 0xA8, 0xCA, 0xD3, 0xC8, 0xDE, 0xC4, 0xDE, 0xDB, 0xB0,
};
#define kJFThreadKwK 0x6B

static const uint8_t kJFImageKwB[] = {
    0x51, 0x4A, 0x50, 0x5E, 0x5A, 0x11, 0x5A, 0x5F, 0x5B, 0x27, 0x24, 0x36,
    0x43, 0x22, 0x37, 0x2F, 0x23, 0x29, 0x64, 0x2B, 0x2C, 0x29, 0x23, 0x3A,
    0x4F, 0x3C, 0x38, 0x30, 0x35, 0x26, 0x3C, 0x32, 0x36, 0x58, 0x1F, 0x28,
    0x32, 0x38, 0x3C, 0x1D, 0x30, 0x12, 0x04, 0x62, 0x0F, 0x0D, 0x07, 0x15,
    0x12, 0x0A, 0x1A, 0x1E, 0x19, 0x0D, 0x19, 0x0B, 0x6F, 0x33, 0x08, 0x16,
    0x1A, 0x15, 0x26, 0x03, 0x15, 0x0B, 0x0D, 0x08, 0x1A, 0x08, 0x18, 0x7E,
    0x13, 0xE9, 0xE3, 0xF1, 0xF6, 0xE6, 0xF6, 0xF2, 0xEE, 0xFC, 0xFC, 0xFE,
    0xEE, 0x8C, 0xFE, 0xFB, 0xED, 0xE3, 0xE5, 0xFB, 0xE7, 0xE1, 0xE1, 0xF3,
    0xBA, 0xF1, 0xF7, 0xE9, 0xFE, 0xEE, 0xE9, 0xFB, 0xED, 0xA0, 0xCD, 0xCB,
    0xC1, 0xCC, 0xCA, 0xC9, 0xCC, 0xCD, 0xDB, 0xAA, 0xEE, 0xC0, 0xC1, 0xCB,
    0xE4, 0xD9, 0xC5, 0xB2, 0xD6, 0xD8, 0xD9, 0xD3, 0xDC, 0xD1, 0xCD, 0xBA,
    0xD7, 0xD5, 0xDF, 0xDB, 0xD3, 0xAC, 0xA4, 0xA9, 0xAA, 0xB0, 0xC5, 0xA5,
    0xBE, 0xAB, 0xBB, 0xA3, 0xBB, 0xB8, 0xCD, 0xA2, 0xA6, 0xB2, 0xB2, 0xAB,
    0xB0, 0xA6, 0xBC, 0xA6, 0xA3, 0xD8, 0xAB, 0xB5, 0xB8, 0xB7, 0xB8, 0xAA,
    0xBD, 0x8F, 0x8E, 0x96, 0x90, 0x90, 0x97, 0x87, 0x97, 0xE8, 0xBD, 0x9D,
    0x8E, 0x8D, 0x86, 0xA7, 0x81, 0x9A, 0x94, 0x91, 0x87, 0xF4, 0x99, 0x9F,
    0x95, 0x92, 0x98, 0x93, 0x97, 0x9E, 0x8F, 0x9B, 0x9E, 0x6B, 0x01, 0x68,
    0x62, 0x6D, 0x69, 0x64, 0x75, 0x6D, 0x68, 0x61, 0x6F, 0x0C, 0x61, 0x67,
    0x6D, 0x7B, 0x63, 0x65, 0x13, 0x5F, 0x70, 0x64, 0x79, 0x5A, 0x60, 0x6A,
    0x7A, 0x6F, 0x6E, 0x1E, 0x73, 0x49, 0x43, 0x71, 0x42, 0x4A, 0x41, 0x5F,
    0x27, 0x44, 0x40, 0x48, 0x43, 0x45, 0x49, 0x4B, 0x2F, 0x00, 0x62, 0x5A,
    0x52, 0x50, 0x5A, 0x41, 0x37, 0x54, 0x50, 0x58, 0x53, 0x53, 0x52, 0x55,
    0x5A, 0x32, 0x6C, 0x31, 0x2B, 0x2D, 0x28, 0x46,
};
#define kJFImageKwK 0x37

static const uint8_t kJFEnvKwB[] = {
    0x15, 0x0B, 0x1F, 0x10, 0x0A, 0x1F, 0x19, 0x0B, 0x1C, 0x08, 0x0F, 0x03,
    0x11, 0x17, 0x1D, 0x32, 0x20, 0x30, 0x2A, 0x21, 0x36, 0x66, 0x21, 0x3A,
    0x20, 0x2E, 0x2A, 0x33, 0x2A, 0x2F, 0x2B, 0x37, 0x34, 0x26, 0x2C, 0x37,
    0x3A, 0x38, 0x31, 0x31, 0x3E, 0x7A,
};
#define kJFEnvKwK 0x51


// 每个 blob 解一次就缓存（volatile key 防 -O2 把异或常量折叠回明文）
#define JF_DEK(NAME, BUF, KEY)                                                 \
    static const char *NAME(void) {                                            \
        static char _b[sizeof(BUF) + 1];                                       \
        static volatile int _done = 0;                                         \
        if (!_done) {                                                          \
            volatile uint8_t _k = (uint8_t)(KEY);                              \
            for (size_t _i = 0; _i < sizeof(BUF); _i++)                        \
                _b[_i] = (char)((BUF)[_i] ^ (uint8_t)(_k + _i));               \
            _b[sizeof(BUF)] = 0;                                               \
            _done = 1;                                                         \
        }                                                                      \
        return (const char *)_b;                                               \
    }
#define JF_DEK_STR(NAME, BUF, KEY) JF_DEK(NAME, BUF, KEY)

JF_DEK(jfThreadKw, kJFThreadKwB, kJFThreadKwK)
JF_DEK(jfImageKw,  kJFImageKwB,  kJFImageKwK)
JF_DEK(jfEnvKw,    kJFEnvKwB,    kJFEnvKwK)

// dlsym 用的符号名也混淆：破解的人 grep "SecTrustSettings" / "proc_regionfilename"
// 就能直接定位到这几行，跟白送一样。

static const uint8_t jfSymProcRegion_b[] = {
    0x3D, 0x3C, 0x20, 0x33, 0x0E, 0x20, 0x36, 0x33, 0x3C, 0x39, 0x39, 0x3E,
    0x30, 0x36, 0x3E, 0x32, 0x3C, 0x33, 0x3A, 0x60,
};
#define jfSymProcRegion_k 0x4D
JF_DEK_STR(jfSymProcRegion, jfSymProcRegion_b, jfSymProcRegion_k)

static const uint8_t jfSymCopyProxy_b[] = {
    0x21, 0x25, 0x2A, 0x00, 0x12, 0x10, 0x07, 0x1B, 0x01, 0x28, 0x03, 0x1D,
    0x17, 0x3C, 0x09, 0x02, 0x06, 0x16, 0x19, 0x25, 0x04, 0x18, 0x00, 0x00,
    0x29, 0x1E, 0x08, 0x09, 0x17, 0x11, 0xE7, 0xF2, 0x82,
};
#define jfSymCopyProxy_k 0x62
JF_DEK_STR(jfSymCopyProxy, jfSymCopyProxy_b, jfSymCopyProxy_k)

static const uint8_t jfSymTrustCerts_b[] = {
    0x7B, 0x4C, 0x49, 0x7F, 0x5E, 0x58, 0x5D, 0x5B, 0x63, 0x54, 0x46, 0x47,
    0x5D, 0x5B, 0x51, 0x44, 0x7B, 0x56, 0x4A, 0x42, 0x7F, 0x58, 0x4C, 0x4B,
    0x29, 0x27, 0x2B, 0x20, 0x25, 0x31, 0x23, 0x34, 0x48,
};
#define jfSymTrustCerts_k 0x28
JF_DEK_STR(jfSymTrustCerts, jfSymTrustCerts_b, jfSymTrustCerts_k)

static const uint8_t jfSymTrustSettings_b[] = {
    0x20, 0x11, 0x16, 0x22, 0x05, 0x0D, 0x0A, 0x0E, 0x28, 0x19, 0x09, 0x0A,
    0x16, 0xEE, 0xE6, 0xF1, 0xC0, 0xEB, 0xF5, 0xFF, 0xD3, 0xFA, 0xFC, 0xF9,
    0xFF, 0xDF, 0xE8, 0xFA, 0xFB, 0xF9, 0xFF, 0xF5, 0xE0, 0x94,
};
#define jfSymTrustSettings_k 0x73
JF_DEK_STR(jfSymTrustSettings, jfSymTrustSettings_b, jfSymTrustSettings_k)


/// 在 "a\0b\0c\0" 这种串表里逐条比对（大小写不敏感）
static BOOL jfBlobContains(const char *blob, size_t blobLen, const char *needle) {
    size_t off = 0;
    while (off < blobLen) {
        const char *tok = blob + off;
        size_t len = strnlen(tok, blobLen - off);
        if (len == 0) break;
        if (strcasestr(needle, tok) != NULL) return YES;
        off += len + 1;
    }
    return NO;
}

#pragma mark - 反 Frida / 反注入：线程 + 镜像

static NSArray<NSString *> *jfSuspiciousThreadNames(void) {
    const char *kw = jfThreadKw();
    size_t kwLen = sizeof(kJFThreadKwB);

    NSMutableArray<NSString *> *hits = [NSMutableArray array];
    mach_port_t task = mach_task_self();
    thread_act_array_t threads = NULL;
    mach_msg_type_number_t n = 0;
    if (task_threads(task, &threads, &n) != KERN_SUCCESS) return hits;

    for (mach_msg_type_number_t i = 0; i < n; i++) {
        char name[64] = {0};
        pthread_t pth = pthread_from_mach_thread_np(threads[i]);
        if (pth) {
            (void)pthread_getname_np(pth, name, sizeof(name) - 1);
        }
        if (name[0] == 0) {
            struct thread_extended_info tei;
            mach_msg_type_number_t cnt = THREAD_EXTENDED_INFO_COUNT;
            if (thread_info(threads[i], THREAD_EXTENDED_INFO,
                            (thread_info_t)&tei, &cnt) == KERN_SUCCESS) {
                memcpy(name, tei.pth_name, sizeof(tei.pth_name) - 1);
            }
        }
        if (name[0] == 0) continue;
        if (jfBlobContains(kw, kwLen, name)) {
            NSString *s = [NSString stringWithUTF8String:name];
            if (s.length && ![hits containsObject:s]) [hits addObject:s];
        }
    }
    for (mach_msg_type_number_t i = 0; i < n; i++) mach_port_deallocate(task, threads[i]);
    if (threads) vm_deallocate(task, (vm_address_t)threads, sizeof(thread_t) * n);
    return hits;
}

static NSArray<NSString *> *jfSuspiciousImageNames(void) {
    const char *kw = jfImageKw();
    size_t kwLen = sizeof(kJFImageKwB);

    NSMutableArray<NSString *> *hits = [NSMutableArray array];
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (!nm) continue;
        if (jfBlobContains(kw, kwLen, nm)) {
            NSString *s = [NSString stringWithUTF8String:nm];
            if (s.length && ![hits containsObject:s]) [hits addObject:s];
        }
    }
    return hits;
}

static BOOL jfPortOpen(int port, int timeoutMs) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, (flags < 0 ? 0 : flags) | O_NONBLOCK);

    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons((uint16_t)port);
    sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    BOOL open = NO;
    int r = connect(fd, (struct sockaddr *)&sa, sizeof(sa));
    if (r == 0) {
        open = YES;
    } else if (errno == EINPROGRESS) {
        fd_set wf; FD_ZERO(&wf); FD_SET(fd, &wf);
        struct timeval tv;
        tv.tv_sec = timeoutMs / 1000;
        tv.tv_usec = (timeoutMs % 1000) * 1000;
        if (select(fd + 1, NULL, &wf, NULL, &tv) > 0) {
            int err = 0; socklen_t el = sizeof(err);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) == 0 && err == 0) open = YES;
        }
    }
    close(fd);
    return open;
}

static NSArray<NSString *> *jfOpenFridaPorts(NSArray<NSNumber *> *ports) {
    NSMutableArray<NSString *> *hits = [NSMutableArray array];
    for (NSNumber *p in ports ?: @[@27042, @27043, @4444]) {
        int port = p.intValue;
        if (port > 0 && jfPortOpen(port, 30)) {
            [hits addObject:[NSString stringWithFormat:@"127.0.0.1:%d", port]];
        }
    }
    return hits;
}

#pragma mark - 越狱痕迹 / 抓包环境

static const uint8_t kJFSecPathBlob[] = {
    0x6E, 0x03, 0x33, 0x34, 0x29, 0x2F, 0x24, 0x29, 0x3D, 0x23, 0x24, 0x22, 0x3E, 0x61, 0x0C, 0x29,
    0x35, 0x3B, 0x32, 0x7A, 0x34, 0x26, 0x27, 0x58, 0x76, 0x1B, 0x2B, 0x2C, 0x31, 0x37, 0x3C, 0x01,
    0x15, 0x0B, 0x0C, 0x0A, 0x16, 0x49, 0x34, 0x01, 0x05, 0x0F, 0x04, 0x42, 0x0C, 0x1E, 0x1F, 0x70,
    0x5E, 0x33, 0x03, 0x04, 0x19, 0x1F, 0x14, 0x19, 0x0D, 0x13, 0x14, 0x12, 0x0E, 0x51, 0x25, 0xE5,
    0xE3, 0xF0, 0xE2, 0xAA, 0xE4, 0xF6, 0xF7, 0x88, 0xA6, 0xC6, 0xE2, 0xEE, 0xFF, 0xEF, 0xFD, 0xE9,
    0xBE, 0xDF, 0xFC, 0xF6, 0xFC, 0xFA, 0xF2, 0xCB, 0xEC, 0xF8, 0xE8, 0xE8, 0xEF, 0xFF, 0xEB, 0xC5,
    0x8E, 0xEF, 0xCC, 0xC6, 0xCC, 0xCA, 0xC2, 0xFB, 0xDC, 0xC8, 0xD8, 0xD8, 0xDF, 0xCF, 0xDB, 0xD5,
    0x9F, 0xD6, 0xCA, 0xD8, 0xDC, 0xD4, 0xB7, 0x97, 0xCC, 0xC9, 0xC9, 0x93, 0xCE, 0xDC, 0xD6, 0xAE,
    0xEE, 0xB1, 0xB0, 0xAC, 0xA1, 0xC6, 0xE8, 0xBD, 0xBA, 0xB8, 0xE4, 0xAE, 0xA4, 0xA0, 0xE0, 0xA3,
    0xA2, 0xBA, 0xD3, 0xFB, 0xB7, 0xBF, 0xB9, 0xF7, 0xBB, 0xBB, 0xA8, 0xB4, 0xDD, 0xF1, 0xBA, 0x94,
    0x82, 0xCD, 0x82, 0x94, 0x91, 0xE6, 0xC8, 0x98, 0x9B, 0x83, 0x9D, 0x8D, 0x99, 0x8B, 0xC0, 0x86,
    0x90, 0x80, 0xDC, 0x98, 0x9C, 0x94, 0xD8, 0x9C, 0x89, 0x91, 0x9C, 0xFC, 0xD2, 0x8B, 0x8C, 0x72,
    0x2E, 0x6E, 0x6A, 0x66, 0x60, 0x7E, 0x62, 0x6B, 0x26, 0x69, 0x72, 0x68, 0x64, 0x6F, 0x0F, 0x3F,
    0x67, 0x73, 0x61, 0x3B, 0x7F, 0x74, 0x17, 0x37, 0x6F, 0x7B, 0x69, 0x33, 0x77, 0x7C, 0x30, 0x55,
    0x52, 0x50, 0x0C, 0x46, 0x4C, 0x48, 0x08, 0x28, 0x06, 0x5C, 0x4A, 0x5E, 0x02, 0x44, 0x4D, 0x1F,
    0x44, 0x41, 0x41, 0x1B, 0x59, 0x5F, 0x55, 0x17, 0x55, 0x53, 0x59, 0x54, 0x52, 0x51, 0x54, 0x25,
    0x33, 0x6C, 0x27, 0x3D, 0x29, 0x2F, 0x25, 0x48, 0x66, 0x3C, 0x2A, 0x3E, 0x62, 0x24, 0x2D, 0x7F,
    0x24, 0x21, 0x21, 0x7B, 0x39, 0x3F, 0x35, 0x77, 0x35, 0x33, 0x39, 0x2F, 0x28, 0x3C, 0x2C, 0x14,
    0x08, 0x16, 0x16, 0x10, 0x00, 0x48, 0x03, 0x11, 0x05, 0x03, 0x09, 0x6C, 0x42, 0x18, 0x0E, 0x02,
    0x5E, 0x18, 0x11, 0x5B, 0x39, 0x1F, 0x15, 0x0A, 0x18, 0x08, 0x02, 0x53, 0x2D, 0x0C, 0x1A, 0xE6,
    0xE4, 0xF0, 0xE6, 0xEA, 0xE6, 0xE3, 0xC5, 0xFD, 0xE7, 0xEE, 0xE7, 0xE9, 0xFE, 0x8E, 0xA0, 0xE6,
    0xF0, 0xE0, 0xBC, 0xFE, 0xF7, 0xB9, 0xE2, 0xEB, 0xEB, 0xB5, 0xF9, 0xF5, 0xF3, 0xB1, 0xF9, 0xD2,
    0xC8, 0xC6, 0xC2, 0x89, 0xD6, 0xC3, 0xD5, 0xDE, 0xCC, 0xD8, 0xAB, 0x83, 0xDD, 0xDC, 0xC6, 0xC6,
    0xD0, 0xC6, 0xD6, 0x9B, 0xC5, 0xC4, 0xD2, 0xDA, 0xD6, 0xD5, 0xCF, 0x93, 0xD7, 0xDC, 0xBF, 0xEF,
    0xB7, 0xA3, 0xB1, 0xEB, 0xA6, 0xA9, 0xA9, 0xBC, 0xA8, 0xA3, 0xA5, 0xA9, 0xBF, 0xBD, 0xE0, 0x92,
    0xA4, 0xBC, 0xB7, 0xB8, 0xB0, 0xF9, 0x96, 0xA8, 0xA9, 0xB6, 0xB2, 0xBF, 0xBC, 0xAA, 0xB6, 0x8F,
    0x8F, 0xCD, 0xCD, 0x8E, 0x87, 0x94, 0x88, 0x87, 0x9D, 0xEA,
};
#define kJFSecPathKey 0x41

static const char *jfSecPath(int idx) {
    static char buf[2048];
    static volatile int done = 0;
    if (!done) {
        volatile uint8_t kv = kJFSecPathKey;
        size_t n = sizeof(kJFSecPathBlob);
        if (n >= sizeof(buf)) n = sizeof(buf) - 1;
        for (size_t i = 0; i < n; i++) buf[i] = (char)(kJFSecPathBlob[i] ^ (uint8_t)(kv + i));
        buf[n] = 0;
        done = 1;
    }
    const char *p = buf;
    for (int i = 0; i < idx && p; i++) p += strlen(p) + 1;
    return p;
}

static NSArray<NSString *> *jfJailbreakTraces(void) {
    // 路径串全走异或表（见 kJFStrBlob），这里只留索引
    NSMutableArray *hits = [NSMutableArray array];
    for (int i = 0; i < 18; i++) {
        const char *p = jfSecPath(i);
        if (p && *p && access(p, F_OK) == 0) [hits addObject:[NSString stringWithUTF8String:p]];
    }
    return hits;
}

static BOOL jfForkWorks(void) {
#if TARGET_OS_MACCATALYST
    // macOS Catalyst 上 fork 被系统禁止，而且在 libdispatch 进程里 fork 会破坏 once/ulock 状态
    return NO;
#endif
    // fork 在带线程的进程里有死锁风险，但子进程只有 _exit 一条路，所以安全。
    // 只测一次，结果缓存，别每次都 fork。
    static BOOL cached; static dispatch_once_t once;
    dispatch_once(&once, ^{
        pid_t p = fork();
        if (p == 0) _exit(0);
        cached = (p > 0);
    });
    return cached;
}

/// 安全地从字典里取 int：键不存在或不是 CFNumber 就当 0。
/// ★ 真机崩溃根因：CFNumberGetValue(NULL) 会一路走到 CF_IS_OBJC(NULL) → SIGSEGV(0x0)
static void jfCFInt(CFDictionaryRef dict, CFStringRef key, int *out) {
    if (!dict || !key || !out) return;
    CFTypeRef v = CFDictionaryGetValue(dict, key);
    if (!v || CFGetTypeID(v) != CFNumberGetTypeID()) return;
    int tmp = 0;
    if (CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &tmp)) *out = tmp;
}

/// 系统代理：__SCOPED__ 里任一接口开了 HTTP/HTTPS/SOCKS 就算
static BOOL jfSystemProxyActive(void) {
    typedef CFDictionaryRef (*JFCopySysProxy)(void);
    static JFCopySysProxy fn = NULL;
    static BOOL tried = NO;
    if (!tried) {
        tried = YES;
        void *h = dlopen("/System/Library/Frameworks/CFNetwork.framework/CFNetwork", RTLD_LAZY);
        if (h) fn = (JFCopySysProxy)dlsym(h, jfSymCopyProxy());
    }
    if (!fn) return NO;

    CFDictionaryRef d = fn();
    if (!d) return NO;
    BOOL on = NO;

    CFTypeRef scoped = CFDictionaryGetValue(d, CFSTR("__SCOPED__"));
    if (scoped && CFGetTypeID(scoped) == CFDictionaryGetTypeID()) {
        CFDictionaryRef sd = (CFDictionaryRef)scoped;
        CFIndex n = CFDictionaryGetCount(sd);
        const void *keys[64], *vals[64];
        if (n > 64) n = 64;
        CFDictionaryGetKeysAndValues(sd, keys, vals);
        for (CFIndex i = 0; i < n && !on; i++) {
            if (!vals[i] || CFGetTypeID(vals[i]) != CFDictionaryGetTypeID()) continue;
            CFDictionaryRef e = (CFDictionaryRef)vals[i];
            int http = 0, https = 0, socks = 0;
            jfCFInt(e, CFSTR("HTTPEnable"),  &http);
            jfCFInt(e, CFSTR("HTTPSEnable"), &https);
            jfCFInt(e, CFSTR("SOCKSEnable"), &socks);
            if (http || https || socks) on = YES;
        }
    }
    if (!on) {
        int http = 0;
        jfCFInt(d, CFSTR("HTTPEnable"), &http);
        if (http) on = YES;
    }
    CFRelease(d);
    return on;
}

static NSArray<NSString *> *jfVPNInterfaces(void) {
    NSMutableArray<NSString *> *hits = [NSMutableArray array];
    struct ifaddrs *ifa = NULL;
    if (getifaddrs(&ifa) != 0) return hits;
    for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
        if (!p->ifa_name) continue;
        unsigned int f = p->ifa_flags;
        if (!(f & IFF_UP)) continue;
        if (strncmp(p->ifa_name, "utun", 4) == 0 ||
            strncmp(p->ifa_name, "ipsec", 5) == 0 ||
            strncmp(p->ifa_name, "ppp", 3) == 0 ||
            strncmp(p->ifa_name, "tap", 3) == 0 ||
            strncmp(p->ifa_name, "tun", 3) == 0) {
            NSString *s = [NSString stringWithUTF8String:p->ifa_name];
            if (s.length && ![hits containsObject:s]) [hits addObject:s];
        }
    }
    freeifaddrs(ifa);
    return hits;
}

/// 用户/管理员域装的根证书 = Charles / Proxyman / Stream / Thor 之类抓包工具的指纹。
/// SecTrustSettingsCopyCertificates 不是所有 iOS 版本都能用，拿不到就当没装（fail-open，别瞎杀）。
static NSArray<NSString *> *jfUserRootCAs(void) {
    typedef OSStatus (*JFCopyCerts)(int domain, CFArrayRef *out);
    typedef OSStatus (*JFCopyTrust)(SecCertificateRef cert, int domain, CFArrayRef *out);

    static JFCopyCerts copyCerts = NULL;
    static JFCopyTrust copyTrust = NULL;
    static BOOL tried = NO;
    if (!tried) {
        tried = YES;
        void *h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY);
        if (h) {
            copyCerts = (JFCopyCerts)dlsym(h, jfSymTrustCerts());
            copyTrust = (JFCopyTrust)dlsym(h, jfSymTrustSettings());
        }
    }
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    if (!copyCerts) return out;

    // 只看 kSecTrustSettingsDomainUser(2)：抓包工具的根证书是用户自己装并"完全信任"的，
    // 只会落在 user 域。admin 域在 macOS 上会把整份系统根证书带出来（噪音），不看了。
    CFArrayRef arr = NULL;
    if (copyCerts(2, &arr) != noErr || !arr) { if (arr) CFRelease(arr); return out; }
    CFIndex n = CFArrayGetCount(arr);
    for (CFIndex i = 0; i < n && out.count < 8; i++) {
        SecCertificateRef c = (SecCertificateRef)CFArrayGetValueAtIndex(arr, i);
        if (!c || CFGetTypeID(c) != SecCertificateGetTypeID()) continue;

        // 必须真的带 trust settings 才算"被信任的根证书"，
        // 光躺在钥匙串里没开信任的证不影响 TLS，不报。
        if (copyTrust) {
            CFArrayRef ts = NULL;
            OSStatus st = copyTrust(c, 2, &ts);
            BOOL trusted = (st == noErr && ts && CFArrayGetCount(ts) > 0);
            if (ts) CFRelease(ts);
            if (!trusted) continue;
        }

        CFStringRef sum = SecCertificateCopySubjectSummary(c);
        NSString *s = sum ? (__bridge_transfer NSString *)sum : @"(unnamed)";
        if (s.length && ![out containsObject:s]) [out addObject:s];
    }
    CFRelease(arr);
    return out;
}

#pragma mark - 代码段完整性

static uint64_t jfTextHash(BOOL full) {
    const uint8_t *b = NULL; size_t n = 0;
    if (!jfTextRange(&b, &n, NULL) || !b || n == 0) return 0;
    if (full) return jfFNV(b, n, 0);
    // 抽样：步长 7（质数，避免和指令对齐撞车），大约 1/7 字节参与
    uint64_t h = 0xcbf29ce484222325ULL;
    for (size_t i = 0; i < n; i += 7) {
        h ^= (uint64_t)b[i];
        h *= 0x100000001b3ULL;
    }
    // 尾部再算 64 字节，防"只改末尾"
    size_t tail = n > 64 ? n - 64 : 0;
    for (size_t i = tail; i < n; i++) {
        h ^= (uint64_t)b[i];
        h *= 0x100000001b3ULL;
    }
    return h;
}

static NSUInteger jfTextBreakpoints(void) {
    const uint8_t *b = NULL; size_t n = 0;
    if (!jfTextRange(&b, &n, NULL) || !b) return 0;
    NSUInteger hits = 0;
    size_t words = n / 4;
    const uint32_t *w = (const uint32_t *)b;
    // AArch64 BRK: 1101 0100 001i iiii iiii iiii iii0 0000
    for (size_t i = 0; i < words; i++) {
        if ((w[i] & 0xFFE0001Fu) == 0xD4200000u) hits++;
    }
    return hits;
}

/// 内存里的 __text 和可执行文件里的 __text 比：抓脱壳/热补丁/加载后被改写
static BOOL jfTextDiffersFromFile(void) {
    const uint8_t *mem = NULL; size_t n = 0; uint32_t off = 0;
    if (!jfTextRange(&mem, &n, &off) || !mem || n == 0) return NO;

    char path[1024] = {0};
    uint32_t plen = sizeof(path);
    if (_NSGetExecutablePath(path, &plen) != 0) return NO;

    int fd = open(path, O_RDONLY);
    if (fd < 0) return NO;
    size_t cap = n > (8u << 20) ? (8u << 20) : n;      // 最多比 8MB，别把启动拖死
    uint8_t *buf = (uint8_t *)malloc(cap);
    if (!buf) { close(fd); return NO; }
    ssize_t got = pread(fd, buf, cap, (off_t)off);
    close(fd);
    if (got <= 0) { free(buf); return NO; }
    BOOL differ = memcmp(buf, mem, (size_t)got) != 0;
    free(buf);
    return differ;
}

#pragma mark - 匿名 RX 页扫描（Frida 的 trampoline / gadget 代码页躲在这里）

// 已加载镜像的地址区间表（用来判断"这块可执行内存是不是属于某个正规 dylib"）
typedef struct { uintptr_t start, end; } jfRange;

static int jfImageRanges(jfRange *out, int cap) {
    int n = 0;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count && n < cap; i++) {
        const struct mach_header_64 *h =
            (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!h || h->magic != MH_MAGIC_64) continue;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        const uint8_t *p = (const uint8_t *)h + sizeof(struct mach_header_64);
        for (uint32_t c = 0; c < h->ncmds; c++) {
            const struct load_command *lc = (const struct load_command *)p;
            if (lc->cmdsize < sizeof(struct load_command)) break;
            if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
                if (seg->vmsize > 0) {
                    out[n].start = (uintptr_t)(seg->vmaddr + slide);
                    out[n].end   = (uintptr_t)(seg->vmaddr + slide + seg->vmsize);
                    n++;
                }
            }
            p += lc->cmdsize;
        }
    }
    return n;
}

static BOOL jfRangeHas(const jfRange *r, int n, uintptr_t a) {
    for (int i = 0; i < n; i++) if (a >= r[i].start && a < r[i].end) return YES;
    return NO;
}

/// 统计本进程可执行内存页：总数 / 不属于任何已加载镜像的"孤儿 RX" / 其中匿名(无文件背书)的
/// Frida 的 Interceptor trampoline、gadget 代码页都落在孤儿 RX 里，且没有文件路径。
static void jfScanRX(int *total, int *orphan, int *anon, uintptr_t *sample) {
    if (total) *total = 0;
    if (orphan) *orphan = 0;
    if (anon) *anon = 0;
    if (sample) *sample = 0;

    static jfRange ranges[4096];
    int rn = jfImageRanges(ranges, 4096);

    // proc_regionfilename 在 iOS 上通常被沙盒挡住；拿得到就用它判文件背书，拿不到就只靠区间判断
    typedef int (*JFRegionFile)(int pid, uint64_t addr, void *buf, uint32_t bufsize);
    // 不用 dispatch_once：Catalyst 上这一处偶发 ulock 崩溃（once 状态被踩），
    // 这里只是 dlsym 一次，直接用普通静态变量 + 空指针判断就够了
    static JFRegionFile regionFile = NULL;
    static BOOL regionFileTried = NO;
    if (!regionFileTried) {
        regionFileTried = YES;
        regionFile = (JFRegionFile)dlsym(RTLD_DEFAULT, jfSymProcRegion());
    }

    mach_port_t task = mach_task_self();
    vm_address_t addr = 0;
    int t = 0, o = 0, a = 0;
    while (1) {
        vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(task, &addr, &size, VM_REGION_BASIC_INFO_64,
                                        (vm_region_info_t)&info, &cnt, &obj);
        if (obj != MACH_PORT_NULL) mach_port_deallocate(task, obj);
        if (kr != KERN_SUCCESS || size == 0) break;

        if (info.protection & VM_PROT_EXECUTE) {
            t++;
            if (!jfRangeHas(ranges, rn, (uintptr_t)addr)) {
                o++;
                // 有没有文件背书：能读出路径 = 有（正规 mmap 的 dylib / 缓存）
                BOOL hasFile = NO;
                if (regionFile) {
                    char path[PATH_MAX] = {0};
                    if (regionFile(getpid(), (uint64_t)addr, path, sizeof(path) - 1) > 0
                        && path[0]) hasFile = YES;
                }
                if (!hasFile) {
                    a++;
                    if (sample && *sample == 0) *sample = (uintptr_t)addr;
                }
            }
        }
        addr += size;
    }
    if (total) *total = t;
    if (orphan) *orphan = o;
    if (anon) *anon = a;
}

#pragma mark - 加密函数自检（负样本）

/// 如果 CommonCrypto 被 hook（或者被换成假实现），这两个公开向量一定算不对。
static BOOL jfCryptoSane(NSString **why) {
    // SHA-256("abc")
    NSData *d = jfSHA256([@"abc" dataUsingEncoding:NSUTF8StringEncoding]);
    NSString *hex = jfHexStr(d.bytes, d.length);
    if (![hex isEqualToString:
          @"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"]) {
        if (why) *why = @"SHA-256 自检失败（CommonCrypto 被改）";
        return NO;
    }
    // HMAC-SHA256 (RFC 4231 case 1)
    uint8_t key[20]; memset(key, 0x0b, sizeof(key));
    NSData *mac = nil;
    {
        uint8_t out[CC_SHA256_DIGEST_LENGTH] = {0};
        CCHmac(kCCHmacAlgSHA256, key, sizeof(key), "Hi There", 8, out);
        mac = [NSData dataWithBytes:out length:sizeof(out)];
    }
    NSString *mhex = jfHexStr(mac.bytes, mac.length);
    if (![mhex isEqualToString:
          @"b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"]) {
        if (why) *why = @"HMAC-SHA256 自检失败（CommonCrypto 被改）";
        return NO;
    }
    return YES;
}

#pragma mark - keychain（设备指纹用，和 JFAuth 分开 service，避免互相覆盖）

static NSString *const kJFSecKCService = @"com.tools.syshelper.sec";
static NSString *const kJFSecKCFpKey   = @"fp";

static NSData *jfKCGet(NSString *key) {
    NSDictionary *q = @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                         (__bridge id)kSecAttrService: kJFSecKCService,
                         (__bridge id)kSecAttrAccount: key,
                         (__bridge id)kSecReturnData: @YES,
                         (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne };
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess || !out) {
        if (out) CFRelease(out);
        return nil;
    }
    return (__bridge_transfer NSData *)out;
}

static void jfKCSet(NSString *key, NSData *val) {
    NSDictionary *base = @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                            (__bridge id)kSecAttrService: kJFSecKCService,
                            (__bridge id)kSecAttrAccount: key };
    SecItemDelete((__bridge CFDictionaryRef)base);
    if (!val) return;
    NSMutableDictionary *m = [base mutableCopy];
    m[(__bridge id)kSecValueData] = val;
    m[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    SecItemAdd((__bridge CFDictionaryRef)m, NULL);
}

#pragma mark -

@interface JFu7c ()
- (JFRisk)checkFast;
- (void)raise:(JFRisk)r why:(NSString *)why;
@end

@implementation JFu7c {
    dispatch_queue_t _q;
    dispatch_source_t _fastTimer;
    dispatch_source_t _fullTimer;
    NSMutableArray<NSDictionary *> *_watched;   // @{name, ptr, bytes}
    uint64_t _baseFast, _baseFull;
    NSUInteger _baseBp;
    int _baseRX;
    int _baseOrphan;
    int _baseAnon;
    JFRisk _last;
    NSString *_report;
    NSMutableSet<NSString *> *_seen;            // 已经报过的证据，避免刷屏
}

+ (instancetype)shared {
    static JFu7c *s; static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [JFu7c new];
        s->_q = dispatch_queue_create("jf.secure", DISPATCH_QUEUE_SERIAL);
        s->_watched = [NSMutableArray array];
        s->_seen = [NSMutableSet set];
        s.f0xd = 3.0;
        s.f0xe = 15.0;
        s.p0xf = @[@27042, @27043, @4444];
        s.p0xc = @[];
    });
    return s;
}

#pragma mark - 安装

- (void)g0x1 {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // ① 封 attach。注意：必须在被挂之前（所以要最早调）
        jfDenyAttach();

        // ② 拍基线（三次取一致值，防刚启动时页还没稳定）
        _baseFast = [JFu7c textHashFast];
        _baseFull = [JFu7c textHashFull];
        _baseBp   = [JFu7c textBreakpoints];
        {
            int t = 0, o = 0, a = 0;
            jfScanRX(&t, &o, &a, NULL);
            _baseRX = t; _baseOrphan = o; _baseAnon = a;
        }

        // ③ 巡检定时器（弱引用 self 没必要，单例活到进程结束）
        __weak typeof(self) ws = self;
        if (self.f0xd > 0) {
            _fastTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _q);
            dispatch_source_set_timer(_fastTimer,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(self.f0xd * NSEC_PER_SEC)),
                                      (uint64_t)(self.f0xd * NSEC_PER_SEC),
                                      (uint64_t)(0.5 * NSEC_PER_SEC));
            dispatch_source_set_event_handler(_fastTimer, ^{ [ws checkFast]; });
            dispatch_resume(_fastTimer);
        }
        if (self.f0xe > 0) {
            _fullTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _q);
            dispatch_source_set_timer(_fullTimer,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(self.f0xe * NSEC_PER_SEC)),
                                      (uint64_t)(self.f0xe * NSEC_PER_SEC),
                                      (uint64_t)(2.0 * NSEC_PER_SEC));
            dispatch_source_set_event_handler(_fullTimer, ^{ [ws scan]; });
            dispatch_resume(_fullTimer);
        }
    });
}

#pragma mark - 快检（只做便宜的：调试器 / 线程名 / 代码段抽样）

/// 盯着的关键函数前 32 字节有没有被改（抓内联 hook 最直接的一招）
- (JFRisk)watchedRisk:(NSMutableString *)why {
    JFRisk r = JFRiskNone;
    NSArray *snap = nil;
    @synchronized (_watched) { snap = [_watched copy]; }
    for (NSDictionary *w in snap) {
        const uint8_t *p = (const uint8_t *)[w[@"ptr"] pointerValue];
        NSData *base = w[@"bytes"];
        if (!p || base.length < 8) continue;
        if (memcmp(p, base.bytes, MIN((NSUInteger)32, base.length)) != 0) {
            r |= JFRiskHook;
            if (why) [why appendFormat:@"%@ 被改 ", w[@"name"]];
        }
    }
    return r;
}

- (JFRisk)checkFast {
    JFRisk r = JFRiskNone;
    NSMutableString *why = [NSMutableString string];

    if (jfDebuggerAttached()) {
        r |= JFRiskDebugger;
        [why appendString:@"P_TRACED "];
    }
    if (jfCSDebugged()) {
        r |= JFRiskDebugger;
        [why appendString:@"CS_DEBUGGED "];
    }
    NSArray<NSString *> *threads = jfSuspiciousThreadNames();
    if (threads.count) {
        r |= JFRiskFrida;
        [why appendFormat:@"线程=%@ ", [threads componentsJoinedByString:@","]];
    }
    uint64_t fast = [JFu7c textHashFast];
    if (_baseFast && fast != _baseFast) {
        r |= JFRiskHook;
        [why appendFormat:@"代码段变了 %016llx→%016llx ", (unsigned long long)_baseFast,
             (unsigned long long)fast];
    }
    NSUInteger bp = [JFu7c textBreakpoints];
    if (_baseBp && bp > _baseBp) {
        r |= JFRiskHook;
        [why appendFormat:@"BRK %lu→%lu ", (unsigned long)_baseBp, (unsigned long)bp];
    }
    // 盯防的关键函数前 32 字节
    r |= [self watchedRisk:why];

    if (r != JFRiskNone) [self raise:r why:why.copy];
    return r;
}

#pragma mark - 全检

- (JFRisk)scan {
    JFRisk r = JFRiskNone;
    NSMutableString *report = [NSMutableString string];
    NSMutableString *why = [NSMutableString string];

    // ① 调试器
    BOOL traced = jfDebuggerAttached();
    BOOL csdbg = jfCSDebugged();
    int exc = jfExceptionPortCount();
    if (traced || csdbg) { r |= JFRiskDebugger; [why appendString:@"调试器 "]; }
    [report appendFormat:@"调试器      %@ (P_TRACED=%d CS_DEBUGGED=%d 异常端口=%d)\n",
        (traced || csdbg) ? @"⚠️" : @"✅", traced ? 1 : 0, csdbg ? 1 : 0, exc];

    // ② Frida
    NSArray<NSString *> *th = jfSuspiciousThreadNames();
    NSArray<NSString *> *imgs = jfSuspiciousImageNames();
    NSArray<NSString *> *ports = jfOpenFridaPorts(self.p0xf);
    if (th.count || ports.count) { r |= JFRiskFrida; [why appendString:@"Frida "]; }
    [report appendFormat:@"Frida       %@ (线程=%@ 端口=%@)\n",
        (th.count || ports.count) ? @"⚠️" : @"✅",
        th.count ? [th componentsJoinedByString:@","] : @"无",
        ports.count ? [ports componentsJoinedByString:@","] : @"无"];

    // ③ 注入
    NSMutableArray<NSString *> *injected = [imgs mutableCopy] ?: [NSMutableArray array];
    for (NSString *prefix in self.p0xc) {
        [injected filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *p, id b) {
            return ![p hasPrefix:prefix];
        }]];
    }
    if (injected.count) {
        r |= JFRiskInjection;
        [why appendString:@"注入 "];
    }
    [report appendFormat:@"注入库      %@ (%@)\n",
        injected.count ? @"⚠️" : @"✅",
        injected.count ? [injected componentsJoinedByString:@","] : @"无"];

    // ④ 盯防函数
    JFRisk wrisk = [self watchedRisk:why];
    r |= wrisk;

    // ⑤ 代码段
    uint64_t fast = [JFu7c textHashFast];
    uint64_t full = [JFu7c textHashFull];
    NSUInteger bp = [JFu7c textBreakpoints];
    int rxT = 0, rxO = 0, rxA = 0;
    uintptr_t rxSample = 0;
    jfScanRX(&rxT, &rxO, &rxA, &rxSample);
    // 匿名可执行页在装好防护之后**新冒出来** = 有人在往里塞代码（Frida trampoline 最典型）。
    // 绝对数量也看一眼：8 页以上的匿名 RX 基本不可能是正常 JIT。
    BOOL rxFrida = NO;
    if (rxA > _baseAnon) rxFrida = YES;
    if (rxA >= 8) rxFrida = YES;
    if (rxFrida) {
        r |= JFRiskFrida;
        [why appendFormat:@"匿名RX页 %d(基线 %d)@%p ", rxA, _baseAnon, (void *)rxSample];
    }
    BOOL hook = (_baseFast && fast != _baseFast) ||
                (_baseFull && full != _baseFull) ||
                (_baseBp && bp > _baseBp);
    if (hook) { r |= JFRiskHook; [why appendString:@"代码被改 "]; }
    [report appendFormat:@"代码段      %@ (fast %016llx/%016llx full %016llx/%016llx brk %lu/%lu)\n",
        hook ? @"⚠️" : @"✅",
        (unsigned long long)fast, (unsigned long long)_baseFast,
        (unsigned long long)full, (unsigned long long)_baseFull,
        (unsigned long)bp, (unsigned long)_baseBp];
    [report appendFormat:@"可执行内存  %@ (RX %d 页 / 孤儿 RX %d / 匿名 RX %d，基线 %d/%d/%d%s)\n",
        rxFrida ? @"⚠️ 有新冒出的匿名可执行页" : @"✅",
        rxT, rxO, rxA, _baseRX, _baseOrphan, _baseAnon,
        rxSample ? [[NSString stringWithFormat:@" 首块@%p", (void *)rxSample] UTF8String] : ""];

    // ⑤ 内存 vs 文件
    BOOL differ = jfTextDiffersFromFile();
    if (differ) { r |= JFRiskCodeTamper; [why appendString:@"内存代码≠文件 "]; }
    [report appendFormat:@"代码对比    %@\n", differ ? @"⚠️ 内存和可执行文件不一致" : @"✅"];

    // ⑥ 加密函数自检
    NSString *cwhy = nil;
    if (!jfCryptoSane(&cwhy)) {
        r |= JFRiskCryptoPwned;
        [why appendFormat:@"%@ ", cwhy];
    }
    [report appendFormat:@"加密自检    %@\n", cwhy ?: @"✅"];

    // ⑦ 抓包环境（环境类，不进 HOSTILE）
    BOOL proxy = jfSystemProxyActive();
    NSArray<NSString *> *vpn = jfVPNInterfaces();
    NSArray<NSString *> *cas = jfUserRootCAs();
    if (proxy) r |= JFRiskProxy;
    if (vpn.count) r |= JFRiskVpn;
    if (cas.count) r |= JFRiskUserCA;
    [report appendFormat:@"代理        %@\n", proxy ? @"⚠️ 系统代理开着" : @"✅"];
    [report appendFormat:@"VPN         %@\n", vpn.count ? [NSString stringWithFormat:@"⚠️ %@", [vpn componentsJoinedByString:@","]] : @"✅"];
    [report appendFormat:@"用户根证书  %@\n", cas.count ? [NSString stringWithFormat:@"⚠️ %@", [cas componentsJoinedByString:@","]] : @"✅"];

    // ⑧ 越狱痕迹（本产品预期为真，只记录）
    NSArray<NSString *> *jb = jfJailbreakTraces();
    BOOL forked = jfForkWorks();
    if (jb.count || forked) r |= JFRiskJailbroken;
    [report appendFormat:@"越狱痕迹    %@ (fork=%d 命中 %lu 个路径)\n",
        (jb.count || forked) ? @"ℹ️ 是（正常，本产品就跑这上面）" : @"—",
        forked ? 1 : 0, (unsigned long)jb.count];

    // ⑨ 环境异常
    BOOL envBad = NO;
    {
        const char *envKw = jfEnvKw();
        size_t envLen = sizeof(kJFEnvKwB);
        size_t off = 0;
        while (off < envLen) {
            const char *name = envKw + off;
            size_t len = strnlen(name, envLen - off);
            if (len == 0) break;
            if (getenv(name)) {
                envBad = YES;
                [why appendFormat:@"%s ", name];
            }
            off += len + 1;
        }
    }
    if (envBad) r |= JFRiskEnvAnomaly;
    [report appendFormat:@"环境变量    %@\n", envBad ? @"⚠️ 有注入变量" : @"✅"];

    _last = r;
    _report = [report copy];

    if (r & JFRiskHostileMask)    [self raise:r why:why.copy];
    return r;
}

- (void)raise:(JFRisk)r why:(NSString *)why {
    if (r == JFRiskNone) return;
    NSString *key = [NSString stringWithFormat:@"%lu|%@", (unsigned long)r, why ?: @""];
    @synchronized (_seen) {
        if ([_seen containsObject:key]) return;
        [_seen addObject:key];
    }
    void (^cb)(JFRisk, NSString *) = self.o0xb;
    if (cb) {
        NSString *w = [why copy] ?: @"";
        dispatch_async(dispatch_get_main_queue(), ^{ cb(r, w); });
    }
}

- (BOOL)h0x8 { return (_last & JFRiskHostileMask) != 0; }
- (NSString *)l0x9 { return _report ?: @""; }

#pragma mark - 风险编码 / 证据

- (NSString *)r0x3:(JFRisk)risk {
    if (risk == JFRiskNone) return @"ok";
    NSMutableArray *a = [NSMutableArray array];
    if (risk & JFRiskDebugger)    [a addObject:@"dbg"];
    if (risk & JFRiskFrida)       [a addObject:[NSString stringWithFormat:@"%@%@", @"fr", @"ida"]];
    if (risk & JFRiskInjection)   [a addObject:@"inj"];
    if (risk & JFRiskHook)        [a addObject:@"hook"];
    if (risk & JFRiskCodeTamper)  [a addObject:@"tamper"];
    if (risk & JFRiskCryptoPwned) [a addObject:@"crypto"];
    if (risk & JFRiskProxy)       [a addObject:@"proxy"];
    if (risk & JFRiskVpn)         [a addObject:@"vpn"];
    if (risk & JFRiskUserCA)      [a addObject:@"ca"];
    if (risk & JFRiskJailbroken)  [a addObject:@"jb"];
    if (risk & JFRiskEnvAnomaly)  [a addObject:@"env"];
    return [a componentsJoinedByString:@","];
}

// 内置 HMAC 密钥（XOR 混淆，别指望挡得住决心，只挡 strings）
static const uint8_t kJFEvKeyB[] = {
    0x3C, 0x57, 0x2A, 0x6E, 0x19, 0x44, 0x7B, 0x0D,
    0x51, 0x62, 0x38, 0x4F, 0x25, 0x7A, 0x16, 0x43,
    0x6B, 0x0E, 0x35, 0x58, 0x21, 0x4C, 0x72, 0x07,
    0x3E, 0x60, 0x2D, 0x49, 0x14, 0x77, 0x3A, 0x5E,
};
#define kJFEvKeyK 0x2B

static NSData *jfEvidenceKey(void) {
    static NSMutableData *k;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        volatile uint8_t kv = kJFEvKeyK;
        k = [NSMutableData dataWithLength:sizeof(kJFEvKeyB)];
        uint8_t *p = k.mutableBytes;
        for (size_t i = 0; i < sizeof(kJFEvKeyB); i++) p[i] = kJFEvKeyB[i] ^ (uint8_t)(kv + i);
    });
    return k;
}

- (NSString *)e0x7:(JFRisk)risk {
    // 时间窗：5 分钟一格，服务端允许前后各一格，避免时钟误差
    NSInteger win = (NSInteger)([NSDate date].timeIntervalSince1970 / 300);
    NSString *canonical = [NSString stringWithFormat:@"%@|%@|%ld",
                           [self r0x3:risk], [self d0x5], (long)win];
    NSData *msg = [canonical dataUsingEncoding:NSUTF8StringEncoding];
    NSData *key = jfEvidenceKey();
    uint8_t out[CC_SHA256_DIGEST_LENGTH] = {0};
    CCHmac(kCCHmacAlgSHA256, key.bytes, key.length, msg.bytes, msg.length, out);
    // 格式：<32hex>.<r0x3> —— 服务端拆开复算，对不上就是伪造/被改
    return [NSString stringWithFormat:@"%@.%@", jfHexStr(out, 16), [self r0x3:risk]];
}


- (NSString *)d0x5 {
    static NSString *cached;
    static BOOL tried = NO;
    if (!tried) {
        tried = YES;
        cached = [JFu7c loadOrCreateFingerprint];
    }
    return cached ?: @"s_unknown";
}

+ (NSString *)loadOrCreateFingerprint {
    NSData *d = jfKCGet(kJFSecKCFpKey);
    if (d.length) {
        NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        if (s.length) return s;
    }
    NSMutableString *raw = [NSMutableString string];
#if TARGET_OS_IPHONE
    struct utsname u; uname(&u);
    [raw appendFormat:@"%s|", u.machine];
#endif
    // 磁盘总容量（换机器基本必变，重装不变）
    NSDictionary *attr = [[NSFileManager defaultManager]
                          attributesOfFileSystemForPath:NSHomeDirectory() error:NULL];
    NSNumber *total = attr[NSFileSystemSize];
    [raw appendFormat:@"%lld|", total.longLongValue];
    // 首次生成时的一次性随机（落 keychain，卸载重装还在）
    uint8_t rnd[16] = {0};
    (void)SecRandomCopyBytes(kSecRandomDefault, sizeof(rnd), rnd);
    [raw appendFormat:@"%@|", jfHexStr(rnd, sizeof(rnd))];
    [raw appendFormat:@"%lu", (unsigned long)_dyld_image_count()];

    NSData *h = jfSHA256([raw dataUsingEncoding:NSUTF8StringEncoding]);
    NSString *fp = [@"s_" stringByAppendingString:[jfHexStr(h.bytes, 16) substringToIndex:32]];
    jfKCSet(kJFSecKCFpKey, [fp dataUsingEncoding:NSUTF8StringEncoding]);
    return fp;
}

#pragma mark - 盯防

- (void)w0x2:(const void *)fn named:(NSString *)name {
    if (!fn) return;
    // ★ arm64e：函数指针是 PAC 签名的，必须 strip 掉才能当普通指针读字节，
    //   否则读的是 0x3e70... 这种签名地址 → EXC_BAD_ACCESS（就是那次闪退）
    const void *raw = fn;
#if __has_feature(ptrauth_calls)
    raw = __builtin_ptrauth_strip(fn, ptrauth_key_function_pointer);
#endif
    const uint8_t *p = (const uint8_t *)raw;
    NSData *bytes = [NSData dataWithBytes:p length:32];
    @synchronized (_watched) {
        [_watched addObject:@{ @"name": name ?: @"fn",
                               @"ptr": [NSValue valueWithPointer:raw],
                               @"bytes": bytes }];
    }
}

#pragma mark - 负样本：验签函数是否被换成"永远返回真"

+ (BOOL)v0x6:(SecKeyRef)pubKey {
    if (!pubKey) return YES;   // 没有 key 就没法验，交给别的检测
    // 64 字节全 0x01 的假签名 + 任意消息 → 真 RSA 一定返回 NO
    uint8_t garbage[64];
    memset(garbage, 0x01, sizeof(garbage));
    NSData *sig = [NSData dataWithBytes:garbage length:sizeof(garbage)];
    NSData *msg = [@"jf-probe" dataUsingEncoding:NSUTF8StringEncoding];
    CFErrorRef err = NULL;
    BOOL ok = SecKeyVerifySignature(pubKey,
                                    kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256,
                                    (__bridge CFDataRef)msg, (__bridge CFDataRef)sig, &err);
    if (err) CFRelease(err);
    return ok ? NO : YES;   // 假签名"验过了" = 已经被 hook
}


#pragma mark - 外部上报

- (void)n0x4:(JFRisk)risk why:(NSString *)why {
    if (risk == JFRiskNone) return;
    @synchronized (self) { _last |= risk; }
    [self raise:risk why:why];
}


#pragma mark - 单项检测（公开包装）

+ (BOOL)debuggerAttached { return jfDebuggerAttached(); }
+ (BOOL)csDebugged { return jfCSDebugged(); }
+ (BOOL)denyAttach { return jfDenyAttach(); }
+ (NSArray<NSString *> *)suspiciousThreads { return jfSuspiciousThreadNames(); }
+ (NSArray<NSString *> *)suspiciousImages { return jfSuspiciousImageNames(); }
+ (NSArray<NSString *> *)openFridaPorts {
    return jfOpenFridaPorts([JFu7c shared].p0xf);
}
+ (NSArray<NSString *> *)jailbreakTraces { return jfJailbreakTraces(); }
+ (BOOL)systemProxyActive { return jfSystemProxyActive(); }
+ (NSArray<NSString *> *)vpnInterfaces { return jfVPNInterfaces(); }
+ (NSArray<NSString *> *)userRootCAs { return jfUserRootCAs(); }
+ (uint64_t)textHashFast { return jfTextHash(NO); }
+ (uint64_t)textHashFull { return jfTextHash(YES); }
+ (NSUInteger)textBreakpoints { return jfTextBreakpoints(); }
+ (BOOL)textDiffersFromFile { return jfTextDiffersFromFile(); }

@end

#pragma mark - 仅供测试（正式编译不定义 JF_SEC_TEST，符号不会进包）

#ifdef JF_SEC_TEST
const char *jfTestSym(int idx) {
    switch (idx) {
        case 0: return jfSymCopyProxy();
        case 1: return jfSymTrustCerts();
        case 2: return jfSymTrustSettings();
        case 3: return jfSymProcRegion();
        case 4: return jfThreadKw();
        case 5: return jfImageKw();
        case 6: return jfEnvKw();
    }
    return NULL;
}
#endif
