#import <Foundation/Foundation.h>

/// 到期强制下班：杀游戏进程 → 杀 SpringBoard（注销）→ 退自己。
/// 只查本地到期时间，不联网，60 秒一跳。
void jfExpireWatchStart(void);

/// 立刻执行（心跳判定失效时也调）
void jfExpireEnforce(void);

/// 现在是否已过期（含未激活）
BOOL jfExpireDue(void);
