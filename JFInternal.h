//
//  JFInternal.h
//  JFCore 对外暴露给 ESP 的内部接口
//

#import <Foundation/Foundation.h>
#import "JFCore.h"
#import "JFWorld.h"   // JFPlayerData 的唯一一份定义在这里（纯 C，主机端单测也用）

int  jfSBHold(void);
void jfSBRelease(void);

// SpringBoard 的读通道（自标定用；和猎手线程抢同一把读锁，不会互相切目标）
uint64_t jfSBVMMap(void);
bool jfSBRead(uint64_t va, void *buf, size_t len);

// 内存快照（MB），给心跳日志用
void jfMemSnapshot(double *freeMB, double *inactiveMB, double *compMB, double *externalMB);

@interface JFCore (Internal)

- (id)rcCodeV;          // 实际类型是 RemoteCall*
- (id)rcSpringBoard;
- (uint64_t)sbHostWindow;
- (uint64_t)sbHostView;
- (uint64_t)uworldAddr;
- (BOOL)worldIsReal:(uint64_t)u;
- (void)dropWorldAndHunt;
- (BOOL)worldLooksBroken;
- (BOOL)worldCameraAlive:(uint64_t)u;   // ★ v213.23 采用世界的硬标准
- (void)syncWorldFromSlot;   // ★ v213.22：每帧现读 GWorld 槽（直装同款）
- (BOOL)dropWorldAndRefind;   // ★ v213.19：丢旧世界 + 同步重探槽（YES = 已拿到新世界）
- (BOOL)kwWrite:(uint64_t)addr buf:(const void *)buf len:(size_t)len;   // ★ v213.20 写原语
- (BOOL)setGameBackgroundResident:(BOOL)on;   // ★ v213.36：跨进程给游戏挂真后台（BKSProcessAssertion + SBApplication 前台钉住）
- (uint64_t)sbAppObjectForBundle:(NSString *)bundle;
- (BOOL)kwRead:(uint64_t)addr buf:(void *)buf len:(size_t)len;
- (NSString *)recentLogText;   // ★ v213.21 菜单日志页
- (int)sbPidNow;          // SpringBoard 当前 pid（重启会变）
- (int)sbPidCached;       // ★ v197：同上，但 250ms 缓存（每帧都能问一次）
- (BOOL)attachedNow;
- (BOOL)reattachIfNeeded;
- (BOOL)rebuildSpringBoardRC;
- (BOOL)ensureCodeVRC;      // 建/复用 CodeV 的 RemoteCall（触摸注入要用）
- (uint64_t)mainImageBase;  // CodeV 主镜像基址（视线函数的地址 = base + 0x71A1AE0）
- (void)shutdownClean;      // 停 ESP + 销毁 SpringBoard RemoteCall（退出前必须跑）
- (void)destroySpringBoardRC;   // 只销毁 SpringBoard 那条远程通道
- (BOOL)pinSpringBoardTarget;
- (void)pinCodeVTarget;
- (void)traceWorldChain;   // ★ v201：把 world 链每一跳打出来
- (void)markWorldStale;    // ★ v201：世界失效 → 清掉 + 后台重新找

/// 读全部玩家，返回有效条数
- (int)readPlayersInto:(JFPlayerData *)out max:(int)max;

/// 读相机 POV（Location / Rotation / FOV），全 VERIFIED 偏移
- (BOOL)readCameraLoc:(float[3])loc rot:(float[3])rot fov:(float *)fov;

/// ★ v171：一行体检串（world / GameState / 数组 Num / 读通道状态），
/// ESP 每 2 秒统计行会带上，用来定位"开了 ESP 但一个框都没有"。
- (NSString *)espReadSummary;

/// ★ v223.2：自动挂载驾驶（游戏起来自动挂、退出自动摘）
- (void)startAutoPilot;
/// ★ v225.0：绘制链路体检报告（9 步，状态变化时打一次）
- (void)logChainReport:(NSString *)why;
- (void)autoPilotTick;

@end

// ── 运行时自标定的 CodeV 结构偏移（JFCore.m 定义，找世界时标定） ──────────
extern uint32_t g_gsOff;   // UWorld -> GameState
extern uint32_t g_paOff;   // GameState -> PlayerArray.Data
extern uint32_t g_pnOff;   // GameState -> PlayerArray.Num
