//
//  JFv2k.m
//  防抓包层实现
//
//  关键点，别写错：
//    · Pinning 自己比 **证书 DER / 公钥的哈希**，不信任 SecTrustEvaluate 的返回值。
//      SSL Kill Switch 2 之类就是 hook SecTrustEvaluate 让它永远返回成功，
//      但它没法凭空让我们的 == 成立（除非连 SecCertificateCopyData 一起改 ——
//      那种情况下 JFu7c 的代码段校验/加密自检会报）。
//    · 请求 HMAC 只是"防小白改包"，密钥在客户端必然能被扒；
//      真正的防线是服务端用私钥签回来的 sig（JFAuth 已经验了），这里只是加一层成本。
//    · 序号 seq 是给服务端做**重放过滤**用的，客户端只负责发出去。
//

#import "JFPin.h"
#import "JFSecure.h"

#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#include <stdlib.h>
#include <string.h>

static NSString *jfpSHA256Hex(NSData *d) {
    uint8_t out[CC_SHA256_DIGEST_LENGTH] = {0};
    CC_SHA256(d.bytes, (CC_LONG)d.length, out);
    static const char *t = "0123456789abcdef";
    char s[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        s[i * 2] = t[out[i] >> 4];
        s[i * 2 + 1] = t[out[i] & 15];
    }
    s[CC_SHA256_DIGEST_LENGTH * 2] = 0;
    return [NSString stringWithUTF8String:s];
}

// 内置签名密钥（XOR 混淆：strings 里看不到明文；被逆出来是必然的，别指望）
static const uint8_t kJFPinKeyB[] = {
    0x18, 0x73, 0x2E, 0x5A, 0x47, 0x0C, 0x66, 0x39,
    0x51, 0x24, 0x7D, 0x0B, 0x42, 0x6F, 0x15, 0x38,
    0x5C, 0x21, 0x4A, 0x77, 0x0E, 0x33, 0x69, 0x56,
    0x2B, 0x40, 0x1D, 0x74, 0x4F, 0x62, 0x0A, 0x37,
};
#define kJFPinKeyK 0x5D

@interface JFv2k ()
- (void)handleChallenge:(NSURLAuthenticationChallenge *)challenge
      completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler;
- (BOOL)shouldAcceptTrust:(SecTrustRef)trust host:(NSString *)host;
- (void)notePinFailure:(NSString *)why;
@end

@implementation JFv2k {
    NSURLSession *_session;
    NSUInteger _seq;
    NSInteger _pinFailures;
    NSMutableOrderedSet<NSString *> *_nonces;
    dispatch_queue_t _q;
}

+ (instancetype)shared {
    static JFv2k *s; static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [JFv2k new];
        s->_q = dispatch_queue_create("jf.pin", DISPATCH_QUEUE_SERIAL);
        s->_nonces = [NSMutableOrderedSet orderedSet];
        s.c0xg = @[];
        s.k0xh = @[];
        s.h0xi = @[];
        s.t0xj = YES;
        s.timeout = 15.0;
    });
    return s;
}

#pragma mark - 密钥 / HMAC

+ (NSData *)y0xq {
    static NSMutableData *k;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        volatile uint8_t kv = kJFPinKeyK;
        k = [NSMutableData dataWithLength:sizeof(kJFPinKeyB)];
        uint8_t *p = k.mutableBytes;
        for (size_t i = 0; i < sizeof(kJFPinKeyB); i++) p[i] = kJFPinKeyB[i] ^ (uint8_t)(kv + i);
    });
    return k;
}

+ (NSData *)y0xr:(NSData *)msg key:(NSData *)key {
    uint8_t out[CC_SHA256_DIGEST_LENGTH] = {0};
    CCHmac(kCCHmacAlgSHA256, key.bytes, key.length, msg.bytes, msg.length, out);
    return [NSData dataWithBytes:out length:sizeof(out)];
}

+ (NSString *)y0xs:(NSData *)d {
    static const char *t = "0123456789abcdef";
    const uint8_t *b = d.bytes;
    char *s = (char *)malloc(d.length * 2 + 1);
    if (!s) return @"";
    for (NSUInteger i = 0; i < d.length; i++) { s[i * 2] = t[b[i] >> 4]; s[i * 2 + 1] = t[b[i] & 15]; }
    s[d.length * 2] = 0;
    NSString *r = [NSString stringWithUTF8String:s];
    free(s);
    return r ?: @"";
}

- (NSString *)m0xm:(NSString *)canonical {
    NSData *msg = [canonical dataUsingEncoding:NSUTF8StringEncoding];
    NSData *mac = [[self class] y0xr:msg key:[[self class] y0xq]];
    return [[self class] y0xs:mac];
}

- (NSUInteger)y0xt {
    __block NSUInteger v = 0;
    @synchronized (self) { v = ++_seq; }
    return v;
}

#pragma mark - host 校验

- (BOOL)j0xo:(NSString *)host {
    if (!host.length) return NO;
    if (!self.h0xi.count) return YES;
    NSString *h = host.lowercaseString;
    for (NSString *allow in self.h0xi) {
        NSString *a = allow.lowercaseString;
        if (!a.length) continue;
        if ([h isEqualToString:a]) return YES;
        if ([h hasSuffix:[@"." stringByAppendingString:a]]) return YES;
    }
    return NO;
}

#pragma mark - TLS 校验

- (BOOL)i0xk {
    return self.c0xg.count > 0 || self.k0xh.count > 0;
}

- (NSUInteger)n0xl { return (NSUInteger)_pinFailures; }

- (void)notePinFailure:(NSString *)why {
    @synchronized (self) { _pinFailures++; }
    [[JFu7c shared] n0x4:JFRiskProxy why:why];
}

- (BOOL)shouldAcceptTrust:(SecTrustRef)trust host:(NSString *)host {
    if (!trust) return NO;

    if (![self j0xo:host]) {
        [self notePinFailure:[NSString stringWithFormat:@"host 不在白名单：%@", host]];
        return NO;
    }

    BOOL dbg = getenv("JF_PIN_DEBUG") != NULL;

    SecCertificateRef leaf = SecTrustGetCertificateAtIndex(trust, 0);
    if (!leaf) {
        [self notePinFailure:@"证书链里没有叶子证书"];
        return NO;
    }

    // ① 证书 DER 指纹
    if (self.c0xg.count) {
        NSData *der = (__bridge_transfer NSData *)SecCertificateCopyData(leaf);
        NSString *h = jfpSHA256Hex(der ?: [NSData data]);
        if (dbg)        if ([self.c0xg containsObject:h.lowercaseString]) return YES;
    }

    // ② 公钥指纹（换证书不换密钥时仍然有效）
    if (self.k0xh.count) {
        SecKeyRef key = SecCertificateCopyKey(leaf);   // iOS 12+
        if (key) {
            CFErrorRef err = NULL;
            NSData *raw = (__bridge_transfer NSData *)SecKeyCopyExternalRepresentation(key, &err);
            if (err) CFRelease(err);
            if (raw.length) {
                NSString *h = jfpSHA256Hex(raw);
                if (dbg)                CFRelease(key);
                if ([self.k0xh containsObject:h.lowercaseString]) return YES;
            } else {
                CFRelease(key);
            }
        }
    }

    // ③ 没配 pin：按配置决定退回系统信任还是直接拒
    if (!self.i0xk && self.t0xj) {
        SecTrustResultType res = kSecTrustResultInvalid;
        if (SecTrustEvaluate(trust, &res) == errSecSuccess) {
            if (res == kSecTrustResultProceed || res == kSecTrustResultUnspecified) {
                return YES;
            }
        }
        [self notePinFailure:@"系统信任链校验失败"];
        return NO;
    }

    [self notePinFailure:@"证书/公钥指纹不匹配（疑似中间人抓包）"];
    return NO;
}

#pragma mark - NSURLSession

- (NSURLSession *)session {
    @synchronized (self) {
        if (_session) return _session;
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = self.timeout;
        cfg.timeoutIntervalForResource = self.timeout * 2;
        cfg.HTTPShouldSetCookies = NO;
        cfg.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever;
        cfg.URLCache = nil;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        cfg.TLSMinimumSupportedProtocolVersion = tls_protocol_version_TLSv12;
        _session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];
        return _session;
    }
}

- (void)s0xp {
    @synchronized (self) {
        [_session invalidateAndCancel];
        _session = nil;
    }
}

- (void)handleChallenge:(NSURLAuthenticationChallenge *)challenge
      completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    NSString *method = challenge.protectionSpace.authenticationMethod;
    if (![method isEqualToString:NSURLAuthenticationMethodServerTrust]) {
        completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
        return;
    }
    SecTrustRef trust = challenge.protectionSpace.serverTrust;
    NSString *host = challenge.protectionSpace.host;
    if ([self shouldAcceptTrust:trust host:host]) {
        completionHandler(NSURLSessionAuthChallengeUseCredential,
                          [NSURLCredential credentialForTrust:trust]);
    } else {
        completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
    }
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    [self handleChallenge:challenge completionHandler:completionHandler];
}

// session 级挑战（同一套逻辑，别让某些请求绕过去）
- (void)URLSession:(NSURLSession *)session
 didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
   completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    [self handleChallenge:challenge completionHandler:completionHandler];
}

#pragma mark - 反重放

- (BOOL)a0xn:(NSString *)nonce serverTime:(NSInteger)ts window:(NSInteger)windowSec {
    if (!nonce.length) return NO;
    NSInteger now = (NSInteger)[NSDate date].timeIntervalSince1970;
    NSInteger w = windowSec > 0 ? windowSec : 300;
    if (ts > 0 && labs((long)(now - ts)) > w) {
        return NO;
    }
    __block BOOL fresh = YES;
    @synchronized (self) {
        if ([_nonces containsObject:nonce]) {
            fresh = NO;
        } else {
            [_nonces addObject:nonce];
            while (_nonces.count > 128) [_nonces removeObjectAtIndex:0];
        }
    }
    if (!fresh)    return fresh;
}

@end
