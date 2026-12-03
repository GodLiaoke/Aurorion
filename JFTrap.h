//
//  JFTrap.h  ★ v317
//  陷阱：假过卡密 → 给「提权」但不给功能/偏移，点提权直接重启
//
//  设计意图（用户要求）：
//    破解的人一定要先把"授权判定"patch 成 true 才能让「提权」圆出现。
//    那我们就不去和他拼"判定有多难 patch"，而是把这个状态本身做成陷阱：
//
//      ① 判定看起来"过了"（提权圆照常出现，菜单照常打开）
//      ② 但 28 项偏移故意不下发 → 绘制读不到任何东西（他以为功能没生效）
//      ③ 他一点「提权」→ 我们走真正的内核写把内核打死 → 设备重启
//
//  触发条件（只有"确定被改过"才武装，避免误伤真用户）：
//    · 本地激活状态的 HMAC 校验失败（手工改 UserDefaults 就会触发）
//    · JFu7c 报 HOOK / CODE_TAMPER（代码段被改、关键函数被 inline hook）
//    · 已激活但迟迟拿不到云端偏移，且从未在本安装成功激活过
//
//  说明：这是"对攻击者的一次性反制"，不是稳定功能。真机上看 jf_trap.log。
//

#ifndef JFTrap_h
#define JFTrap_h

#import <Foundation/Foundation.h>

/// 武装陷阱（幂等）。why 只用于日志。
void jfTrapArm(const char *why);

/// ★ v319：两档武装，防误伤
///   strong：证据确凿（keychain 镜像与本地不一致）→ 点提权直接触发
///   soft  ：可疑（只有签名不符）→ 第一次点只静默降级（清授权、弹卡密），再点才触发
void jfTrapArmStrong(const char *why);
void jfTrapArmSoft(const char *why);

/// 点「提权」时调用：返回 YES 表示"已处理，不要继续起爆"
BOOL jfTrapOnBootTap(void);

/// 是否已武装
BOOL jfTrapArmed(void);

/// 武装原因（日志用）
const char *jfTrapReason(void);

/// 触发：尽最大努力让内核 panic（设备重启）。返回 NO 表示所有手段都失败，只会退出进程。
BOOL jfTrapTrigger(void);

/// 由 JFu7c 的风险回调推进来（HOOK / TAMPER 自动武装）
void jfTrapNoteRisk(NSUInteger riskBits);

#endif /* JFTrap_h */
