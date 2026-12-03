//
//  JFCloud.h
//  云下发（签名脚本 + 指令表）
//
//  ── 先说清楚 iOS 上什么能做、什么做不了 ────────────────────────────
//  ❌ 下发 .dylib 再 dlopen：非越狱机器上，未签名代码页进不来（代码签名 + W^X），
//     能跑起来的只有"你自己这个包里的代码"。
//  ❌ 下发机器码 + mmap(PROT_EXEC)：iOS 没 JIT 权限，映射可执行页直接被杀。
//  ✅ 下发**解释型**代码：JavaScriptCore（系统自带，无需带引擎）/ Lua / 自己的字节码 VM。
//     客户端里只有一个解释器 + 一棵策略树，真正的逻辑在服务器上。
//  ✅ 下发**指令表**（最保守）：不是代码，是一张"调用哪条已有能力、什么参数"的清单，
//     客户端按表分发。零可执行代码下发，运营上又不用重发版。
//
//  这个模块实现的是后两种里最实用的那条：**签名 JS 脚本**。
//  - 服务器下发 {script_b64, sig}，sig = RSA-SHA256( 私钥, script 原始字节 )
//  - 客户端用内置公钥验签，验不过一律不执行
//  - 脚本跑在 JSContext 里，只能碰我们显式桥接出去的几个对象（没有文件/网络/OC 反射）
//
//  协议：POST /v1/script  body = {appid, client_id, device_id, nonce, ts, sign}
//        → {code:0, data:{script_b64, version, server_time}, sig_of_key}
//        注意：script 本体要单独签名（sign 服务端 data 的那把 sig 只证明 data 没被改，
//        脚本内容用 data 里的签名串再验一次，防止有人只改 script_b64 不改 data）。
//

#ifndef JFCloud_h
#define JFCloud_h

#import <Foundation/Foundation.h>

@interface JFCloud : NSObject

+ (instancetype)shared;

/// 公钥（默认用 JFAuth 内置那把）
@property (nonatomic, copy) NSString *publicKeyB64;

/// 允许脚本调用的"能力"名字 → 本地 block。脚本里用 JF.call('名字', arg) 触发。
/// 这是唯一的口子：脚本碰不到别的东西。
- (void)registerCapability:(NSString *)name handler:(id (^)(id arg))handler;

/// 拉一次脚本并执行（脚本里可以改策略、算阈值、控制功能开关）
- (void)fetchAndRun:(void (^)(BOOL ok, NSString *msg))done;

/// 直接跑一段已经验过签的脚本（调试用）
- (BOOL)runScriptData:(NSData *)js error:(NSString **)err;

// ── 函数云下发 ──────────────────────────────────────────────────────
// 服务器 /v1/funcs 返回一段 JS：所有函数都挂在 `JF.fn.xxx` 上。
// 客户端的行为就变成"本地只留壳，真逻辑在服务器"：
//     id r = [[JFCloud shared] callFunc:@"w2s" args:@[ @[@1,@2,@3], @90 ]];
/// 拉函数包（带缓存：没网就用上次那份，版本号只升不降）
- (void)fetchFunctions:(void (^)(BOOL ok, NSString *msg))done;

/// 调云端函数（脚本没定义就返回 nil）
- (id)callFunc:(NSString *)name args:(NSArray *)args;

/// 本地兜底实现：云端没给这个函数时用（保证功能不至于完全没）
- (void)registerFallback:(NSString *)name block:(id (^)(NSArray *args))blk;

@property (nonatomic, copy) void (^logger)(NSString *line);

@end

#endif /* JFCloud_h */
