//
//  JFAuth.h
//  授权 / 配置对接层（不依赖内核、不依赖 DS 链，纯联网 + 验签）
//
//  设计目标（先说清楚这套在干什么）：
//    · 客户端只做两件事：① 拿服务器签过名的数据 ② 用内置 RSA 公钥验签
//    · 服务器私钥永远不下发；客户端拿到的任何东西（token / 功能开关 / 公告）
//      都必须带服务器签名，验不过就当没拿到
//    · 设备绑定：device_id 落 keychain（卸载重装也还在），换设备要重新激活
//    · 卡密激活：/v1/login 带卡密换 token；token 有有效期，heartbeat 续期
//
//  协议（和服务器约定，字段都可改，签名串规则必须两边一致）：
//    canonical = appid \n client_id \n device_id \n nonce \n ts \n sha256_hex(body_without_sign)
//    sign      = RSA-SHA256-PKCS1v15(server_private_key, canonical)   → base64
//    客户端：SecKeyVerifySignature(kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256)
//
//  接口：
//    POST /v1/config    {appid, client_id, device_id, nonce, ts, sign}
//         → {code:0, data:{public_key, features:[...], notice, server_time, token_ttl}, sig}
//    POST /v1/login     {appid, client_id, device_id, card, nonce, ts, sign}
//         → {code:0, data:{token, expire, plan, features, server_time}, sig}
//    POST /v1/heartbeat {appid, client_id, device_id, token, nonce, ts, sign}
//         → {code:0, data:{expire, features, server_time}, sig}
//
//  错误码（约定）：0 成功 / 401 签名错 / 402 卡密无效 / 403 已过期 / 409 设备数超限 / 429 太频繁
//

#ifndef JFAuth_h
#define JFAuth_h

#import <Foundation/Foundation.h>

extern NSString *const JFAuthErrorDomain;

typedef NS_ENUM(NSInteger, JFAuthState) {
    JFAuthStateIdle = 0,
    JFAuthStateConfigOK,      // 配置拿到了、验签过了
    JFAuthStateLoggedIn,      // token 有效
    JFAuthStateExpired        // token 过期，要重新激活（或 heartbeat 失败）
};

@interface JFAuth : NSObject

+ (instancetype)shared;

/// 服务器地址（例如 https://api.xxx.com，不带尾斜杠）。默认从 Info.plist 的 JFAuthBaseURL 读
@property (nonatomic, copy) NSString *baseURL;

/// 内嵌兜底公钥（你给的那把）；服务器 /v1/config 返回的公钥会覆盖它（必须验签通过才承认）
@property (nonatomic, copy) NSString *pinnedPublicKeyB64;

@property (nonatomic, readonly) JFAuthState state;
@property (nonatomic, readonly) BOOL pro;              // 有没有授权
@property (nonatomic, readonly) NSInteger expireAt;    // unix 秒
@property (nonatomic, copy, readonly) NSString *plan;
@property (nonatomic, copy, readonly) NSArray<NSString *> *features;

/// 启动时调：拉配置 → 验签 → 有 token 就 heartbeat
- (void)boot:(void (^)(BOOL ok, NSString *msg))done;

/// 卡密激活
- (void)loginWithCard:(NSString *)card done:(void (^)(BOOL ok, NSString *msg))done;

/// 续期（建议 5 分钟一次；失败不影响当前会话，但超过 expire 就掉线）
- (void)heartbeat:(void (^)(BOOL ok, NSString *msg))done;

/// ★ v163：给云下发（JFCloud）复用同一套 appid/client_id/device_id/nonce/ts/sign 的请求体。
/// 以前那边自己拼 body，漏了 nonce/sign，服务器的 check_common 直接拒 → 云脚本/函数永远拉不到。
- (NSDictionary *)signedRequestBody:(NSDictionary *)extra;

/// 退出（清 token）
- (void)logout;

/// 独立验签（给云下发脚本等模块复用）
/// sigB64 是 base64(RSA-SHA256-PKCS1v15(私钥, message))，注意 message 是**原始字节**
+ (BOOL)verifySignature:(NSString *)sigB64 message:(NSData *)message publicKeyB64:(NSString *)pubB64;

/// 日志钩子（接到你的日志视图上）
@property (nonatomic, copy) void (^logger)(NSString *line);

@end

#endif /* JFAuth_h */
