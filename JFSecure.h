//
//  JFu7c.h
//  卡密环境防护层：反调试 / 反 Frida / 反注入 / 反 inline hook / 代码段自校验 / 抓包环境探测
//
//  设计原则（先立规矩，别写成"看着很唬人实际没用"的那种）：
//    1. 只做**能在自己进程里客观测到**的检查，不做"我不知道但看起来很厉害"的玄学检测
//    2. 每个检测项都能给出**证据**（哪个模块名、哪个线程名、哪个端口、哈希差在哪一段）
//    3. 分级：HOSTILE（必须拦，会被人当外挂破解用） / SOFT（环境异常，上报但放行）
//       —— 因为这个产品本身就跑在越狱机上，把"越狱"当致命项等于自杀
//    4. 代码段校验不对"文件里的静态补丁"负责（那要靠签名/服务端），
//       只负责"运行期被 Frida / LLDB / 内联 hook 改过"这一类，这是它真正能抓住的
//
//  用法：
//    [[JFu7c shared] g0x1];          // main() 里最早调，装反调试 + 开巡检
//    JFRisk r = [[JFu7c shared] scan];        // 需要立即结论的地方调（卡密登录前）
//    if (r & JFRiskHostileMask) { 拒绝登录 / 上报 }
//

#ifndef JFSecure_h
#define JFSecure_h

#import <Foundation/Foundation.h>
#import <Security/Security.h>

/// 风险位。前 5 个是「有人在搞我们」，后面是「环境可疑」，最后两个是「抓包环境」
typedef NS_OPTIONS(NSUInteger, JFRisk) {
    JFRiskNone        = 0,
    JFRiskDebugger    = 1 << 0,   // P_TRACED / CS_DEBUGGED / 异常端口 / 父进程不是 launchd
    JFRiskFrida       = 1 << 1,   // gum 线程 / frida 模块 / 27042 端口 / 匿名 RX 页
    JFRiskInjection   = 1 << 2,   // substrate / ellekit / libhooker / cycript 之类被注入
    JFRiskHook        = 1 << 3,   // __text 运行期被改（内联 hook / 软件断点）
    JFRiskCodeTamper  = 1 << 4,   // 内存代码段和自己可执行文件不一致（脱壳/热补丁/劫持）
    JFRiskCryptoPwned = 1 << 5,   // 验签函数被 hook（负样本验证通过 → 一定被搞了）
    JFRiskProxy       = 1 << 6,   // 系统 HTTP/HTTPS/SOCKS 代理开着
    JFRiskVpn         = 1 << 7,   // utun/ipsec/ppp 隧道在跑
    JFRiskUserCA      = 1 << 8,   // 用户/管理员域装了根证书（抓包工具典型特征）
    JFRiskJailbroken  = 1 << 9,   // 越狱痕迹（本产品预期为真，只上报不当致命项）
    JFRiskEnvAnomaly  = 1 << 10,  // 其它：DYLD 注入变量 / 缺 PIE / 异常镜像
};

/// HOSTILE：命中任意一项就说明有人在逆向/改我们的授权逻辑。
/// 越狱、代理、VPN、用户根证书都不在这里 —— 那是环境，不是攻击。
static const JFRisk JFRiskHostileMask =
    JFRiskDebugger | JFRiskFrida | JFRiskInjection | JFRiskHook |
    JFRiskCodeTamper | JFRiskCryptoPwned;

@interface JFu7c : NSObject

+ (instancetype)shared;

#pragma mark - 安装与体检

/// 装防护：PT_DENY_ATTACH + 拍代码段基线 + 起巡检定时器。幂等，重复调无副作用。
- (void)g0x1;

/// 立即全量体检（同步，几十 ms 量级）。返回风险位，l0x9 里有逐项证据。
- (JFRisk)scan;

/// 最近一次体检的结论（多行，可直接丢日志视图）
@property (nonatomic, readonly, copy) NSString *l0x9;

/// 只要 HOSTILE 位
- (BOOL)h0x8;

/// 外部（比如 JFv2k 抓到中间人）也能塞风险进来，统一从 scan/report 走
- (void)n0x4:(JFRisk)risk why:(NSString *)why;

/// 风险位 → "dbg,frida,hook" 这种短码，直接放请求体里上报
- (NSString *)r0x3:(JFRisk)risk;

/// 证据串：HMAC-SHA256(内置混淆密钥, 风险短码|设备指纹|时间窗) 的前 32 hex。
/// 服务端用同一把密钥复算，对不上说明客户端被改过（或这条是伪造上报）。
- (NSString *)e0x7:(JFRisk)risk;

/// 更强设备指纹（keychain 稳定 UUID + IDFV + 机型 + 磁盘容量），首次调用后固定
- (NSString *)d0x5;

#pragma mark - 关键函数盯防（可选）

/// 把关键函数的前 32 字节拍基线，巡检时比对 —— 抓 inline hook 最直接的一招。
/// 典型用法：登录回调、验签入口、功能开关判定函数。
- (void)w0x2:(const void *)fn named:(NSString *)name;

#pragma mark - 巡检与回调

/// 命中风险时回调（在后台队列上调用，别在里面直接碰 UI）
@property (nonatomic, copy) void (^o0xb)(JFRisk risk, NSString *why);

/// 巡检间隔（默认 3 秒快检 / 15 秒全检）。设 0 关掉定时器。
@property (nonatomic, assign) NSTimeInterval f0xd;
@property (nonatomic, assign) NSTimeInterval f0xe;

/// 允许存在的注入镜像前缀（自己的主程序、系统库自动放行；这里补你自己的白名单）
@property (nonatomic, copy) NSArray<NSString *> *p0xc;

/// 允许的抓包端口探测目标（默认 27042/27043/4444）
@property (nonatomic, copy) NSArray<NSNumber *> *p0xf;

#pragma mark - 单项检测（想自己拼逻辑时直接调）

+ (BOOL)debuggerAttached;          // P_TRACED
+ (BOOL)csDebugged;                // CS_DEBUGGED（csops）
+ (BOOL)denyAttach;                // PT_DENY_ATTACH，返回 YES = 已成功封住
+ (NSArray<NSString *> *)suspiciousThreads;   // gum-js-loop / pool-frida / gmain ...
+ (NSArray<NSString *> *)suspiciousImages;    // 注入的 dylib 全路径
+ (NSArray<NSString *> *)openFridaPorts;
+ (NSArray<NSString *> *)jailbreakTraces;
+ (BOOL)systemProxyActive;
+ (NSArray<NSString *> *)vpnInterfaces;
+ (NSArray<NSString *> *)userRootCAs;
+ (uint64_t)textHashFast;          // __text 抽样哈希
+ (uint64_t)textHashFull;          // __text 全量哈希
+ (NSUInteger)textBreakpoints;     // __text 里的 BRK 指令数量
+ (BOOL)textDiffersFromFile;       // 内存 __text vs 可执行文件 __text

/// 负样本自检：把一把真公钥塞进来，喂一个 64 字节垃圾签名。
/// 正常实现必然拒绝 → 返回 YES；返回 NO 说明 SecKeyVerifySignature 被 hook 成"永远通过"，
/// 也就是整个授权验签已经形同虚设（这是最致命的一种）。
+ (BOOL)v0x6:(SecKeyRef)pubKey;

@end

#endif /* JFSecure_h */
