//
//  JFBundle.m  ★ v320
//  Bundle 完整性验证实现
//
//  混淆说明：核心那个 jfBundleCheck 手写成"状态机"（dispatcher 循环 + 乱序 case），
//  不是直白的一长串 if —— 反编译出来是 switch 跳表，比线性代码难读一档。
//  字符串（bundle id / 关键键名 / 资源名）全部异或加密，运行期解出来。
//

#import "JFBundle.h"
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>

#pragma mark - 字符串混淆（局部表）

// "aurorion.VALORANT.com"
static const uint8_t kBidX[] = {0x3C, 0x2B, 0x2D, 0x0F, 0x13, 0x0B, 0x0C, 0x0A, 0x4B, 0x30, 0x26, 0x24, 0x26, 0x38, 0x2A, 0x22, 0x39, 0x40, 0x0C, 0x1F, 0x1C};
#define kBidK 0x5D
// "Aurorion"
static const uint8_t kExeX[] = {0x23, 0x16, 0x16, 0x0A, 0x14, 0x0E, 0x07, 0x07};
#define kExeK 0x62
// "/var/containers/Bundle/Application/"
static const uint8_t kPathX[] = {0x54, 0x0A, 0x1C, 0x0C, 0x50, 0xE3, 0xEE, 0xEC, 0xF7, 0xE5, 0xEC, 0xE8, 0xE2, 0xFA, 0xFA, 0xA5, 0xC9, 0xF9, 0xE3, 0xEA, 0xE3, 0xF5, 0xBE, 0xD3, 0xE3, 0xE4, 0xF9, 0xFF, 0xF4, 0xF9, 0xED, 0xF3, 0xF4, 0xF2, 0xB2};
#define kPathK 0x7B
// "Minecraft.ttf"
static const uint8_t kFontX[] = {0x70, 0x57, 0x51, 0x25, 0x22, 0x30, 0x22, 0x22, 0x31, 0x68, 0x33, 0x3C, 0x2F};
#define kFontK 0x3D
// "kernelcache"
static const uint8_t kKcX[] = {0x02, 0x0F, 0x19, 0x02, 0x08, 0x02, 0x0C, 0x11, 0x12, 0x1A, 0x16};
#define kKcK 0x69

static const char *jfDeob(const uint8_t *b, size_t n, uint8_t k) {
    static char bufs[8][64];
    static int idx = 0;
    char *buf = bufs[idx];
    idx = (idx + 1) & 7;
    if (n >= 63) n = 63;
    for (size_t i = 0; i < n; i++) buf[i] = (char)(b[i] ^ (uint8_t)(k + i));
    buf[n] = 0;
    return buf;
}

#pragma mark - keychain（时间回拨用）

static NSString *const kJFBKcService = @"com.tools.syshelper.bundle";

static NSData *jfBGet(NSString *key) {
    NSDictionary *q = @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                         (__bridge id)kSecAttrService: kJFBKcService,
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

static void jfBSet(NSString *key, NSString *val) {
    NSDictionary *base = @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                            (__bridge id)kSecAttrService: kJFBKcService,
                            (__bridge id)kSecAttrAccount: key };
    SecItemDelete((__bridge CFDictionaryRef)base);
    if (!val.length) return;
    NSMutableDictionary *m = [base mutableCopy];
    m[(__bridge id)kSecValueData] = [val dataUsingEncoding:NSUTF8StringEncoding];
    m[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    SecItemAdd((__bridge CFDictionaryRef)m, NULL);
}

#pragma mark - 单项检查

static BOOL jfBCheckID(void) {
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    return [bid isEqualToString:[NSString stringWithUTF8String:jfDeob(kBidX, sizeof(kBidX), kBidK)]];
}

static BOOL jfBCheckExe(void) {
    NSString *exe = [[NSBundle mainBundle] infoDictionary][@"CFBundleExecutable"];
    return [exe isEqualToString:[NSString stringWithUTF8String:jfDeob(kExeX, sizeof(kExeX), kExeK)]];
}

static BOOL jfBCheckPath(void) {
#if TARGET_OS_IPHONE
    NSString *p = [[NSBundle mainBundle] bundlePath];
    return [p hasPrefix:[NSString stringWithUTF8String:jfDeob(kPathX, sizeof(kPathX), kPathK)]];
#else
    return YES;   // macOS 上测壳不判
#endif
}

static BOOL jfBCheckPlist(void) {
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    if (![info[@"CFBundleIdentifier"] isKindOfClass:[NSString class]]) return NO;
    if (![info[@"CFBundleExecutable"] isKindOfClass:[NSString class]]) return NO;
    if (![info[@"CFBundleShortVersionString"] isKindOfClass:[NSString class]]) return NO;
    // 我们自己的图标键被删 = 有人重打包
    if (![info[@"CFBundleIconFiles"] isKindOfClass:[NSArray class]]) return NO;
    return YES;
}

static BOOL jfBCheckResource(void) {
    NSString *root = [[NSBundle mainBundle] bundlePath];
    NSString *font = [root stringByAppendingPathComponent:
                      [NSString stringWithUTF8String:jfDeob(kFontX, sizeof(kFontX), kFontK)]];
    NSString *kc = [root stringByAppendingPathComponent:
                    [NSString stringWithUTF8String:jfDeob(kKcX, sizeof(kKcX), kKcK)]];
    NSDictionary *fa = [[NSFileManager defaultManager] attributesOfItemAtPath:font error:NULL];
    NSDictionary *ka = [[NSFileManager defaultManager] attributesOfItemAtPath:kc error:NULL];
    if (!fa || !ka) return NO;
    unsigned long long fs = [fa[NSFileSize] unsignedLongLongValue];
    unsigned long long ks = [ka[NSFileSize] unsignedLongLongValue];
    // 固定尺寸（这套资源是我们发版时打进去的，换负载就会变）
    if (fs < 15000000ULL || fs > 17500000ULL) return NO;
    if (ks < 18000000ULL || ks > 21000000ULL) return NO;
    return YES;
}

static BOOL jfBCheckSignatureDir(void) {
    NSString *cr = [[[NSBundle mainBundle] bundlePath]
                    stringByAppendingPathComponent:@"_CodeSignature/CodeResources"];
    NSDictionary *a = [[NSFileManager defaultManager] attributesOfItemAtPath:cr error:NULL];
    return (a && [a[NSFileSize] unsignedLongLongValue] > 100);
}

// SecTask 在公开 SDK 里没有头文件，手写声明 + 运行时取符号
typedef struct __SecTask *SecTaskRef;
extern SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement,
                                               CFErrorRef *error);

static BOOL jfBCheckEntitlement(void) {
    if (!SecTaskCreateFromSelf || !SecTaskCopyValueForEntitlement) return YES;
    // 拿自己的 entitlements：platform-application 必须在
    SecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (!task) return YES;      // 拿不到就不判（避免误伤）
    CFTypeRef v = SecTaskCopyValueForEntitlement(task, CFSTR("platform-application"), NULL);
    BOOL has = (v != NULL);
    if (v) CFRelease(v);
    CFRelease(task);
    return has;
}

/// 时间回拨：记"见过的最大时间"，倒退超过 1 小时才算
static BOOL jfBCheckTime(void) {
    long long now = (long long)[NSDate date].timeIntervalSince1970;
    NSString *s = [[NSString alloc] initWithData:jfBGet(@"last_seen") encoding:NSUTF8StringEncoding];
    long long last = s.longLongValue;
    if (last > 0 && now + 3600 < last) return NO;
    if (now > last) jfBSet(@"last_seen", [NSString stringWithFormat:@"%lld", now]);
    return YES;
}

#pragma mark - 主出口（手写状态机）

JFBundleFlag jfBundleCheck(void) {
    // 顺序被打散 + 用位表收结果：反编译看到的是一堆 case，不是线性的 if 链
    enum { kSt = 0, kID, kExe, kPath, kPlist, kRes, kSig, kEnt, kTime, kDone };
    volatile int st = kSt;
    NSUInteger flags = 0;
    int guard = 0;

    for (;;) {
        if (++guard > 64) break;
        switch (st) {
            case kSt:    st = kRes;   break;
            case kRes:   if (!jfBCheckResource()) flags |= JFBundleBadResource; st = kID; break;
            case kID:    if (!jfBCheckID())       flags |= JFBundleBadID;       st = kSig; break;
            case kSig:   if (!jfBCheckSignatureDir()) flags |= JFBundleBadSignatureDir; st = kExe; break;
            case kExe:   if (!jfBCheckExe())      flags |= JFBundleBadExecutable; st = kPlist; break;
            case kPlist: if (!jfBCheckPlist())    flags |= JFBundleBadPlist;    st = kEnt; break;
            case kEnt:   if (!jfBCheckEntitlement()) flags |= JFBundleBadEntitlement; st = kPath; break;
            case kPath:  if (!jfBCheckPath())     flags |= JFBundleBadPath;     st = kTime; break;
            case kTime:  if (!jfBCheckTime())     flags |= JFBundleTimeRollback; st = kDone; break;
            case kDone:  return (JFBundleFlag)flags;
        }
    }
    return (JFBundleFlag)flags;
}

NSString *jfBundleReport(void) {
    JFBundleFlag f = jfBundleCheck();
    NSMutableArray *a = [NSMutableArray array];
    if (f & JFBundleBadID) [a addObject:@"bundleid"];
    if (f & JFBundleBadExecutable) [a addObject:@"executable"];
    if (f & JFBundleBadPath) [a addObject:@"path"];
    if (f & JFBundleBadPlist) [a addObject:@"plist"];
    if (f & JFBundleBadResource) [a addObject:@"resource"];
    if (f & JFBundleBadEntitlement) [a addObject:@"entitlement"];
    if (f & JFBundleTimeRollback) [a addObject:@"time-rollback"];
    if (f & JFBundleBadSignatureDir) [a addObject:@"codesign-dir"];
    return a.count ? [a componentsJoinedByString:@","] : @"ok";
}
