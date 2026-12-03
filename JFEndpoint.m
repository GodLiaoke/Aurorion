//
//  JFEndpoint.m
//

#import "JFEndpoint.h"
#import <Security/Security.h>
#import "JFObf.h"

// ── 内置域名（密文，三段拼起来）────────────────────────────────────
// 现在这三段拼出来是一个占位域名（不是明文存在这里的）—— 换成你自己的域名时，
// 用 tools/encstr.py 重新生成，替换下面三段数组 + key 即可。
// ★ 注意：`strings` 里永远不该出现完整域名，这是这层存在的唯一理由。

// 第 1 段（协议+子域前缀）  key 0x46
static const uint8_t jfs_ep_a_b[] = {
    0x2E, 0x33, 0x3C, 0x39, 0x39, 0x71, 0x63, 0x62, 0x2F, 0x3F, 0x39, 0x7F,
};
#define jfs_ep_a_k 0x46

// 第 2 段（主体）           key 0xB6
static const uint8_t jfs_ep_b_b[] = {
    0xD3, 0xCF, 0xD9, 0xD4, 0xCA, 0xD7, 0xD9,
};
#define jfs_ep_b_k 0xB6

// 第 3 段（后缀）           key 0x9A
static const uint8_t jfs_ep_c_b[] = {
    0xB4, 0xF8, 0xF3, 0xF0,
};
#define jfs_ep_c_k 0x9A

static NSString *const kJFEpService = @"com.tools.syshelper.endpoint";
static NSString *const kJFEpKeyRemote = @"remote_list";
static NSString *const kJFEpKeyBad    = @"bad_list";

@implementation JFEndpoint

+ (NSData *)kcGet:(NSString *)k {
    NSDictionary *q = @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                         (__bridge id)kSecAttrService: kJFEpService,
                         (__bridge id)kSecAttrAccount: k,
                         (__bridge id)kSecReturnData: @YES,
                         (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne };
    CFTypeRef o = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &o);
    // ★ v163：失败返回时 o 若被填充，以前直接 return nil 漏掉
    if (st != errSecSuccess || !o) {
        if (o) CFRelease(o);
        return nil;
    }
    return (__bridge_transfer NSData *)o;
}

+ (void)kcSet:(NSString *)k data:(NSData *)d {
    NSDictionary *base = @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                            (__bridge id)kSecAttrService: kJFEpService,
                            (__bridge id)kSecAttrAccount: k };
    SecItemDelete((__bridge CFDictionaryRef)base);
    if (!d) return;
    NSMutableDictionary *m = [base mutableCopy];
    m[(__bridge id)kSecValueData] = d;
    m[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    SecItemAdd((__bridge CFDictionaryRef)m, NULL);
}

// 三段解密再拼（每段各用各的 key，单看一段不像域名）
+ (NSString *)baked {
    NSString *a = [NSString stringWithUTF8String:JFSTR(jfs_ep_a)];
    NSString *b = [NSString stringWithUTF8String:JFSTR(jfs_ep_b)];
    NSString *c = [NSString stringWithUTF8String:JFSTR(jfs_ep_c)];
    return [NSString stringWithFormat:@"%@%@%@", a ?: @"", b ?: @"", c ?: @""];
}

+ (NSArray<NSString *> *)remoteList {
    NSData *d = [self kcGet:kJFEpKeyRemote];
    if (!d) return @[];
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [o isKindOfClass:[NSArray class]] ? o : @[];
}

+ (NSArray<NSString *> *)badList {
    NSData *d = [self kcGet:kJFEpKeyBad];
    if (!d) return @[];
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [o isKindOfClass:[NSArray class]] ? o : @[];
}

+ (void)markFailed:(NSString *)base {
    if (!base.length) return;
    // ★ v163：统一去尾斜杠 —— 否则 "https://a.com" 和 "https://a.com/" 会算成两个端点，
    //   bad_list 很快被同一条占满，真正的主端点反而轮不回来
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    if (!base.length) return;
    NSMutableArray *bad = [[self badList] mutableCopy];
    if (![bad containsObject:base]) [bad addObject:base];
    if (bad.count > 8) [bad removeObjectAtIndex:0];
    [self kcSet:kJFEpKeyBad data:[NSJSONSerialization dataWithJSONObject:bad options:0 error:nil]];
}

+ (void)resetPreferred {
    [self kcSet:kJFEpKeyBad data:nil];
}

+ (void)adoptRemoteEndpoints:(NSArray *)list {
    if (![list isKindOfClass:[NSArray class]] || !list.count) return;
    NSMutableArray *clean = [NSMutableArray array];
    for (id v in list) {
        if (![v isKindOfClass:[NSString class]]) continue;
        NSString *s = [(NSString *)v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (![s hasPrefix:@"http"]) continue;
        while ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
        if (s.length) [clean addObject:s];
    }
    if (!clean.count) return;
    // ★ v163：服务器下发多少就存多少的话，被投毒的配置能把这个列表撑到几万条，
    //   之后每次 primary 都要反序列化一大坨。只留前 8 个。
    if (clean.count > 8) [clean removeObjectsInRange:NSMakeRange(8, clean.count - 8)];
    [self kcSet:kJFEpKeyRemote data:[NSJSONSerialization dataWithJSONObject:clean options:0 error:nil]];
    [self kcSet:kJFEpKeyBad data:nil];
}

+ (NSArray<NSString *> *)all {
    NSMutableArray *out = [NSMutableArray array];
    // ① 服务器下发过的（最新优先）
    for (NSString *s in [self remoteList]) if (![out containsObject:s]) [out addObject:s];
    // ② Info.plist（调试/联调用）
    NSString *plist = [[NSBundle mainBundle] infoDictionary][@"JFAuthBaseURL"];
    if ([plist isKindOfClass:[NSString class]] && plist.length) {
        NSString *s = [plist stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        while ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
        if (s.length && ![out containsObject:s]) [out addObject:s];
    }
    // ③ 内置密文
    NSString *baked = [self baked];
    if (baked.length && ![out containsObject:baked]) [out addObject:baked];

    // 踢掉已知挂的，但至少留一个（全挂也得试）
    NSArray *bad = [self badList];
    NSMutableArray *alive = [NSMutableArray array];
    for (NSString *s in out) if (![bad containsObject:s]) [alive addObject:s];
    return alive.count ? alive : out;
}

+ (NSString *)primary { return [self all].firstObject ?: @""; }

@end
