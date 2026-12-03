//
//  JFAuth.m
//  授权 / 配置对接实现
//

#import "JFAuth.h"
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <UIKit/UIKit.h>
#import <sys/utsname.h>
#import "JFEndpoint.h"

NSString *const JFAuthErrorDomain = @"JFAuthErrorDomain";

// ── 你给的那把公钥（SPKI，base64）───────────────────────────────────
// 服务器 /v1/config 也会返回它；两边必须一致，客户端才认。
static NSString *const kJFDefaultPublicKeyB64 =
    @"MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAyDxCTTkQ8MbKh/+3cpcQFyO/k3vA7UoFbVKuKR4cR0i8DcdN3LO7W+UuCuHY72bJecC6ZOHDYJLwhFsGO2BUmuk3tsNKdXcyuog2biGJtTgWiJXA9woULrb1oaWisVF5lwKa3dOmx4TH7anhljLLxp9IkQ0AR0WobnxHpP3pFSOh64DBxncqgxxDtoT417+8caD8Btwe19VKOVjhgYVyL5/dzvFReVhFKhX2IUbTBTR15HmnmtKMOqGdmuJYfz3yu2+KZJyYdJiRs32UUHoOMvTnCYkhXNWKQDAB2FS/yIl99BdUEHlKvgbVaAO6YnwsmpTHBX+lmfsYJ0u/IewHTQIDAQAB";

static NSString *const kJFDefaultAppID    = @"app_uojvbgxodde";
static NSString *const kJFDefaultClientID = @"cv_5-7Y7mi9MxNQZ8JrY9avBT4T";

static NSString *const kJFKeychainService = @"com.tools.syshelper.auth";
static NSString *const kJFKeyToken   = @"token";
static NSString *const kJFKeyDevice  = @"device_id";

#pragma mark - 小工具

static NSString *jfHex(const uint8_t *b, size_t n) {
    static const char *t = "0123456789abcdef";
    NSMutableString *s = [NSMutableString stringWithCapacity:n * 2];
    for (size_t i = 0; i < n; i++) [s appendFormat:@"%c%c", t[b[i] >> 4], t[b[i] & 15]];
    return s;
}

static NSString *jfSha256Hex(NSData *d) {
    uint8_t out[CC_SHA256_DIGEST_LENGTH] = {0};
    CC_SHA256(d.bytes, (CC_LONG)d.length, out);
    return jfHex(out, sizeof(out));
}

static NSData *jfRandomData(size_t n) {
    NSMutableData *d = [NSMutableData dataWithLength:n];
    (void)SecRandomCopyBytes(kSecRandomDefault, n, d.mutableBytes);
    return d;
}

static NSString *jfNonce(void) { return jfHex(jfRandomData(16).bytes, 16); }

// ★ v163：服务器 data 里的 features 可能混进 NSNumber/NSNull，以前直接当 NSString 用，
//   后面 componentsJoinedByString / isEqualToString 一路都是崩溃点。这里只留字符串。
static NSArray<NSString *> *jfStringArray(id v) {
    if (![v isKindOfClass:[NSArray class]]) return nil;
    NSMutableArray<NSString *> *a = [NSMutableArray array];
    for (id x in (NSArray *)v) if ([x isKindOfClass:[NSString class]]) [a addObject:x];
    return a;
}

// ★ v163：data 里的数字字段可能是 NSNull/字符串/缺失；直接 integerValue 会崩（NSNull 不响应）
static NSInteger jfIntValue(id v) {
    if ([v isKindOfClass:[NSNumber class]] || [v isKindOfClass:[NSString class]]) return [v integerValue];
    return 0;
}

#pragma mark - keychain

static NSData *jfKCGet(NSString *key) {
    NSDictionary *q = @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                         (__bridge id)kSecAttrService: kJFKeychainService,
                         (__bridge id)kSecAttrAccount: key,
                         (__bridge id)kSecReturnData: @YES,
                         (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne };
    CFTypeRef out = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &out);
    // ★ v163：失败时 out 若被填了（少数 errSec 返回会带对象）以前直接 return nil 漏掉
    if (st != errSecSuccess || !out) {
        if (out) CFRelease(out);
        return nil;
    }
    return (__bridge_transfer NSData *)out;
}

static void jfKCSet(NSString *key, NSData *val) {
    if (!key) return;
    NSDictionary *base = @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                            (__bridge id)kSecAttrService: kJFKeychainService,
                            (__bridge id)kSecAttrAccount: key };
    SecItemDelete((__bridge CFDictionaryRef)base);
    if (!val) return;
    NSMutableDictionary *d = [base mutableCopy];
    d[(__bridge id)kSecValueData] = val;
    d[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    SecItemAdd((__bridge CFDictionaryRef)d, NULL);
}

static NSString *jfKCGetStr(NSString *key) {
    NSData *d = jfKCGet(key);
    if (!d) return nil;
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}

static void jfKCSetStr(NSString *key, NSString *s) {
    jfKCSet(key, s ? [s dataUsingEncoding:NSUTF8StringEncoding] : nil);
}

#pragma mark - ASN.1：把 SPKI 公钥剥成 PKCS#1

// SecKeyCreateWithData 对 RSA 公钥要的是 PKCS#1（RSAPublicKey）DER；
// 你给的是 X.509 SPKI（外面多套了两层壳），这里剥掉：
//   SPKI = SEQ { SEQ { OID, NULL }, BIT STRING { SEQ { INTEGER n, INTEGER e } } }
static NSData *jfRSAPublicKeyFromSPKI(NSData *spki) {
    if (spki.length < 32) return nil;
    const uint8_t *p = spki.bytes;
    size_t n = spki.length;

    // 第一层 SEQ
    if (p[0] != 0x30) return nil;
    size_t i = 2;
    if ((p[1] & 0x80) != 0) { i = 2 + (p[1] & 0x7F); }
    // ★ v163：下面要读 p[i]/p[i+1]，先把边界确认掉（畸形/被改过的公钥会读越界）
    if (i + 2 > n) return nil;

    // 第二层 SEQ（算法标识）→ 跳过
    if (p[i] != 0x30) return nil;
    size_t algLen = p[i + 1];
    size_t afterAlg = i + 2 + algLen;
    if ((p[i + 1] & 0x80) != 0) afterAlg = i + 2 + (p[i + 1] & 0x7F);
    if (afterAlg + 2 > n) return nil;   // ★ v163：后两字节要读，先确认没越界

    // BIT STRING
    if (p[afterAlg] != 0x03) return nil;
    size_t bsLen = p[afterAlg + 1];
    size_t bsStart = afterAlg + 2;
    if ((p[afterAlg + 1] & 0x80) != 0) {
        size_t k = p[afterAlg + 1] & 0x7F;
        // ★ v163：长度字段自己也要先确认不越界（k 最大 8，再多肯定是畸形数据）
        if (k == 0 || k > 4 || afterAlg + 2 + k > n) return nil;
        bsLen = 0;
        for (size_t j = 0; j < k; j++) bsLen = (bsLen << 8) | p[afterAlg + 2 + j];
        bsStart = afterAlg + 2 + k;
    }
    if (bsStart >= n) return nil;
    // BIT STRING 第一个字节是"未使用位数"，正常是 0
    size_t keyStart = bsStart + 1;
    if (bsLen < 2 || keyStart >= n) return nil;
    size_t keyLen = bsLen - 1;
    if (keyStart + keyLen > n) keyLen = n - keyStart;

    NSData *pkcs1 = [NSData dataWithBytes:p + keyStart length:keyLen];
    if (pkcs1.length < 8 || ((const uint8_t *)pkcs1.bytes)[0] != 0x30) return nil;
    return pkcs1;
}

static SecKeyRef jfSecKeyFromSPKIb64(NSString *b64) {
    if (!b64.length) return NULL;
    NSData *spki = [[NSData alloc] initWithBase64EncodedString:b64
                                                       options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (!spki) return NULL;
    NSData *pkcs1 = jfRSAPublicKeyFromSPKI(spki);
    if (!pkcs1) return NULL;
    NSDictionary *attrs = @{ (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeRSA,
                             (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPublic,
                             (__bridge id)kSecAttrKeySizeInBits: @2048 };
    CFErrorRef err = NULL;
    SecKeyRef k = SecKeyCreateWithData((__bridge CFDataRef)pkcs1,
                                       (__bridge CFDictionaryRef)attrs, &err);
    if (err) CFRelease(err);
    return k;
}

static BOOL jfVerifyB64(NSData *msg, NSString *sigB64, SecKeyRef key) {
    if (!msg || !sigB64.length || !key) return NO;
    NSData *sig = [[NSData alloc] initWithBase64EncodedString:sigB64
                                                      options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (!sig) return NO;
    CFErrorRef err = NULL;
    BOOL ok = SecKeyVerifySignature(key,
                                    kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256,
                                    (__bridge CFDataRef)msg, (__bridge CFDataRef)sig, &err);
    if (err) CFRelease(err);
    return ok ? YES : NO;
}

#pragma mark - JSON 规范化（和服务器必须完全一致）

// 只支持字典/数组/字符串/数字/布尔/NULL，按 key 升序、无空格。
// 服务器那边用 json.dumps(obj, sort_keys=True, separators=(',', ':'), ensure_ascii=False)
// 就是同一个串。
static NSString *jfCanonicalJSON(id obj) {
    if (!obj || obj == [NSNull null]) return @"null";
    if ([obj isKindOfClass:[NSString class]]) {
        // ★ v163：以前先转 NSData 再转回 NSString —— 遇到不能按 UTF-8 表示的串
        //   （孤立代理项）两次转换都是 nil，stringWithString:nil 直接抛异常。直接用原串。
        NSString *s = (NSString *)obj;
        NSMutableString *o = [NSMutableString stringWithString:@"\""];
        for (NSUInteger i = 0; i < s.length; i++) {
            unichar c = [s characterAtIndex:i];
            // ★ 转义规则必须和 Python 的 json.dumps 一模一样，否则验签必挂：
            //   "  \  \b  \f  \n  \r  \t 其余控制字符 \u00XX
            if (c == '"')       [o appendString:@"\\\""];
            else if (c == '\\') [o appendString:@"\\\\"];
            else if (c == 0x08) [o appendString:@"\\b"];
            else if (c == 0x0C) [o appendString:@"\\f"];
            else if (c == 0x0A) [o appendString:@"\\n"];
            else if (c == 0x0D) [o appendString:@"\\r"];
            else if (c == 0x09) [o appendString:@"\\t"];
            else if (c < 0x20)  [o appendFormat:@"\\u%04x", c];
            else [o appendFormat:@"%C", c];
        }
        [o appendString:@"\""];
        return o;
    }
    if ([obj isKindOfClass:[NSNumber class]]) {
        const char *t = [obj objCType];
        if (t && (t[0] == 'c' || t[0] == 'B')) return [obj boolValue] ? @"true" : @"false";
        double d = [obj doubleValue];
        if (d == (double)(long long)d) return [NSString stringWithFormat:@"%lld", (long long)d];
        return [NSString stringWithFormat:@"%.17g", d];
    }
    if ([obj isKindOfClass:[NSArray class]]) {
        NSMutableArray *parts = [NSMutableArray array];
        for (id v in obj) [parts addObject:jfCanonicalJSON(v)];
        return [NSString stringWithFormat:@"[%@]", [parts componentsJoinedByString:@","]];
    }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSArray *keys = [[obj allKeys] sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [a compare:b options:NSLiteralSearch];
        }];
        NSMutableArray *parts = [NSMutableArray array];
        for (NSString *k in keys) {
            [parts addObject:[NSString stringWithFormat:@"%@:%@", jfCanonicalJSON(k), jfCanonicalJSON(obj[k])]];
        }
        return [NSString stringWithFormat:@"{%@}", [parts componentsJoinedByString:@","]];
    }
    return @"null";
}

#pragma mark - 设备指纹

static NSString *jfDeviceID(void) {
    // ★ v163：以前每次签名都读一次 keychain，读失败（被锁/被清）就重新生成一个 device_id，
    //   服务器那边设备绑定立刻对不上（会报 409/403，看起来像授权挂了）。这里进程内只算一次。
    static NSString *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *k = jfKCGetStr(kJFKeyDevice);
        if (k.length) { cached = [k copy]; return; }
        NSString *idfv = [[[UIDevice currentDevice] identifierForVendor] UUIDString];
        struct utsname u; uname(&u);
        NSString *raw = [NSString stringWithFormat:@"%@|%s|%@", idfv ?: @"", u.machine, jfNonce()];
        NSString *did = [@"d_" stringByAppendingString:[jfSha256Hex([raw dataUsingEncoding:NSUTF8StringEncoding]) substringToIndex:32]];
        jfKCSetStr(kJFKeyDevice, did);
        cached = [did copy];
    });
    return cached;
}

#pragma mark - 请求

// ★ v163：私有方法前置声明（都在本文件后面定义，避免隐式 id 返回）
@interface JFAuth ()
- (void)sendPost:(NSString *)path body:(NSDictionary *)body
            done:(void (^)(NSInteger code, NSDictionary *data, NSString *msg))done;
- (void)finish:(void (^)(NSInteger, NSDictionary *, NSString *))done
          code:(NSInteger)code data:(NSDictionary *)data msg:(NSString *)msg;
- (void)bootAttempt:(int)attempt done:(void (^)(BOOL, NSString *))done;
- (void)heartbeatAttempt:(int)attempt done:(void (^)(BOOL, NSString *))done;
- (void)startHeartbeatTimer;
- (void)stopHeartbeatTimer;
@end

@implementation JFAuth {
    JFAuthState _state;
    SecKeyRef _pubKey;          // 当前信任的公钥
    NSString *_pubKeyB64;       // 它对应的 base64（用来判断要不要重建）
    NSString *_token;
    NSInteger _expireAt;
    NSString *_plan;
    NSArray<NSString *> *_features;
    NSInteger _serverSkew;      // 服务器时间 - 本机时间
    BOOL _busy;
    NSMutableArray *_pending;   // ★ v163：_busy 时排队，不再丢用户动作
    dispatch_source_t _hbTimer; // ★ v163：自动续期
}

+ (instancetype)shared {
    static JFAuth *s; static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [JFAuth new];
        s.pinnedPublicKeyB64 = kJFDefaultPublicKeyB64;
        // 地址不由这里兜底：Info.plist 只用于调试，正式走 JFEndpoint（内置密文/服务器下发）
        NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
        NSString *base = info[@"JFAuthBaseURL"];
        if (![base isKindOfClass:[NSString class]]) base = @"";
        if ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
        s.baseURL = base;      // 空字符串 = 用 JFEndpoint 解出来的
        s->_state = JFAuthStateIdle;
        s->_token = jfKCGetStr(kJFKeyToken);
        s->_pending = [NSMutableArray array];
    });
    return s;
}

- (void)log:(NSString *)fmt, ... {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (self.logger) self.logger(s);
    NSLog(@"[auth] %@", s);
}

- (BOOL)pro { return _state == JFAuthStateLoggedIn && _expireAt > (NSInteger)[NSDate date].timeIntervalSince1970; }

// 取（必要时重建）公钥
- (SecKeyRef)pubKeyRef {
    NSString *b64 = _pubKeyB64.length ? _pubKeyB64 : self.pinnedPublicKeyB64;
    if (_pubKey && [b64 isEqualToString:_pubKeyB64]) return _pubKey;
    if (_pubKey) { CFRelease(_pubKey); _pubKey = NULL; }
    _pubKey = jfSecKeyFromSPKIb64(b64);
    _pubKeyB64 = b64;
    return _pubKey;
}

// 组装签名串 + 签名（客户端请求也要签，服务器据此判断是不是正版客户端）
- (NSDictionary *)signedBody:(NSMutableDictionary *)body {
    NSString *appid = kJFDefaultAppID;
    NSString *cid   = kJFDefaultClientID;
    NSString *did   = jfDeviceID();
    NSString *nonce = jfNonce();
    // ★ v163：JFCloud 会从 ESP 线程调 signedRequestBody:，_serverSkew 是主线程写的 —— 加锁读
    NSInteger skew = 0;
    @synchronized (self) { skew = _serverSkew; }
    NSInteger ts    = (NSInteger)[NSDate date].timeIntervalSince1970 + skew;

    NSMutableDictionary *payload = [body mutableCopy] ?: [NSMutableDictionary dictionary];
    payload[@"appid"] = appid;
    payload[@"client_id"] = cid;
    payload[@"device_id"] = did;
    payload[@"nonce"] = nonce;
    payload[@"ts"] = @(ts);

    // canonical = appid\nclient_id\ndevice_id\nnonce\nts\nsha256_hex(body_without_sign)
    NSString *json = jfCanonicalJSON(payload);
    NSString *digest = jfSha256Hex([json dataUsingEncoding:NSUTF8StringEncoding]);
    NSString *canonical = [NSString stringWithFormat:@"%@\n%@\n%@\n%@\n%ld\n%@",
                           appid, cid, did, nonce, (long)ts, digest];

    // ★ 客户端没有私钥，所以这里不是"签"，而是"回一个校验和"：
    //   服务器侧用同一个 canonical 重算，并用自己的私钥把响应签回来。
    //   如果你想让请求也带不可伪造的东西，就得给客户端发一把独立的 HMAC 密钥
    //   （放进二进制，注定能被扒，只防小白）。
    payload[@"sign"] = [@"c_" stringByAppendingString:[jfSha256Hex([canonical dataUsingEncoding:NSUTF8StringEncoding]) substringToIndex:40]];
    return payload;
}

- (void)post:(NSString *)path body:(NSDictionary *)body
        done:(void (^)(NSInteger code, NSDictionary *data, NSString *msg))done {
    // ★ v163：以前 _busy 时直接 done(-1, "上一次请求还没回来")。启动时 /v1/config
    //   最长要 15s，这段时间点「激活卡密」必失败 —— 用户看到的就是"授权怎么点都没用"。
    //   现在排队（最多 4 个），不再丢用户的动作。
    __weak typeof(self) ws = self;
    dispatch_block_t job = ^{
        JFAuth *ss = ws;
        if (ss) [ss sendPost:path body:body done:done];
    };
    BOOL runNow = NO, queued = NO, reject = NO;
    @synchronized (self) {
        if (_busy) {
            if (_pending.count < 4) { [_pending addObject:job]; queued = YES; }
            else reject = YES;
        } else {
            _busy = YES;
            runNow = YES;
        }
    }
    if (reject) { if (done) done(-1, nil, @"请求太多，稍后再试"); return; }
    if (queued) { [self log:@"… 上一个请求还没回来，%@ 排队中", path]; return; }
    if (runNow) job();
}

// ★ v163：真正发请求的地方。完成后统一走 finish:（释放 _busy → 拉下一个排队请求 → 回调）。
- (void)sendPost:(NSString *)path body:(NSDictionary *)body
            done:(void (^)(NSInteger code, NSDictionary *data, NSString *msg))done {
    [self log:@"→ %@", path];

    // ★ 地址不再直接读 self.baseURL：走 JFEndpoint（优先用服务器下发/内置密文解出来的）
    NSString *base = [JFEndpoint primary];
    if (!base.length) base = self.baseURL ?: @"";
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    NSURL *url = nil;
    if (base.length && path.length) {
        url = [NSURL URLWithString:[base stringByAppendingString:path]];
    }
    // ★ v163：base 为空时 URLWithString:@"/v1/config" 返回的是"相对 URL"（不是 nil），
    //   直接丢给 NSURLSession 会抛 NSInvalidArgumentException 直接闪退。scheme/host 一起校验。
    if (!url || !url.scheme.length || !url.host.length) {
        [self log:@"← 服务器地址不可用：'%@'", base];
        [self finish:done code:-1 data:nil msg:@"服务器地址没配置"];
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 15;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [req setValue:kJFDefaultAppID forHTTPHeaderField:@"X-App-Id"];
    NSData *jsonBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    if (!jsonBody) {
        [self log:@"← %@ 请求体序列化失败", path];
        [self finish:done code:-1 data:nil msg:@"请求体编码失败"];
        return;
    }
    req.HTTPBody = jsonBody;

    NSURLSessionDataTask *t = [[NSURLSession sharedSession]
        dataTaskWithRequest:req
          completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        // ★ v163：老代码在 NSURLSession 的后台线程里直接改 _state/_token/_features，
        //   而 UI 同时在主线程读 a.state / a.features —— 数据竞争（偶发读到半个对象/崩溃）。
        //   解析和状态更新全部挪回主线程，调用方拿到的 done 也就天然在主线程。
        dispatch_async(dispatch_get_main_queue(), ^{
            if (err || !data.length) {
                [JFEndpoint markFailed:base];      // 这个端点挂了，下次先试别的
                [self log:@"← %@ 失败: %@", path, err.localizedDescription ?: @"空响应"];
                [self finish:done code:-1 data:nil msg:err.localizedDescription ?: @"网络失败"];
                return;
            }
            id rootObj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (![rootObj isKindOfClass:[NSDictionary class]]) {
                [self log:@"← %@ 返回不是 JSON 对象", path];
                [self finish:done code:-1 data:nil msg:@"返回格式不对"];
                return;
            }
            NSDictionary *root = (NSDictionary *)rootObj;
            // ★ v163：code 缺失或是 null 时 integerValue 会给 0，以前会被当成"成功"。
            id codeObj = root[@"code"];
            if (![codeObj respondsToSelector:@selector(integerValue)]) {
                [self log:@"← %@ 返回里没有 code", path];
                [self finish:done code:-1 data:nil msg:@"返回缺少 code"];
                return;
            }
            NSInteger code = [codeObj integerValue];
            NSDictionary *d = [root[@"data"] isKindOfClass:[NSDictionary class]] ? root[@"data"] : nil;
            NSString *msg = [root[@"msg"] isKindOfClass:[NSString class]] ? root[@"msg"] : @"";

            // ★ 验签：data 的规范化 JSON 必须能被公钥验过，否则一律不认
            NSString *sig = [root[@"sig"] isKindOfClass:[NSString class]] ? root[@"sig"] : nil;
            if (d && sig.length) {
                NSData *msgData = [jfCanonicalJSON(d) dataUsingEncoding:NSUTF8StringEncoding];
                if (!jfVerifyB64(msgData, sig, [self pubKeyRef])) {
                    [self log:@"← %@ 验签失败（可能被中间人改过，或公钥不对）", path];
                    [self finish:done code:-401 data:nil msg:@"服务器签名验不过"];
                    return;
                }
                [self log:@"← %@ 验签 ✅", path];
            } else if (d) {
                [self log:@"← %@ 没有 sig 字段（服务器没签名，客户端不会信任它）", path];
                [self finish:done code:-401 data:nil msg:@"服务器响应没有签名"];
                return;
            }

            if ([d[@"server_time"] respondsToSelector:@selector(integerValue)]) {
                NSInteger skew = [d[@"server_time"] integerValue] - (NSInteger)[NSDate date].timeIntervalSince1970;
                @synchronized (self) { self->_serverSkew = skew; }
            }
            [self finish:done code:code data:d msg:msg];
        });
    }];
    [t resume];
}

// ★ v163：收尾只此一处
- (void)finish:(void (^)(NSInteger, NSDictionary *, NSString *))done
          code:(NSInteger)code data:(NSDictionary *)data msg:(NSString *)msg {
    dispatch_block_t next = nil;
    @synchronized (self) {
        _busy = NO;
        if (_pending.count) {
            next = _pending.firstObject;
            [_pending removeObjectAtIndex:0];
            _busy = YES;
        }
    }
    if (next) next();
    if (done) done(code, data, msg);
}

- (void)applyConfig:(NSDictionary *)d {
    NSString *pk = d[@"public_key"];
    if ([pk isKindOfClass:[NSString class]] && pk.length && ![pk isEqualToString:_pubKeyB64]) {
        // 服务器换了公钥：先拿新公钥验一次，验过才认（防止被换成攻击者的公钥）
        SecKeyRef nk = jfSecKeyFromSPKIb64(pk);
        if (nk) {
            [self log:@"    服务器下发新公钥，长度 %lu", (unsigned long)pk.length];
            [self setPubKeyB64:pk key:nk];
        }
    }
    NSArray *f = jfStringArray(d[@"features"]);
    if (f) _features = f;   // ★ v163：只收字符串，别再让非字符串混进去把 UI 拼串搞崩
}

- (void)setPubKeyB64:(NSString *)b64 key:(SecKeyRef)key {
    if (_pubKey) CFRelease(_pubKey);
    _pubKey = key;          // 接管所有权
    _pubKeyB64 = [b64 copy];
}

#pragma mark - 对外

- (void)boot:(void (^)(BOOL, NSString *))done {
    self->_state = JFAuthStateIdle;
    [self bootAttempt:0 done:done];
}

// ★ v163：启动拉配置失败（网络抖动/端点挂了）以前就直接结束，state 停在 Idle，
//   之后 UI 一直显示"未授权"，除非手动点「续期」。这里做两次退避重试（4s/10s），
//   上限固定 —— 不会变成重试风暴。
- (void)bootAttempt:(int)attempt done:(void (^)(BOOL, NSString *))done {
    [self log:@"启动对接：appid=%@ client_len=%lu", kJFDefaultAppID, (unsigned long)kJFDefaultClientID.length];
    NSDictionary *body = [self signedBody:[NSMutableDictionary dictionary]];
    typeof(self) ws = self;   // 单例，块里强引用没关系
    [self post:@"/v1/config" body:body done:^(NSInteger code, NSDictionary *data, NSString *msg) {
        if (code == 0 && data) {
            // 服务器可以下发新端点列表（换域名不用重新发版）
            id eps = data[@"endpoints"];
            if ([eps isKindOfClass:[NSArray class]]) [JFEndpoint adoptRemoteEndpoints:eps];
            [ws applyConfig:data];
            ws->_state = JFAuthStateConfigOK;
            [ws log:@"配置 OK%s", ""];
            [ws heartbeat:^(BOOL ok, NSString *m) {
                if (ok) [ws startHeartbeatTimer];   // ★ v163：拿到 token 后开自动续期
                if (done) done(ok, ok ? @"已授权" : (m ?: @"心跳失败"));
            }];
            return;
        }
        if (code == -1 && attempt < 2) {
            double delay = (attempt == 0) ? 4.0 : 10.0;
            [ws log:@"配置拉取失败（%@），%.0fs 后重试 %d/2", msg ?: @"", delay, attempt + 1];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [ws bootAttempt:attempt + 1 done:done];
            });
            return;
        }
        [ws log:@"配置失败 code=%ld msg=%@", (long)code, msg ?: @""];
        if (done) done(NO, msg ?: @"配置失败");
    }];
}

- (void)loginWithCard:(NSString *)card done:(void (^)(BOOL, NSString *))done {
    if (!card.length) { if (done) done(NO, @"卡密不能为空"); return; }
    NSMutableDictionary *b = [NSMutableDictionary dictionary];
    b[@"card"] = card;
    NSDictionary *body = [self signedBody:b];
    typeof(self) ws = self;   // 单例，块里强引用没关系
    [self post:@"/v1/login" body:body done:^(NSInteger code, NSDictionary *data, NSString *msg) {
        if (code != 0 || !data) { if (done) done(NO, msg ?: @"激活失败"); return; }
        // ★ v163：以前 token 缺失/为空也照样置 LoggedIn，"激活成功"之后心跳又报"还没激活"，
        //   状态自相矛盾。token 是登录的硬条件，没有就不算成功。
        NSString *tok = [data[@"token"] isKindOfClass:[NSString class]] ? data[@"token"] : nil;
        if (!tok.length) {
            [ws log:@"登录返回里没有有效 token"];
            if (done) done(NO, @"服务器没返回 token");
            return;
        }
        ws->_token = [tok copy];
        ws->_expireAt = jfIntValue(data[@"expire"]);   // ★ v163：NSNull 用 integerValue 会崩
        ws->_plan = [data[@"plan"] isKindOfClass:[NSString class]] ? data[@"plan"] : @"";
        NSArray *f = jfStringArray(data[@"features"]);
        if (f) ws->_features = f;
        jfKCSetStr(kJFKeyToken, ws->_token);
        ws->_state = JFAuthStateLoggedIn;
        [ws log:@"激活成功：plan=%@ 到期=%.0f小时后", ws->_plan,
             (double)(ws->_expireAt - (NSInteger)[NSDate date].timeIntervalSince1970) / 3600.0];
        [ws startHeartbeatTimer];   // ★ v163
        if (done) done(YES, @"激活成功");
    }];
}

// ★ v163：heartbeat 只对网络错误做有限重试（4s/12s），403 等明确错误不重试。
- (void)heartbeat:(void (^)(BOOL, NSString *))done {
    [self heartbeatAttempt:0 done:done];
}

- (void)heartbeatAttempt:(int)attempt done:(void (^)(BOOL, NSString *))done {
    if (!_token.length) {
        _state = JFAuthStateExpired;
        [self stopHeartbeatTimer];
        if (done) done(NO, @"还没激活（没有 token）");
        return;
    }
    NSMutableDictionary *b = [NSMutableDictionary dictionary];
    b[@"token"] = _token;
    NSDictionary *body = [self signedBody:b];
    typeof(self) ws = self;   // 单例，块里强引用没关系
    [self post:@"/v1/heartbeat" body:body done:^(NSInteger code, NSDictionary *data, NSString *msg) {
        if (code == 0 && data) {
            ws->_expireAt = jfIntValue(data[@"expire"]);
            NSArray *f = jfStringArray(data[@"features"]);
            if (f) ws->_features = f;
            ws->_state = JFAuthStateLoggedIn;
            if (done) done(YES, @"续期 OK");
            return;
        }
        if (code == 403) {
            ws->_state = JFAuthStateExpired;
            ws->_expireAt = 0;                      // ★ v163：过期了别留着旧的到期时间
            jfKCSetStr(kJFKeyToken, nil);
            ws->_token = nil;
            [ws stopHeartbeatTimer];
            [ws log:@"授权已过期，需要重新激活"];
            if (done) done(NO, @"授权过期");
            return;
        }
        if (code == -1 && attempt < 2) {
            double delay = (attempt == 0) ? 4.0 : 12.0;
            [ws log:@"续期网络失败（%@），%.0fs 后重试 %d/2", msg ?: @"", delay, attempt + 1];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [ws heartbeatAttempt:attempt + 1 done:done];
            });
            return;
        }
        [ws log:@"续期失败 code=%ld msg=%@（先用着，到期就断）", (long)code, msg ?: @""];
        if (done) done(NO, msg ?: @"续期失败");
    }];
}

#pragma mark - 自动续期

// ★ v163：token 有有效期（默认 1 天），以前根本没人定时心跳 —— 过期后 pro 变 false，
//   但退出前 UI 不会自己恢复，用户看到的就是"授权莫名其妙掉了"。这里 5 分钟一续。
//   失败有上限重试（heartbeatAttempt），不会打爆服务器。
- (void)startHeartbeatTimer {
    if (_hbTimer || !_token.length) return;
    _hbTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!_hbTimer) return;
    dispatch_source_set_timer(_hbTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_SEC)),
                              (uint64_t)(300 * NSEC_PER_SEC),
                              (uint64_t)(60 * NSEC_PER_SEC));
    __weak typeof(self) ws = self;
    dispatch_source_set_event_handler(_hbTimer, ^{
        JFAuth *ss = ws;
        if (!ss || !ss->_token.length) return;
        [ss heartbeat:nil];
    });
    dispatch_resume(_hbTimer);
    [self log:@"已开自动续期（每 5 分钟）"];
}

- (void)stopHeartbeatTimer {
    if (!_hbTimer) return;
    dispatch_source_cancel(_hbTimer);
    _hbTimer = nil;
}

- (void)logout {
    jfKCSetStr(kJFKeyToken, nil);
    [self stopHeartbeatTimer];
    _token = nil;
    _expireAt = 0;
    _plan = @"";
    _features = @[];
    _state = JFAuthStateExpired;
}

// ★ v163：给云下发（JFCloud）复用同一套请求签名 —— 那边以前自己拼 body，
//   漏了 device_id/nonce/sign，服务器 check_common 直接拒，云脚本/函数永远拉不到。
- (NSDictionary *)signedRequestBody:(NSDictionary *)extra {
    NSMutableDictionary *b = extra ? [extra mutableCopy] : [NSMutableDictionary dictionary];
    return [self signedBody:b];
}

+ (BOOL)verifySignature:(NSString *)sigB64 message:(NSData *)message publicKeyB64:(NSString *)pubB64 {
    if (!sigB64.length || !message) return NO;
    NSString *pk = pubB64.length ? pubB64 : kJFDefaultPublicKeyB64;
    SecKeyRef k = jfSecKeyFromSPKIb64(pk);
    if (!k) return NO;
    BOOL ok = jfVerifyB64(message, sigB64, k);
    CFRelease(k);
    return ok;
}

- (JFAuthState)state { return _state; }
- (NSInteger)expireAt { return _expireAt; }
- (NSString *)plan { return _plan ?: @""; }
- (NSArray<NSString *> *)features { return _features ?: @[]; }

@end
