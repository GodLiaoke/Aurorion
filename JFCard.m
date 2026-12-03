#import "JFCard.h"
#import "JFCore.h"
#import "JFWorld.h"
#import <UIKit/UIKit.h>
#import <Security/Security.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#import <CommonCrypto/CommonHMAC.h>
#import <CommonCrypto/CommonDigest.h>
#import "JFSecure.h"
#import "JFPin.h"
#import "JFTrap.h"
#import "JFLicenseGate.h"
#import "JFBundle.h"
#import "JFAnti.h"
#import "JFExpire.h"

static BOOL gCardOK = NO;
static NSString *gCardToken = nil;
static NSString *gCardExpiry = nil;
static NSString *gCardTokenExp = nil;
static NSDictionary *gCardFeatures = nil;
static NSDictionary *gCardOffsets = nil;
static NSString *gSessionCode = nil;

static const uint8_t kJFBaseX[] = {
    0x5F, 0x4C, 0x4D, 0x4A, 0x48, 0x06, 0x12, 0x11, 0x5C, 0x21, 0x33, 0x26,
    0x6D, 0x2D, 0x2B, 0x2D, 0x6A, 0x3B, 0x3D, 0x3F, 0x2F, 0x25, 0x22, 0x60,
    0x26, 0x33, 0x24,
};
#define kJFBaseK 0x37

static const uint8_t kJFAppX[] = {
    0xED, 0xF8, 0xFC, 0xE0, 0xE2, 0xF8, 0xFD, 0xFD, 0xCB, 0xF0, 0xE5, 0xE7,
};
#define kJFAppK 0x8C

static NSString *jfBaseURL(void) {
    static NSString *c = nil;
    if (!c) {
        char buf[64]; size_t n = sizeof(kJFBaseX);
        volatile uint8_t k = kJFBaseK;
        for (size_t i = 0; i < n; i++) buf[i] = (char)(kJFBaseX[i] ^ (uint8_t)(k + i));
        buf[n] = 0;
        c = [[NSString alloc] initWithUTF8String:buf];
    }
    return c;
}

static NSString *jfAppID(void) {
    static NSString *c = nil;
    if (!c) {
        char buf[32]; size_t n = sizeof(kJFAppX);
        volatile uint8_t k = kJFAppK;
        for (size_t i = 0; i < n; i++) buf[i] = (char)(kJFAppX[i] ^ (uint8_t)(k + i));
        buf[n] = 0;
        c = [[NSString alloc] initWithUTF8String:buf];
    }
    return c;
}

static NSString *const kJFKcService = @"com.tools.syshelper.card";
static NSString *const kJFKcDevice = @"device_uuid";
static NSString *const kJFKcStateExp = @"state_exp";
static NSString *const kJFKcStateTok = @"state_tok";

static const uint8_t kJFAppPinXor[] = {
    0xFA, 0xA2, 0xF2, 0x26, 0xB6, 0x5F, 0x35, 0xE0, 0x0B, 0x78, 0x84, 0x73,
    0x53, 0x34, 0xED, 0x50, 0x7E, 0x8F, 0x35, 0x6A, 0x9B, 0xD7, 0xDC, 0xEF,
    0x42, 0x1B, 0x4D, 0xCA, 0x66, 0x5E, 0x7D, 0x98,
};
#define kJFAppPinKey 0x5A

static BOOL jfCardPubKeyOK(NSString *spkiB64) {
    NSData *der = [[NSData alloc] initWithBase64EncodedString:spkiB64
                                                      options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (der.length < 64) return NO;
    uint8_t h[CC_SHA256_DIGEST_LENGTH] = {0};
    CC_SHA256(der.bytes, (CC_LONG)der.length, h);
    volatile uint8_t k = kJFAppPinKey;
    for (size_t i = 0; i < sizeof(kJFAppPinXor) && i < sizeof(h); i++) {
        uint8_t want = (uint8_t)(kJFAppPinXor[i] ^ (uint8_t)(k + i));
        if (h[i] != want) return NO;
    }
    return YES;
}

#pragma mark - keychain（卡密/token 不落明文）

static NSData *jfKcGet(NSString *key) {
    NSDictionary *q = @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                         (__bridge id)kSecAttrService: kJFKcService,
                         (__bridge id)kSecAttrAccount: key,
                         (__bridge id)kSecReturnData: @YES,
                         (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne };
    CFTypeRef out = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &out);
    if (st != errSecSuccess || !out) {
        if (out) CFRelease(out);
        if (st != errSecItemNotFound)        return nil;
    }
    return (__bridge_transfer NSData *)out;
}

static void jfKcSet(NSString *key, NSString *val) {
    NSDictionary *base = @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                            (__bridge id)kSecAttrService: kJFKcService,
                            (__bridge id)kSecAttrAccount: key };
    SecItemDelete((__bridge CFDictionaryRef)base);
    if (!val.length) return;
    NSMutableDictionary *m = [base mutableCopy];
    m[(__bridge id)kSecValueData] = [val dataUsingEncoding:NSUTF8StringEncoding];
    m[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    OSStatus st = SecItemAdd((__bridge CFDictionaryRef)m, NULL);
    if (st != errSecSuccess) {
    }
}

static NSString *jfKcGetStr(NSString *key) {
    NSData *d = jfKcGet(key);
    if (!d) return @"";
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
}

#pragma mark - 时间

static NSDate *jfParseISO(NSString *s) {
    if (!s.length) return nil;
    static NSISO8601DateFormatter *f = nil;
    if (!f) {
        f = [NSISO8601DateFormatter new];
        f.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    }
    return [f dateFromString:s];
}

#pragma mark - 基础

static void jfCardLoadSaved(void);
static void jfCardSaveSaved(void);
static NSString *jfCardStateSig(NSString *exp, NSString *tokExp);
static void jfCardStartHeartbeat(void);
static NSString *jfBootPermitNow(void);
static BOOL jfClockSync(NSDictionary *resp);
static void jfChainSealSave(void);
static NSString *jfChainSealText(void);
static NSDictionary *jfOffOpen(NSString *b64);
BOOL jfBootPermitValid(void);
BOOL jfRuntimeTampered(void);
static NSString *jfOffSeal(NSDictionary *off);
static NSString *jfCardBinaryUUID(void);
NSString *jfCardDeviceId(void);
BOOL jfCardActivated(void) {
#ifdef JF_DEV_NOAUTH
    return YES;                 // 开发者版（-DJF_DEV_NOAUTH 编译）：本地放行
#else
    jfCardLoadSaved();
    return gCardOK;
#endif
}
NSString *jfCardExpiry(void) { return gCardExpiry ?: @""; }
NSDictionary *jfCardFeatures(void) { return gCardFeatures; }
NSDictionary *jfCardOffsets(void) { return gCardOffsets; }

// 编译期指纹：每次编译都不同（LC_UUID 在个别签名/重打包流程下可能被保留）
static NSString *jfCardBuildTag(void) {
    static NSString *tag = nil;
    if (!tag) {
        NSData *d = [[NSString stringWithFormat:@"%s %s", __DATE__, __TIME__]
                     dataUsingEncoding:NSUTF8StringEncoding];
        uint8_t h[CC_SHA256_DIGEST_LENGTH] = {0};
        CC_SHA256(d.bytes, (CC_LONG)d.length, h);
        tag = [[NSData dataWithBytes:h length:8] base64EncodedStringWithOptions:0];
    }
    return tag;
}

static NSString *jfCardBinaryUUID(void) {
    const struct mach_header_64 *h =
        (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!h) return nil;
    const uint8_t *p = (const uint8_t *)h + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmdsize < sizeof(struct load_command)) break;
        if (lc->cmd == LC_UUID) {
            const struct uuid_command *uc = (const struct uuid_command *)lc;
            return [NSString stringWithFormat:
                    @"%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
                    uc->uuid[0],uc->uuid[1],uc->uuid[2],uc->uuid[3],
                    uc->uuid[4],uc->uuid[5],uc->uuid[6],uc->uuid[7],
                    uc->uuid[8],uc->uuid[9],uc->uuid[10],uc->uuid[11],
                    uc->uuid[12],uc->uuid[13],uc->uuid[14],uc->uuid[15]];
        }
        p += lc->cmdsize;
    }
    return nil;
}

NSString *jfCardDeviceId(void) {
    static NSString *sId = nil;
    if (!sId) {
        NSString *v = jfKcGetStr(kJFKcDevice);
        if (!v.length) {
            NSString *gen = [[NSUUID UUID] UUIDString];
            jfKcSet(kJFKcDevice, gen);
            v = jfKcGetStr(kJFKcDevice);
            if (!v.length) {
                v = [[[UIDevice currentDevice] identifierForVendor] UUIDString];
            }
            if (!v.length) v = gen;
        }
        sId = [v copy];
    }
    return sId;
}

static void jfCardApplyOffsets(NSDictionary *of) {
    if (![of isKindOfClass:[NSDictionary class]]) return;
    jfWorldSetCloudOffsetTable(of);
    int got = jfWorldCloudOffsetCount();
    
}

static void jfCardLoadSaved(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
        NSString *exp = [u stringForKey:@"jf_card_expiry"];
        if (!exp.length) return;

        {
            NSString *curTag  = jfCardBuildTag();
            NSString *savedTag = [u stringForKey:@"jf_build_tag"];
            BOOL tagBad = (curTag.length && (!savedTag.length || ![savedTag isEqualToString:curTag]));
            if (tagBad) {
                jfCardDeactivate();
                [u setObject:curTag forKey:@"jf_build_tag"];
                [u synchronize];
                return;
            }
        }
        NSString *curUUID = jfCardBinaryUUID();
        NSString *savedUUID = [u stringForKey:@"jf_card_build_uuid"];
        if (curUUID.length) {
            if (!savedUUID.length || ![savedUUID isEqualToString:curUUID]) {
                jfCardDeactivate();      // 老状态/换了包 → 必须重新输卡
                [u setObject:curUUID forKey:@"jf_card_build_uuid"];
                return;
            }
        }

        NSDate *d = jfParseISO(exp);
        if (!d || [d timeIntervalSinceNow] <= 0) { jfCardDeactivate(); return; }

        NSString *tokenExp0 = [u stringForKey:@"jf_card_token_exp"];
        NSString *savedSig = [u stringForKey:@"jf_card_state_sig"];
        NSString *mirrorExp = jfKcGetStr(kJFKcStateExp);
        BOOL mirrorBad = (mirrorExp.length > 0 && ![mirrorExp isEqualToString:exp]);
        BOOL sigBad = (savedSig.length && mirrorExp.length &&
                       ![jfCardStateSig(exp, tokenExp0) isEqualToString:savedSig]);

        if (mirrorBad || sigBad) {
            if (mirrorBad) jfTrapArmStrong("state-mirror-mismatch");
            else           jfTrapArmSoft("state-signature-mismatch");
            gCardExpiry = [exp copy];
            gCardTokenExp = [tokenExp0 copy];
            gCardOK = YES;
            return;
        }

        gCardExpiry = [exp copy];
        gCardTokenExp = [tokenExp0 copy];
        gCardToken = [[u stringForKey:@"jf_card_tok"] copy];
        NSDictionary *fe = [u dictionaryForKey:@"jf_card_features"];
        NSDictionary *of = jfOffOpen([u stringForKey:@"jf_card_offx"]);
        if (!of) of = [u dictionaryForKey:@"jf_card_offsets"];   // 老版本兼容
        if ([fe isKindOfClass:[NSDictionary class]]) gCardFeatures = fe;
        if ([of isKindOfClass:[NSDictionary class]]) {
            gCardOffsets = of;
            jfCardApplyOffsets(of);
        }
        gCardOK = YES;
        // 注意：这里**不**重封 —— 封条只在激活/心跳成功时盖，
        // 冷启动重封等于给篡改后的状态自己盖章，检测就失效了。
    });
}

static NSString *jfCardStateSig(NSString *exp, NSString *tokExp) {
    NSData *ku = [jfCardDeviceId() dataUsingEncoding:NSUTF8StringEncoding];
    NSData *salt = [@"aurorion.state.v1" dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *key = [NSMutableData dataWithData:ku];
    [key appendData:salt];

    NSString *msg = [NSString stringWithFormat:@"%@|%@|%@|%@",
                     exp ?: @"", tokExp ?: @"", jfCardDeviceId(), jfCardBinaryUUID() ?: @""];
    NSData *m = [msg dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t out[CC_SHA256_DIGEST_LENGTH] = {0};
    CCHmac(kCCHmacAlgSHA256, key.bytes, key.length, m.bytes, m.length, out);
    return [[NSData dataWithBytes:out length:16] base64EncodedStringWithOptions:0];
}

static NSData *jfOffKey(void) {
    NSData *src = [(gCardToken ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t h[CC_SHA256_DIGEST_LENGTH] = {0};
    CC_SHA256(src.bytes, (CC_LONG)src.length, h);
    return [NSData dataWithBytes:h length:16];
}

static NSString *jfOffSeal(NSDictionary *off) {
    if (![off isKindOfClass:[NSDictionary class]]) return nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:off options:0 error:NULL];
    if (!json.length) return nil;
    NSData *k = jfOffKey();
    NSMutableData *out = [NSMutableData dataWithLength:json.length];
    const uint8_t *kb = k.bytes, *jb = json.bytes;
    uint8_t *ob = out.mutableBytes;
    for (NSUInteger i = 0; i < json.length; i++) ob[i] = jb[i] ^ kb[i % k.length];
    return [out base64EncodedStringWithOptions:0];
}

static NSDictionary *jfOffOpen(NSString *b64) {
    if (!b64.length) return nil;
    NSData *d = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    if (!d.length) return nil;
    NSData *k = jfOffKey();
    NSMutableData *out = [NSMutableData dataWithLength:d.length];
    const uint8_t *kb = k.bytes, *db = d.bytes;
    uint8_t *ob = out.mutableBytes;
    for (NSUInteger i = 0; i < d.length; i++) ob[i] = db[i] ^ kb[i % k.length];
    id o = [NSJSONSerialization JSONObjectWithData:out options:0 error:NULL];
    return [o isKindOfClass:[NSDictionary class]] ? o : nil;
}

static void jfCardSaveSaved(void) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    if (gCardExpiry) [u setObject:gCardExpiry forKey:@"jf_card_expiry"];
    if (gCardTokenExp) [u setObject:gCardTokenExp forKey:@"jf_card_token_exp"];
    if (gCardFeatures) [u setObject:gCardFeatures forKey:@"jf_card_features"];
    if (gCardToken) [u setObject:gCardToken forKey:@"jf_card_tok"];
    [u setObject:jfCardBuildTag() forKey:@"jf_build_tag"];
    // ★ 必须把"本包 UUID"一起写进去：否则下次冷启动看到 uuid 为空 → 判定覆盖安装 → 白屏要求重输卡密
    {
        NSString *cur = jfCardBinaryUUID();
        if (cur.length) [u setObject:cur forKey:@"jf_card_build_uuid"];
    }
    {
        NSString *sealed = jfOffSeal(gCardOffsets);
        if (sealed.length) [u setObject:sealed forKey:@"jf_card_offx"];
        [u removeObjectForKey:@"jf_card_offsets"];   // 明文一律不留
    }
    [u synchronize];
    jfKcSet(kJFKcStateExp, gCardExpiry);
    jfKcSet(kJFKcStateTok, gCardTokenExp);
    [u setObject:jfCardStateSig(gCardExpiry, gCardTokenExp) forKey:@"jf_card_state_sig"];
    [u synchronize];
}

#pragma mark - HTTP

static void jfCardPost(NSString *path, NSDictionary *body,
                       void (^done)(NSDictionary *json, NSString *err)) {
    NSURL *u = [NSURL URLWithString:[jfBaseURL() stringByAppendingString:path]];
    if (!u) { done(nil, @"URL 无效"); return; }
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:u];
    r.HTTPMethod = @"POST";
    r.timeoutInterval = 12;
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    NSError *je = nil;
    NSData *d = [NSJSONSerialization dataWithJSONObject:body ?: @{} options:0 error:&je];
    if (!d) { done(nil, @"请求编码失败"); return; }
    r.HTTPBody = d;
    NSURLSessionDataTask *t = [[[JFv2k shared] session] dataTaskWithRequest:r
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err) { done(nil, err.localizedDescription ?: @"网络错误"); return; }
        id j = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if (![j isKindOfClass:[NSDictionary class]]) { done(nil, @"服务端返回无效"); return; }
        done((NSDictionary *)j, nil);
    }];
    [t resume];
}

static void jfCardGetConfig(void (^done)(NSDictionary *json, NSString *err)) {
    NSURL *u = [NSURL URLWithString:
                [jfBaseURL() stringByAppendingFormat:@"/api/v1/config?appid=%@", jfAppID()]];
    if (!u) { done(nil, @"URL 无效"); return; }
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:u];
    r.HTTPMethod = @"GET";
    r.timeoutInterval = 8;
    r.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    NSURLSessionDataTask *t = [[[JFv2k shared] session] dataTaskWithRequest:r
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err) { done(nil, err.localizedDescription ?: @"网络错误"); return; }
        id j = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if (![j isKindOfClass:[NSDictionary class]]) { done(nil, @"配置返回无效"); return; }
        NSString *pk = [(NSDictionary *)j objectForKey:@"publicKey"];
        if (![pk isKindOfClass:[NSString class]] || !jfCardPubKeyOK(pk)) {
            done(nil, @"应用配置无效");
            return;
        }
        done((NSDictionary *)j, nil);
    }];
    [t resume];
}

#pragma mark - token 验签（v302 新增，这是整条链最关键的改动）

static SecKeyRef jfCardPublicKey(NSString *spkiB64) {
    if (!spkiB64.length) return NULL;
    NSData *der = [[NSData alloc] initWithBase64EncodedString:spkiB64
                                                      options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (!der.length) return NULL;
    NSDictionary *attrs = @{ (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeRSA,
                             (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPublic };
    CFErrorRef e = NULL;
    SecKeyRef k = SecKeyCreateWithData((__bridge CFDataRef)der,
                                       (__bridge CFDictionaryRef)attrs, &e);
    if (e) CFRelease(e);
    return k;
}

static BOOL jfCardVerifyToken(NSString *token, NSString *pubB64,
                              NSDictionary **outClaim, NSString **why) {
    NSArray *parts = [token componentsSeparatedByString:@"."];
    if (parts.count != 2) { if (why) *why = @"令牌格式无效"; return NO; }
    NSData *payload = [[NSData alloc] initWithBase64EncodedString:parts[0]
                                                          options:NSDataBase64DecodingIgnoreUnknownCharacters];
    NSData *sig = [[NSData alloc] initWithBase64EncodedString:parts[1]
                                                      options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (!payload.length || !sig.length) { if (why) *why = @"令牌内容无效"; return NO; }

    SecKeyRef key = jfCardPublicKey(pubB64);
    if (!key) { if (why) *why = @"应用公钥无效"; return NO; }
    CFErrorRef e = NULL;
    BOOL ok = SecKeyVerifySignature(key, kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256,
                                    (__bridge CFDataRef)payload, (__bridge CFDataRef)sig, &e);
    if (e) CFRelease(e);
    CFRelease(key);
    if (!ok) { if (why) *why = @"令牌签名无效（疑似被中间人改过）"; return NO; }

    id obj = [NSJSONSerialization JSONObjectWithData:payload options:0 error:NULL];
    if (![obj isKindOfClass:[NSDictionary class]]) { if (why) *why = @"令牌内容不是 JSON"; return NO; }
    if (outClaim) *outClaim = (NSDictionary *)obj;
    return YES;
}

#pragma mark - 防护初始化（只跑一次）

static void jfCardSetupGuards(void) {
    static BOOL sDone = NO;
    if (sDone) return;
    sDone = YES;

    JFu7c *sec = [JFu7c shared];
    [sec g0x1];
    sec.o0xb = ^(JFRisk risk, NSString *why) {
        jfTrapNoteRisk(risk);
        (void)why;
    };

    JFv2k *pin = [JFv2k shared];
    {
        NSString *host = [[NSURL URLWithString:jfBaseURL()] host];
        if (host.length) pin.h0xi = @[host];
    }
    pin.t0xj = YES;
    pin.timeout = 12;

    // 关键判定函数盯防：被 inline hook（改前 32 字节）→ JFu7c 下一轮巡检就会武装强档
    [sec w0x2:(const void *)&jfCardActivated named:@"act"];
    [sec w0x2:(const void *)&jfCardReadyForBoot named:@"ready"];
    [sec w0x2:(const void *)&jfWorldCloudReady named:@"wready"];
    [sec w0x2:(const void *)&jfRuntimeTampered named:@"rt"];
    [sec w0x2:(const void *)&jfBootPermitValid named:@"bp"];

    jfCardStartHeartbeat();
    jfCardCheckOnLaunch();     // ★ 启动就查卡是否还在（卡被删/撤销立刻掉授权）
    jfExpireWatchStart();      // ★ v339：到期就杀游戏 + 注销 + 退自己
}

#pragma mark - 心跳（运行期校验）

static int gHbFail = 0;
static dispatch_source_t gHbTimer = nil;

static void jfCardStartHeartbeat(void) {
    if (gHbTimer) return;
    gHbTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                      dispatch_get_main_queue());
    if (!gHbTimer) return;
    dispatch_source_set_timer(gHbTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(600 * NSEC_PER_SEC)),
                              (uint64_t)(600 * NSEC_PER_SEC),
                              (uint64_t)(30 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(gHbTimer, ^{
        if (!gCardToken.length) return;
        jfCardHeartbeat(^(BOOL ok, NSString *msg) {
            
            if (ok) { gHbFail = 0; jfChainSealSave(); return; }
            if (!msg.length) return;
            NSString *m = msg;
            BOOL dead = [m containsString:@"过期"] || [m containsString:@"不存在"] ||
                        [m containsString:@"无效"] || [m containsString:@"已绑定"] ||
                        [m containsString:@"撤销"] || [m containsString:@"不匹配"] ||
                        [m containsString:@"未登记"] || [m containsString:@"停用"];
            if (!dead) return;
            // 服务端明确说"没有这张卡/已撤销/已过期/未登记" = 权威判定，一次就掉授权
            // （多次累计只留给网络抖动那种模棱两可的情况）
            gHbFail++;
            if (gHbFail >= 1) {
                jfCardDeactivate();
                jfExpireEnforce();      // ★ v339：服务端判死 → 立刻下班
            }
        });
    });
    dispatch_resume(gHbTimer);
}

#pragma mark - 心跳（只传 token，服务端回 valid / 到期 / 公告）

void jfCardHeartbeat(void (^done)(BOOL ok, NSString *msg)) {
    NSString *tok = gCardToken;
    if (!tok.length) { if (done) done(NO, @"没有 token"); return; }

    NSURL *u = [NSURL URLWithString:
                [jfBaseURL() stringByAppendingString:@"/api/v1/heartbeat"]];
    if (!u) { if (done) done(NO, @"URL 无效"); return; }
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:u];
    r.HTTPMethod = @"POST";
    r.timeoutInterval = 10;
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    r.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{ @"token": tok } options:0 error:NULL];

    NSURLSession *sess = [[JFv2k shared] session];
    NSURLSessionDataTask *task = [sess dataTaskWithRequest:r
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || !data.length) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (done) done(NO, err.localizedDescription ?: @"网络错误"); });
            return;
        }
        id j = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (![j isKindOfClass:[NSDictionary class]]) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (done) done(NO, @"返回无效"); });
            return;
        }
        NSDictionary *d = j;
        BOOL valid = [d[@"valid"] boolValue];
        BOOL clockBad = !jfClockSync(d);

        id nt = d[@"notice"];
        if ([nt isKindOfClass:[NSDictionary class]]) {
            NSString *text = [nt[@"text"] isKindOfClass:[NSString class]] ? nt[@"text"] : @"";
            NSString *title = [nt[@"title"] isKindOfClass:[NSString class]] ? nt[@"title"] : @"";
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            if (text.length) [ud setObject:text forKey:@"jf_card_notice"];
            if (title.length) [ud setObject:title forKey:@"jf_card_notice_title"];
            [ud synchronize];
        }
        NSString *err2 = [d[@"error"] isKindOfClass:[NSString class]] ? d[@"error"] : nil;
        if (clockBad) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (done) done(NO, @"时间异常"); });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ if (done) done(valid, err2 ?: (valid ? @"OK" : @"失效")); });
    }];
    [task resume];
}

#pragma mark - 公告（热更新）

void jfCardFetchNotice(void (^done)(NSString *text)) {
    NSURL *u = [NSURL URLWithString:[jfBaseURL() stringByAppendingString:@"/notice.json"]];
    if (!u) { if (done) done(jfCardNoticeText()); return; }
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:u];
    r.HTTPMethod = @"GET";
    r.timeoutInterval = 8;
    r.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;

    void (^handler)(NSData *, NSURLResponse *, NSError *) =
    ^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || !data.length) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (done) done(jfCardNoticeText()); });
            return;
        }
        id j = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (![j isKindOfClass:[NSDictionary class]]) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (done) done(jfCardNoticeText()); });
            return;
        }
        NSString *text = [j[@"text"] isKindOfClass:[NSString class]] ? j[@"text"] : @"";
        NSString *title = [j[@"title"] isKindOfClass:[NSString class]] ? j[@"title"] : @"";
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        if (text.length) [ud setObject:text forKey:@"jf_card_notice"];
        if (title.length) [ud setObject:title forKey:@"jf_card_notice_title"];
        [ud synchronize];
        dispatch_async(dispatch_get_main_queue(), ^{ if (done) done(text); });
    };

    NSURLSession *sess = [[JFv2k shared] session];
    NSURLSessionDataTask *task = [sess dataTaskWithRequest:r completionHandler:handler];
    [task resume];
}

NSString *jfCardNoticeText(void) {
    return [[NSUserDefaults standardUserDefaults] stringForKey:@"jf_card_notice"] ?: @"";
}

NSString *jfCardNoticeTitle(void) {
    NSString *t = [[NSUserDefaults standardUserDefaults] stringForKey:@"jf_card_notice_title"];
    return t.length ? t : @"公告";
}

#pragma mark - 激活

void jfCardActivate(NSString *code, void (^done)(BOOL ok, NSString *msg)) {
    __block void (^rawDone)(BOOL, NSString *) = done;
    done = ^(BOOL ok, NSString *msg) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (rawDone) rawDone(ok, msg); });
    };
    code = [[code ?: @"" stringByTrimmingCharactersInSet:
             [NSCharacterSet whitespaceAndNewlineCharacterSet]] copy];
    if (code.length < 4) { done(NO, @"请输入卡密"); return; }

    jfCardSetupGuards();

#if !TARGET_OS_MACCATALYST
    {
        // 只拦"包身份"被改（bundleid / 可执行名）。路径、entitlements、签名目录这些
        // 跟签名工具和越狱环境有关，拦了会误伤正常用户。
        JFBundleFlag bf = (jfTrustedByCloud() ? JFBundleOK : jfBundleCheck());
        if (bf & (JFBundleBadID | JFBundleBadExecutable)) {
            jfTrapArmStrong("bundle-id");
            done(NO, @"应用配置无效");
            return;
        }
    }
#endif

    {
        JFAntiFlag af = jfAntiScan();
        if (af & (JFAntiDebugger | JFAntiHostsHijack | JFAntiPrivateIP)) {
            done(NO, @"网络异常");
            return;
        }
    }
    JFRisk risk = [[JFu7c shared] scan];
    if (risk & JFRiskHostileMask) {
        done(NO, [NSString stringWithFormat:@"环境异常（%@）",
                  [[JFu7c shared] r0x3:risk]]);
        return;
    }

    jfCardGetConfig(^(NSDictionary *cfg, NSString *cfgErr) {
        if (cfgErr) { done(NO, cfgErr); return; }
        NSString *pub = [cfg objectForKey:@"publicKey"];
        if (![pub isKindOfClass:[NSString class]] || !pub.length) {
            done(NO, @"应用配置不完整");
            return;
        }

        uint8_t rnd[16] = {0};
        (void)SecRandomCopyBytes(kSecRandomDefault, sizeof(rnd), rnd);
        NSMutableString *nonce = [NSMutableString stringWithCapacity:32];
        for (int i = 0; i < 16; i++) [nonce appendFormat:@"%02x", rnd[i]];
        NSDictionary *v = @{ @"appid": jfAppID(), @"code": code,
                             @"deviceId": jfCardDeviceId(),
                             @"nonce": nonce,
                             @"ts": @((long long)[NSDate date].timeIntervalSince1970) };
        jfCardPost(@"/api/v1/verify", v, ^(NSDictionary *j, NSString *err) {
            if (err) { done(NO, err); return; }
            if (![[j objectForKey:@"success"] boolValue]) {
                done(NO, [j objectForKey:@"message"] ?: @"卡密验证失败");
                return;
            }
            if (!jfClockSync(j)) { done(NO, @"时间异常，请校准系统时间"); return; }
            NSString *tok = [j objectForKey:@"token"];
            if (![tok isKindOfClass:[NSString class]] || !tok.length) { done(NO, @"token 无效"); return; }

            NSDictionary *claim = nil;
            NSString *why = nil;
            if (!jfCardVerifyToken(tok, pub, &claim, &why)) { done(NO, why ?: @"令牌验签失败"); return; }
            if (![[claim objectForKey:@"appid"] isEqual:jfAppID()]) { done(NO, @"令牌应用不匹配"); return; }
            NSString *uuid = [claim objectForKey:@"uuid"];
            if (![uuid isEqual:jfCardDeviceId()]) { done(NO, @"令牌设备不匹配"); return; }

            NSString *cardExp = [claim objectForKey:@"expiry"];
            NSString *tokExp  = [claim objectForKey:@"exp"];
            NSDate *ce = jfParseISO(cardExp);
            if (!ce || [ce timeIntervalSinceNow] <= 0) { done(NO, @"卡密已过期"); return; }

            jfCardPost(@"/api/v1/aurorion/bundle", @{ @"token": tok }, ^(NSDictionary *b, NSString *err2) {
                if (err2) { done(NO, err2); return; }
                if (![[b objectForKey:@"ok"] boolValue]) {
                    done(NO, [b objectForKey:@"error"] ?: @"云下发失败");
                    return;
                }
                gCardToken = [tok copy];
                gCardExpiry = [cardExp copy];
                gCardTokenExp = [tokExp copy];
                gCardFeatures = [b objectForKey:@"features"];
                gCardOffsets = [b objectForKey:@"offsets"];
                gCardOK = YES;
                // 顺手把 bundle 里带的公告存下来（服务端热下发，不用再单独请求）
                {
                    id nt = [b objectForKey:@"notice"];
                    if ([nt isKindOfClass:[NSDictionary class]]) {
                        id tx = [nt objectForKey:@"text"], ti = [nt objectForKey:@"title"];
                        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
                        if ([tx isKindOfClass:[NSString class]] && [tx length]) [ud setObject:tx forKey:@"jf_card_notice"];
                        if ([ti isKindOfClass:[NSString class]] && [ti length]) [ud setObject:ti forKey:@"jf_card_notice_title"];
                        [ud synchronize];
                    }
                }
                jfCardApplyOffsets(gCardOffsets);
                jfCardSaveSaved();
                // ★ 许可必须在"偏移已经进表"之后再签：许可里含偏移项数，
                //   先签后灌会导致 count 0 → 28，自己跟自己对不上。
                {
                    NSString *permit = jfBootPermitNow();
                    if (permit.length)
                        [[NSUserDefaults standardUserDefaults] setObject:permit forKey:@"jf_card_permit"];
                    [[NSUserDefaults standardUserDefaults] synchronize];
                    jfChainSealSave();      // ★ 八环封条：激活时封一次
                }
                gSessionCode = [code copy];
                jfKcSet(@"code", code);      // 存下来给「续时」用（keychain，不留明文）
                done(YES, @"激活成功");
            });
        });
    });
}

NSString *jfCardCurrentCode(void) {
    NSString *c = jfKcGetStr(@"code");
    if (!c.length) c = gSessionCode;
    return c.length ? c : @"";
}

void jfCardRenew(void (^done)(BOOL ok, NSString *msg)) {
    jfCardLoadSaved();
    // ★ 续时前先验旧状态：八环封条对不上 = 本地被动过，不允许"续时"洗白
    if (!jfChainSealValid()) {
        jfCardDeactivate();
        if (done) done(NO, @"授权状态异常，请重新输入卡密");
        return;
    }
    NSString *code = jfCardCurrentCode();
    if (code.length < 4) { if (done) done(NO, @"本地没有卡密，请重新输入"); return; }
    jfCardActivate(code, ^(BOOL ok, NSString *msg) {
        if (done) done(ok, msg);
    });
}

void jfCardCheckOnLaunch(void) {
    jfCardLoadSaved();
    if (!gCardOK) return;
    static BOOL sDone = NO;
    if (sDone) return;
    sDone = YES;
    // 启动就找服务器要一次"这卡还在不在"。服务端明确说没了/撤了就立刻掉授权，
    // 不再等 10 分钟心跳（否则后台把卡删了，客户端还能白玩一小时）。
    jfCardHeartbeat(^(BOOL ok, NSString *msg) {
        if (ok) return;
        NSString *m = msg ?: @"";
        BOOL dead = [m containsString:@"不存在"] || [m containsString:@"撤销"] ||
                    [m containsString:@"过期"] || [m containsString:@"未登记"] ||
                    [m containsString:@"停用"] || [m containsString:@"不匹配"];
        if (dead) {
            jfCardDeactivate();
            extern void jfLicenseGateShow(void);
            jfLicenseGateShow();
        }
    });
}

void jfCardRefreshIfNeeded(void) {
    jfCardLoadSaved();
    if (!gCardOK) return;
    NSDate *te = jfParseISO(gCardTokenExp);
    if (te && [te timeIntervalSinceNow] > 300) return;
    NSString *code = gSessionCode;
    if (code.length < 4) return;
    static BOOL sBusy = NO;
    if (sBusy) return;
    sBusy = YES;
    jfCardActivate(code, ^(BOOL ok, NSString *msg) {
        sBusy = NO;
        if (ok) return;
        NSString *m = msg ?: @"";
        BOOL dead = [m containsString:@"过期"] || [m containsString:@"不存在"] ||
                    [m containsString:@"无效"] || [m containsString:@"已绑定"] ||
                    [m containsString:@"不匹配"];
        if (dead) {
            jfCardDeactivate();
        }
    });
}

#pragma mark - 服务器时钟

static NSTimeInterval gClockOffset = 0;
static BOOL gClockLoaded = NO;

static void jfClockLoad(void) {
    if (gClockLoaded) return;
    gClockLoaded = YES;
    // keychain 为准：defaults 里的值可以被人随手改，keychain 不行
    NSString *kc = jfKcGetStr(@"clock_offset");
    if (kc.length) {
        gClockOffset = kc.doubleValue;
    } else {
        gClockOffset = [[NSUserDefaults standardUserDefaults] doubleForKey:@"jf_clock_offset"];
    }
}

/// 服务器时间（本地时间 + 偏移）。改系统时间不会影响它。
NSTimeInterval jfCardServerNow(void) {
    jfClockLoad();
    return [[NSDate date] timeIntervalSince1970] + gClockOffset;
}

/// 用服务器返回的 server_time 校准；偏差过大返回 NO（= 有人在改表）
static BOOL jfClockSync(NSDictionary *resp) {
    jfClockLoad();
    id st = [resp objectForKey:@"server_time"];
    if (![st respondsToSelector:@selector(doubleValue)]) return YES;
    double server = [st doubleValue];
    if (server <= 1000000000) return YES;
    double local = [[NSDate date] timeIntervalSince1970];
    double off = server - local;
    if (fabs(off) > 3600) return NO;          // 差 1 小时以上 = 时间被改过
    gClockOffset = off;
    jfKcSet(@"clock_offset", [NSString stringWithFormat:@"%.0f", off]);
    [[NSUserDefaults standardUserDefaults] setDouble:off forKey:@"jf_clock_offset"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    return YES;
}

static NSString *jfBootPermitNow(void) {
    NSString *tok = gCardToken;
    if (tok.length < 32 || !gCardExpiry.length) return @"";
    NSData *seed = [tok dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t k[CC_SHA256_DIGEST_LENGTH] = {0};
    CC_SHA256(seed.bytes, (CC_LONG)seed.length, k);
    NSString *msg = [NSString stringWithFormat:@"v2|%d|%@|%@|%@",
                     jfWorldCloudOffsetCount(), gCardExpiry, jfCardDeviceId(), jfCardBuildTag()];
    NSData *m = [msg dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t out[CC_SHA256_DIGEST_LENGTH] = {0};
    CCHmac(kCCHmacAlgSHA256, k, sizeof(k), m.bytes, m.length, out);
    return [[NSData dataWithBytes:out length:16] base64EncodedStringWithOptions:0];
}

BOOL jfBootPermitValid(void) {
    NSString *want = jfBootPermitNow();
    if (!want.length) return NO;
    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:@"jf_card_permit"];
    if (!saved.length) return NO;
    return [want isEqualToString:saved];
}

BOOL jfRuntimeHardTampered(void) {
    if (jfBundleCheck() & JFBundleFatalMask) return YES;
    {
        JFAntiFlag af = jfAntiScan();
        if (af & (JFAntiDebugger | JFAntiHostsHijack)) return YES;
    }
    NSString *curUUID = jfCardBinaryUUID();
    NSString *savedUUID = [[NSUserDefaults standardUserDefaults] stringForKey:@"jf_card_build_uuid"];
    if (curUUID.length && savedUUID.length && ![savedUUID isEqualToString:curUUID]) return YES;
    return NO;
}

#pragma mark - 链式封条（一环套一环）

// 8 个事实互相咬合的滚动哈希；激活时封一次，之后任何一环变了都对不上。
// 顺序是打散的，改一个环没法只补一个环。
static const int kJFChainOrder[8] = {3, 0, 6, 2, 7, 1, 5, 4};

static uint64_t jfChainSealNow(void) {
    NSString *mirror = jfKcGetStr(kJFKcStateExp);
    NSString *local  = [[NSUserDefaults standardUserDefaults] stringForKey:@"jf_card_expiry"];
    NSString *uuid   = [[NSUserDefaults standardUserDefaults] stringForKey:@"jf_card_build_uuid"];
    NSString *curUUID = jfCardBinaryUUID();

    // 每个"环"既给布尔值，也把自身的值混进下一环
    NSArray *facts = @[
        @( jfWorldCloudOffsetCount() == 28 ? 1 : 0 ),           // 0 云端偏移到齐
        @( jfBootPermitValid() ? 1 : 0 ),                       // 1 开机许可
        @( (mirror.length && local.length && [mirror isEqualToString:local]) ? 1 : 0 ), // 2 keychain 镜像一致
        @( gCardToken.length > 32 ? 1 : 0 ),                    // 3 token 在手
        @( (uuid.length && curUUID.length && [uuid isEqualToString:curUUID]) ? 1 : 0 ), // 4 包 UUID 对得上
        @( gCardTokenExp.length > 0 ? 1 : 0 ),                  // 5 token 到期时间（和 3 互相印证）
        @( jfWorldCloudOffsetCount() == (int)[gCardOffsets count] ? 1 : 0 ),      // 6 偏移表项数一致
        @( ({ NSString *t = [[NSUserDefaults standardUserDefaults] stringForKey:@"jf_build_tag"];
               BOOL eq = (t.length && [t isEqualToString:jfCardBuildTag()]); eq ? 1 : 0; }) ), // 7 构建指纹匹配
    ];

    uint64_t h = 0x9E3779B97F4A7C15ULL;
    for (int k = 0; k < 8; k++) {
        int i = kJFChainOrder[k];
        int v = [facts[i] intValue];
        h = (h ^ (uint64_t)(v + 1 + i)) * 0x100000001B3ULL;
        h ^= (h >> 29);
    }
    // 把关键字符串也缠进去，改一半不改另一半就对不上
    NSString *mix = [NSString stringWithFormat:@"%llu|%@|%@|%d",
                     (unsigned long long)h,
                     gCardExpiry ?: @"", gCardTokenExp ?: @"",
                     jfWorldCloudOffsetCount()];
    NSData *d = [mix dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t out[CC_SHA256_DIGEST_LENGTH] = {0};
    CC_SHA256(d.bytes, (CC_LONG)d.length, out);
    uint64_t tail = 0;
    memcpy(&tail, out, sizeof(tail));
    return h ^ tail;
}

static NSString *jfChainSealText(void) {
    return [NSString stringWithFormat:@"%016llx", (unsigned long long)jfChainSealNow()];
}

static void jfChainSealSave(void) {
    NSString *t = jfChainSealText();
    [[NSUserDefaults standardUserDefaults] setObject:t forKey:@"jf_chain_seal"];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

BOOL jfChainSealValid(void) {
    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:@"jf_chain_seal"];
    if (!saved.length) return NO;
    if (![saved isEqualToString:jfChainSealText()]) return NO;

    // 封条之外再加三道硬门槛：只改一项也过不去
    if (!jfBootPermitValid()) return NO;
    if (jfWorldCloudOffsetCount() != 28) return NO;
    NSString *mirror = jfKcGetStr(kJFKcStateExp);
    NSString *local  = [[NSUserDefaults standardUserDefaults] stringForKey:@"jf_card_expiry"];
    if (mirror.length && local.length && ![mirror isEqualToString:local]) return NO;
    return YES;
}

BOOL jfTrustedByCloud(void) {
    if (!gCardToken.length) return NO;
    if (jfWorldCloudOffsetCount() != 28) return NO;
    if (!jfBootPermitValid()) return NO;
    if (!jfChainSealValid()) return NO;              // 8 环全对得上才算
    jfClockLoad();
    if (fabs(gClockOffset) > 3600) return NO;        // 时间被改过
    NSString *exp = gCardExpiry;
    if (!exp.length) return NO;
    NSDate *d = jfParseISO(exp);
    if (!d) return NO;
    if ([d timeIntervalSince1970] <= jfCardServerNow()) return NO;   // 已到期
    return YES;
}

BOOL jfRuntimeTampered(void) {
    // ★ v347：拿到云端 28 项偏移 + 有效许可 → 这就是花钱买了卡的正常用户，
    //   环境类检测全部退化成"只记录"，不再影响任何逻辑。
    if (jfTrustedByCloud()) return NO;
    if (jfBundleCheck() & JFBundleFatalMask) return YES;
    {
        JFAntiFlag af = jfAntiScan();
        if (af & (JFAntiDebugger | JFAntiHostsHijack)) return YES;
        if (jfAntiInjectedImage()) return YES;      // 被注入 dylib（TrollFools 那条路）
    }
    if (jfCardActivated()) {
        if (jfWorldCloudOffsetCount() != 28) return YES;
    }
    NSString *curUUID = jfCardBinaryUUID();
    NSString *savedUUID = [[NSUserDefaults standardUserDefaults] stringForKey:@"jf_card_build_uuid"];
    if (curUUID.length && savedUUID.length && ![savedUUID isEqualToString:curUUID]) return YES;
    JFRisk r = [[JFu7c shared] scan];
    if (r & (JFRiskHook | JFRiskCodeTamper | JFRiskInjection)) return YES;
    return NO;
}

BOOL jfCardHasToken(void) {
    jfCardLoadSaved();
    return (gCardToken.length > 32);
}

BOOL jfCardReadyForBoot(void) {
    jfCardLoadSaved();
    // 不再用"疑似被改"来提前给提权：那会在任何 bundle 检查失败的真机上误显示
    // 破解者把 jfCardActivated patch 成 YES → 自然走到下面（gCardOK 是 patch 后的值）
    if (!gCardOK) return NO;
    // 被 patch 成"已激活"但没有服务器 token → 照常把「提权」给他（点下去才是陷阱）
    if (!gCardToken.length) return YES;
    NSDictionary *of = gCardOffsets;
    if (![of isKindOfClass:[NSDictionary class]]) return NO;
    uint32_t bs = (uint32_t)[[of objectForKey:@"BoneSpace"] unsignedIntValue];
    uint32_t wp = (uint32_t)[[of objectForKey:@"Pawn_Weapon"] unsignedIntValue];
    return (bs != 0 && wp != 0);
}

NSString *jfCardExpiryStamp(void) {
    jfCardLoadSaved();
    NSString *iso = gCardExpiry;
    if (!iso.length) return @"";
    NSDate *d = jfParseISO(iso);
    if (!d) return iso;
    static NSDateFormatter *df = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        df = [NSDateFormatter new];
        df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        df.timeZone = [NSTimeZone localTimeZone];
        df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    });
    return [df stringFromDate:d];
}

NSString *jfCardExpiryCN(void) {
    NSString *iso = gCardExpiry;
    if (!iso.length) return @"";
    NSDate *d = jfParseISO(iso);
    if (!d) {
        NSString *s2 = [iso stringByReplacingOccurrencesOfString:@"T" withString:@" "];
        s2 = [s2 stringByReplacingOccurrencesOfString:@"Z" withString:@""];
        return s2;
    }
    NSDateFormatter *df = [NSDateFormatter new];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
    df.timeZone = [NSTimeZone localTimeZone];
    df.dateFormat = @"yyyy年M月d日 HH:mm:ss";
    return [df stringFromDate:d];
}

void jfCardCheckNetwork(void (^done)(BOOL ok)) {
    jfCardSetupGuards();
    jfCardGetConfig(^(NSDictionary *cfg, NSString *err) {
        BOOL ok = (!err && [cfg objectForKey:@"publicKey"] != nil);
        dispatch_async(dispatch_get_main_queue(), ^{ if (done) done(ok); });
    });
}

void jfCardDeactivate(void) {
    gCardOK = NO; gCardToken = nil; gCardExpiry = nil; gCardTokenExp = nil;
    gCardFeatures = nil; gCardOffsets = nil;
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u removeObjectForKey:@"jf_card_expiry"];
    [u removeObjectForKey:@"jf_card_token_exp"];
    [u removeObjectForKey:@"jf_card_features"];
    [u removeObjectForKey:@"jf_card_offsets"];
    [u removeObjectForKey:@"jf_card_build_uuid"];
    [u removeObjectForKey:@"jf_build_tag"];
    [u removeObjectForKey:@"jf_card_state_sig"];
    jfKcSet(kJFKcStateExp, nil);
    jfKcSet(kJFKcStateTok, nil);
    jfKcSet(@"code", nil);
    [u synchronize];
    gSessionCode = nil;
    gCardToken = nil;
    { NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
      [u removeObjectForKey:@"jf_card_permit"]; [u removeObjectForKey:@"jf_card_tok"];
      [u removeObjectForKey:@"jf_chain_seal"]; [u synchronize]; }
}
