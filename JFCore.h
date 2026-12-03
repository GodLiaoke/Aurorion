//
//  JFCore.h
//  直装包核心：DarkSword 起爆 + CodeV 外部挂载 + SpringBoard 悬浮窗
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^JFLogBlock)(NSString *line);

extern NSString *const JFStageChanged;   // userInfo: @"stage"

@interface JFCore : NSObject

/// ★ v214.6：检测到游戏 pid 就立刻挂真后台（独立线程，永不退出）

+ (instancetype)shared;

@property (nonatomic, copy, nullable) JFLogBlock logger;
@property (nonatomic, readonly) BOOL ready;         // KRW 可用
@property (nonatomic, readonly) BOOL attached;      // 挂上 CodeV
@property (nonatomic, readonly) uint64_t kernelBase;
@property (nonatomic, readonly) uint64_t mainBase;  // CodeV 主镜像
@property (nonatomic, readonly) uint64_t uworld;    // 自动扫出来的 UWorld

/// ★ v228.57：宽松查找游戏进程（CodeV 改名/大小写变体都能找到）
// ★ v51：给 UI 用 —— 起爆前先问一句"内存够不够"（不够就别显示提权圆，只提示删后台）
BOOL jfBootMemOK(void);
void jfGateForceAllow(void);
double jfSelfAvailMBValue(void);
double jfSelfFootMBValue(void);
// ★ v238：内存体检三件套（UI 直接显示"需要 X / 现在 Y"，不再让用户猜）
int    jfBootMemoryVerdict(void);     // 0=不够 1=勉强 2=够
double jfBootNeedAvailMB(void);
double jfBootNeedFreeMB(void);
BOOL   jfBootDeepTrim(void);          // 深度清理一次，返回清理后是否达标
// ★ v51：给 UI 用 —— 提权进度 0.0~1.0（按阶段推进；ready 时为 1.0）
double jfBootProgress(void);
// ★ v65：当前起爆阶段名（卡住时能直接看到卡在哪一步）
const char *jfBootStageName(void);
const char *jfLastDsStage(void);
/// ★ v238：阶段名 → 人话（UI 状态行用）
const char *jfBootStageCN(const char *stage);
/// ★ v238：起爆失败的中文原因 + 可操作建议（弹窗用，绝不再甩英文阶段名）
NSString *jfBootFailReasonCN(void);
/// ★ v230.10：ds_run() 是否已经执行过（true 就绝不能再起爆）
int jfDsRanOnce(void);
/// ★ v230.50：失败后把进度阶段归零（进度条回到 0）
void jfBootResetStage(void);
void jfBootBegin(void);   // ★ v271：新一轮提权开始（清 failed/stage，进度条才会动）
void jfBootClearFailed(void);
// ★ v65：主动标记起爆阶段（UI 流水线每一步）
void jfBootMark(const char *stage);

- (id)rcBackboardd;      // ★ backboardd 的 RemoteCall（HID 服务派发要用）
- (BOOL)ensureCodeVRC;
/// ★ v273：游戏内掩体判断（跨进程 RemoteArbCall，走新版整数 ABI 的 sub_102248218）。
/// 返回 -1=不可用/失败，0=看得见，1=被挡。from=相机点，to=目标点（世界坐标）。
- (int)coverLosFrom:(const float[3])from to:(const float[3])to2
           localPawn:(uint64_t)local targetPawn:(uint64_t)target;
- (uint64_t)findGameProcLoose:(NSString **)nameOut;

/// ★ v222.0：相机被"帧间突变闸"丢掉的累计次数（自瞄据此让路，避免拽准心）
@property (nonatomic, readonly) unsigned camSpikeCount;

/// 手动指定 GWorld，跳过扫描（扫描太慢时用）
@property (nonatomic, assign) uint64_t forcedUWorld;

/// 完整流程，会阻塞，请在后台线程调用
- (void)runAll;

/// 分步，UI 上可以一个个点
- (BOOL)stepOffsets;
- (BOOL)stepExploit;
- (BOOL)stepAttach;
- (BOOL)stepLocate;

/// ★ v219.9：一键验收自检 —— 世界/相机/玩家/骨骼/血量/名字/悬浮球逐项 ✅/❌
/// 菜单「验收自检」按钮调它；上机时截图这一屏就能定位到哪一环没通。
- (void)runAcceptanceCheck;

/// ★ v220.0：一键导出反馈包（设备信息 + 验收结果 + 最近日志 → Documents/jf_feedback_*.txt）
- (void)exportFeedbackBundle;

/// 后台自动找世界：点一次「找世界」没找到就会自己起来，一直找直到找到或调用 stopWorldHunt
- (void)startWorldHunt;
- (void)stopWorldHunt;
- (BOOL)stepSpringBoardHUD;
- (void)dumpPlayers;                 // 重新打一遍玩家名单
- (void)selfCheckAgainstCamera;      // 内存对账：不用画框，判断读得对不对

- (void)logLine:(NSString *)fmt, ... NS_FORMAT_FUNCTION(1, 2);

@end

NS_ASSUME_NONNULL_END
