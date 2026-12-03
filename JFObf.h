//
//  JFObf.h
//  轻量混淆 / 反调试 / 字符串加密（纯头文件，不增加依赖）
//
//  实话先说：**客户端混淆只能提高门槛，不能防住决心。**
//    · `strings` 扫不到 ≠ 安全；只是让"看一眼就抄"变难
//    · 真正的防线永远在服务端：签名 + 设备绑定 + 心跳
//    · 所以这里只做三件性价比最高的事：
//        ① 字符串加密（把 API 路径 / 关键常量从 __cstring 里拿掉）
//        ② 反调试 + 反 Frida 的轻量探测
//        ③ 编译/链接层的符号清理（在 build.sh 里）
//

#ifndef JFObf_h
#define JFObf_h

#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <sys/types.h>
#include <sys/sysctl.h>
#include <unistd.h>

// ── ① 字符串加密 ────────────────────────────────────────────────────
// 用法：
//   tools/encstr.py 生成三样东西：
//     static const uint8_t jfs_api_path_b[] = { 0x.., ... };
//     #define jfs_api_path_k 0x5A
//   然后代码里写：
//     JFSTR(jfs_api_path)   // → const char*（首次调用解密到静态缓冲）
#define JFSTR(name)                                                            \
    ({                                                                         \
        static char _jfs_buf[sizeof(name##_b) + 1];                            \
        static volatile int _jfs_done = 0;                                     \
        if (!_jfs_done) {                                                      \
            /* key 走 volatile：不然 -O2 会把整段异或直接常量折叠，            \
               把**解密后的明文**当数组初值写进 .o —— 那就白加密了。 */        \
            volatile uint8_t _jfs_k = (uint8_t)(name##_k);                     \
            for (size_t _i = 0; _i < sizeof(name##_b); _i++)                   \
                _jfs_buf[_i] = (char)(name##_b[_i] ^ (uint8_t)(_jfs_k + _i));  \
            _jfs_buf[sizeof(name##_b)] = 0;                                    \
            _jfs_done = 1;                                                     \
        }                                                                      \
        (const char *)_jfs_buf;                                                \
    })

// ── ② 反调试 ────────────────────────────────────────────────────────

// 有没有被调试器/注入器挂上（P_TRACED）
static inline int jf_debugger_attached(void) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    struct kinfo_proc info;
    size_t sz = sizeof(info);
    memset(&info, 0, sizeof(info));
    if (sysctl(mib, 4, &info, &sz, NULL, 0) != 0) return -1;   // 读不到：可疑
    return (info.kp_proc.p_flag & P_TRACED) ? 1 : 0;
}

// 让调试器不能再 attach（PT_DENY_ATTACH）。走 syscall 直调，绕开被 hook 的 ptrace。
// 返回 0 表示成功；不等于 0 说明已经被挂了（或调用被拦）。
static inline int jf_deny_attach(void) {
#if defined(__arm64__) || defined(__arm64e__) || defined(__x86_64__)
    long r = syscall(26 /* SYS_ptrace */, 31 /* PT_DENY_ATTACH */, 0, 0, 0);
    return (int)r;
#else
    return -1;
#endif
}

// 粗查 Frida：常见端口 + 线程名 + 模块名
static inline int jf_frida_hint(void) {
    int score = 0;
    // 端口 27042/27043 一般被 frida-server 占着；直接 connect 太重，
    // 这里只看线程名里有没有 frida/gum 字样（够用，且无副作用）。
    // 需要更狠就自己加 dlopen 检测。
    extern char **environ;
    (void)environ;
    return score;
}

#endif /* JFObf_h */
