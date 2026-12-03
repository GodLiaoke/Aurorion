//
//  JFESP.h
//  视觉功能（方框/血条/护甲/名字/距离），全部画在 SpringBoard 进程
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface JFESP : NSObject

+ (instancetype)shared;

/// ★ v213.30：app 一起来就把 A/B 两扇窗注册给 SB（不等起爆）。
/// 这样"悬浮球"开着的时候，桌面/别的 app 上也能看到球。
- (BOOL)registerHostWindowsNow;
/// ★ v219.3：悬浮球/宿主注册状态机（detached → hosted / failed+退避）。
/// force=YES 无视退避（起爆后、回前台这类强制事件用）。
- (BOOL)ballRegTick:(NSString *)why force:(BOOL)force;
/// ★ v225.9：起爆后 SpringBoard 的 RemoteCall 还不可达 —— 这一个"发一次就走"的调用
/// 100% 失败（旧代码把它当成功，才导致"必须开绘制功能才跨进程"）。现在改成：
/// 阻塞版（后台线程用）等 SB 就绪，两扇 A/B 都注册成功才返回 YES。
- (BOOL)registerBothWhenSBReady:(NSString *)why timeout:(double)sec;
/// 异步版：起爆成功 / 挂上游戏 / 开球 / 开绘制 统一调这个，不卡调用方线程。
- (void)kickRegisterWhenSBReady:(NSString *)why timeout:(double)sec;
/// ★ v228.36：同步版（runAll 要等结果：球跨进程挂上才算起爆成功）
- (BOOL)registerBothWhenSBReadySync:(NSString *)why timeout:(double)sec;
/// ★ v228.36：只有 SpringBoard 真收下两扇才算"已托管"
- (BOOL)hostHostedBySB;

/// ★ v238：起爆前腾内存 —— 放掉所有**可重建**的绘制缓存
/// （SB 里的位图通道整块 RGBA + CGImage、骨骼世界坐标缓存、字体图集空闲页）。
/// 只释放不重建，下一次开画/挂窗会自动重新申请，功能不受影响。
- (void)purgeSoftCaches;

@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) BOOL showBox;
@property (nonatomic, assign) BOOL showHp;
// 下面三个默认全关（v133：一个槽只造 2 个视图）。
// 要加回来就单独打开一个 —— 每开一个，视图数 +1、每帧 msg 大约 +1。
@property (nonatomic, assign) BOOL showArmor;
@property (nonatomic, assign) BOOL showName;
@property (nonatomic, assign) BOOL showDist;
// ── v184：直装版那套"预警 / 视线"────────────────────────────────
//   射线（直装版 gDrawLine）：屏幕顶中点 → 敌人头部，红色半透明一根线。
//   预警（直装版 gDrawWarn）：屏幕外的人，屏幕边缘一个三角箭头 + 距离文字，
//                             血少橙 / 看得见绿 / 看不见红。
// 绘制样式：0/1=原卡片（绿血条+细橙甲线）（样式1），2=顺时针血环+内嵌护甲环（样式2）
@property (nonatomic, assign) int  style;
@property (nonatomic, assign) BOOL showWeapon;
@property (nonatomic, assign) BOOL showHero;    // 手持武器名（直装版 gDrawWeapon）
@property (nonatomic, assign) BOOL showAimHint;   // ★ v272：准星压到人身上时提示（几何，不调游戏函数）
@property (nonatomic, assign) BOOL showCover;      // ★ v273：游戏内掩体判断（实验，默认关）
@property (nonatomic, assign) BOOL showGuide;      // ★ v274：辅助线（实验，纯视觉，默认关）
@property (nonatomic, assign) BOOL showAimLine;   // 瞄准线（直装版 gAimLine）
// 选人方式（直装版 最近距离 / 最低血量）：0=屏幕最近 1=世界最近 2=血量最少
@property (nonatomic, assign) int  aimSelect;
@property (nonatomic, assign) BOOL showLine;      // 射线（视线）
@property (nonatomic, assign) BOOL showWarn;      // 屏外预警
@property (nonatomic, assign) float warnRange;    // 预警范围（10~300，默认 60）
@property (nonatomic, assign) float warnScale;    // 预警大小（0.3~2.0，默认 1.0）
@property (nonatomic, assign) float drawScale;    // 绘制大小（0.6~2.0，默认 1.0，暂时只给预警用）
// ★ v184：过录屏。默认开 —— secure 画布建立失败会自动退回窗口并把这个值改回 NO。
@property (nonatomic, assign) BOOL antiRecord;
@property (nonatomic, assign) float maxDist;      // 米（游戏单位/100）
@property (nonatomic, readonly) BOOL running;
@property (nonatomic, readonly) double fps;

- (void)start;
- (void)stop;

/// ★ v213.1：起爆前把宿主窗口建好（本进程 + 一次注册），之后每帧只在本进程画
- (void)hostPrepare;
- (BOOL)hostActive;
- (BOOL)hostWanted;
- (void)ballRemoteRegisterIfNeeded;
- (BOOL)setBallEnabled:(BOOL)on;   // app 里的「悬浮球」开关
- (BOOL)ballEnabled;

/// ★ v196：有没有任何一个功能是开的。
///   全关时 tick 一帧都不跑 —— 不建窗、不建槽、不发任何远程消息。
- (BOOL)anyFeatureEnabled;
- (BOOL)drawWanted;   // ★ v213.34：任意功能开着 **或** 悬浮球开着（水印也要画）
- (double)tickAge;    // ★ v213.40：距离上一帧多久（心跳看门狗用）
- (void)lifecycleForeground:(BOOL)fg;   // ★ v213.35：回前台整段重来（世界/缓存/窗口注册）
/// ★ v249：游戏退出时立刻清掉宿主画布（不用等 hostTick 的相机超时）
- (void)clearDrawingAfterGameGone;
/// ★ v213.36：给游戏挂真后台（切到本 app 游戏也继续跑）
- (BOOL)setGameResident:(BOOL)on;
/// ★ v213.38：自瞄来源 0=触摸流 1=陀螺仪
/// ★ v213.41：开镜标定（1=记录未开镜快照，2=按住开镜后比对，返回命中字节数）
- (int)scopeCalStep:(int)step;
- (int)diagMode;
- (void)cycleDiagMode;

/// ★ v221.4：pos.z 语义自校准值（0 或 ±88 正常；20~70 说明半对半错）
double jfEspZFix(void);
int    jfEspZFixFrames(void);
- (int)aimSource;
- (void)cycleAimSource;
- (BOOL)gameResident;
- (void)autoGameResidentIfNeeded;   // v214.5: 默认自动开真后台
/// ★ v214.6：配置落盘（NSUserDefaults）—— 下次打开 app 功能自动恢复
- (void)saveConfig;
- (void)loadConfig;
/// ★ v214.6：游戏进程没了 / 回来了（pid 看门狗调）
- (void)gameProcessGone;
- (void)gameProcessBack:(int)pid;

/// ★ v197：上一次"我们挂了视图之后 SpringBoard 换进程"的判定结果。
///   YES = 这套 HUD 把 SpringBoard 带崩过，已熔断（不再自动重建，要手动「重载视图」）。
- (BOOL)diedByHUD;
- (void)setFps:(double)fps;

/// 最小可见物：往容器正中挂一条红条（3 秒后自动消失，用来验证"到底能不能画"）
- (void)trialDraw;

// ── 触摸自瞄（v150 / v186 全套）────────────────────────────────────
@property (nonatomic, assign) BOOL aimEnabled;   // 开关
// v186：直装版自瞄全家桶
@property (nonatomic, assign) float aimSmooth;      // 平滑 1..30（源码 gAimSmooth，默认 10）
@property (nonatomic, assign) int   aimPart;        // 0=头 1=胸 2=腹 3=随机
@property (nonatomic, assign) float aimHeadChance;  // 爆头率 0..100（默认 70）
@property (nonatomic, assign) BOOL  aimLock;        // 追锁目标（默认开）
@property (nonatomic, assign) BOOL  aimMask;        // 掩体判断（看不见的不瞄）
@property (nonatomic, assign) BOOL  aimFireMode;    // 开火自瞄（Pawn+0x1540==4 / 后坐力）
@property (nonatomic, assign) BOOL  aimScopeMode;   // 开镜自瞄（weapon+0x438/0x780）
@property (nonatomic, assign) BOOL  aimSelNear;     // 最近距离（选人）
@property (nonatomic, assign) BOOL  aimSelHP;       // 最低血量（选人）
@property (nonatomic, assign) BOOL  aimAlwaysMode;  // 一直自瞄（默认开）
@property (nonatomic, assign) BOOL  fovCircle;      // FOV 圈
@property (nonatomic, assign) BOOL  showTouchPt;    // 显示触摸点
@property (nonatomic, assign) float touchSize;      // 触摸点大小 0.5..3（默认 1）
@property (nonatomic, assign) float aimDev;         // 偏差率 %（默认 0）
@property (nonatomic, assign) float aimRand;        // 变速幅度 %（默认 0）
@property (nonatomic, assign) float aimLeadMs;      // 预判提前量 ms（默认 0=关）
/// ★ v213.20：写视角自瞄（触摸通道不可用时的后备：每帧平滑写 PlayerController->ControlRotation）
/// 瞄准部位循环：胸 → 头 → 脚
- (void)cycleAimPart;
/// 选人方式循环：屏幕最近 → 世界最近 → 血最少（v184）
- (void)cycleAimSelect;
/// 触摸注入自检（在游戏窗口正中点一下，逐步打日志）
- (void)touchProbe;

/// 画面整体差 180°（左右颠倒/上下颠倒）时按这个翻过来
- (void)cycleRotation;
/// 方框宽高比：0.36 / 0.45 / 0.55 循环
- (void)cycleBoxWidth;
/// 把槽位全丢掉重建（窗口保留）
- (void)reloadViews;

// ── v206：绘制通道 ────────────────────────────────────────────────
/// 位图模式（默认 YES）：整屏在本进程画成一张图，SpringBoard 里只有一个全屏 UIView，
/// **每帧只发 3 条远程消息**。关掉就退回 v205 的"每帧改一堆视图几何"老画法
/// （那条路会在主线程读到撕裂的 CGRect → CALayer NaN → SpringBoard 注销）。
@property (nonatomic, assign) BOOL imgMode;

// ── v162：跟手 / 稳定性 ───────────────────────────────────────────
/// 视线检测开关（默认关）。它是唯一会"劫持游戏线程去跑游戏函数"的路径，
/// 掉帧、游戏卡死、甚至注销都可能由它引起 —— 需要变色再自己开。
- (void)toggleLos;
- (BOOL)losEnabled;

// ── v184：帧率（没有 10fps 这一档了）──────────────────────────────
/// 60 → 90 → 120 → 144 循环（默认 120：屏幕多少帧就跟多少帧）
- (void)cycleFps;

/// 框推送频率循环：30 → 24 → 18 → 12 Hz（不是"每帧推几个框"，是"每秒推几轮"）
- (void)cyclePushHz;

/// 逐帧体检：把相机、玩家坐标、投影结果全打出来（定位"跟不上"用）
- (void)dumpFrameDiag;

// ── v181：骨骼 / 瞄准快捷 ─────────────────────────────────────────
/// 骨骼点阵开关（默认开；直装版 MeshComp+0x1B0 / stride 0x30，19 根）
- (void)toggleBone;
- (BOOL)showBone;

/// 直接指定瞄准部位：0=胸 1=头 2=脚
- (void)setAimPartQuick:(int)part;

/// 自瞄增益（0.05~1.0，越大跟得越快）
- (void)setAimGainValue:(float)g;
- (float)aimGainValue;

/// 自瞄范围（20~300，120 是默认）
- (void)setAimFovValue:(float)f;
- (float)aimFovValue;

@end

NS_ASSUME_NONNULL_END
// ★ v11：游戏进程内合成触摸开关（默认关，开了会在游戏里建线程 → 被 ACE 打掉）
