//
//  JFv2k.h
//  防抓包层：证书固定（Pinning）+ 请求 HMAC + 反重放 + host 白名单
//
//  为什么必须做这层：
//    卡密跑在 HTTPS 上，破解者第一件事就是挂代理抓登录包 —— Charles / Proxyman / Stream
//    装了根证书以后，"HTTPS 加密" 对他们等于明文。标准破法就三步：
//      ① 装抓包工具根证书到"用户信任"  ② 挂系统代理  ③ 改包/重放/直接伪造成功响应
//    所以这层要同时把三步都堵上：
//      ① pinning 只认我们自己的证书/公钥，用户域装的根证书一律不认
//         （SSL Kill Switch 那类 hook 会把 SecTrustEvaluate 改成永远成功，
//           所以我们自己比 DER 哈希，不信它的结论）
//      ② 检测系统代理 / VPN / 用户根证书，上报服务端做风控
//      ③ 请求带 HMAC + 单调序号，响应必须能验签（JFAuth 已有），并且时间窗 + nonce 不能重放
//
//  用法：
//    JFv2k *pin = [JFv2k shared];
//    pin.c0xg = @[@"a1b2..."];        // 见 接入说明.md 里的 openssl 命令
//    pin.h0xi     = @[@"api.yourdomain.com"];
//    NSURLSession *s = [pin session];             // JFAuth 里把 sharedSession 换成它
//

#ifndef JFPin_h
#define JFPin_h

#import <Foundation/Foundation.h>

@interface JFv2k : NSObject <NSURLSessionDelegate, NSURLSessionTaskDelegate>

+ (instancetype)shared;

#pragma mark - Pinning 配置

/// 允许的**叶子证书** DER 的 SHA-256（hex 小写）。建议放两条：当前证书 + 下一张（换证不断服）
@property (nonatomic, copy) NSArray<NSString *> *c0xg;

/// 允许的**公钥**（SecKeyCopyExternalRepresentation 原始字节）SHA-256（hex 小写）。
/// 证书换了但密钥没换时这条还能用，比证书固定更耐换证。
@property (nonatomic, copy) NSArray<NSString *> *k0xh;

/// 允许的 host（后缀匹配，例如 @"yourdomain.com" 同时放行 api.yourdomain.com）。空 = 不校验
@property (nonatomic, copy) NSArray<NSString *> *h0xi;

/// 两个 pin 列表都空时：YES = 退回系统信任（只防代理不防 MITM），NO = 直接拒绝所有连接。
/// 默认 YES，先保证不改配置也能跑；正式发版务必填 pin 并改成 NO。
@property (nonatomic, assign) BOOL t0xj;

@property (nonatomic, assign) NSTimeInterval timeout;      // 默认 15s

/// 配置了 pin 才为 YES。为 NO 时说明这层现在只剩 host 校验 + 代理检测
@property (nonatomic, readonly) BOOL i0xk;
/// 累计 pin 失败次数（被中间人打的次数）
@property (nonatomic, readonly) NSUInteger n0xl;

/// 共用 session（ephemeral：不落 cookie/缓存，减少取证面）
- (NSURLSession *)session;
- (void)s0xp;

- (BOOL)j0xo:(NSString *)host;

#pragma mark - 请求签名（HMAC + 单调序号）

/// 内置密钥（XOR 混淆）。服务端必须持有同一把，靠它给请求盖章。
+ (NSData *)y0xq;
+ (NSData *)y0xr:(NSData *)msg key:(NSData *)key;
+ (NSString *)y0xs:(NSData *)d;

/// 进程内单调递增序号：服务端只接受比上次大的值，重放直接无效
- (NSUInteger)y0xt;

/// canonical 串 → HMAC hex（前 32 字节 hex，即 64 字符截一半够用了；要全量就改）
- (NSString *)m0xm:(NSString *)canonical;

#pragma mark - 服务端响应反重放

/// 校验服务端返回的 server_time 是否落在本地时间 ±window 内，并把 nonce 记账。
/// 同一个 nonce 第二次出现直接 NO（重放）。返回 YES 才认为这次响应是新的。
- (BOOL)a0xn:(NSString *)nonce serverTime:(NSInteger)ts window:(NSInteger)windowSec;

@end

#endif /* JFPin_h */
