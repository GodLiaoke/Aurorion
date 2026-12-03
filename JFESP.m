//
//  JFESP.m
//  视觉功能：方框 / 血条 / 护甲条 / 名字 / 距离
//
//  ── v149 ────────────────────────────────────────────────────────
//  v148 解决了"能画"（自己的窗口 + 主线程调用），但画出来是这样的：
//    · 框飘在天上         → 只投了一次 Pawn 位置（UE4 的 ActorLocation 在**胶囊中心**），
//                          再往上画 180cm = 整个人高了一半。
//    · 方框变成躺着的红条 → SpringBoard 自己的场景是竖的（402x874），我们在里面按横屏
//                          坐标画，整体被转了 90°。
//    · 样式很乱           → 血条是 box 的子视图、名字没有字号/居中、试画红条永远留在屏上。
//  这一版：
//    1. 头/脚各投影一次，框 = [头顶, 脚底]，宽 = 高 × 0.45；
//    2. 容器摆成"游戏那套横屏坐标"（bounds + center + transform），场景竖着就转 90°，
//       方向不对可以按「转向」翻 180°；
//    3. 样式重排：细边框 + 框顶血条/护甲条 + 框上名字（11pt 粗体居中）+ 框下距离（10pt）；
//    4. 试画红条用完就藏，不再一直挂在屏幕上；
//    5. 开关打开/关闭只在本地改标志，远程调用一律由 tick 发（RemoteCall 不是线程安全的）。
//

#import "JFESP.h"
#import "JFInternal.h"
#import "JFRemote.h"
#import "JFUI.h"
#import "JFTouch.h"
#import "JFCard.h"
#import "JFMem.h"
#import "JFImg.h"
#import "JFHost.h"
#import "JFWorld.h"
// Metal 已删除
#import "JFProj.h"       // ★ v218.0：jfBasis / jfW2S（纯 C，和主机端单测共用）

#include <pthread.h>
#include <time.h>
#include <math.h>
#include <malloc/malloc.h>   // ★ v238：purgeSoftCaches 归还 malloc zone 空闲页

// ★ v217.8：水印状态（截图就能定位卡在哪）
//   W=world 有没有  C=相机通不通  B=这一帧几个框  V=可见性来源(0无 1引擎视线 2探针 3最近渲染 4全可见)
static int g_wmWorld = 0, g_wmCam = 0, g_wmBox = 0, g_wmVis = 0, g_wmBone = 0;
// ★ v230.1：骨骼屏幕点按 pawn 缓存（读不到的那一帧沿用，解决"若隐若现"）
static uint64_t g_bcPawn[64];
// ★ v230.2：**缓存世界坐标，不缓存屏幕坐标**。
//   缓屏幕坐标 = 相机一转，骨骼还用旧屏幕位置 → 跟框对不上（用户实测）。
//   缓世界坐标 = 读不到骨骼时沿用旧的世界点，但**每帧用当前相机重新投影** → 又稳又同步。
static float    g_bcW[64][19][3];
static int      g_bcMode[64];     // ★ v231：和 g_bcW 同槽位的槽序（0=几何 1=名字）
// ★ v230.14：缓存加时间戳 —— 太旧的世界坐标不能用（否则骨骼比框"钝"）
static double   g_bcT[64];
static unsigned char g_bcB[64][19];

// ── CodeV 偏移 ─────────────────────────────────────────────────────
enum {
    kUWorld_GameInstance = 0x220,
    kUWorld_GameState    = 0x1C0,
    kGI_LocalPlayers     = 0x38,
    kPC_Pawn             = 0x2F8,
    kPC_CameraHost       = 0x360,
    kCamHost_POV         = 0x21F0,
    kPOV_Location        = 0x00,
    kPOV_Rotation        = 0x18,
    kPOV_FOV             = 0x24,
    kGS_ArrayData        = 0x2E0,
    kGS_ArrayNum         = 0x2E8,
    kPS_Pawn             = 0x4E8,
    kPS_Team             = 0x4C0,
    kPS_Agent            = 0x4CC,
    kPawn_RootComp       = 0x198,
    kComp_Location       = 0x134,
    kPawn_PlayerState    = 0x2E8,
    kPawn_ASC            = 0x6E8,
    kASC_AttrBasic       = 0x2110,   // 1.26=0x2110 / 1.25=0x20F8
    // ★ v219.4：这里是**条目偏移**（0xD8/0x170/0x1A0/0x218），
    //   当前值 = 条目 + 0x14 → 0xEC/0x184/0x1B4/0x22C。
    //   JFWorld.m 里那组常量存的是**当前值**，两处不是同一个口径，别混用。
    //   （本文件这几个常量目前没被使用，留着当对账参考。）
    kAttr_Health         = 0x0D8,
    kAttr_MaxHealth      = 0x170,
    kAttr_Shield         = 0x1A0,
    kAttr_MaxShield      = 0x218,
    kAttr_Cur            = 0x14,
};

// ── 串行化：按钮线程和 ESP 定时器线程都会碰 SpringBoard ──────────────
// RemoteCall 不是线程安全的，整段"建视图 / 改属性"必须串起来。
static pthread_mutex_t g_espLock;
static void jfEspLockMake(void) {
    pthread_mutexattr_t a;
    pthread_mutexattr_init(&a);
    pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&g_espLock, &a);
    pthread_mutexattr_destroy(&a);
}
static pthread_once_t g_espOnce = PTHREAD_ONCE_INIT;
static void jfEspLockInit(void) { pthread_once(&g_espOnce, jfEspLockMake); }
#define JF_ESP_LOCK()   (jfEspLockInit(), pthread_mutex_lock(&g_espLock))
#define JF_ESP_UNLOCK() pthread_mutex_unlock(&g_espLock)

#define kMaxPlayers 32   // ★ v213.32：读人上限（12 人局以前被 kMaxSlots=10 砍掉两人）
// ★ v214.3：10 → 16。宿主模式（v214 起默认）根本没有"每个槽一个视图"这回事 ——
//   画的是显示列表，槽位只是一组缓存（骨骼/方框/瞄准数据）。10 个槽在 12 人局里
//   疯狂互相踢掉：刚读到骨骼的人下一帧就被别人占了 → 表现就是"有的人完全画不到"。
static const int kMaxSlots = 24;   // ★ v228.81：10 → 24（12 人局 + 观战/备用槽）
static const int kMaxBuildPerTick = 1;   // v196：2 → 1（一个槽现在 ~30 个视图，别一次怼两个）

// 视线检测（照抄直装版 v22/v45）：AActor::LineOfSightTo（CodeV+0x71A1AE0）
//   this = 本地 PlayerController，x1 = 目标 Pawn，w2 = bAlternateChecks(1)
//   返回非 0 = 看得见；颜色：看得见 0xFF00FF00 绿 / 看不见 0xFF1C1CFF 红（不是队伍色！）
//
// ★ v214.5：**改回直装那套调用约定**（05_直装/源码基线_20261105/src/esp.mm HasLOS）。
//   v214.3 里我按 objdump 打出的"最近符号"把它判成 PhysX —— 那是误判：
//   objdump 打的是 `func+0x5d697f0`，也就是最近的前一个符号，隔着 93MB，跟这个地址无关。
//   直装源码里写得清清楚楚：
//       typedef int (*LosFn)(void *, uintptr_t);
//       LosFn f = (LosFn)(GetMainBase() + 0x71A1AE0);
//       ReadMem(pawn + 0x70, &actor, 8);      // actor 句柄
//       return f((void *)GetMainBase(), actor) != 0;
//   也就是 **x0 = 主镜像基址，x1 = 目标 actor**，返回非 0 = 看得见。
//   （直装是 dylib 在游戏进程里直接调；我们用 RemoteArbCall 在同一地址上调，语义一样。）
// ★ v228.1：**重新开启**（用户指出"直装是实现了的"）。
//
//   我把二进制里 0x71A1AE0 的前 16 字节直接读出来了：
//       ff 03 05 d1  eb 2b 0e 6d  e9 23 0f 6d  fc 6f 10 a9
//       ↑ pacibsp    ↑ stp x11,x10,[sp,#-0x110]!        ← 标准函数入口，指纹完全对上
//   所以地址是对的、函数是存在的。调用约定照直装 esp.mm 的 HasLOS：
//       typedef int (*LosFn)(void *, uintptr_t);
//       f((void*)mainBase, actor)  ≠ 0  → 看得见
//   跨进程我们用 RemoteArbCall 在同一地址上调（和触摸那条路一样）。
//   安全网：① 调之前先验 8 字节指纹，不符**绝不调**；② 连续 40 次全"看不见"→ 自动关；
//          ③ 每槽 0.2 秒最多判一次。
// ★ v228.1：**先关回 0**（用户指出：跨进程/内核这条路调不了游戏函数，要找纯内存判据）。
//   纯内存可见性正在查（bRecentlyRendered / bHiddenInGame / LastRenderTime），
//   vis-fields 子代理在 IDA 里挖准确字节偏移，拿到就换成读内存，不调任何游戏函数。
static const uint64_t kLoSFuncOff = 0;
static const uint64_t kLoS_ActorOff = 0x70;   // pawn+0x70 = actor 句柄（直装同款）

typedef struct {
    CFAbsoluteTime t;    // 上次检测时间
    int   v;             // 0/1
    int   known;
    uint64_t pawn;       // ★ v207：这个缓存属于哪个 Pawn（换人就要重判）
} JFLoS;

static JFLoS g_los[kMaxPlayers];   // ★ v213.32：以前按 kMaxSlots(10) 开，人一多就越界写
static int  g_losGood = 0;      // 判"看得见"的次数
static int  g_losBad  = 0;      // 判"看不见"的次数
static int  g_losOff  = 0;      // 连续全看不见 → 关掉（别让人整局没颜色）

// 角色高度（世界单位 = cm）
static const float kCharHeight = 180.0f;
static const float kCharHalf   = 90.0f;    // UE4 角色 ActorLocation 在胶囊中心

// ★ v254：手持武器名（1.26 实测表，ID 10101..10901；下标是 jfWeaponNameIdx 的 0..19）
static const char *kWeaponNames[21] = {
    "标配手枪","短炮手枪","狂怒手枪","鬼魅手枪","正义手枪","追猎手枪",
    "蜂刺冲锋枪","骇灵冲锋枪","雄鹿霰弹枪","判官霰弹枪",
    "獠犬步枪","戍卫步枪","幻影步枪","狂徒步枪",
    "飞将狙击枪","冥驹狙击枪","莽侠狙击枪",
    "战神机枪","奥丁机枪","迷你小刀",
    "悍狼",                    // ★ 10405（用户实测确认）
};
static int jfWeaponNameIdx(int wid);
static const char *jfWeaponTypeName(int wid) {
    if (wid >= 10100 && wid < 10200) return "手枪";
    if (wid >= 10200 && wid < 10300) return "冲锋枪";
    if (wid >= 10300 && wid < 10400) return "霰弹枪";
    if (wid >= 10400 && wid < 10500) return "步枪";
    if (wid >= 10500 && wid < 10600) return "狙击枪";
    if (wid >= 10600 && wid < 10700) return "机枪";
    if (wid >= 10900 && wid < 11000) return "近战";
    return "武器";
}
typedef struct { int id; const char *name; } jfHeroEnt;
static const jfHeroEnt kJFHeroTable[] = {
    {3001001,"捷风"},{3002003,"贤者"},{3003001,"不死鸟"},{3004001,"芮娜"},{3005001,"猎枭"},
    {3006001,"蝰蛇"},{3007001,"雷兹"},{3008003,"零"},{3009003,"铁臂"},{3010003,"斯凯"},
    {3011001,"奇乐"},{3012001,"炼狱"},{3013001,"幽影"},{3014001,"夜露"},{3015001,"星礈"},
    {3016001,"K/O"},{3017001,"尚勃勒"},{3018001,"霓虹"},{3019001,"黑梦"},{3020001,"盖可"},
    {3021001,"海神"},{3022001,"钢锁"},{3023001,"壹决"},{3024001,"暮蝶"},{3025001,"维斯"},
    {3026001,"钛狐"},{3027001,"幻棱"},{3028001,"禁灭"},{3029001,"迷核"},
};
static void jfHeroName(int agentId, char *out, int cap) {
    if (!out || cap <= 0) return;
    out[0] = 0;
    if (agentId <= 0) return;
    int n = (int)(sizeof(kJFHeroTable) / sizeof(kJFHeroTable[0]));
    for (int i = 0; i < n; i++)
        if (kJFHeroTable[i].id == agentId) { snprintf(out, cap, "%s", kJFHeroTable[i].name); return; }
    snprintf(out, cap, "英雄#%d", agentId);
}

static void jfWeaponLabel(int wid, char *out, int cap) {
    if (!out || cap <= 0) return;
    out[0] = 0;
    // ★ v262：**只显示中文名，居中；后面的（类型）[ID] 不再显示**（用户指定）。
    //   没收录的 ID 仍显示 ID xxxx（不然什么都看不到，没法验证新枪）。
    int wi = jfWeaponNameIdx(wid);
    if (wi >= 0) snprintf(out, cap, "%s", kWeaponNames[wi]);
    else if (wid > 0) snprintf(out, cap, "ID %d", wid);
    else snprintf(out, cap, "无");
}

typedef struct {
    uint64_t box;        // ★ 注意：这个在样式2 里是"卡片容器"，不是身体方框
    // ★ v205：**真正的身体方框**（对照 esp.mm drawBox：3px 黑底 + 1.2px 彩线）
    //   以前把方框和卡片共用 s->box —— 一开卡片，方框就变成"卡片那块 190×29"，
    //   于是"没有框，只有头顶一个标签"。现在两个视图各管各的。
    uint64_t outlineSh;  // 3px 深色垫底
    uint64_t outline;    // 1.2px 彩线（看得见绿 / 看不见红）
    JFFrameInv outlineFrame, outlineShFrame;
    int      outlineShown;
    uint64_t teamBar;    // v180：样式二卡片的队伍色块（50×29）
    uint64_t edgeTop;    // 上描边 190×1
    uint64_t edgeDiv;    // 分栏线 1×29
    uint64_t hbBg;       // 血条底 190×7
    uint64_t idxLab;     // 序号标签
    uint64_t hp;
    uint64_t ar;
    uint64_t name;
    uint64_t dist;
    uint64_t layer;
    JFFrameInv boxFrame;
    JFFrameInv hpFrame;
    int      shown;
    int      lastTeam;
    float    lastHp;
    float    lastSh;
    int      lastNameLen;
    int      lastDistM;
    CGRect   lastFrame;
    int      arHidden, nameHidden, distHidden;
    int      hpTries;
    float    lastBoxW;
    float    scrX, scrY;   // 这一帧的屏幕位置（自瞄选目标用）
    int      visible;
    int      lastVis;      // v180：上一帧可见性（-1 未知）
    int      lastIdx;      // 上一帧序号
    uint64_t boneDots[19]; // v181：19 个骨骼点（直装版 0x1B0 / stride 0x30）
    JFFrameInv dotFrame[19];   // v184：骨骼点走 setFrame 快路（以前每点每帧 6 条消息）

    // ── v184：射线 / 预警 ──────────────────────────────────────────
    uint64_t    line;        // 射线（2×2 的小方块，靠 affineTransform 拉成斜线）
    JFAffineInv lineInv;
    int         lineShown;
    float       lineLastA, lineLastL;   // 上一帧的角度/长度（死区用）

    uint64_t    warn;        // 屏外预警三角（UILabel "▶"，转个角度指出去）
    JFAffineInv warnInv;
    int         warnShown;
    int         warnLastVis; // 三角颜色（绿/红/橙）
    int         warnLastM;   // 距离文字

    uint64_t    weapon;      // v184：手持武器名（卡片上方一行小字）
    int         lastWeapon;
    float       distM;       // v184：世界距离（米），"最近距离"选人用
    float       hp01;        // v184：血量比例，"最低血量"选人用

    uint64_t    warnLab;     // 预警距离文字（不跟着三角转，免得倒着）
    JFFrameInv  warnLabFrame;
    int         warnLabShown;

    // ── v185：三套绘制样式（照直装版 esp.mm HealthStyle 0/1/2）──────────
    uint64_t    bar, fill, tipL, tipR;   // 样式1：六边形箭头血条（底/填充/两个箭尖）
    JFFrameInv  barFrame, fillFrame;
    JFAffineInv tipLInv, tipRInv;
    uint64_t    ring;                    // 样式3：血环容器
    uint64_t    ringLayer;               // 容器里的 CAShapeLayer（弧线）
    JFFrameInv  ringFrame;
    float       lastRingHp;
    uint64_t    arLayer;                 // ★ v60：血环里的橙色护甲内弧
    float       lastRingArmor;
    uint64_t    nameA, distA;            // 样式1/3 用的名字/距离（绝对坐标）
    JFFrameInv  nameAFrame, distAFrame;
    int         lastNameALen, lastDistAM;
    int         nameAShown, distAShown;
    int         styleShown;              // 当前露出来的是哪一套（-1 都没露）

    // ── v186：自瞄（头/胸/腹 三个屏幕点 + 速度预判）──────────────────
    float       aimY[3];                 // 0=头 1=胸 2=腹（屏幕 y）
    float       lastW[3];                // 上一帧世界坐标
    float       vel[3];                  // 平滑后的速度（cm/s，预判用）
    CFAbsoluteTime lastWT;
    uint64_t    pawn;                    // 这槽是哪个 Pawn（追锁要用）
} JFSlot;

// ── 颜色（只造一次；每个 UIColor 都要好几次远程往返）────────────────
typedef struct {
    uint64_t clear, red, green, white, black, orange;
    uint64_t cgClear, cgRed, cgGreen, cgWhite, cgBlack;   // ★ v205：方框垫底要用
    uint64_t hpGreen, hpYellow, hpRed, armor;
    uint64_t cgHpGreen, cgHpYellow, cgHpRed, cgArmor;
} JFColors;

static JFColors g_col;
static int g_colPid = 0;

static uint64_t g_fontName = 0;   // 名字：11pt 粗体
static BOOL     g_greenArrow = NO;  // ★ v58：样式1 箭头用绿色（直装 gArrowGreen）
static uint64_t g_fontDist = 0;   // 距离：10pt
static int      g_fontPid  = 0;

static uint64_t g_trialView = 0;  // 试画红条（用完要藏，不能一直挂屏幕上）
static int      g_trialPid  = 0;

static uint64_t jfColorRetain(RemoteCall *rc, const char *sel) { return jfUIColorRetained(rc, sel); }

// 真彩色：+colorWithRed:green:blue:alpha: 四个 CGFloat → NSInvocation 轻松传
static uint64_t jfColor4(RemoteCall *rc, double r, double g, double b, double a) {
    uint64_t cls = jfUICls(rc, "UIColor");
    uint64_t sel = jfUISel(rc, "colorWithRed:green:blue:alpha:");
    if (!cls || !sel) return 0;
    JFUIArg args[4] = {
        jfUIArg(&r, sizeof(r)), jfUIArg(&g, sizeof(g)),
        jfUIArg(&b, sizeof(b)), jfUIArg(&a, sizeof(a))
    };
    uint64_t out = 0;
    if (!jfUIInvoke(rc, cls, sel, args, 4, &out, sizeof(out))) return 0;
    if (out) jfUIRetain(rc, out);
    return out;
}

// 类工厂 + retain（UIFont 那种带 CGFloat 参数的，走 NSInvocation 完全没问题）
static uint64_t jfClassFactory(RemoteCall *rc, uint64_t cls, const char *sel,
                               void *arg, size_t argSz) {
    if (!rc || !cls || !sel) return 0;
    uint64_t s = jfUISel(rc, sel);
    if (!s) return 0;
    uint64_t out = 0;
    JFUIArg a = jfUIArg(arg, argSz);
    if (!jfUIInvoke(rc, cls, s, arg ? &a : NULL, arg ? 1 : 0, &out, sizeof(out))) return 0;
    if (out) jfUIRetain(rc, out);
    return out;
}

static BOOL jfFontsReady(RemoteCall *rc) {
    if (g_fontPid == (int)rc.pid && g_fontName && g_fontDist) return YES;
    g_fontPid = 0; g_fontName = 0; g_fontDist = 0;
    uint64_t fCls = jfUICls(rc, "UIFont");
    if (!fCls) return NO;
    double sName = 18.0, sDist = 18.0;
    g_fontName = jfClassFactory(rc, fCls, "boldSystemFontOfSize:", &sName, sizeof(sName));
    g_fontDist = jfClassFactory(rc, fCls, "boldSystemFontOfSize:", &sDist, sizeof(sDist));
    if (!g_fontName || !g_fontDist) return NO;
    g_fontPid = (int)rc.pid;
    return YES;
}

static BOOL jfColorsReady(RemoteCall *rc) {
    if (g_colPid == (int)rc.pid && g_col.red && g_col.clear && g_col.cgRed) return YES;
    memset(&g_col, 0, sizeof(g_col));
    g_colPid = 0;

    // ★ v159：退回"系统预置色"（零参数类方法，v148/v149 实测能用的那条路）。
    //   v153 我换成了 +colorWithRed:green:blue:alpha:（4 个 double 走 NSInvocation），
    //   而你现在"一开 ESP 就注销、日志里连 [HUD 01] 都没到" —— 说明死在
    //   HUD 之前的**建色/建字体**这一步。先把这条路退回去，保证能画。
    //   要精确色值以后再用"读回对象内存改 RGBA"的方式做（不走参数）。
    g_col.clear    = jfColorRetain(rc, "clearColor");
    g_col.red      = jfColorRetain(rc, "redColor");
    g_col.green    = jfColorRetain(rc, "greenColor");
    g_col.white    = jfColorRetain(rc, "whiteColor");
    g_col.black    = jfColorRetain(rc, "blackColor");
    g_col.orange   = jfColorRetain(rc, "orangeColor");
    g_col.hpGreen  = g_col.green;
    g_col.hpYellow = jfColorRetain(rc, "yellowColor");
    g_col.hpRed    = g_col.red;
    g_col.armor    = jfColorRetain(rc, "orangeColor");   // ★ v60：护甲 = 橙色

    g_col.cgClear    = jfUIColorCGColor(rc, g_col.clear);
    g_col.cgRed      = jfUIColorCGColor(rc, g_col.red);
    g_col.cgGreen    = jfUIColorCGColor(rc, g_col.green);
    g_col.cgWhite    = jfUIColorCGColor(rc, g_col.white);
    g_col.cgHpGreen  = jfUIColorCGColor(rc, g_col.hpGreen);
    g_col.cgHpYellow = jfUIColorCGColor(rc, g_col.hpYellow);
    g_col.cgHpRed    = jfUIColorCGColor(rc, g_col.hpRed);
    g_col.cgArmor    = jfUIColorCGColor(rc, g_col.armor);
    g_col.cgBlack    = jfUIColorCGColor(rc, g_col.black);   // ★ v205

    if (!g_col.clear || !g_col.red || !g_col.cgRed) return NO;
    g_colPid = (int)rc.pid;
    return YES;
}

@implementation JFESP {
    BOOL _running;
    double _fps;
    dispatch_source_t _timer;
    dispatch_queue_t _q;
    JFSlot _slots[kMaxSlots];
    JFUIHUD _hud;
    float _tanV;
    float _tanH;          // ★ v162：水平半角正切（横轴用这个）
    int _slotCount;
    int    _style;        // v185：绘制样式 0=箭头 1=卡片 2=血环
    BOOL _showBox;        // v184 getter/setter 自己写了 → ivar 必须自己声明
    BOOL _showBone;       // v181：骨骼开关
    BOOL _showArmor;      // getter/setter 都是自己写的 → 这些 ivar 必须自己声明
    BOOL _showName;
    BOOL _showDist;
    // ── v184：射线 / 预警 / 过录屏 ────────────────────────────────
    BOOL   _showWeapon;
    BOOL   _showHero;
    BOOL   _showAimHint;   // ★ v272：准星提示
    BOOL   _showCover;     // ★ v273：掩体判断（实验）
    BOOL   _showGuide;     // ★ v274：辅助线（实验）
    BOOL   _showAimLine;
    uint64_t _aimLine;       // 瞄准线视图（一条，全屏共用）
    JFAffineInv _aimLineInv;
    int      _aimLineShown;
    float    _aimTX, _aimTY; // 锁定的目标屏幕坐标
    BOOL     _aimHasTgt;
    BOOL     _aimTgtVis;      // ★ v213.29：当前目标是否可见（瞄准线绿/红）
    int      _aimSel;        // 0=屏幕最近 1=世界最近 2=血最少
    // ── v186：全套自瞄参数（直装版 gAim*）────────────────────────────
    float    _aimSmooth;       // 平滑（越大越慢越稳）
    float    _aimHeadChance;   // 爆头率 %
    BOOL     _aimLock;         // 追锁（属性 aimLock 的 ivar 必须是这个名字）
    BOOL     _aimMask;         // 掩体判断
    BOOL     _aimFireMode;     // 开火自瞄
    BOOL     _aimScopeMode;    // 开镜自瞄
    BOOL     _aimSelNear;      // 最近距离
    BOOL     _aimSelHP;        // 最低血量
    uint64_t _localPawn;       // 本地 Pawn（读开火/开镜状态用）
    int      _fireByte;        // 诊断：Pawn+0x1540 的原始值
    BOOL     _aimAlwaysMode;   // 一直自瞄
    BOOL     _fovCircle;       // FOV 圈
    BOOL     _showTouchPt;     // 显示触摸点
    float    _touchSize;       // 触摸点大小
    float    _aimDev;          // 偏差率 %
    float    _aimRand;         // 变速幅度 %
    float    _aimLeadMs;       // 预判 ms
    uint64_t _lockPawn;        // 追锁的 Pawn
    int      _lockMiss;        // 丢帧计数（连续 6 帧才断锁）
    float    _aimCX, _aimCY;   // 锁定的屏幕点（瞄准线用）
    double   _fireT;           // 最近一次"检测到开火"的时间
    float    _prevPitch;       // 上一帧相机 pitch（后坐力检测）
    BOOL     _prevPitchOK;
    double   _aimPhase;        // 变速幅度用的相位
    float    _aimDevOver;      // 偏差率的一次性过冲
    uint64_t _devPawn;         // 偏差率作用于哪个目标
    uint32_t _crOff;           // ★ v213.20：PlayerController->ControlRotation 的自标定偏移（写视角自瞄）
    uint64_t _crPc;            // ★ v213.24：标定时的 PC，换了就重标
    // ★ v213.32：多候选验正（每个候选先备份原值，失败写回）
    uint32_t _crScanOff;       // 分帧扫描游标
    int      _crScanPhase;     // 0=扫 PC 1=扫 Pawn
    float    _crSave[3];       // 候选字段的原值（验正失败必须还原）
    float    _crRoll;          // 原 roll（写回时保留）
    int      _crSwap, _crSign; // 分量顺序 / 符号
    BOOL     _crTried;
    // ★ v213.33：触摸自瞄（外部 HID 注入；不写游戏内存）
    BOOL     _aimTouch;        // 触摸自瞄开关（默认开）
    double   _tAimHz;          // 触摸事件频率（默认 30，流模式每次 3 次跨进程调用）
    int      _tStage;          // 0=没按 1=标定X 2=标定Y 3=收尾 4=正常 5=保留
    int      _tAnchor;          // ★ v213.35：落点轮换（中心/右/下）——落点落在摇杆区就换一个
    int      _tFails;           // ★ v213.47：触摸注入连败计数（超过就关，别拖住绘制）
    int      _diag;            // ★ v213.48：0 正常 1 停绘制 2 停读内存 3 全停
    // ★ v213.38：陀螺仪自瞄（系统 HID 层喂样本）
    int      _aimSrc;          // 0=触摸流 1=陀螺仪
    int      _gStage;          // 0=标定Y 1=标定X 2=就绪 3=死
    int      _gFrames;
    double   _gT0, _gLastT;
    float    _gYaw0, _gPitch0;
    float    _gScaleY, _gScaleP;
    float    _gSignY, _gSignP;
    CFAbsoluteTime _lastTickT;   // ★ v213.40：绘制心跳（看门狗用）
    // ★ v213.41：开火/开镜
    CFAbsoluteTime _lastAimMoveT;   // 我们上次自己转视角的时间（防后坐力误判）
    uint32_t _scopeOff[8];
    int      _scopeN;
    BOOL     _tDown;
    float    _tBestM[4];       // ★ v214.2：历史上信号最强的那次标定矩阵
    float    _tBestDet;        // 那个矩阵的行列式（信号强度）
    int      _tDebugNo;
    BOOL     _tMatOk;
    float    _tM[4];           // M = [[a,b],[c,d]]：(dYaw,dPitch) = M·(dx,dy)
    float    _tPx, _tPy;       // 注入手指现在停在哪（显示坐标）
    float    _tCalYaw, _tCalPitch;
    int      _tFrames;
    // ★ v214.3：标定重写用的状态
    int      _tSub;            // 本次拖动已经发了几小步
    int      _tStable;         // 相机连续多少帧没动了
    float    _tLastYaw, _tLastPitch;
    float    _tDragX, _tDragY; // 这一轮要拖到的点（相对锚点）
    double   _tNoMatT;         // 上一次标定失败的时间（隔一会儿再试，不再永久关掉）
    double   _tDownT;          // 这根注入手指按下去的绝对时间（按住太久要抬一次）
    int      _tAnchorOk;       // ★ v214.3：标定成功用的那个落点（之后微步回按也用它）
    // ★ v228.71：**直装控制律用的状态**（横屏窗口点 + 收敛自检）
    float    _tLx, _tLy;       // 注入手指现在停在哪（**横屏窗口点**，不是竖屏）
    int      _tMoved;          // 这一次按住已经注入过几步
    float    _tErr0;           // 按下那一刻的"目标离中心"像素误差（收敛判据基准）
    int      _tBadV;           // 连续多少次"注入后误差没变小"（用来翻 90° 旋转方向）
    double   _tLastT;
    float    _tgtWorld[3];     // ★ v224.4：目标世界坐标（写视角算角度差用）
    BOOL     _tgtWorldOk;
    uint64_t _vwAddr;          // ViewRotation 地址（IDA: *(*(owner+0x138)+0x440)+0x644）
    int      _vwConfirm;       // 连续命中帧计数（接管确认）
    double   _vwHoldUntil;     // 命中后 0.25 秒保持（和平 0x1004ee5d4）
    int      _vwWatchRun;
    int      _vwFail;
    BOOL     _vwKilled;        // 该字段也无效 → 永久停用          // 连续写失败计数（超阈值重新试字段）      // 连续有效帧（和平 60 帧看门狗 0x1004ee57c）
    double   _vwLastT;         // 上次写的时间（算 dt）
    float    _aimSpeedDeg;     // 水平/垂直速度（deg/s，和平 30..720）
    int      _aimConfirmFrames;// 接管确认帧数（和平 clamp 1..6）          // ★ v22：写视角的字段地址（自标定）
    uint64_t _vwPC;
    BOOL     _vwOk;
    float    _crVYaw, _crVPitch;
    int      _crVFrames;
    uint64_t _fovView, _fovLayer;
    uint64_t _tpView, _tpLayer;
    float    _fovR;            // FOV 圈的半径（变了才重建路径）
    float    _tpR;             // 触摸点圆环半径
    int      _fovShown, _tpShown;
    BOOL   _showLine;
    BOOL   _showWarn;
    float  _warnRange;
    float  _warnScale;
    float  _drawScale;
    BOOL   _antiRec;
    int    _antiFail;      // 过录屏建不起来的次数（3 次就放弃，别每帧重试）
    BOOL _hudFailed;
    BOOL _hudHidden;
    int  _rr;             // 旧版轮转游标（v162 起只在统计里用，不再限流）
    int  _budget;         // 旧版每帧推几个框（v162 起固定 kMaxSlots，不再限流）
    CFAbsoluteTime _rateT;
    unsigned long long _rateCalls;

    // ── v162：帧推送不再"轮着来" ─────────────────────────────────
    //   旧版每帧只推 _budget=2 个框、10 个框轮一圈要 5 帧 —— 这就是"完全跟不上"的直接原因。
    //   现在所有可见框每帧都能推，只按实测消息率给总体推送频率设一个上限（30/24/18/12 Hz），
    //   而且 setFrame 走异步（不等 SpringBoard 主线程），主线程再忙也卡不住我们。
    double _pushHz;          // 当前推送频率
    BOOL   _pushHzManual;    // 「推送率」按钮手动锁定了频率
    int    _visibleBoxes;    // 上一帧真正在推的框数（自适应频率用）
    int    _visibleLines;    // ★ v184：上一帧在推的射线数（也要算进消息预算）
    double _measuredMsgRate; // 实测消息条/秒
    CFAbsoluteTime _lastPushT;
    CFAbsoluteTime _tickT0;  // 本帧起点（算耗时）
    double _readMs;          // 读相机+玩家花的时间
    double _pushMs;          // 推帧花的时间
    int    _frames;          // 这 2 秒里跑了几帧
    int    _pushes;          // 这 2 秒里推了几次 setFrame
    int    _pushSkip;        // 这 2 秒里因为死区/限流跳过的次数
    int    _camFail;         // 这 2 秒里相机读失败次数
    int    _zeroBoxStats;    // 连续几次统计都是 0 个框（用来触发提示）
    BOOL _drawBroken;
    int  _badTicks;
    int  _slotFails;
    // ── v197：注销熔断（这是"连续注销"的直接来源）─────────────────────
    //   v195 日志：建 HUD → SpringBoard 换进程（34→1457）→ 它又建了一遍 → 又崩。
    //   规则：只要"我们已经在 SB 里挂了视图"的那一任 SB 死了，就判定是这套 HUD 带崩的，
    //   当场停手（_drawBroken），不再自动重建；用户点「重载视图」才允许再来一次（_rearm）。
    int  _sbRespawns;
    BOOL _holdByRespawn;
    BOOL _rearm;

    float _widthRatio;    // 框宽 = 框高 × 这个（0.36 / 0.45 / 0.55）

    // ── v206：位图模式（默认开）───────────────────────────────────
    //   整屏画面在本进程画成一张图，SB 里只有一个全屏 UIView。
    //   每帧只发 3 条远程消息（wr + setArg + perform 同步），
    //   不再"每个玩家一堆 view 每帧改几何"——那是注销和低帧的唯一根源。
    JFImg   _img;
    BOOL    _imgMode;        // 用户开关（默认 YES）
    BOOL    _imgDead;        // 通道彻底起不来 / 连续失败 → 这个 SB 里不再重试
    double  _imgFailT;       // 上次失败时间（3 秒内不重试）
    double  _imgShowT;       // 上一帧渲染+上传+提交的总耗时（自适应降倍率用）
    int     _imgSlow;        // 连续多少帧超预算
    int     _imgMiss;        // 连续多少帧没执行完 present
    float   _imgScale;       // 实际倍率
    CGPoint _boneScr[kMaxSlots][19];   // 骨骼点的屏幕坐标（位图里直接画点/连线）
    int     _boneCnt[kMaxSlots];
    int     _boneSlot;       // 骨骼每 8 帧刷一次
    CFTimeInterval _imgStatT;
    unsigned long long _imgStatMsgs;
    int      _imgStatFrames;
    int      _imgStatBoxes;

    // ── ★ v213.1：本进程宿主（照 和平逆向/recon/Host_Recon.m）────────────
    //   v213 原来默认画在 SpringBoard（_imgMode=NO）→ 全屏窗吃触摸 + 每帧远程消息注销；
    //   位图模式又要 rcCodeV（v213 里 ensureCodeVRC 没人调，rcCodeV 恒 0）。
    //   这里第三条路：窗口在本进程，只把 CAContext 注册给 SB，帧内 0 条跨进程消息。
    BOOL     _hostOn;        // 默认开
    BOOL     _hostPrepared;
    BOOL     _hostRegRemote;
    BOOL     _ballRegRemote;
    BOOL     _menuRegRemote;
    int      _hostFail;
    double   _hostStatT;
    int      _hostFrames;
    CFAbsoluteTime _hostTestUntil;
    // ── v207：照 esp.mm 的画法（骨骼世界坐标缓存 / 方框平滑 / 可见性抗闪烁 / 节流）──
    float    _bw[kMaxSlots][19][3];     // 每根骨的世界坐标（每 8 帧读一次）
    BOOL     _bwOK[kMaxSlots][19];
    int      _bwTick;
    CGRect   _boxLast[kMaxSlots];       // 方框平滑（esp.mm 的 JFBoxCache）
    int      _boxLife[kMaxSlots];
    uint64_t _boxPawn[kMaxSlots];
    double   _visUntil[kMaxSlots];      // 看得见后 0.35s 内仍算可见（抗闪烁）
    // ★ v228.25：**每槽"上次真的读到骨骼"的时间** —— 可见性判据（骨骼在更新 = 正在渲染 = 可见）
    double   _boneFreshT[kMaxSlots];
    double   _imgLastT;
    double   _imgHz;                    // 位图提交频率上限（默认 60）
    // ★ v212：最后一次投成功的头/脚屏幕坐标（esp.mm 的 e.lastS / lastSok 同款）。
    //   这一帧投不出来就用上一帧的 —— 闪框/若隐若现的直接原因就是"一投失败整个人消失"。
    float    _lastHX[kMaxSlots], _lastHY[kMaxSlots];
    float    _lastFX[kMaxSlots], _lastFY[kMaxSlots];
    int      _lastLife[kMaxSlots];
    // ── v208：覆盖层搬进**游戏进程**（SB 的全屏窗口会吃掉整个系统的触摸）──
    uint64_t _gameWin;                  // 游戏进程里的 UIWindow
    uint64_t _gameRoot;                 // 挂载点（window.rootViewController.view，没有就用 window）
    int      _gamePid;
    CGFloat  _gameW, _gameH;            // 画布（= 游戏窗口 bounds，横屏 874x402）

    // ── 视线 ─────────────────────────────────────────────────────
    RemoteCall *_losRC;     // CodeV 的 RemoteCall（nullptr = 不检测，全按可见）
    uint64_t    _losPC;     // 本地 PlayerController
    CFAbsoluteTime _losPCT;
    BOOL        _losEnable; // ★ v162：默认关。这是唯一会"劫持游戏线程去跑游戏函数"的东西，
                            //   交接 v157 自己写着「调用游戏函数会把游戏搞死」，所以默认不碰。
    double      _losHz;     // 每个框多久查一次可见性
    int         _losSrc;    // ★ v213.32：0=还没判 1=引擎视线函数 2=上屏时间探针
    double      _readHz;    // ★ v213.32：读人频率（以前每帧全读，120Hz 下每秒上万次内核读 → 游戏掉到 70 帧）
    BOOL        _needResync;   // ★ v213.35：回前台/换进程后要整段重来一次
    BOOL        _hostCleared;  // ★ v213.35：停画时清过一次屏（否则最后一帧冻住）
    int         _regTries;     // ★ v213.37：宿主注册重试次数（照 Core-SET 的 registration-pending-retry）
    double      _regLastT;
    unsigned    _lastDrawN;    // ★ v213.37：渲染看门狗（照 com.darksword.esp.render-watchdog）
    unsigned    _lastPostN;    // ★ v214.0：已提交帧数（看门狗只看"投了没画"）
    double      _drawMoveT;

    // ── 触摸自瞄 ──────────────────────────────────────────────────
    BOOL     _aim;          // 开关
    int      _aimPart;      // 0=胸 1=头 2=脚
    float    _aimGain;      // 每帧把差值吃掉多少（0.35 ≈ 3~4 帧对上）
    float    _aimFov;       // v183：自瞄范围（屏幕半径的比例，120 = 原来的 0.30H）
    BOOL     _touchDown;    // 当前是不是按着
    CGPoint  _touchPt;      // 手指现在停在哪
    CFAbsoluteTime _lastAimAt;
    CFAbsoluteTime _statT;
    CFAbsoluteTime _lastRefresh;
    CFAbsoluteTime _lastPidCheck;
    unsigned long long _statMsgs;
}

+ (instancetype)shared {
    static JFESP *s; static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [JFESP new];
        // ★ v214.3：Metal 通了以后每帧只是拼几百个三角形 + 1 个 draw call，
        //   CPU 侧不再是「整张屏幕位图上传」→ 45 帧这道省钱闸可以放开。
        //   GPU 起不来（退回 CoreGraphics）才留 45。
        s->_fps = 60.0;              // ★ v55：默认 60（用户要求）
        s->_enabled = YES;       // 内部总闸（界面没有这个开关）
        // ★ v187：默认功能全关 —— 只有「一键开整 → 挂游戏 → 找到世界」成功之后，
        //   用户自己打开的开关才开始生效；起爆前点开的开关只是记着，不产生任何动作。
        s->_showBox = NO;
        s->_showHp = NO;
        s->_showArmor = NO;
        s->_showName = NO;
        s->_showDist = NO;
        s->_style = 1;         // ★ v55：内部 1 = 卡片样式（界面上叫「样式2」），默认卡片
        s->_showWeapon = NO;
        s->_showHero   = NO;   // ★ v266：默认全关
        s->_showAimHint = NO;
        s->_showCover = NO;
        s->_showGuide = NO;
        s->_showAimLine = NO;
        s->_aimSel = 0;
        s->_showLine = NO;
        s->_showWarn = NO;
        s->_warnRange = 999999.0f;   // 默认全图预警
        s->_warnScale = 1.0f;
        s->_drawScale = 0.6f;        // ★ 默认最小（滑条下限 0.6）
        s->_antiRec = NO;      // v187：默认全关
        // ★ v228.42：150 → **300m**（用户："远距离绘制，超过一定距离就消失了"）
        //   直装 esp.mm 的 gMaxDistance 是 200，但那是"进程内、每帧读 19 根骨"的预算。
        //   我们是 30Hz 读一次，放宽到 300m 没有额外代价（远的只画框不画骨骼）。
        s->_maxDist = 999999.0f;     // 默认全图绘制
        s->_widthRatio = 0.45f;
        s->_budget = kMaxSlots;    // v162：不再限流（旧的 2 是"跟不上"的直接原因）
        s->_pushHz = 30.0;
        s->_losEnable = NO;    // v187：默认全关
        s->_losHz = 0.4;
        s->_showBone = NO;
        // ★ v213.3：宿主（本进程 + SB 注册）。位图那条会往游戏里建 RemoteCall → 游戏被杀，
        //   彻底停用（imgTick 里不再 ensureCodeVRC）。
        s->_hostOn  = YES;
        s->_imgMode = NO;
        s->_imgHz = 60.0;        // ★ v207：位图提交 60Hz（120Hz 的纹理churn太猛，见交接）
        s->_losEnable = NO;      // ★ v268：默认全关（用户要求）
        s->_losSrc = 0;
        // ★ v228.46：30 → **24Hz**。用户账号进了「观察期」——
        //   内核读频率（每秒多少次跨进程页表翻译）是最容易被统计的特征之一，
        //   24Hz 对绘制几乎无感（骨骼本来就 4 帧一读），但读次数直接降 20%。
        s->_readHz = 60.0;   // ★ v43：默认就按 60Hz 读，别让框滞后
        s->_imgScale = 1.5f;     // ★ v206：1.5 倍图（3x 屏上再放大 2 倍，够清楚，页数只有 2x 的 56%）
        // ★ v214.6：**默认走陀螺仪**（用户指定）。触摸流那条是直装 dylib 在游戏进程内
        //   用 _enqueueHIDEvent: 走的，我们从外部注入不走那条；和平/Core-SET 那套
        //   "HID 喂 gyro 样本 → 游戏自己转视角" 才是外部注入能用的路。
        //   ★ 陀螺仪整条已删除（用户要求：只保留最稳的一条路，不再派发系统级传感器事件）。
        //   历史记录留档：陀螺仪布桩最多 3 次可重试（g_gyroTry >= 3 就放弃）；
        //   而且 CodeV 不读 IOHID 陀螺仪，所以那条本来也无效。
        s->_aimSrc = 0;   // ★ v216.1 SAFE：回到 v214.2 的默认（触摸流）；陀螺仪在菜单里切
        s->_aimPart = 0;          // 0=头
        s->_aimGain = 0.35f;      // 兼容旧接口：gain = 1/smooth
        // ★ v228.43：**自瞄 FOV 默认 120 → 300**（用户："自瞄还是没效果"）。
        //   `jfFovRingRadius(H=402, 120)` = 402*0.30 = **120px** —— 在 874x402 的画布上
        //   只覆盖中心一小块，敌人稍微偏一点就出圈（日志 45：`画出来 4 个 · 圈内 0 个`）。
        //   300 对应 `H*0.75` ≈ 300px，覆盖大半屏，仍然不会去瞄屏幕最边缘的人。
        s->_aimFov = 300.0f;
        // v186：直装版默认值（lumin_ui.inc / tgpa_wrapper.mm JFCfgDefaults）
        s->_aimSmooth = 10.0f;
        s->_aimSpeedDeg = 300.f;      // ★ v30：和平 水平/垂直速度 30..720 deg/s
        s->_aimConfirmFrames = 2;     // ★ v30：和平 接管确认帧数 1..6
        s->_aimHeadChance = 70.0f;
        s->_aimLock = NO;
        s->_aimMask = NO;
        s->_aimFireMode = NO;
        s->_aimScopeMode = NO;
        s->_aimSelNear = NO;
        s->_aimSelHP = NO;
        // ★ v228.51：**默认走"一直自瞄"**（`gate` 恒 YES）。
        //   日志 49：`锁定 #2` 出现了但一次注入都没有 —— 门控 `gate` 在
        //   `!anyMode ? YES : (...)` 里，如果某个模式被打开又检测失败（开火/开镜），
        //   gate 就会一直是 NO。用户开自瞄的意图就是"圈里有人就瞄"，不该再要第二道模式。
        s->_aimAlwaysMode = YES;
        s->_fovCircle = NO;
        s->_showTouchPt = NO;
        // ★ v213.33：写视角 = ACE 100% 抓（视角一致性校验）。默认**关死**。
        {
            NSArray *a = [[NSUserDefaults standardUserDefaults] arrayForKey:@"jf.scope.offs"];
            int n = 0;
            for (id v in a) {
                if (n >= 8) break;
                s->_scopeOff[n++] = (uint32_t)[v unsignedIntValue];
            }
            s->_scopeN = n;
        }
        // ★ v224.5：先关着。用户要求"先把绘制稳定了再搞自瞄"——
        //   写视角是真实可行的路（和平产品就这么干），但它会干扰绘制排障，
        //   所以默认关、菜单里可开。绘制稳定后再默认开。
        s->_aimTouch = YES;      // 自瞄只走外部 HID 触摸注入
        // ★ v228.53：30 → **60Hz**。直装 `AimTick` 跑 60Hz，一帧吃 `误差/10`；
        //   我们只有 30Hz，同样的平滑系数下转视角速度只有它的一半 ——
        //   表现就是"锁上了但跟不上人"。本进程 HID 已就绪，60Hz 不需要跨进程往返。
        s->_tAimHz = 60.0;
        s->_crOff = 0;
        s->_touchSize = 1.0f;
        s->_aimDev = 0.0f;
        s->_aimRand = 0.0f;
        s->_aimLeadMs = 0.0f;
    });
    return s;
}

#pragma mark - 日志 / 小工具

- (void)step:(NSString *)fmt, ... {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
}

- (RemoteCall *)sb { return (RemoteCall *)[[JFCore shared] rcSpringBoard]; }

// ★ v213.30：app 起来（还没起爆）就给两扇窗做 SB 注册。
//   本地那一路（dlopen SpringBoardServices 直接调）在真机上时灵时不灵，
//   这一路是唯一的兜底 —— 不做的话，球要等起爆之后才被 SB 接管，就变成
//   "只有游戏里才看得到球"。
// ★ v224.0：**注册去重（SB pid 维度）**。
//   fps-cost 查出：`lifecycleForeground` 被两个回调各调一次 → 每次回前台跑两遍；
//   看门狗 / 防录屏切换 / 试画 也直接调本函数，都不看 g_reg；而 remoteRegisterCtx 的去重
//   只有 10 秒窗口，全仓库又**没有任何 unregister**。
//   于是同一个 CAContextID 会在 SpringBoard 里注册多次、永不注销 →
//   每帧多 blend 一遍我们这层（整屏）→ 帧数从 120 掉到 80 多，且只有重启 app 才回去。
//   这就是"切一次后台就永久变慢"的机制。
static int g_regSbPid = 0;
// ★ v226.5：SB 注册熔断（连续 3 次 controller init 失败 → 永不碰 SB 注册）
static int  g_sbRegFail = 0;
static BOOL g_sbRegDead = NO;
int jfHostRegSbPid(void) { return g_regSbPid; }

- (BOOL)registerHostWindowsNow {
    int sbx = [[JFCore shared] sbPidCached];
    // ★ v225.9：**SpringBoard 换过进程 → 之前记的 A/B 回执全作废**（旧 context 早没了）
    if (sbx > 0 && g_regSbPid > 0 && sbx != g_regSbPid) {
        jfHostMarkRegA(NO);
        jfHostMarkRegB(NO);
        g_regSbPid = 0;
    }
    // ★ v224.0：同一个 SpringBoard + 两扇都已被收下 → **绝不重复注册**（防合成层越叠越多）
    if (jfHostFullyRegistered() && sbx > 0 && sbx == g_regSbPid) return YES;
    if (!jfHostContextId() && !jfBallContextId()) return NO;
    RemoteCall *sb = [self sb];
    if (!sb || !jfUIAlive(sb)) {
        if ([[JFCore shared] rebuildSpringBoardRC]) sb = [self sb];
    }
    // ★ v225.9：**这一行就是"起爆第一秒必然 ⛔"的真正原因** ——
    //   SpringBoard 的 RemoteCall 要等 KRW 起爆 + rebuild 完成才存在；
    //   之前那几次 force 注册全打在这儿 return NO，而旧代码照样把状态标成已注册。
    if (!sb || !jfUIAlive(sb)) return NO;

    // ★ v225.9：**已经确认被收下的那一扇不再重发**。
    //   同一个 contextID 反复注册，SB 那边会一层层往上叠，帧数掉了只有重启 app 才回来
    //   （v224.0 注释里 fps-cost 的结论）。这里用"每扇自己的回执"去重，
    //   取代以前那个"同一 cid 10 秒内就算成功"的假缓存。
    BOOL a = jfHostRegA() ? YES :
             (jfHostContextId() ? [self remoteRegisterCtx:jfHostContextId()
                                                    level:jfHostWindowLevel() tag:@"宿主·A绘制"] : NO);
    BOOL b = jfHostRegB() ? YES :
             (jfBallContextId() ? [self remoteRegisterCtx:jfBallContextId()
                                                    level:jfTouchWindowLevel() tag:@"宿主·B交互"] : NO);
    // ★ v225.8：**分别记录**（A/B 各自成功与否），不再"一个成功就算都成功"
    jfHostMarkRegA(a);
    jfHostMarkRegB(b);
    sbx = [[JFCore shared] sbPidCached];    // ★ v225.9：rebuild 之后 SB pid 才是真的
    if (a && b && sbx > 0) g_regSbPid = sbx;   // 只有两扇都在同一个 SB 上才算锁定
    [self step:@"",
        a ? @"✅" : @"⛔", b ? @"✅" : @"⛔",
        (a && b) ? @"" : @"（缺的那个每 5 秒自动重试）"];
    return (a && b);
}

#pragma mark - HUD 窗口

- (BOOL)buildHUD:(RemoteCall *)rc {
    JF_ESP_LOCK();
    BOOL r = [self buildHUDLocked:rc];
    JF_ESP_UNLOCK();
    return r;
}

- (BOOL)buildHUDLocked:(RemoteCall *)rc {
    [self step:@""];
    NSString *why = nil;
    JFUIHUD hud;
    memset(&hud, 0, sizeof(hud));
    hud.rot = 90;                     // 场景是竖的时候先转 90°，方向不对按「转向」翻 180°
    if (!jfUIHUDCreate(rc, &hud, &why)) {
        [self step:@"", why ?: @"未知"];
        return NO;
    }
    _hud = hud;
    [self step:@""];

    // ★ v184：过录屏 —— 建好窗顺手把容器搬进 secure 画布。
    //   secureTextEntry 打开后这棵子树不参与屏幕捕获（录屏/截图/投屏都拿不到），肉眼照常可见。
    if (_antiRec && _antiFail < 3) {
        NSString *why = nil;
        if (jfUIHUDSecureSet(rc, &_hud, 1, &why)) {
            [self step:@""];
        } else {
            _antiFail++;
            _antiRec = NO;
            [self step:@"", why ?: @"未知"];
        }
    }
    int orientation = jfUIHUDOrientation(rc, &_hud);
    [self step:@"",
          _hud.window, _hud.container,
          (double)_hud.sceneBounds.size.width, (double)_hud.sceneBounds.size.height,
          (double)_hud.bounds.size.width, (double)_hud.bounds.size.height,
          _hud.rot, orientation];
    // ★ v197：瞄准线 / FOV 圈 / 触摸点 改成**按需创建**（见 ensureOverlayViews:）
    //   默认全关时这三个（以及它们的 CAShapeLayer）一个都不造。
    // ★ v206：位图模式下这些统统不建 —— 它们画在同一张图里。
    if (!_imgMode) [self ensureOverlayViews:rc];

    _lastRefresh = CFAbsoluteTimeGetCurrent();
    return YES;
}

// ★ v197：叠加层（瞄准线 / FOV 圈 / 触摸点）按需创建。
//   以前这三样在「建 HUD」时无条件造：1 个 UIView + 1 个 CAShapeLayer + 一堆 setter，
//   连属性都没有的默认状态也照样造。它们各自还有一条 NSInvocation 快路（永不释放），
//   每建一次 HUD 就多一份 —— 用户全关、只开方框的时候这些全是纯浪费。
//   现在：只有对应的开关真的开着，才在**第一次要用它的那一帧**造出来。
- (void)ensureOverlayViews:(RemoteCall *)rc {
    if (!rc || !_hud.container || _hud.pid != (int)rc.pid) return;

    // 瞄准线（全屏共用一条）
    if (_showAimLine && !_aimLine) {
        _aimLine = [self newChild:rc parent:0 cls:"UIView"];
        if (_aimLine) {
            if (g_col.hpGreen) jfUISetU64(rc, _aimLine, "setBackgroundColor:", g_col.hpGreen);
            jfUISetRect(rc, _aimLine, "setFrame:", CGRectMake(-1, -1, 2, 2));
            jfUISetU64(rc, _aimLine, "setHidden:", 1);
            uint64_t ly = jfUIGetObj(rc, _aimLine, "layer");
            if (ly) jfUIAffineInit(rc, &_aimLineInv, ly, "setAffineTransform:");
        }
        _aimLineShown = 0;
    }

    // FOV 圈
    // ★ v201：**不再用 CAShapeLayer + UIBezierPath + CGPath**。
    //   v2.0 一开"画圈自检"就注销，最可疑的就是这条路：CGPath 是在目标进程里现造的
    //   CoreGraphics 对象，还得经 NSInvocation 传 5 个参数（CGPoint/3×double/BOOL）
    //   setPath: 到 CAShapeLayer 上 —— 跨进程这块只要有一个字节对不上，SpringBoard 就 abort。
    //   现在改用最土的画法：一个透明 UIView + layer.cornerRadius = 半径 + borderWidth/borderColor。
    //   全程只有"单参数属性设置"，不起 CGPath、不传结构体，风险降到最低。
    if ((_fovCircle || _aim) && !_fovView) {
        _fovView = [self newChild:rc parent:0 cls:"UIView"];
        if (_fovView) {
            if (g_col.clear) jfUISetU64(rc, _fovView, "setBackgroundColor:", g_col.clear);
            jfUISetRect(rc, _fovView, "setFrame:", CGRectMake(-100, -100, 200, 200));
            jfUISetU64(rc, _fovView, "setHidden:", 1);
            _fovLayer = jfUIGetObj(rc, _fovView, "layer");   // 只要 layer 句柄，用来设圆角/描边
            if (_fovLayer) {
                if (g_col.cgWhite) jfUISetObj(rc, _fovLayer, "setBorderColor:", g_col.cgWhite);
                jfUISetDouble(rc, _fovLayer, "setBorderWidth:", 1.5);
            }
            _fovShown = 0; _fovR = -1;
        }
    }

    // 触摸点
    if ((_showTouchPt || _aim) && !_tpView) {
        _tpView = [self newChild:rc parent:0 cls:"UIView"];
        if (_tpView) {
            if (g_col.clear) jfUISetU64(rc, _tpView, "setBackgroundColor:", g_col.clear);
            jfUISetRect(rc, _tpView, "setFrame:", CGRectMake(-12, -12, 24, 24));
            jfUISetU64(rc, _tpView, "setHidden:", 1);
            // ★ v201：同 FOV 圈 —— 用 layer.cornerRadius 画圆，不造 CGPath
            _tpLayer = jfUIGetObj(rc, _tpView, "layer");
            if (_tpLayer) {
                if (g_col.cgHpGreen) jfUISetObj(rc, _tpLayer, "setBorderColor:", g_col.cgHpGreen);
                jfUISetDouble(rc, _tpLayer, "setBorderWidth:", 2.0);
            }
            _tpShown = 0; _tpR = -1;
        }
    }
}

// 方向变了（竖↔横）就整块重摆；顺手把旋转按钮的状态也带过去
- (void)refreshHUDBoundsIfNeeded:(RemoteCall *)rc {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_lastRefresh > 0 && now - _lastRefresh < 2.0) return;
    _lastRefresh = now;
    if (!_hud.container) return;
    if (!jfUIHUDRefresh(rc, &_hud)) return;
}

// 在容器里（或某个父视图里）造一个视图
- (uint64_t)newChild:(RemoteCall *)rc parent:(uint64_t)parent cls:(const char *)cls {
    if (!rc || !_hud.container) return 0;
    uint64_t parentView = parent ? parent : _hud.container;
    uint64_t v = jfUINewOnMain(rc, cls);
    if (!v) return 0;
    jfUISetU64(rc, v, "setUserInteractionEnabled:", 0);
    if (!jfUISetObj(rc, parentView, "addSubview:", v)) return 0;
    return v;
}

// v180：卡片里的色块/描边（UIView，纯背景色）
- (void)cardPart:(RemoteCall *)rc parent:(uint64_t)parent view:(uint64_t *)out
            cls:(const char *)cls frame:(CGRect)fr color:(uint64_t)color {
    if (!out || *out) return;
    uint64_t v = [self newChild:rc parent:parent cls:cls];
    if (!v) return;
    if (color) jfUISetU64(rc, v, "setBackgroundColor:", color);
    jfUISetRect(rc, v, "setFrame:", fr);
    *out = v;
}

// v180：卡片里的文字（UILabel，白字居中）
- (void)cardText:(RemoteCall *)rc parent:(uint64_t)parent view:(uint64_t *)out
           frame:(CGRect)fr font:(uint64_t)font {
    if (!out || *out) return;
    uint64_t v = [self newChild:rc parent:parent cls:"UILabel"];
    if (!v) return;
    if (g_col.white) jfUISetU64(rc, v, "setTextColor:", g_col.white);
    if (g_col.clear) jfUISetU64(rc, v, "setBackgroundColor:", g_col.clear);
    jfUISetU64(rc, v, "setTextAlignment:", 1);
    jfUISetU64(rc, v, "setNumberOfLines:", 1);
    if (font) jfUISetU64(rc, v, "setFont:", font);
    jfUISetRect(rc, v, "setFrame:", fr);
    *out = v;
}

// v180：队伍色（直装版 7 队调色板，这里用系统色近似 —— 造精确 RGBA 那条路会崩）
- (void)setAimGainValue:(float)g {
    if (g < 0.05f) g = 0.05f;
    if (g > 1.0f) g = 1.0f;
    _aimGain = g;
}
- (float)aimGainValue { return _aimGain; }
- (void)setAimFovValue:(float)f {
    if (f < 20) f = 20;
    if (f > 300) f = 300;
    _aimFov = f;
}
- (float)aimFovValue { return _aimFov; }

- (void)toggleBone {
    _showBone = !_showBone;
    if (_showBone) {
        // ★ v197：点阵是按需创建的 —— 打开时把槽位清掉，下一帧重建才会真的造出 19 个点
        JF_ESP_LOCK();
        RemoteCall *rc0 = [self sbIfFresh];
        for (int i = 0; i < kMaxSlots; i++) {
            if (rc0 && _slots[i].box && _hud.container && _hud.pid == (int)rc0.pid)
                jfUISetU64(rc0, _slots[i].box, "setHidden:", 1);
            memset(&_slots[i], 0, sizeof(_slots[i]));
        }
        _slotCount = 0;
        JF_ESP_UNLOCK();
    }
    if (!_showBone) {
        // 关掉时把点藏起来（不然会停在最后一帧的位置）
        RemoteCall *rc = [self sbIfFresh];
        if (rc) for (int i = 0; i < kMaxSlots; i++)
            for (int k = 0; k < 19; k++)
                if (_slots[i].boneDots[k]) jfUISetRect(rc, _slots[i].boneDots[k], "setFrame:", CGRectMake(-20, -20, 0, 0));
    }
}
- (BOOL)showBone { return _showBone; }
- (void)setAimPartQuick:(int)part {
    if (part < 0) part = 0;
    if (part > 3) part = 3;
    _aimPart = part;
}

- (uint64_t)teamColor:(int)team {
    if (team < 0) team = 0;
    switch (team % 7) {
        case 0:  return g_col.orange;
        case 1:  return g_col.green;
        case 2:  return g_col.white;
        case 3:  return g_col.hpYellow;
        case 4:  return g_col.hpRed;
        case 5:  return g_col.armor;
        default: return g_col.red;
    }
}

- (BOOL)createSlot:(int)i rc:(RemoteCall *)rc {
    JF_ESP_LOCK();
    BOOL r = [self createSlotLocked:i rc:rc];
    JF_ESP_UNLOCK();
    return r;
}

- (BOOL)createSlotLocked:(int)i rc:(RemoteCall *)rc {
    if (i < 0 || i >= kMaxSlots) return NO;
    if (_slots[i].box) return YES;
    if (!_hud.container) return NO;

    JFSlot *s = &_slots[i];
    memset(s, 0, sizeof(*s));
    s->lastHp = -1; s->lastSh = -1; s->lastTeam = -1;
    s->lastNameLen = -1; s->lastDistM = -1; s->lastBoxW = -1;

    s->box = [self newChild:rc parent:0 cls:"UIView"];
    if (!s->box) {
        [self step:@"", i];
        return NO;
    }
    if (g_col.clear) jfUISetU64(rc, s->box, "setBackgroundColor:", g_col.clear);  // 只画边框
    jfUISetU64(rc, s->box, "setHidden:", 1);
    jfUISetU64(rc, s->box, "setClipsToBounds:", 0);   // 距离在卡片外，别被裁掉

    // ★ v205：身体方框（和卡片无关，任何时候 _showBox 开着就该有）
    s->outlineSh = [self newChild:rc parent:0 cls:"UIView"];
    if (s->outlineSh) {
        if (g_col.clear) jfUISetU64(rc, s->outlineSh, "setBackgroundColor:", g_col.clear);
        jfUISetU64(rc, s->outlineSh, "setHidden:", 1);
        uint64_t ly = jfUIGetObj(rc, s->outlineSh, "layer");
        if (ly) {
            jfUISetDouble(rc, ly, "setBorderWidth:", 3.0);
            if (g_col.cgBlack) jfUISetObj(rc, ly, "setBorderColor:", g_col.cgBlack);
        }
        jfUIFrameInit(rc, &s->outlineShFrame, s->outlineSh, "setFrame:");
    }
    s->outline = [self newChild:rc parent:0 cls:"UIView"];
    if (s->outline) {
        if (g_col.clear) jfUISetU64(rc, s->outline, "setBackgroundColor:", g_col.clear);
        jfUISetU64(rc, s->outline, "setHidden:", 1);
        uint64_t ly = jfUIGetObj(rc, s->outline, "layer");
        if (ly) {
            jfUISetDouble(rc, ly, "setBorderWidth:", 1.2);
            if (g_col.cgGreen) jfUISetObj(rc, ly, "setBorderColor:", g_col.cgGreen);
        }
        jfUIFrameInit(rc, &s->outlineFrame, s->outline, "setFrame:");
    }
    s->outlineShown = 0;

    // ★ v180：样式二（直装版 HealthStyle==1 的 190×29 卡片）
    //   几何照 esp.mm：card=(x-95, y-58, 190, 29)，队伍色块宽 50，下 7px 白条，血条 188×hp。
    //   所有子视图的位置都是"相对卡片"，建的时候定死 —— 每帧只推卡片一个 setFrame，
    //   否则 10 个玩家 × 7 个子视图 = 70 条消息/帧，直接把消息预算打爆。
    // v185：几何照 esp.mm 0x154470：y0..y1 = 22 高、y1..y2 = 下 7px 血条；
    //       距离画在卡片**上沿之外**（y0-21），名字在卡片里。
    [self cardPart:rc parent:s->box view:&s->teamBar cls:"UIView" frame:CGRectMake(0, 0, 50, 22) color:g_col.red];
    [self cardPart:rc parent:s->box view:&s->edgeTop cls:"UIView" frame:CGRectMake(0, 0, 190, 1) color:g_col.white];
    [self cardPart:rc parent:s->box view:&s->edgeDiv cls:"UIView" frame:CGRectMake(50, 0, 1, 22) color:g_col.white];
    [self cardPart:rc parent:s->box view:&s->hbBg    cls:"UIView" frame:CGRectMake(0, 22, 190, 7) color:g_col.white];
    [self cardPart:rc parent:s->box view:&s->hp      cls:"UIView" frame:CGRectMake(1, 23, 188, 5) color:g_col.hpGreen];
    [self cardText:rc parent:s->box view:&s->idxLab  frame:CGRectMake(0, 1, 50, 20)    font:g_fontName];
    [self cardText:rc parent:s->box view:&s->name    frame:CGRectMake(52, 1, 136, 20)  font:g_fontName];
    [self cardText:rc parent:s->box view:&s->dist    frame:CGRectMake(0, -21, 190, 18) font:g_fontDist];

    // ★ v181：骨骼点（19 根，直装版 esp.mm 的 MeshComp+0x1B0 / stride 0x30）
    // ★ v197：骨骼默认是关的 —— 19 个视图 × 10 个槽 = 190 个远程对象，
    //   以前不管开没开都照样造。现在只有「骨骼」真的开着才造；
    //   中途打开由 toggleBone 清槽重建来补上。
    if (_showBone) for (int k = 0; k < 19; k++) {
        uint64_t d = [self newChild:rc parent:0 cls:"UIView"];
        if (!d) break;
        if (g_col.hpGreen) jfUISetU64(rc, d, "setBackgroundColor:", g_col.hpGreen);
        jfUISetRect(rc, d, "setFrame:", CGRectMake(-20, -20, 3, 3));
        jfUISetU64(rc, d, "setHidden:", 0);
        s->boneDots[k] = d;
        jfUIFrameInit(rc, &s->dotFrame[k], d, "setFrame:");   // v184：快路
    }

    // ── v184：射线（斜线）──────────────────────────────────────────
    //   造一个 2×2 的小方块，位置固定在画布原点 (0,0)，之后**只改 affineTransform**：
    //     T = 平移(中点) · 旋转(角度) · x 缩放(长度/2)
    //   2×2 缩放后就是"长度 × 2px"的一根线。每帧 2 条远程消息，和推一个框同价。
    s->line = [self newChild:rc parent:0 cls:"UIView"];
    if (s->line) {
        if (g_col.red) jfUISetU64(rc, s->line, "setBackgroundColor:", g_col.red);
        jfUISetRect(rc, s->line, "setFrame:", CGRectMake(-1, -1, 2, 2));
        jfUISetU64(rc, s->line, "setHidden:", 1);
        uint64_t ly = jfUIGetObj(rc, s->line, "layer");
        if (ly) jfUIAffineInit(rc, &s->lineInv, ly, "setAffineTransform:");
    }

    // ── v184：屏外预警（三角 + 距离）────────────────────────────────
    s->warn = [self newChild:rc parent:0 cls:"UILabel"];
    if (s->warn) {
        uint64_t t = jfUIString(rc, "▶");
        if (t) jfUISetU64(rc, s->warn, "setText:", t);
        jfUISetU64(rc, s->warn, "setTextAlignment:", 1);
        if (g_fontName) jfUISetU64(rc, s->warn, "setFont:", g_fontName);
        if (g_col.hpRed) jfUISetU64(rc, s->warn, "setTextColor:", g_col.hpRed);
        if (g_col.clear) jfUISetU64(rc, s->warn, "setBackgroundColor:", g_col.clear);
        jfUISetRect(rc, s->warn, "setFrame:", CGRectMake(-9, -9, 18, 18));
        jfUISetU64(rc, s->warn, "setHidden:", 1);
        uint64_t ly = jfUIGetObj(rc, s->warn, "layer");
        if (ly) jfUIAffineInit(rc, &s->warnInv, ly, "setAffineTransform:");
    }
    // v184：手持武器名（卡片上方 190×18）
    s->weapon = [self newChild:rc parent:s->box cls:"UILabel"];
    if (s->weapon) {
        jfUISetU64(rc, s->weapon, "setTextAlignment:", 1);
        if (g_fontDist) jfUISetU64(rc, s->weapon, "setFont:", g_fontDist);
        if (g_col.white) jfUISetU64(rc, s->weapon, "setTextColor:", g_col.white);
        if (g_col.clear) jfUISetU64(rc, s->weapon, "setBackgroundColor:", g_col.clear);
        jfUISetRect(rc, s->weapon, "setFrame:", CGRectMake(0, -42, 190, 18));
        jfUISetU64(rc, s->weapon, "setHidden:", _showWeapon ? 0 : 1);
        s->lastWeapon = -1;
    }

    s->warnLab = [self newChild:rc parent:0 cls:"UILabel"];
    if (s->warnLab) {
        jfUISetU64(rc, s->warnLab, "setTextAlignment:", 1);
        if (g_fontDist) jfUISetU64(rc, s->warnLab, "setFont:", g_fontDist);
        if (g_col.white) jfUISetU64(rc, s->warnLab, "setTextColor:", g_col.white);
        if (g_col.clear) jfUISetU64(rc, s->warnLab, "setBackgroundColor:", g_col.clear);
        jfUISetRect(rc, s->warnLab, "setFrame:", CGRectMake(-30, -30, 60, 16));
        jfUISetU64(rc, s->warnLab, "setHidden:", 1);
        jfUIFrameInit(rc, &s->warnLabFrame, s->warnLab, "setFrame:");
    }
    s->warnLastVis = -1;
    s->warnLastM = -1;

    // ── v184：护甲条（卡片正上方 190×2，黄条按 甲/甲上限 收）──────────
    [self cardPart:rc parent:s->box view:&s->ar cls:"UIView"
             frame:CGRectMake(0, -4, 190, 2) color:g_col.armor];

    // ── v185：样式1（六边形箭头血条，esp.mm HealthStyle==0）──────────
    //   底条 + 血量填充条 + 两端箭尖（UILabel ◀ / ▶，靠 affine 缩放，不每帧换字体）。
    s->bar = [self newChild:rc parent:0 cls:"UIView"];
    if (s->bar) {
        if (g_col.red) jfUISetU64(rc, s->bar, "setBackgroundColor:", g_col.red);
        jfUISetRect(rc, s->bar, "setFrame:", CGRectMake(-20, -20, 40, 8));
        jfUISetU64(rc, s->bar, "setHidden:", 1);
        jfUIFrameInit(rc, &s->barFrame, s->bar, "setFrame:");
    }
    s->fill = [self newChild:rc parent:0 cls:"UIView"];
    if (s->fill) {
        if (g_col.hpRed) jfUISetU64(rc, s->fill, "setBackgroundColor:", g_col.hpRed);
        jfUISetRect(rc, s->fill, "setFrame:", CGRectMake(-20, -20, 20, 8));
        jfUISetU64(rc, s->fill, "setHidden:", 1);
        jfUIFrameInit(rc, &s->fillFrame, s->fill, "setFrame:");
    }
    s->tipL = [self newChild:rc parent:0 cls:"UILabel"];
    if (s->tipL) {
        uint64_t t = jfUIString(rc, "◀");
        if (t) jfUISetU64(rc, s->tipL, "setText:", t);
        jfUISetU64(rc, s->tipL, "setTextAlignment:", 1);
        if (g_fontDist) jfUISetU64(rc, s->tipL, "setFont:", g_fontDist);
        if (g_col.hpRed) jfUISetU64(rc, s->tipL, "setTextColor:", g_col.hpRed);
        if (g_col.clear) jfUISetU64(rc, s->tipL, "setBackgroundColor:", g_col.clear);
        jfUISetRect(rc, s->tipL, "setFrame:", CGRectMake(-7, -7, 14, 14));
        jfUISetU64(rc, s->tipL, "setHidden:", 1);
        uint64_t ly = jfUIGetObj(rc, s->tipL, "layer");
        if (ly) jfUIAffineInit(rc, &s->tipLInv, ly, "setAffineTransform:");
    }
    s->tipR = [self newChild:rc parent:0 cls:"UILabel"];
    if (s->tipR) {
        uint64_t t = jfUIString(rc, "▶");
        if (t) jfUISetU64(rc, s->tipR, "setText:", t);
        jfUISetU64(rc, s->tipR, "setTextAlignment:", 1);
        if (g_fontDist) jfUISetU64(rc, s->tipR, "setFont:", g_fontDist);
        if (g_col.hpRed) jfUISetU64(rc, s->tipR, "setTextColor:", g_col.hpRed);
        if (g_col.clear) jfUISetU64(rc, s->tipR, "setBackgroundColor:", g_col.clear);
        jfUISetRect(rc, s->tipR, "setFrame:", CGRectMake(-7, -7, 14, 14));
        jfUISetU64(rc, s->tipR, "setHidden:", 1);
        uint64_t ly = jfUIGetObj(rc, s->tipR, "layer");
        if (ly) jfUIAffineInit(rc, &s->tipRInv, ly, "setAffineTransform:");
    }

    // ── v185：样式3（半径 25 的绿色血环，esp.mm HealthStyle==2）────────
    //   跨进程画不了 CGContext 弧线 → 用 CAShapeLayer + 在目标进程里现造的 CGPath。
    //   弧长只在血量变化时重建（很少发），每帧只推容器 setFrame。
    s->ring = [self newChild:rc parent:0 cls:"UIView"];
    if (s->ring) {
        if (g_col.clear) jfUISetU64(rc, s->ring, "setBackgroundColor:", g_col.clear);
        jfUISetRect(rc, s->ring, "setFrame:", CGRectMake(-25, -25, 50, 50));
        jfUISetU64(rc, s->ring, "setHidden:", 1);
        jfUIFrameInit(rc, &s->ringFrame, s->ring, "setFrame:");
        s->ringLayer = jfUINewOnMain(rc, "CAShapeLayer");
        if (s->ringLayer) {
            uint64_t rl = jfUIGetObj(rc, s->ring, "layer");
            if (rl) jfUISetObj(rc, rl, "addSublayer:", s->ringLayer);
            jfUISetDouble(rc, s->ringLayer, "setLineWidth:", 5.0);
            if (g_col.cgHpGreen) jfUISetObj(rc, s->ringLayer, "setStrokeColor:", g_col.cgHpGreen);
            if (g_col.cgClear) jfUISetObj(rc, s->ringLayer, "setFillColor:", g_col.cgClear);
        }
        s->lastRingHp = -1;
        // ★ v60：**护甲内嵌在环里** —— 同一容器里再叠一条更小半径的橙色弧
        s->arLayer = jfUINewOnMain(rc, "CAShapeLayer");
        if (s->arLayer) {
            uint64_t rl2 = jfUIGetObj(rc, s->ring, "layer");
            if (rl2) jfUISetObj(rc, rl2, "addSublayer:", s->arLayer);
            jfUISetDouble(rc, s->arLayer, "setLineWidth:", 3.0);
            if (g_col.cgArmor) jfUISetObj(rc, s->arLayer, "setStrokeColor:", g_col.cgArmor);
            if (g_col.cgClear) jfUISetObj(rc, s->arLayer, "setFillColor:", g_col.cgClear);
        }
        s->lastRingArmor = -1;
    }

    // ── v185：样式1/3 共用的名字 / 距离（绝对坐标，样式2 不用这两个）────
    s->nameA = [self newChild:rc parent:0 cls:"UILabel"];
    if (s->nameA) {
        jfUISetU64(rc, s->nameA, "setTextAlignment:", 1);
        if (g_fontName) jfUISetU64(rc, s->nameA, "setFont:", g_fontName);
        if (g_col.white) jfUISetU64(rc, s->nameA, "setTextColor:", g_col.white);
        if (g_col.clear) jfUISetU64(rc, s->nameA, "setBackgroundColor:", g_col.clear);
        jfUISetRect(rc, s->nameA, "setFrame:", CGRectMake(-60, -40, 120, 20));
        jfUISetU64(rc, s->nameA, "setHidden:", 1);
        jfUIFrameInit(rc, &s->nameAFrame, s->nameA, "setFrame:");
    }
    s->distA = [self newChild:rc parent:0 cls:"UILabel"];
    if (s->distA) {
        jfUISetU64(rc, s->distA, "setTextAlignment:", 1);
        if (g_fontDist) jfUISetU64(rc, s->distA, "setFont:", g_fontDist);
        if (g_col.white) jfUISetU64(rc, s->distA, "setTextColor:", g_col.white);
        if (g_col.clear) jfUISetU64(rc, s->distA, "setBackgroundColor:", g_col.clear);
        jfUISetRect(rc, s->distA, "setFrame:", CGRectMake(-60, -60, 120, 20));
        jfUISetU64(rc, s->distA, "setHidden:", 1);
        jfUIFrameInit(rc, &s->distAFrame, s->distA, "setFrame:");
    }
    s->styleShown = -1;

    // v184：按当前开关把子视图一次摆好（开关现在就真的能关了）
    if (s->hp)   jfUISetU64(rc, s->hp,   "setHidden:", _showHp   ? 0 : 1);
    if (s->hbBg) jfUISetU64(rc, s->hbBg, "setHidden:", _showHp   ? 0 : 1);
    if (s->name) jfUISetU64(rc, s->name, "setHidden:", _showName ? 0 : 1);
    if (s->dist) jfUISetU64(rc, s->dist, "setHidden:", _showDist ? 0 : 1);
    if (s->ar)   jfUISetU64(rc, s->ar,   "setHidden:", _showArmor ? 0 : 1);

    s->layer = jfUIGetObj(rc, s->box, "layer");
    if (!s->layer) {
        [self step:@"", i];
        memset(s, 0, sizeof(*s));
        return NO;
    }
    jfUISetDouble(rc, s->layer, "setBorderWidth:", _showBox ? 1.0 : 0.0);
    if (g_col.cgRed) jfUISetObj(rc, s->layer, "setBorderColor:", g_col.cgRed);

    if (!jfUIFrameInit(rc, &s->boxFrame, s->box, "setFrame:")) {
        [self step:@"", i];
    }

    if (_slotCount < i + 1) _slotCount = i + 1;
    return YES;
}

- (void)destroyViews {
    JF_ESP_LOCK();
    [self destroyViewsLocked];
    JF_ESP_UNLOCK();
}

- (void)destroyViewsLocked {
    RemoteCall *rc = [self sbIfFresh];      // ★ v197：SB 换过进程就不发（新 SB 里本来也没有我们的视图）
    if (!rc) return;
    jfSBHold();
    [[JFCore shared] pinSpringBoardTarget];
    for (int i = 0; i < kMaxSlots; i++) {
        if (_slots[i].box) jfUISetU64(rc, _slots[i].box, "setHidden:", 1);
        memset(&_slots[i], 0, sizeof(_slots[i]));   // ★ 视图不 release，只丢句柄
    }
    _slotCount = 0;
    _aimLineShown = 0;   // v184：HUD 藏了，瞄准线状态也跟着归零
    jfImgHide(rc, &_img);
    jfUIHUDHide(rc, &_hud);
    _hudHidden = YES;
    jfSBRelease();
    [[JFCore shared] pinCodeVTarget];
}

#pragma mark - 骨骼探测（v153：先定位，再画）

// 扫描 pawn 里的 TArray<FTransform>（ptr/count/max），把候选打出来。
// 判据：count 50~400、ptr 像指针、前两根骨的四元数模长≈1、缩放≈1。
// 这是"照抄骨骼"的第一步 —— 拿到偏移和骨骼数，下一版才能把 19 根索引对上去。
static int g_boneProbed = 0;

- (void)probeBonesOnce:(uint64_t)pawn {
    if (g_boneProbed) return;
    g_boneProbed = 1;
    if (!pawn || (pawn & 7) || pawn < 0x100000000ULL) return;

    [[JFCore shared] pinCodeVTarget];
    int shown = 0;
    for (uint32_t off = 0x100; off < 0x3000 && shown < 4; off += 8) {
        uint64_t desc[2] = {0, 0};
        uint32_t cnt = 0, max = 0;
        if (!jfMemRead(pawn + off, desc, 8)) continue;
        if (!jfMemRead(pawn + off + 8, &cnt, 4)) continue;
        if (!jfMemRead(pawn + off + 12, &max, 4)) continue;
        if (cnt < 50 || cnt > 400 || max < cnt) continue;
        if (desc[0] < 0x100000000ULL || desc[0] > 0x00007F0000000000ULL || (desc[0] & 7)) continue;

        // 头两根骨：4 个 float 四元数 + 3 个 float 位置 + 3 个 float 缩放（0x30 步长）
        float q0[4] = {0}, t0[3] = {0}, s0[3] = {0};
        if (!jfMemRead(desc[0], q0, 16)) continue;
        if (!jfMemRead(desc[0] + 0x10, t0, 12)) continue;
        if (!jfMemRead(desc[0] + 0x20, s0, 12)) continue;
        float qn = sqrtf(q0[0]*q0[0] + q0[1]*q0[1] + q0[2]*q0[2] + q0[3]*q0[3]);
        if (qn < 0.7f || qn > 1.3f) continue;
        if (s0[0] < 0.3f || s0[0] > 3.0f) continue;
        if (fabsf(t0[0]) > 1e6f || fabsf(t0[1]) > 1e6f) continue;

        shown++;
    }
    if (!shown)    [[JFCore shared] pinCodeVTarget];
}

#pragma mark - 视线（可见性）

// 调游戏自己的 AActor::LineOfSightTo：看得见 → 绿，看不见 → 红（直装版同款语义）
- (BOOL)losCheck:(RemoteCall *)rcCV pc:(uint64_t)pc pawn:(uint64_t)pawn {
    if (!rcCV || !pawn) return NO;
    uint64_t base = [[JFCore shared] mainImageBase];
    if (!base) return NO;
    uint64_t fn = base + kLoSFuncOff;
    // ★ v207：调游戏函数前先验指纹（直装源码这么干的）。对不上就**绝不调** ——
    //   调错地址 = 直接把游戏打崩，那比"没有红绿"严重一百倍。
    {
        static int g_losSig = 0;             // 0 没验 1 通过 2 不通过
        if (g_losSig == 0) {
            static const uint8_t sig[8] = {0xff,0x03,0x05,0xd1,0xeb,0x2b,0x0e,0x6d};
            uint8_t got[8] = {0};
            g_losSig = (jfMemRead(fn, got, 8) && memcmp(got, sig, 8) == 0) ? 1 : 2;
            if (g_losSig == 2) {
                g_losOff = 1;
            } else {
            }
        }
        if (g_losSig == 2) return YES;
    }
    // ★ v214.5：直装同款 —— x0 = 主镜像基址，x1 = actor（= pawn+0x70）
    uint64_t actor = 0;
    if (!jfMemRead(pawn + kLoS_ActorOff, &actor, sizeof(actor)) || !actor) return YES;
    __atomic_add_fetch(&g_jfMsgCalls, 1, __ATOMIC_RELAXED);
    uint64_t r = RemoteArbCallWithTimeout(1, rcCV, (void *)fn, base, actor, 0, 0);
    if (!rcCV.trojanMem) return NO;
    if (r) { g_losGood++; return YES; }
    g_losBad++;
    // 全部判"看不见"超过 40 次 → 说明这版函数/参数不对，退回"全可见"，别让人整局没颜色
    if (g_losGood == 0 && g_losBad > 40 && !g_losOff) {
        g_losOff = 1;
    }
    return NO;
}

#pragma mark - 位置 Z 语义自校准（v218.9）

// 问题：pos.z 到底是"脚底"还是"胶囊中心"，不同链路/不同版本可能不一样。
// 差 88 单位就是"框一半盖在腿上、一半飘在空中"，看着就是"框乱"。
// 做法：只要某个人的骨头读到了（头顶骨 + 脚骨），就拿 (头顶+脚底)/2 和 pos.z 比，
//       把差值做慢速 EMA 存下来，之后投头/投脚时统一加上。
// 保险：|差值| > 200 视为"不是同一套坐标"（读错/换图），丢掉不学；EMA 0.9/0.1 防抖。
// ★ v61：**护甲比例**
//   用户明确：护甲最大值是 **50**，血量是 **100**，两者**单独算**，不能共用一个分母。
//   直装里 shieldMax 读到的是 50 就是 50；读不到（<=1 的哨兵值）就按 50 折算。
//   返回值 0..1，只表示"护甲掉了多少"。
// ★ v61：血条"某一段"的 6 点轮廓（xa..xb），触到两端才带箭尖。
static void jfBarSeg(CGPoint o[6], CGFloat ax, CGFloat barW, CGFloat barH,
                     CGFloat cyA, CGFloat tip, CGFloat xa, CGFloat xb) {
    BOOL hasL = (xa <= ax + 0.75f);
    BOOL hasR = (xb >= ax + barW - 0.75f);
    o[0] = CGPointMake(xa, cyA - barH * 0.5f);
    o[1] = CGPointMake(xb, cyA - barH * 0.5f);
    o[2] = CGPointMake(xb + (hasR ? tip : 0), cyA);
    o[3] = CGPointMake(xb, cyA + barH * 0.5f);
    o[4] = CGPointMake(xa, cyA + barH * 0.5f);
    o[5] = CGPointMake(xa - (hasL ? tip : 0), cyA);
}

static float jfArmorFrac(const JFPlayerData *p) {
    if (!p) return 0.f;
    float v = p->shield;
    float mx = p->shieldMax;
    float f;
    if (mx > 1.0f) f = v / mx;
    else if (v > 0.5f) f = v / 50.0f;      // shieldMax 没读出来：按满甲 50 算
    else f = 0.f;
    if (f < 0.f) f = 0.f;
    if (f > 1.f) f = 1.f;
    return f;
}

static int g_aimHintPart = 0;
static double g_guideSlideUntil = 0;   // ★ v274：相机在转 → 辅助线才画
static CGPoint g_guidePts[16];
static int     g_guidePtsN = 0;   // ★ v272：1=身体 2=头（准星压在目标上）
static uint64_t g_coverPawn[64]; // ★ v273：掩体判断 per-pawn 缓存
static double   g_coverT[64];
static int      g_coverV[64];   // ★ v272：1=身体 2=头（准星压在目标上）
static uint64_t g_smPawn[64];          // ★ v271：骨骼世界坐标平滑（重进要复位）
static float    g_smW[64][19][3];
static uint64_t g_hrPawn[64];          // ★ v271：头圈半径 EMA（新 pawn 复用地址会沿用旧大头）
static float    g_hr[64];
static uint64_t g_boneFailPawn[32];
static int    g_legacyHideTries = 0;   // ★ v268：宿主模式藏 legacy 的次数（重进要复位）
static double g_legacyHideT = 0;
static float g_posZFix = 0.0f;
static int   g_posZFixN = 0;
// ★ v221.4：给验收自检/日志看"框高低修了多少"
double jfEspZFix(void) { return (double)g_posZFix; }
int    jfEspZFixFrames(void) { return g_posZFixN; }
// ★ v228.12：**zFix 稳定化**（用户："框一闪一闪的"）。
//   以前 EMA 是 0.9/0.1，一点噪声就跟着动（实机日志里 -52 ~ -103 来回跳），
//   而它会被加到框锚点上 → 框上下跳几十厘米 → 看着就是闪。
//   现在：① EMA 改成 0.98/0.02（很慢）② **结果硬夹 ±88cm（= 一个胶囊半高）**
//        ③ 稳定后（样本 > 60）就锁死不再动。
// ★ v228.13：**再补两条**（jf_run 37 的 zFix 仍在 -52 / -103 之间变，说明上面三条不够）：
//   ④ **每个世界只标定一次** —— 原来 EMA 是全局共享的：换图/换对局/换 Pawn 之后
//      新世界的骨骼中心算出来的 d 会和旧世界的混在同一个 EMA 里，于是它永远在漂；
//      现在世界地址一变（jfZFixBindWorld）就清零重来，学完一轮就锁死。
//   ⑤ 上限从 ±120 收到 **±88**：胶囊半高就 88，超过这个数一定是"读错了一杆子"，
//      而它**会被直接加到每个玩家的 pos.z 上**（投头/投脚都加）→ 坐标整体漂。
static uint64_t g_posZFixWorld  = 0;
static int      g_posZFixLocked = 0;
// ★ v228.13：宿主绘制"坐标总闸"的跳过计数（诊断：这个涨 = 有人送垃圾坐标被提前掐掉了）
static unsigned g_skipGeo  = 0;      // 整个人被跳过（锚点/pos 非法）
static unsigned g_skipBone = 0;      // 单个骨点被跳过（投影到画布外很远）

int jfEspZFixLocked(void) { return g_posZFixLocked; }
unsigned jfEspSkipGeoCount(void) { return g_skipGeo; }
unsigned jfEspSkipBoneCount(void) { return g_skipBone; }

static void jfZFixBindWorld(uint64_t w) {
    if (!w || w == g_posZFixWorld) return;
    g_posZFixWorld  = w;
    g_posZFix       = 0.0f;      // 换世界 → 旧世界学到的语义修正一律作废
    g_posZFixN      = 0;
    g_posZFixLocked = 0;
}

static void jfZFixUpdate(float boneCenterZ, float posZ) {
    if (g_posZFixLocked) return;                  // 每个世界只标定一轮
    if (!isfinite(boneCenterZ) || !isfinite(posZ)) return;
    float d = boneCenterZ - posZ;
    if (!isfinite(d) || fabsf(d) > 200.0f) return;
    if (g_posZFixN <= 0) {
        g_posZFix = d;
    } else if (g_posZFixN < 60) {                 // 前 60 个样本慢慢收敛
        g_posZFix = g_posZFix * 0.98f + d * 0.02f;
    } else {
        g_posZFixN++;                             // 稳定后不再动（只累加计数）
        g_posZFixLocked = 1;
        return;
    }
    if (!isfinite(g_posZFix)) g_posZFix = 0.0f;
    if (g_posZFix >  88.f) g_posZFix =  88.f;
    if (g_posZFix < -88.f) g_posZFix = -88.f;
    if (g_posZFixN < 1000000) g_posZFixN++;
    if (g_posZFixN >= 60) g_posZFixLocked = 1;
}

// ─────────────────────────────────────────────────────────────────────
//  ★ v228.13：**宿主绘制坐标总闸**（jf_run 37 的 6511 个坏图元就是从这里漏出去的）
//
//  根因：`jfW2S()` 只挡了"在相机背后"（vz < 1），**没挡"几乎贴到相机平面"**。
//  一个点半步在相机前面、横向几百米 → vx/vz 是天文数字、但仍然 finite 且返回 true，
//  坐标就变成 1e7 级的垃圾。下游 `jfPrimOk()` 会丢掉它，但**每个玩家白送 30~40 个图元**
//  （方框 2 + 卡片 11 + 骨骼 26 + 文字 3 + 射线 1），于是坏图元计数一路涨。
//
//  所以：画之前先判"这个人整个几何在不在画布附近"，不在就整段跳过 ——
//  既不给显示列表喂垃圾，也省掉 19 根骨骼的内核读。
static inline BOOL jfEspNumSane(float v) {
    return isfinite(v) && v > -1.0e7f && v < 1.0e7f;
}
static inline BOOL jfEspPtSane(CGFloat x, CGFloat y) {
    return jfEspNumSane((float)x) && jfEspNumSane((float)y);
}
/// 在画布附近（±6 倍画布，比 jfPrimOk 的 8 倍稍紧，留一层余量给最终裁决）
static inline BOOL jfEspPtNear(CGFloat x, CGFloat y, CGFloat W, CGFloat H) {
    if (!jfEspPtSane(x, y)) return NO;
    CGFloat mx = (W > 8) ? W * 6.0f : 6.0f * 874.0f;
    CGFloat my = (H > 8) ? H * 6.0f : 6.0f * 402.0f;
    if (x < -mx || x > mx) return NO;
    if (y < -my || y > my) return NO;
    return YES;
}
/// ★ v285：骨骼点专用量程（宿主最终 8 倍裁决，前面先用 8 倍，别在 6 倍就把近处脚丢了）
static inline BOOL jfEspBoneNear(CGFloat x, CGFloat y, CGFloat W, CGFloat H) {
    if (!jfEspPtSane(x, y)) return NO;
    CGFloat mx = (W > 8) ? W * 8.0f : 8.0f * 874.0f;
    CGFloat my = (H > 8) ? H * 8.0f : 8.0f * 402.0f;
    if (x < -mx || x > mx) return NO;
    if (y < -my || y > my) return NO;
    return YES;
}
/// 文字专用：位置/字号任一非法就不进显示列表（不喂坏样本、不刷坏图元计数）
static inline void jfEspHostText(const char *s, CGFloat x, CGFloat y, CGFloat sz,
                                 uint32_t col, uint32_t shadow, BOOL center) {
    if (!s || !s[0]) return;
    if (!isfinite((double)sz) || sz < 1 || sz > 200) return;
    if (!jfEspPtSane(x, y)) return;
    jfHostText(s, x, y, sz, col, shadow, center);
}

#pragma mark - 数学

// ★ v218.0：jfBasis / jfW2S 搬到 JFProj.h（纯 C，主机端单测直接调同一份实现）。
//   行为一字未改：横轴 tanH、纵轴 tanV = tanH*(H/W)。
//   （头文件必须在文件顶部 import —— 在 @implementation 里 import 会打断
//     clang 对"同一 @implementation 里后置方法"的可见性，编译器会报 missing '@end'。）

#pragma mark - v185：三套样式的公共件

// 把三套样式的东西全藏起来（切换样式/所有人不在屏上时用）
- (void)hideStyleViews:(JFSlot *)s rc:(RemoteCall *)rc {
    if (!s || !rc) return;
    if (s->box && s->shown) { jfUISetU64(rc, s->box, "setHidden:", 1); s->shown = 0; }
    if (s->bar) {
        jfUISetU64(rc, s->bar, "setHidden:", 1);
        if (s->fill) jfUISetU64(rc, s->fill, "setHidden:", 1);
        if (s->tipL) jfUISetU64(rc, s->tipL, "setHidden:", 1);
        if (s->tipR) jfUISetU64(rc, s->tipR, "setHidden:", 1);
    }
    if (s->ring) jfUISetU64(rc, s->ring, "setHidden:", 1);
    if (s->nameA) jfUISetU64(rc, s->nameA, "setHidden:", 1);
    if (s->distA) jfUISetU64(rc, s->distA, "setHidden:", 1);
    s->nameAShown = 0;
    s->distAShown = 0;
    s->styleShown = -1;
}

// 样式1/3 的名字 + 距离（绝对坐标）
- (void)styleText:(JFSlot *)s rc:(RemoteCall *)rc p:(JFPlayerData *)p
          distM:(int)dm nameRect:(CGRect)nr distRect:(CGRect)dr moved:(BOOL)moved {
    if (s->nameA) {
        if (_showName && p->name[0]) {
            // ★ v55：**每帧都推位置**（以前只在 moved 时推 → 一旦算错位置就永久卡在人身上）
            if (!jfUIFramePost(rc, &s->nameAFrame, nr)) jfUIFrameSet(rc, &s->nameAFrame, nr);
            int len = (int)strlen(p->name);
            if (len != s->lastNameALen) {
                s->lastNameALen = len;
                uint64_t t = jfUIString(rc, p->name);
                if (t) jfUISetU64(rc, s->nameA, "setText:", t);
            }
            if (!s->nameAShown) { jfUISetU64(rc, s->nameA, "setHidden:", 0); s->nameAShown = 1; }
        } else if (s->nameAShown) {
            jfUISetU64(rc, s->nameA, "setHidden:", 1);
            s->nameAShown = 0;
        }
    }
    if (s->distA) {
        if (_showDist) {
            if (!jfUIFramePost(rc, &s->distAFrame, dr)) jfUIFrameSet(rc, &s->distAFrame, dr);
            if (dm != s->lastDistAM) {
                s->lastDistAM = dm;
                char buf[16];
                snprintf(buf, sizeof(buf), "%dM", dm);
                uint64_t t = jfUIString(rc, buf);
                if (t) jfUISetU64(rc, s->distA, "setText:", t);
            }
            if (!s->distAShown) { jfUISetU64(rc, s->distA, "setHidden:", 0); s->distAShown = 1; }
        } else if (s->distAShown) {
            jfUISetU64(rc, s->distA, "setHidden:", 1);
            s->distAShown = 0;
        }
    }
}

// 样式2 卡片里的文字/血条（位置建时定死，这里只换内容和宽度）
- (void)cardTextUpdate:(JFSlot *)s rc:(RemoteCall *)rc p:(JFPlayerData *)p
                    hp:(float)hp idx:(int)idx distM:(int)dm {
    // 血条 188×hp
    if (s->hp && fabsf(hp - s->lastHp) >= 0.01f) {
        s->lastHp = hp;
        jfUISetRect(rc, s->hp, "setFrame:", CGRectMake(1, 23, 188.f * hp, 5.f));
        uint64_t col = (hp > 0.6f) ? g_col.hpGreen : (hp > 0.3f) ? g_col.hpYellow : g_col.hpRed;
        if (col) jfUISetU64(rc, s->hp, "setBackgroundColor:", col);
    }
    // 序号（左侧 50 宽块里居中）
    if (s->idxLab && s->lastIdx != idx) {
        s->lastIdx = idx;
        char b[8];
        snprintf(b, sizeof(b), "%02d", idx);
        uint64_t tx = jfUIString(rc, b);
        if (tx) jfUISetU64(rc, s->idxLab, "setText:", tx);
    }
    // 名字
    if (s->name && p->name[0]) {
        int len = (int)strlen(p->name);
        if (len != s->lastNameLen) {
            s->lastNameLen = len;
            uint64_t tx = jfUIString(rc, p->name);
            if (tx) jfUISetU64(rc, s->name, "setText:", tx);
        }
    }
    // 距离（卡片上沿之外）
    if (s->dist && dm != s->lastDistM) {
        s->lastDistM = dm;
        char buf[16];
        snprintf(buf, sizeof(buf), "%dM", dm);
        uint64_t tx = jfUIString(rc, buf);
        if (tx) jfUISetU64(rc, s->dist, "setText:", tx);
    }
    // 手持武器
    if (s->weapon && _showWeapon) {
        int wiW = jfWeaponNameIdx(p->weaponId);
        if (wiW >= 0 && p->weaponId != s->lastWeapon) {
            s->lastWeapon = p->weaponId;
            uint64_t tx = jfUIString(rc, kWeaponNames[wiW]);
            if (tx) jfUISetU64(rc, s->weapon, "setText:", tx);
        }
    }
}

// 样式3 的弧线：在目标进程里造一条 UIBezierPath，再把它的 CGPath 塞给 CAShapeLayer。
// 血量不变就不重建（造路径要十来条远程消息）。
- (void)buildRingPath:(JFSlot *)s rc:(RemoteCall *)rc radius:(CGFloat)R hp:(float)hp {
    [self buildArcInto:s->ringLayer slot:s rc:rc radius:R frac:hp];
}

// ★ v60：把任意弧线层设成"从 sweep/360 到 sweep"这一段（直装同一套角度），
//   血环用 R、护甲内弧用 R-7，两条弧叠在同一个容器里 → 护甲看起来是"嵌"在环里。
- (void)buildArcInto:(uint64_t)layer slot:(JFSlot *)s rc:(RemoteCall *)rc
              radius:(CGFloat)R frac:(float)hp {
    if (!layer) return;
    uint64_t bpCls = jfUICls(rc, "UIBezierPath");
    if (!bpCls) return;
    uint64_t path = jfUIGetObj(rc, bpCls, "bezierPath");
    if (!path) return;
    CGPoint c = CGPointMake(R, R);
    double r  = (double)(R - 2.5);
    // ★ 样式2 统一角度规则：终点钉在 12 点（-π/2），起点随扣血顺时针后移。
    double sweep = 2.0 * M_PI * (double)(hp > 0.995f ? 0.995f : hp);
    double a0 = -M_PI_2 + (2.0 * M_PI - sweep);
    double a1 = -M_PI_2 + 2.0 * M_PI;
    BOOL cw = YES;
    uint64_t sel = jfUISel(rc, "addArcWithCenter:radius:startAngle:endAngle:clockwise:");
    if (!sel) return;
    JFUIArg args[5] = {
        jfUIArg(&c, sizeof(c)), jfUIArg(&r, sizeof(r)),
        jfUIArg(&a0, sizeof(a0)), jfUIArg(&a1, sizeof(a1)), jfUIArg(&cw, sizeof(cw))
    };
    if (!jfUIInvoke(rc, path, sel, args, 5, NULL, 0)) return;
    uint64_t cg = jfUIGetObj(rc, path, "CGPath");
    if (cg) jfUISetU64(rc, layer, "setPath:", cg);
}

// v186：整圈（FOV 圈 / 触摸点）。半径变了才重建。
- (void)buildCirclePath:(uint64_t)shape rc:(RemoteCall *)rc radius:(CGFloat)R {
    if (!shape || !rc) return;
    uint64_t bpCls = jfUICls(rc, "UIBezierPath");
    if (!bpCls) return;
    uint64_t path = jfUIGetObj(rc, bpCls, "bezierPath");
    if (!path) return;
    CGPoint c = CGPointMake(R, R);
    double r  = (double)R;
    double a0 = 0.0;
    double a1 = 2.0 * M_PI * 0.999;
    BOOL cw = YES;
    uint64_t sel = jfUISel(rc, "addArcWithCenter:radius:startAngle:endAngle:clockwise:");
    if (!sel) return;
    JFUIArg args[5] = {
        jfUIArg(&c, sizeof(c)), jfUIArg(&r, sizeof(r)),
        jfUIArg(&a0, sizeof(a0)), jfUIArg(&a1, sizeof(a1)), jfUIArg(&cw, sizeof(cw))
    };
    if (!jfUIInvoke(rc, path, sel, args, 5, NULL, 0)) return;
    uint64_t cg = jfUIGetObj(rc, path, "CGPath");
    if (cg) jfUISetU64(rc, shape, "setPath:", cg);
}

#pragma mark - v184：射线 / 预警几何

// 斜线矩阵：把画布原点那个 2×2 小方块变成 (x0,y0)→(x1,y1) 的线。
//   T = 平移(中点) · 旋转(θ) · 缩放(长度/2, 1)
// CGAffineTransformMake(a,b,c,d,tx,ty) 按列向量解释就是：
//   x' = a·x + c·y + tx,  y' = b·x + d·y + ty
// 所以 a=cosθ·(len/2), b=sinθ·(len/2), c=-sinθ, d=cosθ 正好是"先缩放再旋转再平移"。
static CGAffineTransform jfLineMatrix(CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1) {
    CGFloat dx = x1 - x0, dy = y1 - y0;
    CGFloat len = sqrt(dx * dx + dy * dy);
    if (len < 1.0) len = 1.0;
    CGFloat a = atan2(dy, dx);
    CGFloat ca = cos(a), sa = sin(a);
    return CGAffineTransformMake(ca * len * 0.5, sa * len * 0.5, -sa, ca,
                                 (x0 + x1) * 0.5, (y0 + y1) * 0.5);
}

// 箭头矩阵：绕自己中心转 a 弧度，再平移到 (px,py)；sc = 大小系数
static CGAffineTransform jfArrowMatrix(CGFloat px, CGFloat py, CGFloat a, CGFloat sc) {
    CGFloat ca = cos(a) * sc, sa = sin(a) * sc;
    return CGAffineTransformMake(ca, sa, -sa, ca, px, py);
}

// 屏幕外预警：三角贴边 + 距离文字
// ★ v228.0：**"被瞄"提示**（屏幕正上方一行）—— 真正的预警，不是"屏幕外敌人指示"。
//   jfWorldPlayers 里已经算好每个敌人的 aimingAtMe（他的 ControlRotation 是否指向我），
//   这里只负责把它画出来。
- (void)drawAimedWarning:(const JFPlayerData *)ps n:(int)n W:(CGFloat)W {
    if (!ps || n <= 0) return;
    int aimed = 0;
    char who[40] = {0};
    for (int i = 0; i < n && i < kMaxPlayers; i++) {
        if (!ps[i].valid || ps[i].local || !ps[i].aimingAtMe) continue;
        aimed++;
        if (!who[0] && ps[i].name[0]) snprintf(who, sizeof(who), "%s", ps[i].name);
    }
    if (aimed <= 0) return;
    char wb[96];
    if (who[0]) snprintf(wb, sizeof(wb), "⚠ %d 人在瞄你（%s）", aimed, who);
    else        snprintf(wb, sizeof(wb), "⚠ %d 人在瞄你", aimed);
    jfHostText(wb, W * 0.5f, 6.0f, 15.0f, 0xFFFFFFFFu, 0xFF0000E6u, YES);
}

- (void)warnSlot:(JFSlot *)s rc:(RemoteCall *)rc p:(JFPlayerData *)p
              cam:(const float *)cam yawDeg:(float)yawDeg
                W:(CGFloat)W H:(CGFloat)H vis:(int)vis {
    if (!s || !s->warn) return;

    float yaw = yawDeg * (float)M_PI / 180.0f;
    float dx = p->pos[0] - cam[0], dy = p->pos[1] - cam[1];
    float cy = cosf(yaw), sy = sinf(yaw);
    float fv =  dx * cy + dy * sy;      // 正前方分量
    float rv = -dx * sy + dy * cy;      // 右手分量
    float ang = atan2f(-fv, rv);        // 屏幕角：正前=向上（-y）

    float r = _warnRange * 4.0f * (_warnScale > 0.1f ? _warnScale : 1.0f);
    float rmax = fminf((float)W, (float)H) * 0.46f;
    if (r > rmax) r = rmax;
    if (r < 40.0f) r = 40.0f;

    CGFloat px = (CGFloat)W * 0.5f + cosf(ang) * r;
    CGFloat py = (CGFloat)H * 0.5f + sinf(ang) * r;

    if (jfUIAffinePost(rc, &s->warnInv, jfArrowMatrix(px, py, ang, 1.0f))) {
        if (!s->warnShown) { jfUISetU64(rc, s->warn, "setHidden:", 0); s->warnShown = 1; }
    }

    // 颜色：残血橙 / 看得见绿 / 看不见红（直装版 0x153a6c 那一段）
    {
        int st = 0;
        if (p->hpMax > 1.0f && p->hp / p->hpMax <= 0.5f) st = 2;
        else if (vis > 0) st = 1;
        if (st != s->warnLastVis) {
            s->warnLastVis = st;
            uint64_t col = (st == 2) ? g_col.orange : (st == 1 ? g_col.green : g_col.hpRed);
            if (col) jfUISetU64(rc, s->warn, "setTextColor:", col);
        }
    }

    // 距离文字（不跟着三角转，不然会倒过来）
    if (s->warnLab) {
        CGRect fr = CGRectMake(roundf(px - 30.f), roundf(py + 11.f), 60.f, 16.f);
        BOOL first = !s->warnLabShown;
        if (first) {
            jfUIFrameSet(rc, &s->warnLabFrame, fr);
            jfUISetU64(rc, s->warnLab, "setHidden:", 0);
            s->warnLabShown = 1;
        } else {
            jfUIFramePost(rc, &s->warnLabFrame, fr);
        }
        int m = (int)(sqrtf(dx * dx + dy * dy) / 100.0f + 0.5f);
        if (m != s->warnLastM) {
            s->warnLastM = m;
            char buf[16];
            snprintf(buf, sizeof(buf), "%dm", m);
            uint64_t tx = jfUIString(rc, buf);
            if (tx) jfUISetU64(rc, s->warnLab, "setText:", tx);
        }
    }
}

#pragma mark - v206：位图模式（一帧一张图）

// ★ v207：直装源码 esp.mm 的队伍配色（ABGR，原样搬）
static const uint32_t kTeamSolid[7] = {
    0xEE2AB1C4, 0xEE449160, 0xEE5C9431, 0xEE8F6C49, 0xEE894452, 0xEE803D85, 0xEE3C4491
};
static const uint32_t kTeamGlass[7] = {
    0xBE469EA6, 0xBE56944B, 0xBE688F39, 0xBEA68B6F, 0xBEA35C74, 0xBE91468D, 0xBE484AA5
};

// 队伍色（和旧版 teamColor: 的七色轮转一致，只是换成 RGB）
static void jfTeamRGB(int team, CGFloat *r, CGFloat *g, CGFloat *b) {
    if (!r || !g || !b) return;
    if (team < 0) team = 0;
    switch (team % 7) {
        case 0:  *r = 1.00; *g = 0.58; *b = 0.00; break;   // orange
        case 1:  *r = 0.10; *g = 1.00; *b = 0.20; break;   // green
        case 2:  *r = 1.00; *g = 1.00; *b = 1.00; break;   // white
        case 3:  *r = 1.00; *g = 0.90; *b = 0.10; break;   // yellow
        case 4:  *r = 1.00; *g = 0.23; *b = 0.19; break;   // red
        case 5:  *r = 0.30; *g = 0.80; *b = 1.00; break;   // cyan
        default: *r = 1.00; *g = 0.23; *b = 0.19; break;
    }
}

- (BOOL)imgMode { return _imgMode; }

- (void)setImgMode:(BOOL)v {
    // ★ 必须整段拿 ESP 锁：这个 setter 是按钮线程调的，tick 可能正在 jfImgBegin
    //   往 im->ctx / im->mirror 里画 —— 那边 detach 先把内存 free 掉就是 use-after-free。
    JF_ESP_LOCK();
    if (_imgMode == v) { JF_ESP_UNLOCK(); return; }
    _imgMode = v;
    _imgDead = NO;
    _imgFailT = 0;
    _imgMiss = 0;
    RemoteCall *rc = [self sbIfFresh];
    if (!v) {
        // 切回旧视图模式：位图那层藏掉（不 release），槽位全部重建
        if (rc && jfUIAlive(rc)) jfImgHide(rc, &_img);
        jfImgDetach(&_img);
        for (int i = 0; i < kMaxSlots; i++) memset(&_slots[i], 0, sizeof(_slots[i]));
        _slotCount = 0;
    } else {
        if (rc && jfUIAlive(rc)) jfImgHide(rc, &_img);
        jfImgDetach(&_img);
        // 切回位图：旧视图模式建的那堆槽要藏掉，否则两层叠着画
        for (int i = 0; i < kMaxSlots; i++) {
            if (_slots[i].box && rc && jfUIAlive(rc)) {
                jfUISetU64(rc, _slots[i].box, "setHidden:", 1);
                if (_slots[i].outline) jfUISetU64(rc, _slots[i].outline, "setHidden:", 1);
                if (_slots[i].outlineSh) jfUISetU64(rc, _slots[i].outlineSh, "setHidden:", 1);
            }
            memset(&_slots[i], 0, sizeof(_slots[i]));
        }
        _slotCount = 0;
    }
    JF_ESP_UNLOCK();
}

// 把覆盖层挂到**游戏进程**的窗口上（不在 SpringBoard 建窗）。
// 为什么：v206/v207 在 SB 里建了一个全屏 UIWindow，windowLevel 高过一切 ——
// 它把**整个系统**的触摸都吃掉了（连划到别的 app 都点不动，只能等注销）。
// 同一个窗口里 userInteractionEnabled=NO 也救不了，因为窗口服务器已经把触摸投给它了。
// 放进游戏进程的窗口里就完全没有这个问题：同进程 hitTest 遇到 userInteraction=NO 的视图
// 会正常往下传给游戏的控件；而且最坏也只是游戏崩，不是整机注销。
- (BOOL)gameHostEnsure:(RemoteCall *)rcCV {
    if (!rcCV || !jfUIAlive(rcCV) || !rcCV.trojanMem) return NO;
    if (_gameRoot && _gamePid == (int)rcCV.pid) return YES;

    _gameRoot = 0; _gameWin = 0; _gamePid = 0;
    uint64_t appCls = jfUICls(rcCV, "UIApplication");
    if (!appCls) return NO;
    uint64_t app = jfMsg(rcCV, appCls, "sharedApplication", 0, 0, 0, 0);
    if (!app) return NO;

    uint64_t win = jfUIGetObj(rcCV, app, "keyWindow");
    if (!win) {
        uint64_t wins = jfUIGetObj(rcCV, app, "windows");
        uint64_t cnt = wins ? jfUIGetU64(rcCV, wins, "count") : 0;
        if (cnt > 0) win = jfUIGetObj(rcCV, wins, "firstObject");
    }
    if (!win) { [self step:@""]; return NO; }

    CGRect b = CGRectMake(0, 0, 0, 0);
    if (!jfUIGetRect(rcCV, win, "bounds", &b) || b.size.width < 8 || b.size.height < 8) {
        [self step:@""];
        return NO;
    }
    // ★ v228.13：**画布尺寸必须是正常数**。这个 bounds 是跨进程读回来的 double ——
    //   读歪一格就是 1e300/NaN，然后 jfHostSetCanvas 把它存成画布尺寸，
    //   于是**这一帧所有图元的坐标都变成 NaN**（一次性送几千个坏图元，正是 jf_run 37 里那种爆发）。
    if (!isfinite((double)b.size.width) || !isfinite((double)b.size.height) ||
        b.size.width > 10000.0 || b.size.height > 10000.0) {
        [self step:@"",
              (double)b.size.width, (double)b.size.height];
        return NO;
    }
    uint64_t vc = jfUIGetObj(rcCV, win, "rootViewController");
    uint64_t root = vc ? jfUIGetObj(rcCV, vc, "view") : 0;
    if (!root) root = win;

    _gameWin = win;
    _gameRoot = root;
    _gamePid = (int)rcCV.pid;
    _gameW = b.size.width;
    _gameH = b.size.height;
    [self step:@"",
          _gamePid, (unsigned long long)win, (unsigned long long)root,
          (double)_gameW, (double)_gameH];
    return YES;
}

// 位图通道就绪？失败会节流（3 秒一次），连续失败就本次不再试
- (BOOL)imgReady:(RemoteCall *)rc W:(CGFloat)W H:(CGFloat)H {
    if (!_imgMode) return NO;
    if (_imgDead) return NO;
    if (!rc || !_gameRoot || _gamePid != (int)rc.pid) return NO;
    if (_img.ok && _img.pid == (int)rc.pid && _img.container == _gameRoot
        && fabs((double)(_img.W - W)) < 0.5 && fabs((double)(_img.H - H)) < 0.5) return YES;
    if (_img.ok) {
        if (_img.pid == (int)rc.pid) jfImgHide(rc, &_img);
        jfImgDetach(&_img);
    }

    CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
    if (_imgFailT > 0 && t - _imgFailT < 3.0) return NO;

    float sc = (_imgScale > 0.6f) ? _imgScale : 2.0f;
    NSString *why = nil;
    [[JFCore shared] pinCodeVTarget];
    BOOL ok = jfImgAttach(rc, &_img, _gameRoot, W, H, sc, &why);

    if (!ok) {
        _imgFailT = t;
        _imgMiss++;
        [self step:@"", why ?: @"未知"];
        [self step:@""];
        if (_imgMiss >= 3) {
            _imgDead = YES;
            [self step:@"", _imgMiss];
        }
        return NO;
    }
    _imgMiss = 0;
    _imgFailT = 0;
    _imgStatT = 0;
    _imgSlow = 0;
    [self step:@"",
          (double)W, (double)H, (double)sc, _img.pxW, _img.pxH,
          (double)_img.bytes / 1048576.0, jfImgPages(&_img)];
    return YES;
}

// 位图通道自己挂了（连续写失败）→ 退回旧视图模式，并且**当帧就不再发消息**
- (void)imgBroke:(RemoteCall *)rc why:(NSString *)why {
    _img.ok = 0;
    if (_imgMode) {
        _imgMode = NO;
        _imgDead = YES;
        [self step:@"", why ?: @"写不进去"];
        [self step:@""];
        RemoteCall *r2 = rc ?: [self sbIfFresh];
        if (r2 && jfUIAlive(r2)) jfImgHide(r2, &_img);
        jfImgDetach(&_img);
    }
}

- (int)imgFrame:(RemoteCall *)rc W:(CGFloat)W H:(CGFloat)H
            cam:(const float *)cam rot:(const float *)rot
           tanH:(float)tanH tanV:(float)tanV
             ps:(JFPlayerData *)ps n:(int)n {
    if (![self imgReady:rc W:W H:H]) return 0;
    if (_img.hidden) jfImgShow(rc, &_img);

    // ★ 位图提交节流：120Hz 下每秒要新建 120 张 CGImage + 120 张 3MB 纹理，
    //   render server 扛不住（几十秒后就是一次莫名其妙的重启/注销）。60Hz 足够。
    CFTimeInterval now0 = CFAbsoluteTimeGetCurrent();
    double hz = (_imgHz > 1.0) ? _imgHz : 60.0;
    if (_imgLastT > 0 && (now0 - _imgLastT) < (1.0 / hz)) return _imgStatBoxes;
    _imgLastT = now0;

    CFTimeInterval t0 = now0;
    jfImgBegin(&_img);

    // ── 准心 / FOV 圈 / 触摸点（esp 的 drawRect 里没有准心，FOV 圈是另画的，照旧）──
    {
        CGFloat cx = W * 0.5f, cy = H * 0.5f;
        if (_fovCircle) {
            float r = jfFovRingRadius((double)H, _aimFov);      // ★ v218.1 抽到 JFProj.h（可单测）
            jfImgArc(&_img, cx, cy, r, 0, (CGFloat)(M_PI * 2.0), 0xE6FFFFFF, 1.5f);
        }
        if (_showTouchPt) {
            CGFloat px = cx, py = cy;
            if (_touchDown) {
                CGFloat gw = W, gh = H;
                RemoteCall *rcCV = (RemoteCall *)[[JFCore shared] rcCodeV];
                if (rcCV && jfUIAlive(rcCV)) jfTouchWindowSize(rcCV, &gw, &gh);
                // ★ v219.0：游戏窗口 → 画布（jfGameToCanvas，和上面那条互为逆运算）
                double pxc = 0, pyc = 0;
                jfGameToCanvas((double)W, (double)H, (double)gw, (double)gh,
                               (double)_touchPt.x, (double)_touchPt.y, &pxc, &pyc);
                px = (float)pxc; py = (float)pyc;
            }
            float r = 9.0f * _touchSize;
            if (r < 3.f) r = 3.f;
            jfImgArc(&_img, px, py, r, 0, (CGFloat)(M_PI * 2.0), 0xE635FF33, 2.0f);
        }
    }

    // ★ v228.24：**骨骼读取从"每 8 帧"改成"每 4 帧"**（用户："有方框标签但没骨骼，若隐若现"）。
    //   8 帧 @30Hz = 每 0.27 秒才更新一次骨骼；人物走动时骨骼位置和框（每帧算）不同步，
    //   视觉上就是"骨骼跟不上/时不时没有"。
    // ★ v228.58：**骨骼读取改成每帧都试**（用户："必须看到之后此后才会有骨骼"）。
    //   根因：`comp+0x830`（CachedComponentSpaceTransforms）只在**这个模型被渲染时**才更新；
    //   隔墙/刚进视野时它是空的 → 读不到 → 我们只每 4 帧试一次，等于要等更久。
    //   现在每帧都试一次（读失败很快返回，代价很低），一旦这个模型被渲染过就立刻拿到骨骼。
    //   同时 `_bw` 缓存继续保留：读不到就用上一次的好骨骼，绝不清空。
    BOOL boneNow = YES;
    (void)_bwTick;
    int shown = 0;

    // ★ v225.7：**把"这一帧到底画了谁"打出来**（5 秒一次）。
    //   用户截图有 4~6 个框，但日志里玩家表只有 1 条（自己）—— 说明画的是残留/假数据。
    //   这一段会把每个被画的玩家的 name/pawn/pos/hp 原样打出来，一眼看出数据从哪来。
    {
        static double sWhoT = 0;
        double wt = CFAbsoluteTimeGetCurrent();
        if (wt - sWhoT > 5.0) {
            sWhoT = wt;
            NSMutableString *who = [NSMutableString string];
            int cnt = 0;
            for (int wi = 0; wi < n && wi < kMaxPlayers; wi++) {
                if (!ps[wi].valid) continue;
                cnt++;
                if (cnt <= 6) {
                    [who appendFormat:@"[%d]name='%s' pawn=0x%llX hp=%.0f/%.0f 甲=%.0f/%.0f pos=(%.0f,%.0f,%.0f) ",
                        wi, ps[wi].name, (unsigned long long)ps[wi].pawn,
                        (double)ps[wi].hp, (double)ps[wi].hpMax,
                        (double)ps[wi].shield, (double)ps[wi].shieldMax,
                        (double)ps[wi].pos[0], (double)ps[wi].pos[1], (double)ps[wi].pos[2]];
                }
            }
            // ★ v228.40：**关卡遮挡链路探针**（每 15 秒一次，验证 PersistentLevel/Actors/静态几何）
            {
                static double sLvlT = 0;
                double tnL = CFAbsoluteTimeGetCurrent();
                if (tnL - sLvlT > 15.0) {
                    sLvlT = tnL;
                    uint64_t w0 = [[JFCore shared] uworldAddr];
                    if (w0) {
                        char lb[400] = {0};
                        int okL = jfWorldLevelProbe(w0, lb, sizeof(lb));
                        [self step:@"", okL ? @"✅" : @"⚠️", lb];
                        // ★ v228.55：换世界/首次 → 建遮挡 AABB 表（只建一次，之后每帧只做 slab test）
                        // ★ v228.56：**每 1 秒重建一次**（烟/技能会移动，静态表做不到）。
                        //   建表代价：遍历 Actors 读 Bounds（最多 4000 个，400m 内过滤），
                        //   1 秒一次完全可以接受；每帧只做 slab test。
                        {
                            static double sOccT = 0;
                            double tnO = CFAbsoluteTimeGetCurrent();
                            if (jfWorldOcclusionWorld() != w0 || jfWorldOcclusionBoxCount() <= 0 || tnO - sOccT > 1.0) {
                                sOccT = tnO;
                                // 先用一个有效玩家标定 Bounds 偏移（一次就够）
                                for (int q = 0; q < n; q++) {
                                    if (ps[q].valid && ps[q].pawn) {
                                        jfWorldCalibBounds(ps[q].pawn, ps[q].pos);
                                        break;
                                    }
                                }
                                char ob[220] = {0};
                                int nb = jfWorldBuildOcclusionAt(w0, cam, ob, sizeof(ob));
                                [self step:@"", nb > 0 ? @"✅" : @"⚠️", ob];
                            }
                        }
                    }
                }
            }
            [self step:@"", n, cnt,
                  cnt ? who : @"(没有可画的)"];
        }
    }

    // ★ v228.13：位图这条路也用同一个 zFix —— 换世界一样要清零重标
    jfZFixBindWorld([[JFCore shared] uworldAddr]);

    for (int i = 0; i < kMaxSlots; i++) {
        JFSlot *s = &_slots[i];
        s->visible = 0;
        JFPlayerData *p = (i < n) ? &ps[i] : NULL;
        if (!p || !p->valid || p->local) continue;
        // ★ v227.1：**血量/死亡判定统一由 JFWorld 算（p->dead）**，这里只消费。
        //   以前这里自己判 `hpMax>1 && hp<=0.01`，依赖"hp 恰好读不到时 hp 也是 0"这个巧合；
        //   现在 JFWorld 把三件事分开了：
        //     hpOk=1 → 血真的读到了（MaxHP ∈ [1,10000]）
        //     dead=1 → hpOk && hp<=0.01，或 PawnState 枚举「学到过的」死亡值
        //   所以这里写：
        //     · dead            → 不画（用户要求"死人别出框"）
        //     · !hpOk && !dead  → 照样画（**严禁**"血量读不到就全员不画"）
        if (p->dead) continue;
        //    判死的含义没变：**血量读到了、而且确实是空的" = 死人** —— 所以不画。
        if (!p->hpOk && p->hpMax > 1.0f && p->hp <= 0.01f) continue;   // 老判据兜底（行为不变）

        float ddx = p->pos[0] - cam[0], ddy = p->pos[1] - cam[1], ddz = p->pos[2] - cam[2];
        float wdist = sqrtf(ddx * ddx + ddy * ddy + ddz * ddz) / 100.0f;
        // ★ v228.12：**距离过滤也加 5% 滞后**（人在最大距离边界来回走时别闪）
        if (wdist > _maxDist + ((s->visible || s->shown) ? _maxDist * 0.05f : 0.f)) continue;

        // ── 可见性：看不见红 / 看得见绿（和 esp.mm 一样，只要在画就去判）──
        int vis = 1;
        // ★ v228.93：**客户端 PVS 优先**（游戏自己判定"看不见"并把 actor 隐藏的那张表）
        if (jfWorldPVSHiddenContains(p->pawn, NULL)) {
            vis = 0;
            s->lastVis = 0;
            _visUntil[i] = 0;
            goto vis_done_v22893;
        }
        if (!g_losOff && _losRC && jfUIAlive(_losRC) && _losPC) {   // ★ v213：常开
            CFAbsoluteTime tn = CFAbsoluteTimeGetCurrent();
            JFLoS *L = &g_los[i];
            if (L->pawn != p->pawn || !L->known || tn - L->t > (_losHz > 0.05 ? _losHz : 0.25)) {
                L->pawn = p->pawn;
                L->t = tn;
                L->known = 1;
                L->v = [self losCheck:_losRC pc:_losPC pawn:p->pawn] ? 1 : 0;
            }
            // ★ v8：**不再用自建遮挡表判红**（用户："可见性判断就是不能用"）。
            //   只在"游戏自己把这个 actor 隐藏了"时判不可见（PVS 真值），其余一律可见。
            if (jfWorldPVSHiddenContains(p->pawn, NULL)) vis = 0;
            else vis = 1;
            (void)L;
        }
        s->lastVis = vis;
        {
            static int sPvsHit = 0, sPvsAll = 0, sLog = 0;
            sPvsAll++;
            if (vis == 0) sPvsHit++;
            if (sPvsAll >= 200 && sLog < 6) {
                sLog++;
                [self step:@"",
                      sPvsHit, sPvsAll];
                sPvsHit = 0; sPvsAll = 0;
            }
        }
vis_done_v22893:;

        // ── 骨骼（每 8 帧读一次世界坐标，画之前用当前相机重投）──
        if (boneNow) {
            if (_boxPawn[i] != p->pawn) {                 // 换人了才清
                for (int k = 0; k < 19; k++) _bwOK[i][k] = NO;
            }
            // ★ v228.6：**这是"隔墙骨骼缩成一块"的真正元凶 —— 用错了偏移**。
            //
            //   老代码是硬编码：`arr = *(pawn+0x2C0) + 0x1B0`。
            //   而 IDA 实证 + 我们自己的 jfWorldReadBones 用的是：
            //       comp = *(pawn + 0x328)          // ACharacter::Mesh（反射记录 0x1094f0138）
            //       arr  = *(comp  + 0x830)          // CachedComponentSpaceTransforms（0x820 是父相对！）
            //   两者完全是不同字段 —— `+0x1B0` 读到的是别的 TArray（屏幕包围盒/上一帧缓存一类），
            //   被墙挡住时它不更新/被压缩 → **骨骼缩成一团**；看得见时它有值 → 骨骼正常。
            //   这正好对上用户的话："就是隔墙才会这样，看得见的骨骼不会缩"。
            //
            //   现在统一走 jfWorldReadBones（内部有 Mesh 双候选 + 空间自检 + 世界坐标换算）。
            {
                float bones[19][3];
                char bk[160] = {0};
                // ★ v228.10：用 Checked 版 —— 骨点退化（一堆默认值挤在一起）时**不覆盖缓存**，
                //   这样被墙挡住时保留上一次看到的正常骨骼（解决"缩骨功"）。
                int got = jfWorldReadBonesChecked(p->pawn, bones, bk, sizeof(bk));
                // ★ v228.25：骨骼读到且非退化 = 这个人在被渲染 = 可见（可见性判据用）
                if (got > 0 && i < kMaxSlots) _boneFreshT[i] = CFAbsoluteTimeGetCurrent();
                if (got <= 0) {
                    static int g_degenLog = 0;
                    if (g_degenLog++ < 4)
                        [self step:@"", bk[0] ? [NSString stringWithUTF8String:bk] : @"不可用"];
                }
                if (got > 0) {
                    int good = 0;
                    for (int k = 0; k < 19; k++) {
                        float w[3] = { bones[k][0], bones[k][1], bones[k][2] };
                        if (!isfinite(w[0]) || !isfinite(w[1]) || !isfinite(w[2])) continue;
                        // 世界坐标量级校验：UE 世界地图一般 |x|,|y| < 200000，|z| < 20000
                        if (fabsf(w[0]) > 2.0e5f || fabsf(w[1]) > 2.0e5f || fabsf(w[2]) > 2.0e4f) continue;
                        _bw[i][k][0] = w[0]; _bw[i][k][1] = w[1]; _bw[i][k][2] = w[2];
                        _bwOK[i][k] = YES;
                        good++;
                    }
                    // 质量闸：至少要 8 根有效骨，否则这次数据不信（保留上一轮的）
                    if (good < 8) {
                        // 什么都不做 → 沿用 _bw/_bwOK 里的旧值
                    }
                }
            }
        }
        CGPoint bs[19];
        BOOL bsOK[19];
        for (int k = 0; k < 19; k++) {
            bsOK[k] = NO;
            if (!_bwOK[i][k]) continue;
            float sx = 0, sy = 0, dd = 0;
            if (jfW2S(_bw[i][k], cam, rot, tanH, tanV, W, H, &sx, &sy, &dd)) {
                // ★ v227.9：**投影后必须在画布附近**，否则丢弃这个骨点。
                //   用户实机"看不见的时候骨骼缩成一团" —— 那是 vz 接近 0 的点被投到
                //   巨大坐标上（或者一堆点都挤在屏幕边缘），连线就糊成一坨。
                //   这里要求落在 [-W, 2W] × [-H, 2H] 内才认，超出就当这个点没读到。
                // ★ v228.5：**放宽到 [-4W,5W]×[-4H,5H] 且 dd>5**。
                //   v227.9 用的 [-W,2W]×[-H,2H] + dd>20 太狠：隔着墙/远距离的人
                //   一多半骨点被丢，剩下的挤在一起 → 用户看到的"骨骼锁成一块、
                //   框和标签也没了"（框靠骨骼兜底，骨点全丢就没锚点）。
                if (sx > -(float)W * 4.f && sx < (float)W * 5.f &&
                    sy > -(float)H * 4.f && sy < (float)H * 5.f && dd > 5.f) {
                    bs[k] = CGPointMake(sx, sy);
                    bsOK[k] = YES;
                }
            }
        }

        // ── 身体锚点 = 脚（角色原点投影）；头锚点 = 头骨（没有就用 +90cm 那点）──
        float fx = 0, fy = 0, e1 = 0;
        // ★ v228.2：**脚/头的锚点用真实胶囊半高**（蹲下跟随）。
        //   以前固定 kCharHalf=90cm，蹲下的人框就一半罩在腿上、一半飘在空中。
        //   bone-order 实证：actor+0x338 → +0x530 = CapsuleHalfHeight（站 ~88 / 蹲 ~55）。
        // ★ v228.5：**框锚点三级兜底**（用户："没开骨骼就完全绘制不到这人"）。
        //   p->pos 的语义（脚底 / 胶囊中心）在不同链路可能不一样，减错 88cm 就投到地下 → 失败。
        //   所以依次试：① pos ± 胶囊半高  ② pos 本身当地面  ③ 骨骼头点
        float capHalf = jfWorldCapsuleHalf(p->pawn, NULL);
        // ★ v228.7：范围收紧到 40~110（读到 5000 这种垃圾时不会把锚点甩到地下）
        float useHalf = (capHalf > 40.f && capHalf < 110.f) ? capHalf : kCharHalf;
        // ★ v228.11：**把 zFix 用上**（以前只记录不应用）。
        //   `pos.z` 到底是脚底还是胶囊中心，各链路不一致；骨骼标定学出来的差值
        //   （实机 -52~-103）就是它俩的偏移。加到锚点上，框才贴人。
        float pz = p->pos[2] + (g_posZFixN > 0 ? g_posZFix : 0.f);
        float fw[3] = { p->pos[0], p->pos[1], pz - useHalf };
        BOOL footOk = jfW2S(fw, cam, rot, tanH, tanV, W, H, &fx, &fy, &e1);
        float hx = 0, hy = 0, e2 = 0;
        float hw2[3] = { p->pos[0], p->pos[1], pz + useHalf };
        BOOL headOk = jfW2S(hw2, cam, rot, tanH, tanV, W, H, &hx, &hy, &e2);
        if (!footOk || !headOk) {
            // ② pos 本身当脚底（不加不减）
            float fw2b[3] = { p->pos[0], p->pos[1], p->pos[2] };
            float f2x = 0, f2y = 0, e2b = 0;
            if (jfW2S(fw2b, cam, rot, tanH, tanV, W, H, &f2x, &f2y, &e2b)) {
                if (!footOk) { fx = f2x; fy = f2y; footOk = YES; }
                if (!headOk) {
                    float h2[3] = { p->pos[0], p->pos[1], p->pos[2] + useHalf * 2.f };
                    float h2x = 0, h2y = 0, e2c = 0;
                    if (jfW2S(h2, cam, rot, tanH, tanV, W, H, &h2x, &h2y, &e2c)) {
                        hx = h2x; hy = h2y; headOk = YES;
                    }
                }
            }
        }
        if (bsOK[0]) { hx = (float)bs[0].x; hy = (float)bs[0].y; headOk = YES; }
        if (!footOk && !headOk) {
            // ★ v228.7：**兜底顺序**（用户："不开骨骼就完全绘制不到这人"）
            //   ① 骨骼头点  ② 骨骼任意有效点  ③ 都失败 → 直接 continue（人确实在身后/屏外）
            int picked = -1;
            if (bsOK[0]) picked = 0;
            if (picked < 0) {
                for (int k7 = 1; k7 < 19; k7++) if (bsOK[k7]) { picked = k7; break; }
            }
            if (picked >= 0) {
                hx = (float)bs[picked].x;
                hy = (float)bs[picked].y - (picked == 0 ? 0.f : 40.f);
                headOk = YES;
            } else {
                continue;      // 连一个骨点都投不出来 → 这个人在身后/超远，交给预警
            }
        }
        if (!footOk) { fx = hx; fy = hy + 62.f; }            // 脚投不出来就拿头往下顶一段
        if (!headOk) { hx = fx; hy = fy - 62.f; }
        // ★ v228.12：**屏外判定加滞后**（用户："框一闪一闪的，一超过某段距离/视角变了"）。
        //   以前是 `-80 / W+80` 一过界就 continue → 人贴着屏幕边缘来回走时框整帧消失/出现 → 闪。
        //   现在按"上一次是否在画"给不同的边界：在画时允许超出 160，没在画时 80 才算进来。
        {
            CGFloat om = (s->visible || s->shown) ? 160.f : 80.f;
            if (fx < -om || fx > W + om || fy < -om || fy > H + om) {
                // 屏外：只保留预警（预警要用角度，不需要投影）
                if (_showWarn) [self imgWarn:rc i:i p:p cam:cam yawDeg:rot[1] W:W H:H vis:vis wdist:wdist];
                continue;
            }
        }

        shown++;
        s->visible = 1;
        s->scrX = hx;
        s->scrY = (_aimPart == 1) ? hy + 6.f : (_aimPart == 2) ? fy - 6.f : (hy + fy) * 0.5f;
        s->distM = wdist;
        s->hp01 = (p->hpMax > 1.0f) ? (p->hp / p->hpMax) : 1.0f;
        s->pawn = p->pawn;
        s->aimY[0] = hy;
        s->aimY[1] = hy + (fy - hy) * 0.30f;
        s->aimY[2] = hy + (fy - hy) * 0.45f;

        // ── 方框：底 = 最矮那根脚骨（没有就角色原点），顶 = 头骨 - 头半径*1.15 ──
        float botY = -1e9f;
        // ★ v234：脚骨槽位按拓扑选（名字18槽 14/17，几何19槽 13/16）
        {
            BOOL nm = jfWorldBoneSlotMode() ? YES : NO;
            int f1 = nm ? 14 : 13, f2 = nm ? 17 : 16;
            for (int k = 0; k < 19; k++) {
                if (!bsOK[k]) continue;
                if (k != f1 && k != f2) continue;
                if ((float)bs[k].y > botY) botY = (float)bs[k].y;
            }
        }
        if (botY < -1e8f) botY = fy;
        // ★ v228.22：**头半径照直装写死**：`r = |头.y - 颈.y| * 0.45`，夹 [3.5, 13]。
        //   直装 esp.mm drawSkeleton 原文（_Render 0x156098~0x1560fc 复原）：
        //     "头：圆半径 r = |头.y-颈.y|*0.45 夹 [3.5,13]，圆心 (头.x, 头.y-0.12r)"
        //   我前几版擅自改成"头到最近骨 ×0.42 夹 2~9"——那是自己创新，用户要求照直装。
        float headR = 0.f;
        {
            // ★ v235：颈骨槽位按拓扑选（名字18槽 1=Neck；几何19槽 4=Spine3）
            int neckB = jfWorldBoneSlotMode() ? 1 : 4;
            if (bsOK[0] && bsOK[neckB]) {
                headR = fabsf((float)(bs[0].y - bs[neckB].y)) * 0.45f;
                if (headR < 3.5f) headR = 3.5f;
                if (headR > 13.f)  headR = 13.f;
            }
        }
        float topY;
        if (bsOK[0]) topY = (float)bs[0].y - headR * 1.15f;
        else {
            float wTop[3] = { p->pos[0], p->pos[1], p->pos[2] + 175.f };
            float t2x = 0, t2y = 0, e3 = 0;
            if (jfW2S(wTop, cam, rot, tanH, tanV, W, H, &t2x, &t2y, &e3)) topY = t2y;
            else topY = botY - 100.f;
        }
        float bh = botY - topY;
        if (bh > (float)H * 0.9f) bh = (float)H * 0.9f;
        if (bh < 6.f) bh = 6.f;
        float bw = bh * 0.45f;
        float boxCx = fx;
        CGRect r = CGRectMake(boxCx - bw * 0.5f, topY, bw, bh);
        {   // 平滑（esp.mm 的 JFBoxCache：0.35 阻尼 + 12 帧保底）
            if (_boxLife[i] > 0 && _boxPawn[i] == p->pawn) {
                CGFloat a = 0.35f;
                r = CGRectMake(r.origin.x * (1 - a) + _boxLast[i].origin.x * a,
                               r.origin.y * (1 - a) + _boxLast[i].origin.y * a,
                               r.size.width * (1 - a) + _boxLast[i].size.width * a,
                               r.size.height * (1 - a) + _boxLast[i].size.height * a);
            }
            _boxPawn[i] = p->pawn;
            _boxLast[i] = r;
            _boxLife[i] = 12;
        }

        // ══════ 1. 方框（先 3px 黑垫底，再 1.2px 彩线：看得见绿 / 看不见红）══════
        if (_showBox && r.size.width > 2.f) {
            uint32_t col = vis ? 0xFF32D632u : 0xFF2A2AE6u;
            jfImgStrokeRect(&_img, r.origin.x, r.origin.y,
                            r.origin.x + r.size.width, r.origin.y + r.size.height,
                            0xDC000000u, 3.0f);
            jfImgStrokeRect(&_img, r.origin.x, r.origin.y,
                            r.origin.x + r.size.width, r.origin.y + r.size.height,
                            col, 1.2f);
        }

        // ══════ 2. 射线：屏幕顶中点 → (身体x, 脚y-20)，红 65% ══════
        if (_showLine) {
            // ★ v225.6：同上 —— 从底部中心到框底，别横穿名字
            // ★ v227.7：同上 —— 从天空垂直落到框顶
            // ★ v227.9：起点 = 屏幕中心顶部，全部人往这里连（照直装 esp.mm）
            jfImgStrokeLine(&_img, W * 0.5f, 0.f, fx, fy - 4.f, 0x8C0000FFu, 1.2f);
        }

        // ══════ 3. 骨骼（14 段 + 头圈，和 esp.mm 的 kJFSkelSeg 一模一样）══════
        if (_showBone) {
            // ★ v229.3：**两套拓扑并存**，按 jfWorldBoneSlotMode() 切：
            //   1 = 钢铁侠名字 18 槽（链式相邻 + 骨盆双髋，15 段）
            //   0 = 旧的几何 19 槽（13 段）—— 名字没认出来时走这套，否则点全错位
            // ★ v230.19：**补上 Spine3(2) → 双肩(6/9)** —— 截图里两条手臂和躯干是断开的。
            //   钢铁侠原版就是"链内相邻"，手臂不连躯干；但那样看起来像两条飞出去的线。
            //   这里加两条连接段，17 段。
            static const int kSegNew[17][2] = {
                {0,1},{1,2},{2,3},{3,4},{4,5},
                {6,7},{7,8},
                {9,10},{10,11},
                {12,13},{13,14},
                {15,16},{16,17},
                {5,12},{5,15},
                {2,6},{2,9}
            };
            static const int kSegOld[13][2] = {
                {1,4},{1,5},{5,6},{6,7},{1,8},{8,9},{9,10},
                {4,11},{11,12},{12,13},{4,14},{14,15},{15,16}
            };
            const int (*kSeg)[2] = jfWorldBoneSlotMode() ? kSegNew : kSegOld;
            const int kSegN = jfWorldBoneSlotMode() ? 17 : 13;
            float ymin = 1e9f, ymax = -1e9f;
            int nb = 0;
            for (int k = 0; k < 19; k++) {
                if (!bsOK[k]) continue;
                if (bs[k].y < ymin) ymin = (float)bs[k].y;
                if (bs[k].y > ymax) ymax = (float)bs[k].y;
                nb++;
            }
            if (nb >= 3 && (ymax - ymin) >= 14.f) {
                uint32_t sc = 0xFFFFFFFFu;   // 骨骼白色
                // ★ 骨骼整体跨度太小就不画（隔墙时投影失败点被丢弃，剩下的挤成一团）
                BOOL bboxOK = YES;
                {
                    float bbx0 = 1e9f, bbx1 = -1e9f, bby0 = 1e9f, bby1 = -1e9f;
                    int nbv = 0;
                    for (int k2 = 0; k2 < 19; k2++) {
                        if (!bsOK[k2]) continue;
                        bbx0 = fminf(bbx0, (float)bs[k2].x); bbx1 = fmaxf(bbx1, (float)bs[k2].x);
                        bby0 = fminf(bby0, (float)bs[k2].y); bby1 = fmaxf(bby1, (float)bs[k2].y);
                        nbv++;
                    }
                    if (nbv < 3 || ((bbx1 - bbx0) < 18.f && (bby1 - bby0) < 26.f)) bboxOK = NO;
                }
                // ★ 两遍画法：全部黑底 → 全部彩线（避免后段黑底盖前段彩线，关节发黑）
                int segA[24], segB[24], segN2 = 0;
                if (bboxOK) {
                    for (int q = 0; q < kSegN && segN2 < 24; q++) {
                        int a = kSeg[q][0], b = kSeg[q][1];
                        if (!bsOK[a] || !bsOK[b]) continue;
                        if ((a == 0 && b == 1) || (a == 1 && b == 0)) continue;   // 头→颈走桥
                        float dxq = (float)(bs[a].x - bs[b].x), dyq = (float)(bs[a].y - bs[b].y);
                        float sl = sqrtf(dxq * dxq + dyq * dyq);
                        if (sl < 0.05f) continue;   // ★ v244：只跳过完全重合的点
                        if (sl > (float)H * 1.2f) continue;
                        segA[segN2] = a; segB[segN2] = b; segN2++;
                    }
                    if (!bsOK[6] && bsOK[7] && segN2 < 24) {
                        int sp = bsOK[2] ? 2 : (bsOK[3] ? 3 : 5);
                        if (bsOK[sp]) { segA[segN2] = sp; segB[segN2] = 7; segN2++; }
                    }
                    if (!bsOK[9] && bsOK[10] && segN2 < 24) {
                        int sp = bsOK[2] ? 2 : (bsOK[3] ? 3 : 5);
                        if (bsOK[sp]) { segA[segN2] = sp; segB[segN2] = 10; segN2++; }
                    }
                    if (!bsOK[12] && bsOK[13] && bsOK[5] && segN2 < 24) {
                        segA[segN2] = 5; segB[segN2] = 13; segN2++;
                    }
                    if (!bsOK[15] && bsOK[16] && bsOK[5] && segN2 < 24) {
                        segA[segN2] = 5; segB[segN2] = 16; segN2++;
                    }
                }
                CGFloat hcx = 0, hcy = 0;
                BOOL haveRing = (headR > 0.f);
                if (haveRing) { hcx = bs[0].x; hcy = bs[0].y - headR * 0.12f; }
                int neckB2 = jfWorldBoneSlotMode() ? 1 : 4;
                BOOL haveBridge = haveRing && bsOK[neckB2];
                CGFloat bdx = 0, bdy = 0, blen = 0;
                if (haveBridge) {
                    bdx = (CGFloat)bs[neckB2].x - hcx; bdy = (CGFloat)bs[neckB2].y - hcy;
                    blen = sqrt(bdx * bdx + bdy * bdy);
                    if (blen <= 0.001f) haveBridge = NO;
                }
                // ── 第一遍：黑色垫底 ──
                for (int q = 0; q < segN2; q++)
                    jfImgStrokeLine(&_img, bs[segA[q]].x, bs[segA[q]].y,
                                    bs[segB[q]].x, bs[segB[q]].y, 0xDC000000u, 4.5f);
                if (haveRing)
                    jfImgArc(&_img, hcx, hcy, headR, 0, (CGFloat)(M_PI * 2.0), 0xDC000000u, 4.5f);
                if (haveBridge)
                    jfImgStrokeLine(&_img, hcx + bdx / blen * headR, hcy + bdy / blen * headR,
                                    bs[neckB2].x, bs[neckB2].y, 0xDC000000u, 4.5f);
                // ── 第二遍：彩色线 ──
                for (int q = 0; q < segN2; q++)
                    jfImgStrokeLine(&_img, bs[segA[q]].x, bs[segA[q]].y,
                                    bs[segB[q]].x, bs[segB[q]].y, sc, 2.0f);
                if (haveRing)
                    jfImgArc(&_img, hcx, hcy, headR, 0, (CGFloat)(M_PI * 2.0), sc, 2.0f);
                if (haveBridge)
                    jfImgStrokeLine(&_img, hcx + bdx / blen * headR, hcy + bdy / blen * headR,
                                    bs[neckB2].x, bs[neckB2].y, sc, 2.0f);
            }
        }

        // ══════ 4. 文字层（和 esp.mm 的 drawTarget 逐行对齐）══════
        float hp = s->hp01;
        if (hp < 0) hp = 0;
        if (hp > 1) hp = 1;
        char distStr[24];
        snprintf(distStr, sizeof(distStr), "%.0fM", wdist);
        float arm = p->shield;

        // ★ v228.27：**删掉"甲50"文字**（用户："就是样式2那种设计的样子，不要出现甲50"）。
        //   护甲统一走样式2（卡片）那套橙色条：
        //     · 卡片：血槽右侧接一段橙（0xB41E9BFF）
        //     · 箭头：绿条后面接一段橙
        //     · 血环：内圈 0.72R 橙弧
        //   这段文字是位图路径的遗留，宿主路径从来没有它。现在两条路都不再出现文字。
        (void)arm;
        // 手持武器（贴图 → 文字）
        if (_showWeapon) {
            int wiW = jfWeaponNameIdx(p->weaponId);
            if (wiW >= 0) jfImgText(&_img, kWeaponNames[wiW], fx, fy - 70.f, 14.f,
                                    0xFFFFFFFFu, 0x96000000u, YES);
        }

        // ── 血 / 甲比例（位图路径和宿主路径同一套判据）──
        float ar01b = 0.f;
        if (p->shieldMax > 1e-3f)      ar01b = p->shield / p->shieldMax;
        else if (p->shield > 0.5f)     ar01b = 1.f;      // 有甲但不知上限 → 画满
        else                           ar01b = 0.f;
        if (!isfinite(ar01b) || ar01b < 0.f) ar01b = 0.f;
        if (ar01b > 1.f) ar01b = 1.f;
        BOOL wantHp = _showHp;
        BOOL wantAr = _showArmor;
        // 血/甲都关 → 只画距离（上）+ 名字（下），挂在头骨上方（照源码）
        if (!wantHp && !wantAr) {
            if (_showDist)
                jfImgText(&_img, distStr, hx, hy - 46.f, 18.f, 0xFFFFFFFFu, 0x96000000u, YES);
            if (_showName && p->name[0])
                jfImgText(&_img, p->name, hx, hy - 24.f, 18.f, 0xFFFFFFFFu, 0x96000000u, YES);
            continue;
        }

        // ══════ 样式1：原来的卡片（队伍号/名字/绿血条）+ 绿血条下面一条细橙甲线 ══════
        if (_style == 1) {
            const CGFloat x = hx, y = hy;
            const CGFloat x0 = x - 95.f, y0 = y - 38.f;
            const CGFloat x1 = x0 + 190.f, y1 = y0 + 22.f, y2 = y1 + 7.f;
            int team = (p->team > 0) ? ((p->team - 1) % 7) : 0;
            if (team < 0 || team > 6) team = 0;
            jfImgFillRect(&_img, x0 + 2, y0 + 2, x1 + 2, y2 + 2, 0x69000000u);
            jfImgFillRect(&_img, x0, y0, x1, y1, kTeamGlass[team]);
            jfImgFillRect(&_img, x0, y0, x0 + 50.f, y1, kTeamSolid[team]);
            jfImgStrokeLine(&_img, x0, y0, x1, y0, 0x76FFFFFFu, 1.f);
            jfImgStrokeLine(&_img, x0 + 50.f, y0, x0 + 50.f, y1, 0x3AFFFFFFu, 1.f);
            jfImgFillRect(&_img, x0, y1, x1, y2, 0xF2EFF2EEu);
            if (wantHp && hp > 0.f)
                jfImgFillRect(&_img, x0 + 1.f, y1 + 1.f, x0 + 1.f + 188.f * hp, y2 - 1.f, 0xFF2BD62Bu);
            {
                CGFloat ay0 = y2 + 1.f, ay1 = ay0 + 2.5f;
                jfImgFillRect(&_img, x0 + 1.f, ay0, x0 + 1.f + 188.f, ay1, 0x55FF9A33u);
                if (wantAr && ar01b > 0.f)
                    jfImgFillRect(&_img, x0 + 1.f, ay0, x0 + 1.f + 188.f * ar01b, ay1, 0xFF1E9BFFu);
            }
            jfImgStrokeRect(&_img, x0, y0, x1, y2, 0x96181814u, 1.f);
            {
                int tnum = (p->team > 0) ? ((p->team - 1) % 7 + 1) : 1;
                char num[8]; snprintf(num, sizeof(num), "%02d", tnum);
                CGSize nsz = jfImgTextSize(num, 16.f);
                jfImgText(&_img, num, (float)(x0 + (50.f - nsz.width) * 0.5f), (float)(y0 + 2.f),
                          16.f, 0xFFFFFFFFu, 0x96000000u, NO);
            }
            if (_showName && p->name[0]) {
                CGSize wsz = jfImgTextSize(p->name, 16.f);
                CGFloat left = x0 + 50.f;
                CGFloat mx = left + ((x1 - left) - wsz.width) * 0.5f;
                if (mx < left + 3.f) mx = left + 3.f;
                CGContextSaveGState((CGContextRef)_img.ctx);
                CGContextClipToRect((CGContextRef)_img.ctx,
                                    CGRectMake(left + 2.f, y0, (x1 - 2.f) - (left + 2.f), y1 - y0));
                jfImgText(&_img, p->name, (float)mx, (float)(y0 + 2.f), 16.f,
                          0xFFFFFFFFu, 0x9B000000u, NO);
                CGContextRestoreGState((CGContextRef)_img.ctx);
            }
            if (_showDist) {
                CGSize dsz = jfImgTextSize(distStr, 16.f);
                jfImgText(&_img, distStr, (float)(((x0 + x1) - dsz.width) * 0.5f),
                          (float)(y0 - 21.f), 16.f, 0xFFF7F5F5u, 0xAF000000u, NO);
            }
            continue;
        }

        // ══════ 样式2：顺时针血环 + 内嵌护甲环 ══════
        //   终点固定 12 点；扣血后缺口从 12 点顺时针出现（剩 2/3 血 = 4 点连到 12 点）。
        if (_style == 2) {
            CGFloat cx = hx, cy = hy - 58.f, Rr = 25.f;   // ★ v244：70→58
            if (wantHp) {
                if (hp > 0.f) {
                    float a0 = 0, a1 = 0;
                    jfHpRingArc(hp, &a0, &a1);
                    jfImgArc(&_img, cx, cy, Rr, a0, a1, 0xFF00FF00u, 5.f);
                }
            }
            if (wantAr) {
                CGFloat R2 = Rr * 0.72f;
                if (ar01b > 0.f) {
                    float a02 = 0, a12 = 0;
                    jfHpRingArc(ar01b, &a02, &a12);
                    jfImgArc(&_img, cx, cy, R2, a02, a12, 0xFF1E9BFFu, 3.5f);
                }
            }
            if (_showDist)
                jfImgText(&_img, distStr, cx, (float)(cy - Rr - 32.f), 16.f, 0xFFFFFFFFu, 0x96000000u, YES);
            if (_showName && p->name[0])
                jfImgText(&_img, p->name, cx, (float)(cy + Rr + 4.f), 16.f, 0xFFFFFFFFu, 0x96000000u, YES);
            continue;
        }

        // ══════ 样式 1（HealthStyle==0）：六边形箭头血条（贴方框下沿）══════
        {
            CGFloat barW, barH, cxA, cyA;
            if (r.size.width > 8.f && r.size.height > 8.f) {
                // ★ v228.70：框宽兜底。截图里箭头跑到屏幕左边远处 —— r.size.width 若是 0/巨大，
                //   barW 就跟着爆，cxA 也跟着爆。这里对框宽做硬闸。
                float rwSafe = (float)r.size.width;
                if (!isfinite(rwSafe) || rwSafe < 8.f || rwSafe > 2000.f) rwSafe = 60.f;
                barW = fmaxf(rwSafe * 1.30f, 40.f);
                barH = fmaxf((float)barW * 0.16f, 6.f);
                cxA  = r.origin.x + r.size.width * 0.5f;
                cyA  = r.origin.y + r.size.height + barH * 0.5f + 5.f;
            } else {
                barW = 120.f; barH = 16.f; cxA = fx; cyA = fy - 15.f;
            }
            CGFloat ax = cxA - barW * 0.5f;
            CGFloat tip = barH * 0.5f;
            CGFloat wf = barW * hp;
            // ★ v228.25：**样式1 颜色照直装**：`uint32_t col = gArrowGreen ? 0x64008000u : 0x640000FFu;`
            //   默认（gArrowGreen=NO）是 **半透明红 0x640000FF**（alpha=0x64），不是绿。
            //   我上一版误改成 0x64008000（绿），这里改回直装的默认值。
            uint32_t col = 0x640000FFu;
            CGPoint outline[6] = {
                { ax,             cyA - barH * 0.5f }, { ax + barW,            cyA - barH * 0.5f },
                { ax + barW + tip, cyA },              { ax + barW,            cyA + barH * 0.5f },
                { ax,             cyA + barH * 0.5f }, { ax - tip,             cyA }
            };
            CGPoint filled[6] = {
                { ax,             cyA - barH * 0.5f }, { ax + wf,             cyA - barH * 0.5f },
                { ax + wf + tip,  cyA },               { ax + wf,             cyA + barH * 0.5f },
                { ax,             cyA + barH * 0.5f }, { ax - tip,            cyA }
            };
            jfImgStrokePoly(&_img, outline, 6, col, 2.f);
            jfImgFillPoly(&_img, filled, 6, col);
            if (_showDist) {
                CGSize dsz = jfImgTextSize(distStr, 18.f);
                jfImgText(&_img, distStr, (float)(cxA - dsz.width * 0.5f),
                          (float)(cyA - barH * 0.5f - 24.f), 18.f, 0xFFFFFFFFu, 0x96000000u, NO);
            }
            if (_showName && p->name[0]) {
                CGSize nsz = jfImgTextSize(p->name, 19.f);
                jfImgText(&_img, p->name, (float)(cxA - nsz.width * 0.5f),
                          (float)(cyA + barH * 0.5f + 5.f), 19.f, 0xFFFFFFFFu, 0x96000000u, NO);
            }
        }
    }

    // 方框缓存老化
    for (int k = 0; k < kMaxSlots; k++) if (_boxLife[k] > 0) _boxLife[k]--;

    // ★ 空场（没框、没圈、没触摸点、没瞄准线）→ 直接把层藏掉，一点都不上传。
    //   不然"站着不动也在每秒 60 次刷 3MB 纹理"，纯烧 render server。
    if (shown == 0 && !_fovCircle && !_showTouchPt && !(_showAimLine && _aimHasTgt)) {
        // ★ v208.1：空场时**从游戏视图树上摘掉**，不只是 setHidden。
        //   遍历 subviews 是最便宜的检测手段，isHidden 拦不住；摘掉后视图树里就没有我们。
        if (!_img.hidden && _img.view && rc.trojanMem) {
            jfUISetU64(rc, _img.view, "setHidden:", 1);
            jfUIInvokeNoArg(rc, _img.view, "removeFromSuperview");
            _img.hidden = 1;
        }
        _imgStatFrames = 0;
        _imgLastT = now0;
        return 0;
    }
    if (_img.hidden) {
        if (_img.view && rc.trojanMem && _gameRoot) {
            uint64_t sp = jfUIGetObj(rc, _img.view, "superview");
            if (sp != _gameRoot) {
                jfUISetObj(rc, _gameRoot, "addSubview:", _img.view);
                jfUISetRect(rc, _img.view, "setFrame:", CGRectMake(0, 0, W, H));
                jfUISetU64(rc, _img.view, "setUserInteractionEnabled:", 0);
                jfUISetU64(rc, _img.view, "setTag:", 0);
            }
        }
        jfImgShow(rc, &_img);
    }

    // ★ 游戏可能在自己的 viewDidLoad/scene 切换里把我们的层摘掉 —— 每 2 秒验一次还在不在
    {
        static int g_attachCheck = 0;
        if ((++g_attachCheck & 63) == 1 && _img.view && _gameRoot) {
            uint64_t sp = jfUIGetObj(rc, _img.view, "superview");
            if (sp != _gameRoot) {
                [self step:@"",
                      (unsigned long long)sp];
                jfUISetObj(rc, _gameRoot, "addSubview:", _img.view);
                jfUISetRect(rc, _img.view, "setFrame:", CGRectMake(0, 0, W, H));
                jfUISetU64(rc, _img.view, "setUserInteractionEnabled:", 0);
            }
        }
    }

    // ── 提交：一次 memcpy + 一条同步 setContents ──────────────────
    CFTimeInterval t1 = CFAbsoluteTimeGetCurrent();
    BOOL ok = jfImgPresent(rc, &_img);
    CFTimeInterval t2 = CFAbsoluteTimeGetCurrent();
    _imgShowT = (t2 - t0) * 1000.0;
    _imgStatFrames++;
    _imgStatBoxes = shown;
    if (!ok) {
        if (_imgScale > 1.01f) {
            _imgScale = (_imgScale > 1.6f) ? 1.5f : 1.0f;
            [self step:@"",
                  _img.fails, (double)_imgScale];
            jfImgHide(rc, &_img);
            jfImgDetach(&_img);
            _imgFailT = 0;
            return shown;
        }
        if (++_imgMiss >= 3) [self imgBroke:rc why:@"remote_write / setContents 连续失败"];
        return shown;
    }
    _imgMiss = 0;
    (void)t1;

    if (_imgStatT <= 0) { _imgStatT = t2; _imgStatMsgs = g_jfMsgCalls; _imgStatFrames = 0; }
    else if (t2 - _imgStatT >= 2.0) {
        unsigned long long dm = g_jfMsgCalls - _imgStatMsgs;
        double sec = t2 - _imgStatT;
        [self step:@"",
              (double)_imgStatFrames / sec, _imgShowT, _img.upMs, _img.commitMs,
              (double)dm / sec, shown, _img.pxW, _img.pxH, (double)_img.scale,
              (int)g_losGood, (int)(g_losGood + g_losBad)];
        _imgStatT = t2;
        _imgStatMsgs = g_jfMsgCalls;
        _imgStatFrames = 0;
    }
    return shown;
}

// 屏外预警（三角 + 距离），照着老版 warnSlot 的角度算法
- (void)imgWarn:(RemoteCall *)rc i:(int)i p:(JFPlayerData *)p cam:(const float *)cam
         yawDeg:(float)yaw W:(CGFloat)W H:(CGFloat)H vis:(int)vis wdist:(float)wdist {
    float dx = p->pos[0] - cam[0], dy = p->pos[1] - cam[1];
    float yr = yaw * (float)M_PI / 180.0f;
    float cy = cosf(yr), sy = sinf(yr);
    float fv =  dx * cy + dy * sy;
    float rv = -dx * sy + dy * cy;
    float ang = atan2f(-fv, rv);
    float r = _warnRange * 4.0f * (_warnScale > 0.1f ? _warnScale : 1.0f);
    float rmax = fminf((float)W, (float)H) * 0.46f;
    if (r > rmax) r = rmax;
    if (r < 40.0f) r = 40.0f;
    CGFloat px = W * 0.5f + cosf(ang) * r;
    CGFloat py = H * 0.5f + sinf(ang) * r;
    uint32_t col = 0xFF2A2AE6u;                     // 红
    if (p->hpMax > 1.0f && p->hp / p->hpMax <= 0.5f) col = 0xFF00A5FFu;   // 橙
    else if (vis > 0) col = 0xFF32D632u;            // 绿
    CGFloat s = 8.0f * (_warnScale > 0.1f ? _warnScale : 1.0f);
    CGFloat co = cosf(ang), si = sinf(ang);
    CGPoint tri[3] = {
        CGPointMake(px + s * co,            py + s * si),
        CGPointMake(px - s * 0.75f * co + s * 0.72f * si, py - s * 0.75f * si - s * 0.72f * co),
        CGPointMake(px - s * 0.75f * co - s * 0.72f * si, py - s * 0.75f * si + s * 0.72f * co),
    };
    jfImgFillPoly(&_img, tri, 3, col);
    char buf[16];
    snprintf(buf, sizeof(buf), "%dm", (int)(wdist + 0.5f));
    jfImgText(&_img, buf, (float)(px - 40), (float)(py + 10), 12.f, 0xFFFFFFFFu, 0x96000000u, YES);
    (void)rc; (void)i;
}

#pragma mark - 一帧

// ★ v163：整条 tick 走 ESP 锁。
//   为什么：JFCore 那边（stepSpringBoardHUDImpl / rebuildSpringBoardRC / shutdownClean）
//   会在按钮线程里 destroy + 重建同一个 RemoteCall，而 tick 是把 rc 取到局部变量后用一整套消息。
//   两边不共用一把锁 = 我们可能在一条**已经被 destroy 的目标线程**上发消息 → 直接打挂 SpringBoard，
//   这就是"开 ESP 几秒后注销"里最典型的一类（不是渲染问题，是句柄生命周期问题）。
//   g_espLock 是递归锁，tick 内部 createSlot 再拿一次没问题；
//   代价只是按钮动作会等这一帧跑完（几毫秒），完全可接受。
// ★ v214.9：**硬限速**。不管有几个 timer 在跑（start 重入 / setFps 重来），
//   一帧之间至少隔 1/(设定帧率×1.15)。jf_run 14 里统计行是「201 帧/秒(设定 60)」——
//   也就是 tick 真的被跑了 200 次/秒，每次 8 次内核读 + 建显示列表 + 提交，
//   这部分是实打实从游戏手里抢 CPU。限速以后最坏也就是 60×1.15。
static volatile unsigned g_tickCount = 0;
static CFAbsoluteTime g_tickLast = 0;
// ★ v217.7：本进程 CPU 占比（两次统计（约 5 秒）之间的增量）。
//   getrusage 只统计本进程的 user+system 时间，够用来判"是不是我们在吃 CPU"。
static double jfSelfCpuPercent(CFAbsoluteTime nowT) {
    static double lastW = 0, lastC = 0;
    struct rusage ru;
    if (getrusage(RUSAGE_SELF, &ru) != 0) return 0;
    double c = (double)ru.ru_utime.tv_sec + (double)ru.ru_utime.tv_usec / 1e6
             + (double)ru.ru_stime.tv_sec + (double)ru.ru_stime.tv_usec / 1e6;
    if (lastW <= 0 || nowT <= lastW) { lastW = nowT; lastC = c; return 0; }
    double dw = nowT - lastW, dc = c - lastC;
    lastW = nowT; lastC = c;
    if (dw <= 0.01) return 0;
    return dc / dw * 100.0;
}

// ★ v221.0：**tick 频率与提交频率解耦**。
//   叠层提交本来就被限到 33~50Hz（面积分账 + 15Hz 静默档），读人 30Hz。
//   tick 跑到 120Hz 多出来的那一半，只是在重复算同一份几何 —— 白烧 CPU。
//   这里把 tick 硬性封在 60Hz（槽位插值/自瞄 60Hz 完全够）。
- (double)tickHz {
    // ★ v294：**tick 封顶 60**。提交层小面积 60Hz / 大面积 33Hz，tick 跑到 120 多出来的一半
    //   只是重复算几何、白烧 CPU（jf_run 9：CPU 100~119%，游戏被挤掉帧 → 体感更卡）。
    double h = (_fps > 120.0) ? 120.0 : ((_fps < 10.0) ? 10.0 : _fps);
    if (h > 60.0) h = 60.0;
    return h;
}

- (void)tick {
    // ★ 破解版在这里空转：功能清单（features）只有服务端验证通过才下发，
    //   本地没有这份清单 = 授权是伪造的 → 一帧都不画。
    {
        NSDictionary *feat = jfCardFeatures();
        if (![feat isKindOfClass:[NSDictionary class]] || feat.count == 0) return;
        {
            static BOOL sHeroChecked = NO;
            if (!sHeroChecked) {
                sHeroChecked = YES;
                id hv = [feat objectForKey:@"esp.hero"];
                if (!hv) hv = [feat objectForKey:@"heroName"];
                if (!hv) _showHero = NO;
            }
        }
    }
    CFAbsoluteTime tickNow = CFAbsoluteTimeGetCurrent();
    // ★ v217.6：功能全关（连悬浮球都关）→ **不取锁、不绘制、不读内存**，只滚一下心跳。
    //   定时器本身还是 120Hz，但这条早退路径只有一次 BOOL 判断 + 一次取时间，
    //   比"取锁 → 判断 → 提前 return"轻得多；游戏那 80 多帧里我们能省一点是一点。
    if (![self drawWanted]) {
        // ★ v221.1：**关掉全部功能必须把最后一帧清掉**。
        //   上面那条早退是 v217.6 加的（省 CPU），但它绕过了 tickLocked 里的清屏逻辑 ——
        //   结果就是"关完开关，最后一个框永远冻在屏幕上"（这正是 v213.35 修过的老问题，
        //   被我自己的优化又带回来了）。这里做一次性清屏，且只在"刚关上"时做一次。
        if (_hostOn && !_hostCleared) {
            jfHostClearOnce();
            _hostCleared = YES;
            [self step:@""];
        }
        _lastTickT = tickNow;
        g_tickLast = tickNow;
        return;
    }
    _hostCleared = NO;      // 有东西要画了 → 下次关掉时还要再清一次
    double minGap = 1.0 / (MAX([self tickHz], 1.0) * 1.15);     // ★ v221.0
    if (g_tickLast > 0 && (tickNow - g_tickLast) < minGap) return;
    g_tickLast = tickNow;
    g_tickCount++;
    _lastTickT = tickNow;                      // ★ v213.40 心跳
    JF_ESP_LOCK();
    @try {
        [self tickLocked];
    } @finally {
        JF_ESP_UNLOCK();
    }
}

// ★ v196：全关时**什么都不做** —— 不建 HUD、不建 UITextField、不建视图。
//   v195 的教训：功能全关也照样建窗（secure 宿主也建），SpringBoard 直接注销。
- (BOOL)anyFeatureEnabled {
    return (_showBox || _showHp || _showName || _showDist || _showArmor || _showWeapon ||
            _showBone || _showLine || _showWarn || _showAimLine || _fovCircle || _showTouchPt ||
            _aim || _antiRec);
}

// ★ v213.36：给游戏挂真后台（跨进程保活）
// ★ v214.5：**默认自动开**。用户原话：直装那边就是靠"真后台"让游戏不被挂起，
//   世界/UWorld 一直是活的 → 进对局立刻出框、大厅里开绘制也不影响。
//   我们这边每次切前台就把游戏挂起 → UWorld 被重建 → 整套重找，这才是"反复找"的源头。
static BOOL g_gameResident = NO;
static int  g_autoResidentTried = 0;
- (BOOL)setGameResident:(BOOL)on {
    BOOL ok = [[JFCore shared] setGameBackgroundResident:on];
    if (ok) g_gameResident = on;
    [self step:@"", on ? @"开" : @"关",
          ok ? @"已生效" : @"没成，看上面几行"];
    return ok;
}
- (BOOL)gameResident { return g_gameResident; }

// ★ v214.5：自动开真后台（兜底：看门狗没跑起来时，有世界之后也补一次）

// ★ v213.35：回到前台 → 世界/缓存/窗口注册全部重来一次。
//   为什么需要：我们一进前台，游戏就退后台，UWorld 可能被重建、页被压缩、
//   SB 那边我们注册的 context 也可能被回收 —— 用户的感受就是
//   "切出去再切回来，玩一会正常玩一会不正常"。
// ★ v249：游戏退出立刻清屏。以前只靠 hostTick 的"相机断 1.5s 清屏"，
//   如果 hostTick 当时没跑/被节流，上一次的框就挂在屏上（用户："重进会保留上次绘制的东西"）。
- (void)clearDrawingAfterGameGone {
    g_legacyHideTries = 0; g_legacyHideT = 0;   // ★ v268
    jfHostClearOnce();
    _hostCleared = YES;
    for (int i = 0; i < kMaxSlots; i++) {
        _slots[i].shown = 0;
        _slots[i].outlineShown = 0;
    }
}

- (void)lifecycleForeground:(BOOL)fg {
    if (!fg) return;
    _needResync = YES;
    g_legacyHideTries = 0; g_legacyHideT = 0;   // ★ v268：重进/回前台重新藏 legacy
    _camFail = 0;
    g_losOff = 0;                                  // 允许可见性探针重标
    // ★ v219.3：回前台是"强制事件"—— 球/画布很可能被系统回收了，无视退避再挂一次
    g_breTries = 0;
    g_breNext  = 0;
    // ★ v230.7：**未起爆不强制注册**（SB 不可达，强打就是把它建一半 → 注销）
    [self ballRegTick:@"回前台" force:([[JFCore shared] ready] ? YES : NO)];
    [self step:@""];
}

// ★ v213.34：要不要跑绘制循环 —— 功能全关但悬浮球开着，也要画水印
- (BOOL)drawWanted { return [self anyFeatureEnabled] || jfBallEnabled(); }
- (double)tickAge { return _lastTickT > 0 ? (CFAbsoluteTimeGetCurrent() - _lastTickT) : 9999.0; }

// 水印（照直装版 esp.mm / lumin_ui.inc）——功能全关、只开悬浮球时也要画
- (void)drawWatermarkOff { }
// ★ v297：右下角水印 "Aurorion 年月日"，正常白色（用户要求）。
- (void)drawAurorionMark:(CGFloat)W H:(CGFloat)H {
    // ★ v298：激活成功后才显示；带具体时间（时分秒，每秒更新）
    if (!jfCardActivated()) return;
#ifdef JF_DEV_NOAUTH
    // ★ v325 开发者版：水印显示当前时间（年月日时分秒），白色
    static char sD[96]; static time_t sSec = 0;
    time_t tt = time(NULL); struct tm tmv; localtime_r(&tt, &tmv);
    if (!sD[0] || tt != sSec) {
        sSec = tt;
        snprintf(sD, sizeof(sD), "Aurorion %04d-%02d-%02d %02d:%02d:%02d",
                 tmv.tm_year + 1900, tmv.tm_mon + 1, tmv.tm_mday,
                 tmv.tm_hour, tmv.tm_min, tmv.tm_sec);
    }
#else
    // ★ v314：水印显示**到期时间**（不是当前时间、也不是激活时间）
    static char sD[96]; static time_t sSec = 0;
    time_t tt = time(NULL);
    if (!sD[0] || tt != sSec) {
        sSec = tt;
        NSString *stamp = jfCardExpiryStamp();
        snprintf(sD, sizeof(sD), "Aurorion %s", stamp.length ? stamp.UTF8String : "---- -- --");
    }
#endif
    CGFloat scl = (_drawScale > 0.05f) ? _drawScale : 1.0f;
    CGFloat sz = 14.f * scl; if (sz < 8.f) sz = 8.f;
    CGSize tw = jfImgTextSize(sD, sz);
    jfEspHostText(sD, W - 10.f - tw.width * 0.5f, H - 24.f - sz, sz,
                  0xB8FFFFFFu, 0x96000000u, YES);

}

- (void)drawWatermark:(CGFloat)W H:(CGFloat)H {
    static NSString *wmTime = nil;
    static CFAbsoluteTime wmT = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!wmTime || now - wmT > 1.0) {
        wmT = now;
        wmTime = [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                dateStyle:NSDateFormatterNoStyle
                                                timeStyle:NSDateFormatterShortStyle];
    }
    // ★ v223.9：**删掉左上角那个标题**。
    //   它和右下角的状态行一起，把整帧的"内容外接矩形"从左上角拉到了右下角 ——
    //   jf_run 21 里 0 框 0 骨的时候 `合成 100%`，就是这个：两行水印一左一右 = 几乎整屏，
    //   于是每帧都要上传整屏位图 + SpringBoard 合成整屏，游戏被拖到八十多帧。
    //   现在只留右下角那块（bbox ≈ 70×25），0 框时合成几乎是 0。
    //   版本号并在右下角状态行里（见下面 br 的拼法）。
    // ★ v214.4：水印带上状态 ——
    //   右下角能看到这行 = 叠层/渲染管线活着；后面跟"找世界中" = 世界还没找到（所以没框）。
    //   jf_run 12 那种"啥都画不出来"，以后一眼就能分清是渲染挂了还是世界没找到。
    // ★ v216.2：水印直接变成状态行 —— 你截一张图我就能定位到底卡在哪:
    //   W=世界有没有  C=相机通不通  B=这一帧画了几个框
    // ★ v222.8：右下角改成**两行右对齐**。
    //   以前一行太长（`Aurorion 1.0 · W1 C1 B3 V2 · 19:02`），一旦渲染宽度比量出来的宽，
    //   右边缘就被画布裁掉一截；而且时间挤在最后，最容易被裁。
    //   现在：第一行标题+时间，第二行状态（短），各自右对齐、各自夹进画布。
    // ★ v224.7：**只画一行**，并整体上移。
    //   用户截图反馈"右下角水印乱"：两行字（y=370 / y=383，行距 13、字号 10 的中文行高 >13）
    //   直接叠在一起，而且正好压在游戏自己的版本号（"1.25.0.3465 …"）上面。
    //   现在：一行、字号 11、位置 H-64（离底边 64pt，避开游戏 UI），内容就是三段状态。
    NSString *br2 = [NSString stringWithFormat:@"世界%@ 相机%@ 框%d%@",
                     g_wmWorld ? @"✓" : @"✗",
                     g_wmCam   ? @"✓" : @"✗",
                     g_wmBox,
                     g_wmVis ? @" 见" : @""];
    NSString *br = nil;    // 不再单独一行标题/时间（菜单里有）
    // ★ v214.3：水印「显示不全」的根因不是内边距不够，是**量宽度的方法和渲染不是一套**：
    //   jfImgTextSize 走 CoreText（Inter），实际渲染可能是 GPU 字形图集（步进 = 位图宽+1），
    //   两者差 10~20%，按小的那个摆 → 右边被画布裁掉一截。
    //   现在统一用 jfHostTextWidth（两套取最大），再夹一次画布，字一定完整。
    const CGFloat wmSize = 11;
    CGFloat tw2 = jfHostTextWidth(br2.UTF8String, wmSize);
    CGFloat x2 = W - tw2 - 14.0f;
    if (x2 < 8.0f) x2 = 8.0f;
    CGFloat y2 = H - 64.0f;                    // ★ 离底边 64pt，避开游戏版本号那行
    if (y2 < 24.0f) y2 = 24.0f;
    jfHostText(br2.UTF8String, x2, y2, wmSize, 0x88FFFFFFu, 0x60000000u, NO);
    (void)br;
    // 一次性诊断：把画布尺寸/量出来的行宽/实际摆放位置写进日志，
    // 以后"水印被裁"就不用猜了（行宽 > 画布宽 就是被裁）。
    {
        static int sWmLogged = 0;
        if (!sWmLogged) {
            sWmLogged = 1;
            [self step:@"",
                  W, H, tw2, x2, y2];
        }
    }
}

- (RemoteCall *)sbIfFresh {
    RemoteCall *rc = [self sb];
    if (!rc) return nil;
    int p = [[JFCore shared] sbPidCached];
    if (p > 0 && (int)rc.pid != p) return nil;   // ★ v197：pid 对不上就不发消息
    return rc;
}

// ★ v197：注销熔断判定 —— "我们有视图的那一任 SpringBoard 死了"就停手。
//   返回 YES = 已经熔断（调用方必须立刻 return，别再碰这个 rc）。
- (BOOL)holdIfSBDiedUnderOurViews:(RemoteCall *)rc {
    if (_rearm) return NO;                          // 用户刚点过「重载视图」，放它试一次
    if (!_hud.container && !_hud.pid) return NO;    // 我们根本没画过 → 与我们无关
    _holdByRespawn = YES;
    _drawBroken = YES;
    _hudHidden = YES;
    _sbRespawns++;
    memset(&_hud, 0, sizeof(_hud));
    memset(_slots, 0, sizeof(_slots));
    jfImgDetach(&_img);            // ★ v206：位图句柄也属于那一任 SB
    _img.ok = 0; _imgDead = NO; _imgFailT = 0; _imgMiss = 0;
    _slotCount = 0;
    _hudFailed = NO; _slotFails = 0;
    _aimLine = 0; memset(&_aimLineInv, 0, sizeof(_aimLineInv)); _aimLineShown = 0;
    _fovView = 0; _fovLayer = 0; _fovShown = 0; _fovR = -1;
    _tpView = 0; _tpLayer = 0; _tpShown = 0; _tpR = -1;
    [self step:@"", _sbRespawns];
    [self step:@""];
    [self step:@""];
    [self step:@""];
    (void)rc;
    return YES;
}

// ═══════════════════════════════════════════════════════════════════
//  v208：位图模式**完全不碰 SpringBoard**
//    v206/v207 在 SB 里建了一个全屏 UIWindow，windowLevel 高过一切 →
//    整个系统的触摸都被它吃掉（所有 app 都点不动，只能等注销）。
//    现在：覆盖层挂进**游戏进程自己的窗口**，SB 里一个窗口都不建。
//    好处：① 同进程 hitTest 遇到 userInteraction=NO 会正常往下传，不抢触摸
//          ② 最坏情况是游戏崩，不会把整机注销
//          ③ SB 主线程彻底不参与每帧提交
// ═══════════════════════════════════════════════════════════════════
- (void)imgTick {
    JFCore *core = [JFCore shared];
    if (!_running) return;

    if (![self anyFeatureEnabled]) {
        RemoteCall *rcv = (RemoteCall *)[core rcCodeV];
        if (_img.ok && rcv && jfUIAlive(rcv) && _img.pid == (int)rcv.pid) jfImgHide(rcv, &_img);
        return;
    }
    if (![core attachedNow] || ![core uworldAddr]) {
        static CFAbsoluteTime g_lastWhy = 0;
        CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
        if (t - g_lastWhy >= 5.0) {
            g_lastWhy = t;
            [self step:@"", [core attachedNow] ? @"world=0（世界没了）" : @"读通道断了"];
            if ([core attachedNow]) [core startWorldHunt];
        }
        return;
    }
    RemoteCall *rcCV = (RemoteCall *)[core rcCodeV];
    if (!rcCV || !jfUIAlive(rcCV)) {
        static CFAbsoluteTime g_lastNoRC = 0;
        CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
        if (t - g_lastNoRC >= 3.0) {
            g_lastNoRC = t;
            // ★ v213.3：**绝不**在这里建 CodeV RemoteCall —— 实测会把游戏打死。
            [self step:@""];
        }
        return;
    }
    if (![self gameHostEnsure:rcCV]) { return; }
    CGFloat W = _gameW, H = _gameH;
    if (W < 8 || H < 8) return;

    // ── 相机 ─────────────────────────────────────────────────────
    CFAbsoluteTime phase0 = CFAbsoluteTimeGetCurrent();
    float cam[3] = {0}, rot[3] = {0}, fov = 90;
    static float lastCam[3] = {0}, lastRot[3] = {0};
    static float lastFov = 90;
    BOOL camReadOK = [core readCameraLoc:cam rot:rot fov:&fov];
    // ★ v227.0：**读到了 ≠ 能用**。假相机（loc 三轴全 0 / FOV 兜底 90）必须当"没读到"：
    //   位置是 0 的相机投出去，所有玩家都挤在屏幕中心附近那一排，而且会跟着视角一起滑
    //   —— 用户报的"框会跟着视角动"就是这一条。判据 = JFWorld.m 的 jfWorldCamAccept，
    //   和主机端单测（tests/jf_world_test.c [18]）验的是同一个函数、同一组阈值。
    if (camReadOK && !jfWorldCamAccept(cam, rot, fov)) {
        static CFAbsoluteTime sCamRejLog = 0;
        CFAbsoluteTime trj = CFAbsoluteTimeGetCurrent();
        if (trj - sCamRejLog > 10.0) {
            sCamRejLog = trj;
            [self step:@""
                        @" → 本帧当没读到（用上一次的相机）", cam[0], cam[1], cam[2],
                        rot[0], rot[1], rot[2], fov];
        }
        camReadOK = NO;
    }
    if (camReadOK) {
        _camFail = 0;
        memcpy(lastCam, cam, sizeof(lastCam));
        memcpy(lastRot, rot, sizeof(lastRot));
        lastFov = fov;
    } else {
        _camFail++;
        // ★ v213.19：不再问「world 像不像垃圾」。相机连续读不出来本身就是死世界的直接证据
        //   （UE 换图会重建 UWorld，旧指针读出来的字段是别的对象的，log 4 里 Num=123811444）。
        //   丢完立刻同步重探 GWorld 槽，探到就接着画。
        if (_camFail >= 120 && core.uworldAddr) {
            static CFAbsoluteTime g_lastDropI = 0;
            CFAbsoluteTime td = CFAbsoluteTimeGetCurrent();
            if (td - g_lastDropI >= 2.0) {
                g_lastDropI = td;
                _camFail = 0;
                [self step:@""];
                BOOL gotW = [core dropWorldAndRefind];
                [self step:@"", gotW ? @"✅ 新世界已接上，下一帧开始画"
                                          : @"⏳ 还没接上（在换图/没进对局），后台猎手 1.5 秒一轮重试"];
                return;
            }
        }
        memcpy(cam, lastCam, sizeof(cam));
        memcpy(rot, lastRot, sizeof(rot));
        fov = lastFov;
        static CFAbsoluteTime g_lastCamWhy = 0;
        CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
        // ★ v220.4：同宿主路径 —— 抖动不报，连续 30 帧才算真故障
        if (_camFail >= 30 && t - g_lastCamWhy >= 3.0) {
            g_lastCamWhy = t;
            char cd1[512] = {0};
            jfWorldCamDiag(cd1, sizeof(cd1));
            [self step:@"", _camFail];
            [self step:@"", [NSString stringWithUTF8String:cd1]];
            [self step:@"", [core espReadSummary]];
        }
        if (lastCam[0] == 0 && lastCam[1] == 0 && lastCam[2] == 0) {
            JFPlayerData tmp[kMaxPlayers];
            memset(tmp, 0, sizeof(tmp));
            [core readPlayersInto:tmp max:kMaxPlayers];
            return;
        }
    }
    // ★ v227.0：投影比例尺统一走 JFProj.h 的两个纯函数（主机端单测 [6]/[17] 验的就是同一份）
    //   tanH = tan(FOV/2) 是**水平**的（UE 的 FMinimalViewInfo.FOV 就是水平 FOV），
    //   tanV = tanH·H/W。横轴若也除 tanV，比例尺会差 W/H 倍（横屏 874x402 差 2.17 倍）。
    float tanH = jfTanHalfFovH(fov);
    float tanV = jfTanHalfFovV(tanH, W, H);
    _tanH = tanH; _tanV = tanV;

    // ── 视线 ─────────────────────────────────────────────────────
    _losRC = rcCV;
    {
        static CFAbsoluteTime g_losPCT = 0;
        CFAbsoluteTime tn = CFAbsoluteTimeGetCurrent();
        if (tn - g_losPCT > 2.0) {
            g_losPCT = tn;
            uint64_t pc = jfWorldLocalPC();
            if (pc) _losPC = pc;
            else {
                static CFAbsoluteTime g_lastPCWhy = 0;
                if (tn - g_lastPCWhy > 10.0) {
                    g_lastPCWhy = tn;
                    [self step:@""];
                }
            }
        }
    }

    // ── 玩家 ─────────────────────────────────────────────────────
    // ★ v214.3：这里以前是 kMaxSlots(10) —— 读取本身就被砍到 10 个人，
    //   第 11 个以后的人连"读到"都轮不上，当然永远没框。改成 kMaxPlayers(32)。
    JFPlayerData ps[kMaxPlayers];
    memset(ps, 0, sizeof(ps));
    int n = [core readPlayersInto:ps max:kMaxPlayers];
    if (n <= 0) {
        static CFAbsoluteTime g_lastZeroT = 0;
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        if (t0 - g_lastZeroT >= 2.0) {
            g_lastZeroT = t0;
            [self step:@""];
            [self step:@"", [core espReadSummary]];
        }
    }
    for (int i = 0; i < n; i++) if (ps[i].local && ps[i].pawn) { _localPawn = ps[i].pawn; break; }

    // ★ v228.65：**"有 N 个人但一个框都不画"必须能自证**（jf_run 2 的现场：框 0/12）。
    //   每 4 秒打一次：相机、以及前 4 个人的 pos/投影结果。
    //   一眼看出是 pos 全 0（世界/玩家数组错）、还是 pos 有值但投影失败（相机错）。
    {
        static double sWhyZeroT = 0;
        double tnZ = CFAbsoluteTimeGetCurrent();
        if (n > 0 && tnZ - sWhyZeroT > 4.0) {
            sWhyZeroT = tnZ;
            float camD[3] = {0}, rotD[3] = {0}, fovD = 0;
            BOOL camDOK = [core readCameraLoc:camD rot:rotD fov:&fovD];
            NSMutableString *dbg = [NSMutableString string];
            [dbg appendFormat:@"[诊断] n=%d style=%d(0箭头/1卡片/2血环) 名%@ 距%@ 骨%@ 框%@ 线%@ 甲%@ · cam=%@ loc=(%.0f,%.0f,%.0f) rot=(%.0f,%.0f,%.0f) fov=%.1f || ",
                n, _style,
                _showName ? @"开" : @"关", _showDist ? @"开" : @"关",
                _showBone ? @"开" : @"关", _showBox ? @"开" : @"关",
                _showLine ? @"开" : @"关",
                _showArmor ? @"开" : @"关",
                camDOK ? @"✅" : @"⛔",
                (double)camD[0], (double)camD[1], (double)camD[2],
                (double)rotD[0], (double)rotD[1], (double)rotD[2], (double)fovD];
            int shown = 0;
            for (int i = 0; i < n && shown < 4; i++) {
                if (!ps[i].valid) continue;
                shown++;
                [dbg appendFormat:@"#%d pos=(%.0f,%.0f,%.0f) pawn=0x%llX local=%d ",
                    i, (double)ps[i].pos[0], (double)ps[i].pos[1], (double)ps[i].pos[2],
                    (unsigned long long)ps[i].pawn, (int)ps[i].local];
            }
            [self step:@"", dbg];
        }
    }

    int boxes = [self imgFrame:rcCV W:W H:H cam:cam rot:rot tanH:tanH tanV:tanV ps:ps n:n];
    _visibleBoxes = boxes;
    _visibleLines = _showLine ? boxes : 0;
    _readMs = (CFAbsoluteTimeGetCurrent() - phase0) * 1000.0;
    _frames++;

    // 自瞄：只依赖 _slots 里已经填好的可见性/坐标
    {
        RemoteCall *rcv = rcCV;
        if (rcv && !jfUIAlive(rcv)) rcv = nil;
        [self aimStep:rcv width:W height:H];
    }
    if (boxes == 0 && n > 0) {
        static CFAbsoluteTime g_lastZero = 0;
        CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
        if (t - g_lastZero >= 2.0) {
            g_lastZero = t;
            for (int i = 0; i < n && i < 3; i++) {
                JFPlayerData *pp = &ps[i];
                float hx2 = 0, hy2 = 0, fx2 = 0, fy2 = 0, e1 = 0, e2 = 0;
                float hw2[3] = { pp->pos[0], pp->pos[1], pp->pos[2] + kCharHalf };
                float fw2[3] = { pp->pos[0], pp->pos[1], pp->pos[2] - kCharHalf };
                BOOL b1 = jfW2S(hw2, cam, rot, tanH, tanV, W, H, &hx2, &hy2, &e1);
                BOOL b2 = jfW2S(fw2, cam, rot, tanH, tanV, W, H, &fx2, &fy2, &e2);
                [self step:@""
                            @"pos=(%.0f,%.0f,%.0f) 头=%@(%.0f,%.0f) 脚=%@(%.0f,%.0f) 深=%.0f",
                            i, (int)pp->valid, (int)pp->local, pp->hp, pp->hpMax, pp->team,
                            pp->pos[0], pp->pos[1], pp->pos[2],
                            b1 ? @"✅" : @"❌", hx2, hy2, b2 ? @"✅" : @"❌", fx2, fy2,
                            (e1 + e2) * 0.5f];
            }
        }
    }
}

#pragma mark - ★ 宿主 transport（v278：照 和平逆向/recon/Host_Recon.m）

// ★ v238：起爆前腾内存。只放**可重建**的东西，不动任何状态机/注册标志。
//   SpringBoard 里那块位图是最肥的（2622×1206×4 ≈ 12.6MB + CGImage 副本），
//   骨骼缓存是 kMaxSlots×19×3 float ≈ 5KB（小，但顺手清掉避免拿旧坐标画）。
//   下一次开画 / 挂窗会自动重新申请，功能不受影响。
- (void)purgeSoftCaches {
    BOOL booted = [[JFCore shared] ready];
    @synchronized (self) {
    @try {
        // ★ v238：**起爆后在跑的时候绝不动位图通道** —— tick 线程可能正 jfImgBegin/jfImgEnd，
        //   这时候 jfImgDetach 会把 ctx/mirror 清掉 → 当场崩。运行中只清骨骼缓存。
        if (!booted && (_img.ok || _img.ctx || _img.mirror || _img.bytes > 0)) {
            jfImgDetach(&_img);
        }
    } @catch (__unused NSException *e) {}
    memset(_bw, 0, sizeof(_bw));
    memset(_bwOK, 0, sizeof(_bwOK));
    memset(_boneCnt, 0, sizeof(_boneCnt));
    }
    // 让 malloc zone 把已释放的空闲页真的还给系统（footprint 才会掉）
    malloc_zone_pressure_relief(NULL, 0);
}

// 建窗/注册只做一次；必须在起爆（ds_run）之前被 JFCore 调一次。
// 之后每帧只在本进程写显示列表 + drawRect，跨进程消息 0 条。
- (void)hostPrepare {
    if (_hostPrepared) return;
    _hostPrepared = YES;
    if (!_hostOn) return;      // v213.2：默认不走宿主（这台机器上注册了但屏幕不亮）

    jfHostSetRotation(_hud.rot ? _hud.rot : 90);

    // 有游戏通道就先把游戏画布尺寸告诉宿主（没有就用屏幕横过来的默认值）
    {
        RemoteCall *rcCV = (RemoteCall *)[[JFCore shared] rcCodeV];
        if (rcCV && jfUIAlive(rcCV) && [self gameHostEnsure:rcCV]) {
            jfHostSetCanvas(_gameW, _gameH);
        }
    }

    BOOL hostOK = jfHostPrepare();
    // ★ v213.5：悬浮球单独建（小交互窗；宿主挂了它也还能用）
    BOOL ballOK = jfBallPrepare();
    [self step:@"",
          ballOK ? @"✅ 已建" : @"⛔ 没建起来", jfBallContextId()];

    if (!hostOK) {
        _hostOn  = NO;
        _imgMode = NO;
        [self step:@""];
        [self step:@""];
        return;
    }

    _hostTestUntil = CFAbsoluteTimeGetCurrent() + 8.0;
    [self step:@"",
          jfHostContextId(), jfHostWidth(), jfHostHeight(), jfHostRotation(),
          jfHostRegistered() ? @"✅（SB 只合成，0 条/帧）" : @"等起爆后从 SB 补"];
}

- (BOOL)hostActive { return _hostOn && jfHostReady(); }
- (BOOL)hostWanted { return _hostOn; }

// ★ v213.27：球/菜单和 ESP 是**同一个 context**（一根视图树），不再单独注册。
//   以前这里把球（10000003）和菜单（10000002）各注册一次，SB 排下来菜单压住球，
//   于是"菜单一开球就点不到" —— 那正是这次要根掉的。
- (void)ballRemoteRegisterIfNeeded {
    if (!jfBallEnabled()) return;
    if (![[JFCore shared] ready]) return;
    if (_ballRegRemote) return;
    _ballRegRemote = YES;
    _menuRegRemote = YES;
    [self step:@"",
          jfBallContextId()];
}

- (BOOL)setBallEnabled:(BOOL)on {
    if (!jfBallSetEnabled(on)) {
        [self step:@""];
        return NO;
    }
    if (on) [self ballRemoteRegisterIfNeeded];
    return YES;
}

- (BOOL)ballEnabled { return jfBallEnabled(); }

// ★ v217.7：注册去重表。每次 registerWindow 都要在 SpringBoard 里 alloc/init 一个
//   SBSAccessibilityWindowHostingController（跨进程 objc → 每条线程都挂着），
//   重复做既浪费也危险（回前台一次 + 看门狗一次，几秒内能挂 4 个）。
//   同一 context + level 10 秒内成功过就直接认"还挂着"。
static uint32_t g_regCid[4];
static double   g_regT[4];
static double   g_regLv[4];

- (BOOL)registerCtxRecentlyOK:(uint32_t)cid level:(double)level {
    double now = CFAbsoluteTimeGetCurrent();
    for (int i = 0; i < 4; i++) {
        if (g_regCid[i] == cid && fabs(g_regLv[i] - level) < 0.5 && (now - g_regT[i]) < 10.0)
            return YES;
    }
    return NO;
}
- (void)markCtxRegistered:(uint32_t)cid level:(double)level {
    double now = CFAbsoluteTimeGetCurrent();
    int slot = -1;
    for (int i = 0; i < 4; i++) {
        if (g_regCid[i] == cid) { slot = i; break; }
        if (slot < 0 && g_regCid[i] == 0) slot = i;
    }
    if (slot < 0) slot = 0;
    g_regCid[slot] = cid; g_regLv[slot] = level; g_regT[slot] = now;
}

- (BOOL)remoteRegisterCtx:(uint32_t)cid level:(double)level tag:(NSString *)tag {
    if (!cid) return NO;
    // ★ v225.9：**现场复核 contextID**。窗口被重建过（防录屏切 secure 会重建 context）
    //   时，调用方手里缓存的 cid 已经是死号 —— 发给 SB 等于白发，
    //   但旧代码照样 return YES 并把状态标成"已注册"。
    uint32_t curA = jfHostContextId(), curB = jfBallContextId();
    if (cid != curA && cid != curB) {
        [self step:@"",
              tag, cid, curA, curB];
        return NO;
    }
    // ★ v225.9：**删掉"同一 cid 10 秒内就算成功过"的假缓存**（registerCtxRecentlyOK）。
    //   它记的是"调用发出去了"，不是"SB 收下了"。真机第一次没成时，后面 10 秒内
    //   所有重试都被它短路成 YES —— 于是永远补不上，日志还很好看。
    //   现在的去重靠 registerHostWindowsNow 里的"每扇自己的回执"（jfHostRegA/B）。
    RemoteCall *sb = [self sb];
    if (!sb) {
        [[JFCore shared] rebuildSpringBoardRC];
        sb = [self sb];
    }
    if (!sb || !jfUIAlive(sb)) return NO;
    if (!cid) return NO;

    uint64_t cls = jfUICls(sb, "SBSAccessibilityWindowHostingController");
    if (!cls) {
        [self step:@"", tag];
        return NO;
    }
    uint64_t ctl = jfMsg(sb, cls, "alloc", 0, 0, 0, 0);
    ctl = jfMsg(sb, ctl, "init", 0, 0, 0, 0);
    if (!ctl) {
        // ★ v226.5：**这就是"开球就注销屏幕"的直接原因**。
        //   日志实锤：`[RC] 已重建 SpringBoard RemoteCall pid=741` →
        //   `[宿主·A绘制] ⛔ SB 里 controller init 失败` → 屏幕注销。
        //   也就是说：读通道只对游戏进程建过（SB 的 vm_map 179 个区里 176 个读失败），
        //   在这种情况下仍然往 SpringBoard 里反复发 alloc/init/register ——
        //   每一次失败都是一次"在 SB 里把对象建了一半"，叠几次 SB 就挂了。
        //   所以这里**熔断**：连续 3 次 init 失败就彻底不再碰 SB 注册，
        //   改走本地 dlopen 那条路（球可能只在 app 内可见，但**绝不会注销屏幕**）。
        g_sbRegFail++;
        if (g_sbRegFail >= 2) {   // ★ v228.17：阈值 3→2（每次失败都是 SB 里的半成品对象，别叠太多次）
            g_sbRegDead = YES;
            static int sDeadLogged = 0;
            if (!sDeadLogged) {
                sDeadLogged = 1;
                [self step:@""
                            @"不再向 SpringBoard 发注册（之前就是这么把屏幕搞注销的），"
                            @"改走本地注册路径", tag, g_sbRegFail];
            }
        } else {
            [self step:@"",
                  tag, g_sbRegFail];
        }
        return NO;
    }
    g_sbRegFail = 0;    // 成功一次就清零

    jfUILock();
    BOOL ok = NO;
    do {
        uint64_t sigCls = jfUICls(sb, "NSMethodSignature");
        uint64_t invCls = jfUICls(sb, "NSInvocation");
        if (!sigCls || !invCls) break;

        uint64_t typeMem = jfUIScratchBuffer(sb, 0x320, 16);
        if (!typeMem) break;
        typeMem = jfCStringInTarget(sb, typeMem, "v@:Id");
        uint64_t sig = jfMsg(sb, sigCls, "signatureWithObjCTypes:", typeMem, 0, 0, 0);
        uint64_t inv = jfMsg(sb, invCls, "invocationWithMethodSignature:", sig, 0, 0, 0);
        if (!inv) break;

        jfMsg(sb, inv, "setTarget:", ctl, 0, 0, 0);
        uint64_t sel = jfCacheSel(sb, "registerWindowWithContextID:atLevel:");
        if (!sel) break;
        jfMsg(sb, inv, "setSelector:", sel, 0, 0, 0);

        uint64_t args = jfUIScratchBuffer(sb, 0x300, 16);
        if (!args) break;
        uint32_t c = cid;
        double lv = level;
        if (![sb remote_write:args     from:&c  size:sizeof(c)]) break;
        if (![sb remote_write:args + 8 from:&lv size:sizeof(lv)])  break;
        jfMsg(sb, inv, "setArgument:atIndex:", args, 2, 0, 0);
        jfMsg(sb, inv, "setArgument:atIndex:", args + 8, 3, 0, 0);
        uint64_t selInvoke = jfCacheSel(sb, "invoke");
        if (!selInvoke) break;
        jfMsg(sb, inv, "performSelectorOnMainThread:withObject:waitUntilDone:",
              selInvoke, 0, 0, 0);
        ok = YES;
    } while (0);
    jfUIUnlock();

    if (!ok) {
        [self step:@"", tag];
        return NO;
    }
    // ★ v225.9：删掉 `if (tag == "host") jfHostMarkRegistered()`（tag 从来不是 "host"，
    //   这段是死代码；而且"整体成功"现在只允许由 A&&B 推导出来）。
    [self markCtxRegistered:cid level:level];       // 仅记账（日志/统计），不再用于短路
    // ★ v225.9：措辞改诚实 —— 私有 API 返回 void，没有回执。
    //   这里只能说"已经投到 SB 主线程"，真正"球在桌面上可见"由 A/B 两扇 + SB pid 共同背书。
    [self step:@"",
          tag, cid, level, [[JFCore shared] sbPidCached]];
    return YES;
}


// ═══════════════════════════════════════════════════════════════════
//  v213.32：按 Pawn 记账的五张表（存活 / 补留 / 方框 / 骨骼 / 槽位）
//   以前这些东西全按"数组下标"存 —— 人数一变就对不上：框串人、骨骼串人、
//   i 超过 kMaxSlots(10) 直接越界写 _slots。现在统一按 Pawn / 槽记账。
// ═══════════════════════════════════════════════════════════════════
static JFPlayerData g_ps[kMaxPlayers];

// ── 存活表：hp 偶发读成 0 不算死，连续 2 帧为 0 才判死 ──
static struct { uint64_t pawn; int zero; int dead;
                int enumZero; double enumT;   // ★ v234：ESGPawnHealthState=EDead 连续确认
} g_deadTab[kMaxPlayers];

static int jfDeadIdx(uint64_t pawn) {
    for (int i = 0; i < kMaxPlayers; i++) if (g_deadTab[i].pawn == pawn) return i;
    return -1;
}
static int jfIsDead(uint64_t pawn) {
    if (!pawn) return 0;
    int i = jfDeadIdx(pawn);
    if (i >= 0 && g_deadTab[i].dead) return 1;
    // ★ v228.45：**枚举硬判据（补上"血量读不到"那一档）**。
    //   用户："这个地图死了也会绘制啊"。`jfDeadFeed` 只在 `hpMax > 1` 时才判死，
    //   而这张图上血量链经常读不到 → `known=0` → 死不判 → 死人照画。
    //   `ESGPawnHealthState` 枚举（EAlive=0 / EDying=1 / **EDead=2**）是字符串表实证的，
    //   直接读它，不依赖血量。候选偏移都试一遍（PawnStateComp 在不同图/模式会换位置）。
    {
        static const uint32_t kStCand[3] = { 0x14E8, 0x2E8, 0x14F0 };
        for (int k = 0; k < 3; k++) {
            uint64_t st = 0;
            if (!jfMemRead(pawn + kStCand[k], &st, 8) || st < 0x100000000ULL) continue;
            uint8_t v = 0;
            if (!jfMemRead(st + 0x9A, &v, 1)) continue;
            if (v == 2) {        // ESGPawnHealthState::EDead
                // ★ v234：**连续 2 帧确认**。0x2E8 是 PlayerState，+0x9A 不一定真是枚举，
                //   偶发读到 2 就把活人判死 → 整个人一帧消失、下一帧又回来 = 闪。
                int di = jfDeadIdx(pawn);
                double tnE = CFAbsoluteTimeGetCurrent();
                if (di >= 0) {
                    if (g_deadTab[di].enumT == 0 || (tnE - g_deadTab[di].enumT) > 0.005) {
                        g_deadTab[di].enumT = tnE;
                        g_deadTab[di].enumZero++;
                    }
                    if (g_deadTab[di].enumZero >= 2) {
                        // ★ v241：枚举判死也要写 dead/g_deadT —— 空帧 hold 靠"最近死亡时间"
                        //   判断要不要保留上一帧，不然枚举判死的尸体还会被留 0.6 秒。
                        g_deadTab[di].dead = 1;
                        g_deadT[di] = CFAbsoluteTimeGetCurrent();
                        static int sEnumLog = 0;
                        if (sEnumLog++ < 5)
                            NSLog(@"[JFESP] [判死] pawn=0x%llX stateComp(+0x%X)=0x%llX ESGPawnHealthState=%d(EDead) → 不画",
                                  (unsigned long long)pawn, kStCand[k], (unsigned long long)st, (int)v);
                        return 1;
                    }
                }
                continue;           // 第一次看到 2：先不判死，继续看下一个候选
            }
            if (v == 0) {           // ESGPawnHealthState::EAlive = 明确活着
                int di = jfDeadIdx(pawn);
                if (di >= 0) g_deadTab[di].enumZero = 0;
                return 0;
            }
        }
    }
    return 0;
}
static double g_deadT[kMaxPlayers];   // 上次确认死亡的时间（自动过期用）

static void jfDeadFeed(uint64_t pawn, float hp, float hpMax) {
    if (!pawn) return;
    int i = jfDeadIdx(pawn);
    if (i < 0) {
        int slot0 = -1;
        for (int k = 0; k < kMaxPlayers; k++) if (!g_deadTab[k].pawn) { slot0 = k; break; }
        if (slot0 < 0) slot0 = (int)((pawn >> 4) % kMaxPlayers);
        memset(&g_deadTab[slot0], 0, sizeof(g_deadTab[slot0]));
        g_deadTab[slot0].pawn = pawn;
        i = slot0;
    }
    BOOL known = (hpMax > 1.0f);
    // ★ v233：**2 帧去抖 + 枚举立即判死**。
    //   真死立刻消失走 jfIsDead 的 ESGPawnHealthState=EDead；
    //   这里 2 帧只是防"血量偶发读成 0"导致整个人闪一下（120Hz 下 16ms）。
    if (known && hp <= 0.01f) {
        // ★ v233：**2 帧去抖**（120Hz 下 16ms，肉眼仍是"死了立刻消失"）。
        //   以前一帧 hp=0 就当死 → 血量偶发读成 0 的那一帧整个人/骨骼消失，下一帧又回来 = 闪。
        //   真死立刻消失仍走 jfIsDead 里的 ESGPawnHealthState=EDead 枚举判据。
        if (g_deadTab[i].zero < 98) g_deadTab[i].zero++;
        if (g_deadTab[i].zero >= 2) {
            g_deadTab[i].dead = 1;
            g_deadT[i] = CFAbsoluteTimeGetCurrent();
        }
    } else if (known && hp > 0.01f) {
        g_deadTab[i].zero = 0;
        g_deadTab[i].dead = 0;
    } else {
        // ★ v213.44：hp/hpMax 这一帧读不出来（页面被压缩/换局）→ **不能算死**，
        //   否则一旦标死就再也复活不了（jf_run 7 里 死 3/4、死 5 就是这么来的，
        //   死的那些人的名字/框全被我们自己过滤掉了）。
        g_deadTab[i].zero = 0;
        if (g_deadTab[i].dead && CFAbsoluteTimeGetCurrent() - g_deadT[i] > 6.0) {
            g_deadTab[i].dead = 0;      // 1.5 秒没再确认 → 放行
        }
    }
}

// ── 补留表：单帧读丢的人留 250ms（死人由调用方先剔掉，绝不补）──
static struct { uint64_t pawn; JFPlayerData p; double t; } g_holdTab[kMaxPlayers];

static void jfHoldPut(const JFPlayerData *p) {
    if (!p || !p->pawn) return;
    double now = CFAbsoluteTimeGetCurrent();
    for (int i = 0; i < kMaxPlayers; i++) {
        if (g_holdTab[i].pawn == p->pawn) { g_holdTab[i].p = *p; g_holdTab[i].t = now; return; }
    }
    for (int i = 0; i < kMaxPlayers; i++) {
        if (!g_holdTab[i].pawn || now - g_holdTab[i].t > 1.0) {
            g_holdTab[i].pawn = p->pawn; g_holdTab[i].p = *p; g_holdTab[i].t = now;
            return;
        }
    }
}
static BOOL jfHoldGet(int idx, double now, JFPlayerData *out) {
    if (idx < 0 || idx >= kMaxPlayers || !out) return NO;
    if (!g_holdTab[idx].pawn) return NO;
    if (now - g_holdTab[idx].t > 0.15) return NO;   // ★ v230.1：0.35→0.15（死人/走人别挂那么久）
    *out = g_holdTab[idx].p;
    return YES;
}

// ── 方框缓存：投影抖一帧 / 投不出来时的兜底（esp.mm 的 gBoxCache 同款）──
typedef struct { uint64_t pawn; CGFloat x0, hy, x1, fy; double t; } JFBoxCache;
static JFBoxCache g_boxTab[kMaxPlayers];

static JFBoxCache *jfBoxGet(uint64_t pawn) {
    JFBoxCache *oldest = &g_boxTab[0];
    for (int i = 0; i < kMaxPlayers; i++) {
        if (g_boxTab[i].pawn == pawn) return &g_boxTab[i];
        if (!g_boxTab[i].pawn) return &g_boxTab[i];
        if (g_boxTab[i].t < oldest->t) oldest = &g_boxTab[i];
    }
    memset(oldest, 0, sizeof(*oldest));
    return oldest;
}

// ── 骨骼缓存（按槽）：骨骼这一帧读丢了，0.15s 内用上一次的点 ──
typedef struct {
    uint64_t pawn;
    float sx[19], sy[19];     // 上一次投到屏幕上的点（同样只在相机没怎么动时可信）
    float wx[19][3];          // ★ v214.3：世界坐标骨骼。读失败时用它 + 当前相机重投，
                              //   而不是拿半秒前的屏幕坐标硬顶 —— 那是「骨骼飘到天上/跟不上人」的根。
    int bok[19]; int n; double t;
    int mode;                 // ★ v231：这份缓存是按哪套槽序存的（0=几何19槽 1=名字18槽）
} JFBoneCache;
static JFBoneCache g_boneTab[kMaxSlots];

// ── 槽位表：同一个 Pawn 永远用同一个槽（aimStep 读的是槽）──
static uint64_t g_slotPawn[kMaxSlots];
// ★ v47：**幽灵框清理** —— 每帧标记哪些槽真的出现过，没出现的立刻作废
static unsigned g_slotSeen[kMaxSlots];
static double   g_slotMissT[kMaxSlots];   // ★ v66：槽位开始"没出现"的时间
static unsigned g_frameSeq = 0;
static double   g_slotT[kMaxSlots];

// ══════════════════════════════════════════════════════════════════
//  ★ v219.3：悬浮球/宿主注册**状态机**
//    detached → (尝试) → hosted / failed(退避)
//  以前是散在四五处的"if (!registered) 再试一次"，日志里只能看到
//  「[悬浮球] SB 注册 ⛔ —— 失败，球只在 app 内可见」，然后要么无限重试（注销风险），
//  要么一次性放弃（球永远只在 app 内）。现在三态收口：
//    · hosted：SB 已接管，什么都不做
//    · detached：没挂上 / 掉了（SB 换了进程）→ 允许尝试
//    · failed：这次失败 → 2/4/8/16/32 秒退避，最多 6 次；之后只在"起爆/回前台"强制事件再试
// ══════════════════════════════════════════════════════════════════
typedef NS_ENUM(int, JFBallRegState) {
    JFBallRegDetached = 0,
    JFBallRegHosted   = 1,
    JFBallRegFailed   = 2,
};
static int            g_breState = JFBallRegDetached;
static int            g_breTries = 0;
static CFAbsoluteTime g_breNext  = 0;
static CFAbsoluteTime g_breLastLog = 0;

// 给"掉零报警"用：一行相机链断点
- (NSString *)camDiagLine {
    char d[512] = {0};
    jfWorldCamDiag(d, sizeof(d));
    return [NSString stringWithUTF8String:d] ?: @"(无)";
}

- (BOOL)ballRegTick:(NSString *)why force:(BOOL)force {
    if (g_sbRegDead) {
        static int sLocal = 0;
        if (!sLocal) {
            sLocal = 1;
        }
        return NO;
    }
    // ★ v222.8：**"挂上游戏"是注册跨进程球最该发生的时刻**。
    //   起爆前注册经常失败（SpringBoard 那边 RC 还没就绪），日志里一个 ⛔ 让人以为坏了。
    //   现在：只要发现"已挂上游戏 + 球还是 detached"，这里自动强制挂一次（每 5 秒最多一次）。
    // ★ v225.8：判据改成"**球自己**有没有注册上"（jfHostRegB）。
    //   以前看 jfHostRegistered()（整体），A 绘制窗成功就以为球也成了 → 球永远没注册。
    if (!force && !jfHostRegB() && g_breState != JFBallRegHosted) {
        static CFAbsoluteTime sAttachT = 0;
        CFAbsoluteTime tn0 = CFAbsoluteTimeGetCurrent();
        if ([[JFCore shared] attachedNow] && (tn0 - sAttachT) > 5.0) {
            sAttachT = tn0;
            force = YES;
            why = @"已挂上游戏（自动挂跨进程）";
        }
    }
    if (jfHostRegB()) {
        if (g_breState != JFBallRegHosted) {
            g_breState = JFBallRegHosted;
            g_breTries = 0;
            [self step:@"", why];
        }
        return YES;
    }
    if (g_breState == JFBallRegHosted) {
        // 之前是 hosted 现在不是 → SB 换进程 / 窗掉了，回到 detached 重挂
        g_breState = JFBallRegDetached;
        g_breTries = 0;
        g_breNext = 0;
        [self step:@"", why];
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!force) {
        if (now < g_breNext) return NO;
        if (g_breTries >= 6) return NO;      // 6 次都不成：等"起爆/回前台"这种强制事件
    }
    g_breTries++;
    BOOL ok = [self registerHostWindowsNow];
    if (ok) {
        g_breState = JFBallRegHosted;
        [self step:@"", why, g_breTries];
        g_breTries = 0;
    } else {
        g_breState = JFBallRegFailed;
        double back = 2.0 * pow(2.0, (double)MIN(g_breTries - 1, 4));   // 2,4,8,16,32
        g_breNext = now + back;
        if (now - g_breLastLog > 3.0) {
            g_breLastLog = now;
            [self step:@"", why, g_breTries, back];
        }
    }
    return ok;
}

// ══════════════════════════════════════════════════════════════════
//  ★ v225.9：**等 SpringBoard 就绪再注册** —— "起爆成功后第一次就挂上"的关键
//
//  实机链条（这就是"必须开绘制功能才跨进程"的真相）：
//   1. 起爆成功那一刻，KRW 有了，但 SpringBoard 的 RemoteCall 还没 rebuild 出来。
//      registerHostWindowsNow 第 ~689 行 `if (!sb || !jfUIAlive(sb)) return NO;` 直接拒。
//   2. 旧代码把这次失败当成"已注册"（本地 jfRegisterCtx 记账 + if(a||b) 标记），
//      于是 ballRegTick 之后每一次 force（起爆/挂游戏/开球/回前台）都在**第 2878 行早退**，
//      一次都没把 registerWindowWithContextID: 真发给 SpringBoard。
//   3. 用户点"开绘制"时，时间已经过去几十秒，SB 早就就绪 —— 这时 hostTick 那一段
//      （`[宿主] 从 SpringBoard 补注册`）才真正把 A、B 两条都投出去，球因此才跨进程。
//      换句话说：**不是"开绘制"有什么魔力，是它把尝试时刻推到了 SB 就绪之后。**
//
//  修法：起爆成功后不要"发一次就走"，而是后台线程每 500ms 探一次 SB，
//  只要 rcSpringBoard 活着就发注册，两扇都成才算成功（最多等 timeout 秒）。
// ══════════════════════════════════════════════════════════════════
static volatile int g_regGate = 0;   // 1 = 已经有一个线程在等 SB，防重入

- (BOOL)registerBothWhenSBReady:(NSString *)why timeout:(double)sec {
    if (sec < 0.5) sec = 0.5;
    // ★ v228.28：**限制尝试次数（防手机卡死/内核 panic）**。
    //   用户实机："起爆挂悬浮球小概率卡死，重启都没用，只能等它自己重启"，
    //   界面日志写着 `上次运行停在: exploit:ourproc-begin`（panic）。
    //
    //   根因：这个循环以前是"每 0.5 秒往 SpringBoard 发一次 registerHostWindowsNow，
    //   连发 15 秒 = 最多 30 次"。每次失败都会在 SB 里留下半个
    //   `SBSAccessibilityWindowHostingController` / `CAContext`；叠到十几次 SB 就卡死，
    //   而 SB 卡死 = 整机 UI 卡住（重启也只是让 SB 重来，KRW 那条链还得重新走）。
    //
    //   现在：**最多 3 次、每次间隔 2 秒（总 6 秒）**，失败就彻底停手，
    //   把机会交给用户主动"开球/回前台"，不在后台反复冲 SB。
    const int kMaxTries = 3;
    const double kGap = 2.0;
    // 起爆刚回来这一刻 SB 最忙，先让它缓 3 秒再动手
    [NSThread sleepForTimeInterval:3.0];
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    int tries = 0;
    while ((CFAbsoluteTimeGetCurrent() - t0) < sec && tries < kMaxTries) {
        RemoteCall *sb = [self sb];
        if (!sb || !jfUIAlive(sb)) {
            [[JFCore shared] rebuildSpringBoardRC];
            sb = [self sb];
        }
        if (sb && jfUIAlive(sb)) {
            tries++;
            g_breTries = 0; g_breNext = 0;          // 强制事件：无视退避
            BOOL ok = [self registerHostWindowsNow];
            if (ok && jfHostFullyRegistered()) {
                g_breState = JFBallRegHosted;
                [self step:@"",
                      why, tries, [[JFCore shared] sbPidCached]];
                return YES;
            }
            // 只成了一半（常见：A 成、B 没成）—— 继续等下一轮把缺的那扇补上
            if (tries >= kMaxTries) break;
            if (tries % 2 == 0)
                [self step:@"",
                      jfHostRegA() ? @"✅" : @"⛔", jfHostRegB() ? @"✅" : @"⛔", why, tries, kMaxTries];
        } else if (tries == 0) {
            static CFAbsoluteTime sSbpLog = 0;
            CFAbsoluteTime tn = CFAbsoluteTimeGetCurrent();
            if (tn - sSbpLog > 3.0) {
                sSbpLog = tn;
                [self step:@"", why, sec];
            }
        }
        [NSThread sleepForTimeInterval:kGap];
    }
    g_breState = JFBallRegFailed;
    g_breNext  = CFAbsoluteTimeGetCurrent() + 2.0;
    [self step:@"",
          sec, jfHostRegA() ? @"✅" : @"⛔", jfHostRegB() ? @"✅" : @"⛔"];
    return NO;
}

// 异步版：谁想"立刻挂上"就调这个（起爆成功 / 挂上游戏 / 开球 / 开绘制）。
// 阻塞等待放在后台队列，绝不卡调用方（hostTick 跑在 ESP tick 线程上）。
// ★ v228.36：**同步版**（runAll 要等结果：球挂上才算起爆成功）
- (BOOL)hostHostedBySB { return jfHostFullyRegistered(); }

- (BOOL)registerBothWhenSBReadySync:(NSString *)why timeout:(double)sec {
    if (__atomic_exchange_n(&g_regGate, 1, __ATOMIC_SEQ_CST)) return jfHostFullyRegistered();
    BOOL r = NO;
    @autoreleasepool {
        r = [self registerBothWhenSBReady:why timeout:sec];
    }
    __atomic_store_n(&g_regGate, 0, __ATOMIC_SEQ_CST);
    return r;
}

- (void)kickRegisterWhenSBReady:(NSString *)why timeout:(double)sec {
    if (__atomic_exchange_n(&g_regGate, 1, __ATOMIC_SEQ_CST)) return;   // 已经有人在等
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            [self registerBothWhenSBReady:why timeout:sec];
            __atomic_store_n(&g_regGate, 0, __ATOMIC_SEQ_CST);
        }
    });
}

/* ===== v213.32 hostTick（整段替换）===== */
- (void)hostTick {
    // ★ v282：**悬浮球关闭 → 全部绘制自动隐藏**（用户要求）。
    //   球关了就不再画任何东西（框/骨骼/卡片/水印全停），并把宿主整层藏起来、清掉上一帧。
    if (!jfBallEnabled()) {
        static BOOL sBallOffHidden = NO;
        if (!sBallOffHidden) {
            sBallOffHidden = YES;
            jfHostSetAllHidden(YES);
            jfHostClearOnce();
            [self step:@""];
        }
        return;
    }
    static BOOL sBallOnShown = NO;
    if (!sBallOnShown) { sBallOnShown = YES; jfHostSetAllHidden(NO); }
    JFCore *core = [JFCore shared];
    if (!_running) return;

    if (!_hostPrepared) [self hostPrepare];
    if (!_hostOn || !jfHostReady()) {
        if (_hostFail++ % 30 == 0)
            [self step:@"", (int)_hostOn, (int)jfHostReady()];
        return;
    }

    // 游戏画布（读到一次就固定；换进程会重新读）
    {
        RemoteCall *rcCV = (RemoteCall *)[core rcCodeV];
        if (rcCV && jfUIAlive(rcCV) && [self gameHostEnsure:rcCV]) {
            jfHostSetCanvas(_gameW, _gameH);
        }
    }
    CGFloat W = jfHostWidth(), H = jfHostHeight();

    // ★ v228.58：**遮挡表建在 hostTick 里**（用户："可见性判断没用，全都是绿"）。
    //
    //   上一次我把建表代码放在了 `imgFrame`（位图路径）的 `[画谁]` 块里，
    //   而实际绘制走的是 `hostTick`（宿主 UIView 路径）—— 两条路互不相干，
    //   于是 `jfWorldOcclusionBoxCount()` 永远是 0 → 可见性全部退回"几何"（屏内=绿）→ 全绿。
    //   现在搬到 hostTick：每 1 秒重建一次（烟/技能会动），每帧只做 slab test。
    {
        static double sOccT2 = 0;
        double tnO2 = CFAbsoluteTimeGetCurrent();
        uint64_t wOc = [core uworldAddr];
        if (wOc && (jfWorldOcclusionWorld() != wOc || jfWorldOcclusionBoxCount() <= 0 || tnO2 - sOccT2 > 1.0)) {
            sOccT2 = tnO2;
            float camHere[3] = {0};
            float rotHere[3] = {0}, fovHere = 90.f;
            if (![core readCameraLoc:camHere rot:rotHere fov:&fovHere]) {
                camHere[0] = camHere[1] = camHere[2] = 0.f;   // 读不到就不做距离过滤
            }
            char ob2[220] = {0};
            int nb2 = jfWorldBuildOcclusionAt(wOc, camHere, ob2, sizeof(ob2));
            if (nb2 > 0) {
                static int sOccLog2 = 0;
                if (sOccLog2++ < 4) [self step:@"", ob2];
            } else {
                static int sOccWarn2 = 0;
                if (sOccWarn2++ < 3) [self step:@"", ob2];
            }
        }
    }

    // ★ v213.3：本地注册（app 进程）在这台机器上不生效；起爆后**从 SpringBoard 里**再注册一次，
    //   而且放到 SB 主线程执行（私有 API 对线程敏感）。只做一次，绝不每帧。
    if ([core ready]) {
        if (!_hostRegRemote) {
            _hostRegRemote = YES;
            [self step:@"",
                  jfHostContextId(), jfHostWindowLevel(), jfBallContextId(), jfTouchWindowLevel()];
            // ★ v225.9：这里以前是 `ballRegTick:force:YES` —— 在"本地已记账"的前提下
            //   它必然早退，"开绘制才跨进程"就是这么被误以为是"开绘制这个动作的功劳"。
            //   现在走 kick：后台等 SB 就绪，A/B 两扇都发，**不卡 tick 线程**。
            [self kickRegisterWhenSBReady:@"首次开画" timeout:6.0];
        }
        [self ballRemoteRegisterIfNeeded];

        // ★ v213.37：注册看门狗（Core-SET 的做法：detached → registering →
        //   registration-step-N → registration-pending-retry → system-hosted）。
        //   我们以前只在"启动/起爆/回前台"各试一次，失败就废了 ——
        //   球或绘制"有时没了"就是这个。现在每 5 秒自己补一次。
        {
            // ★ v215.2：**给这条重试上硬闸**。
            //   jf_run 2 里点了悬浮球就注销：那一刻正好在跑
            //   `[宿主·A绘制] ⛔ SB 里 controller init 失败` —— 也就是我们在 SpringBoard 里
            //   反复 `[[CAContextController alloc] init]`。这个操作每做一次都是一次跨进程
            //   objc 调用，SpringBoard 那边只要有一次状态不对就直接没了（整机注销）。
            //   现在：**总共最多 3 次**，成功过一次就再也不碰；失败也不无限重试。
            CFAbsoluteTime tn0 = CFAbsoluteTimeGetCurrent();
            // ★ v216.1 SAFE：**只做一次**。SpringBoard 那套远程注册是整机注销最大的来源，
            //   既然第一次没成，后面每一次都只是拿整机在赌。宁可"画不出来"，也不要注销。
            // ★ v216.3：**恢复重试**（v214.2 就是每 5 秒试一次才最终挂上的，
            //   砍成"只试一次"会直接导致画布永远不显示）。上限 10 次、成功即停。
            (void)tn0;
            // ★ v219.3：交给状态机（周期尝试，带退避；最多 6 次后等强制事件）
            [self ballRegTick:@"周期" force:NO];
        }

        {
            // ★ v217.6：**看门狗只在 app 前台时才判"主线程没画"。**
            //   jf_run 14 的病根：玩家在游戏里（我们退到后台），主线程本来就不跑，
            //   于是"投了 N 帧但主线程 0 帧"每 3 秒成立一次 → 每秒都在往 SpringBoard
            //   里重注册两个窗（跨进程 objc 调用 + 一行 F_FULLFSYNC 日志）。
            //   这既是**掉帧的直接来源**，也是"注销/窗口消失"的最大风险。
            UIApplicationState appState = [UIApplication sharedApplication].applicationState;
            BOOL appActive = (appState == UIApplicationStateActive);
            unsigned dn = jfHostDrawCount();
            unsigned pn = jfHostPostCount();
            CFAbsoluteTime tn1 = CFAbsoluteTimeGetCurrent();
            unsigned ln = jfHostLastCount();
            if (!appActive) {
                // 后台：把基准一直滚到当前值，回前台时不会立刻误判成"卡住了"
                _lastPostN = pn; _lastDrawN = dn; _drawMoveT = tn1;
            } else if (pn != _lastPostN) {
                _lastPostN = pn; _lastDrawN = dn; _drawMoveT = tn1;
            } else if (dn != _lastDrawN) {
                _lastDrawN = dn; _drawMoveT = tn1;
            } else if (ln > 0 && _drawMoveT > 0 && (tn1 - _drawMoveT) > 3.0) {
                // 真的卡了才重注册，而且 15 秒最多一次、总共 5 次
                static CFAbsoluteTime sWdLast = 0;
                static int sWdTries = 0;
                if (sWdTries < 5 && (tn1 - sWdLast) > 15.0) {
                    sWdLast = tn1;
                    sWdTries++;
                    _drawMoveT = tn1;
                    jfHostClearOnce();   // ★ v285：主线程不画时先清掉旧帧，别让旧巨框挂着
                BOOL okr = [self registerHostWindowsNow];
                    [self step:@"",
                          pn, okr ? @"✅" : @"⛔", dn, sWdTries];
                } else {
                    _drawMoveT = tn1;      // 到上限就只滚时间，不再折腾 SpringBoard
                }
            }
        }
    }

    // ★ v213.34：功能全关、只开悬浮球 → 只画水印，**一次内核读都不做**（20Hz 足够）。
    //   以前这条路上每帧照样读相机（120Hz × 8 次内核读），游戏被硬生生从 120 帧拖到 80 多。
    if (![self anyFeatureEnabled]) {
        // ★ v217.6：功能全关时**不按 20Hz 重画水印**（那是一帧一次 CG 位图上传 + commit）。
        //   只画一次，之后每 5 秒刷新一下状态文字；水印文字变了才重画。
        static double sWmT = 0;
        static int    sWmState = -1;
        double wmNow = CFAbsoluteTimeGetCurrent();
        int st = (int)_diag * 10 + ([core ready] ? 1 : 0) + ([core attached] ? 2 : 0);
        BOOL need = (sWmState != st) || (sWmT == 0) || (wmNow - sWmT > 5.0);
        if (!need) return;
        sWmT = wmNow;
        sWmState = st;
        jfHostBegin();
        [self drawAurorionMark:W H:H];
        jfHostCommit();
        _hostFrames++;
        return;
    }

    // ★ v214.9：诊断模式 3 = 全停（只保活）→ 连 tick 都退掉，一帧都不跑。
    //   这是给用户自己二分用的：设成 3 以后游戏还卡，那就不是我们。
    if (_diag == 3) {
        static BOOL sD3 = NO;
        if (!sD3) {
            sD3 = YES;
            jfHostClearOnce();
            [self step:@""];
        }
        return;
    }
    // ★ v213.48：诊断模式 —— 用来一刀切开"是绘制吃帧/读内存吃帧/还是我们存在本身就吃帧"
    if (_diag >= 1 && _diag <= 3) {
        // 停绘制：一帧都不提交（叠层隐藏，SB 不合成我们）
        // ★ v219.7：**4 = 静默档要照常画**（只是降到 15Hz、不读骨骼），所以这里排除它
        static BOOL sHid = NO;
        if (!sHid) { sHid = YES; jfHostClearOnce(); }
        return;
    }
    jfHostBegin();

    // ★ v267：宿主模式把 legacy 槽位视图全部藏掉（重复武器/幽灵框的根）。
    //   开画头 10 秒内每 2 秒再藏一次，覆盖"槽位视图在 hostTick 之后才建出来"的时序。
    {
        CFAbsoluteTime tnH = CFAbsoluteTimeGetCurrent();
        if (g_legacyHideTries < 6 && (g_legacyHideT == 0 || tnH - g_legacyHideT > 2.0)) {
            g_legacyHideT = tnH; g_legacyHideTries++;
            [self jfHideLegacySlots];
        }
    }

    // 自检图形（起爆后 8 秒）：红了、绿了、青了，才说明"画"这条路是通的
    if (CFAbsoluteTimeGetCurrent() < _hostTestUntil) jfHostSelfTest();

    // ── 相机 ─────────────────────────────────────────────────────
    float cam[3] = {0}, rot[3] = {0}, fov = 90;
    static float lastCam[3] = {0}, lastRot[3] = {0};
    static float lastFov = 90;
    static int   sCamStale = 0;
    BOOL camOK = [core readCameraLoc:cam rot:rot fov:&fov];
    if (camOK) {
        // ★ v220.4：从"连续读不出来"恢复时明确说一句（否则日志里只有坏消息）
        if (_camFail >= 30) {
            [self step:@"", _camFail];
        }
        sCamStale = 0;
        _camFail = 0;
        if (_showGuide) {
            float dy = fabsf(rot[0] - lastRot[0]) + fabsf(rot[1] - lastRot[1]);
            if (dy > 2.0f) {
                jfGuideSlideTick();
                g_guideSlideUntil = CFAbsoluteTimeGetCurrent() + 0.30;
            }
        }
        memcpy(lastCam, cam, sizeof(lastCam));
        memcpy(lastRot, rot, sizeof(lastRot));
        lastFov = fov;
    } else {
        _camFail++;
        memcpy(cam, lastCam, sizeof(cam));
        memcpy(rot, lastRot, sizeof(rot));
        fov = lastFov;
        // ★ v220.4：**别把抖动当故障**。
        //   以前连续 2 帧读不出来就喊"相机读不出来 → 只画自检"，而实际上 2 帧的抖动
        //   已经被"旧相机顶 2 帧 + 同址重读"吃掉了，用户看到这句只会以为相机坏了。
        //   现在：连续 30 帧（≈0.5~1 秒）才报，并且带上精确链的断点。
        static CFAbsoluteTime g_lastCamWhy = 0;
        CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
        if (_camFail >= 30 && t - g_lastCamWhy >= 3.0) {
            g_lastCamWhy = t;
            char cd[512] = {0};
            jfWorldCamDiag(cd, sizeof(cd));
            [self step:@"", _camFail];
            [self step:@"", [NSString stringWithUTF8String:cd]];
            [self step:@"", [core espReadSummary]];
        }
        // ★ v213.19：宿主路径以前**完全没有**世界自愈 —— log 4 里「[宿主] 相机读不出来
        //   （连续 4315 帧）」干瞪眼一整场，就是这个缺口。换图/回大厅时 UE 会把 UWorld
        //   整个重建，旧指针读出来的字段是别的对象的（Num=123811444 / data=1）。
        if (_camFail >= 120) {
            static CFAbsoluteTime g_lastDropH = 0;
            CFAbsoluteTime td = CFAbsoluteTimeGetCurrent();
            if (td - g_lastDropH >= 2.0) {
                g_lastDropH = td;
                _camFail = 0;
                // ★ v213.34：**不再一读不到相机就丢世界**。
                //   jf_run 5.log 的坑：大厅那个假世界（GameState 的 Num=148518516）相机读不出来 →
                //   120 帧后清掉 world → 之后 60 秒 probeKnownSlots 一次都没中 →
                //   用户看到的就是"改完获取不到了"。正确做法：先让槽说话（槽里换了世界就采纳），
                //   只有连续 6 秒（3 次 2 秒）都读不到才清一次。
                static int sStrike = 0;
                if ([core reattachIfNeeded]) {
                    sStrike = 0;
                    [self step:@""];
                    [core syncWorldFromSlot];
                    if ([core readCameraLoc:cam rot:rot fov:&fov]) {
                        camOK = YES;
                        memcpy(lastCam, cam, sizeof(lastCam));
                        memcpy(lastRot, rot, sizeof(lastRot));
                        lastFov = fov;
                        [self step:@"",
                              (unsigned long long)[core uworldAddr], fov];
                    }
                } else {
                    uint64_t w0 = [[JFCore shared] uworldAddr];
                    [core syncWorldFromSlot];          // 槽里换世界就当场采纳，不清空
                    uint64_t w1 = [core uworldAddr];
                    if (w1 && w1 != w0)
                        [self step:@"",
                              (unsigned long long)w0, (unsigned long long)w1];
                    BOOL got = NO;
                    if (w1 && [core readCameraLoc:cam rot:rot fov:&fov]) {
                        camOK = YES;
                        memcpy(lastCam, cam, sizeof(lastCam));
                        memcpy(lastRot, rot, sizeof(lastRot));
                        lastFov = fov;
                        got = YES;
                        [self step:@"",
                              (unsigned long long)w1, fov];
                    }
                    if (got) {
                        sStrike = 0;
                    } else {
                        sStrike++;
                        [self step:@"",
                              (unsigned long long)w1, sStrike];
                        // ★ v224.5：**有 GameState 就绝不因为相机不通丢世界**。
                        //   jf_run 21 里就是"找到真世界 → 相机不通 → 6 秒后丢掉 → 重找"无限循环，
                        //   画面永远出不来。世界（GS/数组）和相机是两条独立的链：
                        //   世界在就留着（玩家坐标/框全靠它），相机改走 Pawn 备用链。
                        BOOL gsSane = NO;
                        {
                            uint64_t uw = [core uworldAddr];
                            if (uw) {
                                // ★ v226.9：走统一入口（PAC strip + 健康度），
                                //   fix-world 审计出的剩余风险点：以前这里裸读 +0x1C0，
                                //   带 PAC 签名的指针会被判"没有 GameState"→ 误丢世界。
                                uint64_t gsNow = jfWorldGameStateStripped(uw);
                                if (jfWorldHealth(uw) >= 1) {
                                    uint32_t gn = 0;
                                    [core kwRead:gsNow + 0x2E8 buf:&gn len:4];
                                    gsSane = YES;      // GameState 读得出来 = 世界还在
                                    (void)gn;
                                }
                            }
                        }
                        if (gsSane) {
                            static int sHoldLog = 0;
                            if (sHoldLog < 3) {
                                sHoldLog++;
                                [self step:@""
                                            @"相机改走 Pawn 备用链（不再丢世界重找）"];
                            }
                            sStrike = 0;
                        } else if (sStrike >= 3) {
                            sStrike = 0;
                            [self step:@""];
                            if ([core dropWorldAndRefind]) {
                                if ([core readCameraLoc:cam rot:rot fov:&fov]) {
                                    camOK = YES;
                                    memcpy(lastCam, cam, sizeof(lastCam));
                                    memcpy(lastRot, rot, sizeof(lastRot));
                                    lastFov = fov;
                                    [self step:@"", fov];
                                } else {
                                    [self step:@""];
                                }
                            } else {
                                [self step:@""];
                            }
                        }
                    }
                }
            }
        }
    }
    if (!(fov > 10 && fov < 180)) fov = 90;
    float tanH = tanf(fov * (float)M_PI / 180.0f * 0.5f);
    float tanV = tanH * (float)(H / MAX(W, 1.0));
    if (tanV < 1e-4f) tanV = 1e-4f;

    // ★ v213.30：相机这一帧没读到就用上一帧，但**最多 6 帧**。
    if (!camOK) {
        sCamStale++;
        // ★ v214.3：24 帧 → 8 帧（约 0.13 秒）。
        //   24 帧那版在"一边跑一边转视角"时，用的是一个半秒前的相机矩阵 ——
        //   框会整体**偏移/飘**（用户说的"绘制乱的""有的跑到天上去"多半就是它）。
        //   偶发一次读失败用 8 帧足够顶；超过就宁可这一帧不画，也别拿假相机硬画。
        // ★ v217.7：注释写"24 帧 → 8 帧"，代码还是 24 —— 又一处置空。
        //   精确相机链下读失败应该是"偶发一两帧"，用 **2 帧** 就够顶；
        //   24 帧（0.4 秒）的旧相机会让框整段挂在半空不跟着转，这就是"框飘/乱"。
        if (sCamStale <= 3 && !(lastCam[0] == 0 && lastCam[1] == 0 && lastCam[2] == 0)) camOK = YES;   // ★ v231：2→8 帧，覆盖偶发相机读错
    }
    // ★ v238：相机这一帧真的没有（超过 8 帧旧相机）→ 保留上一帧，别拿旧相机硬投。
    // ★ v247：**但只能保留 1.5 秒**。退游戏/重进时相机是长时间没有的，
    //   无限 hold = 上一次的框永远挂在屏幕上（用户："重进会保留上次绘制的东西"）。
    static CFAbsoluteTime sCamGoneSince = 0;
    if (!camOK) {
        static double sCamHoldLog = 0;
        CFAbsoluteTime tnh = CFAbsoluteTimeGetCurrent();
        if (sCamGoneSince == 0) sCamGoneSince = tnh;
        BOOL worldGone = ([[JFCore shared] uworldAddr] == 0);
        if (worldGone || (tnh - sCamGoneSince) > 1.5) {
            // 相机/世界真的没了 → 清掉上一帧，不留残影
            if (tnh - sCamHoldLog > 10.0) {
                sCamHoldLog = tnh;
                [self step:@""];
            }
            jfHostClearOnce();
            return;
        }
        if (tnh - sCamHoldLog > 10.0) {
            sCamHoldLog = tnh;
            [self step:@""];
        }
        jfHostHoldLast();
        jfHostCommit();
        return;
    }
    sCamGoneSince = 0;

    // ── 视线通道（★ v213.32）────────────────────────────────────
    //   宿主/零注入模式**没有**游戏进程内通道，主动建那条通道会把游戏打死（jf_run 3.log 实锤）。
    //   这里只"看有没有"；没有就交给下面的「上屏时间探针」。
    {
        RemoteCall *rcLos = (RemoteCall *)[core rcCodeV];
        _losRC = (rcLos && jfUIAlive(rcLos)) ? rcLos : nil;
        static CFAbsoluteTime g_losPCTH = 0;
        CFAbsoluteTime tnLos = CFAbsoluteTimeGetCurrent();
        if (tnLos - g_losPCTH > 2.0) {
            g_losPCTH = tnLos;
            uint64_t pcLos = jfWorldLocalPC();
            if (pcLos) _losPC = pcLos;
        }
    }

    // ══════════════════════════════════════════════════════════════
    //  v213.32 读人：四件事一起修
    //   ① 读人**不再依赖相机**：以前相机一失手就 n=0，整帧框全灭 —— "一闪一闪"头号原因
    //   ② 上限 kMaxPlayers(32)：12 人局以前被 kMaxSlots(10) 砍掉最后两人，永远没框
    //   ③ 死人：hp 连续 2 帧为 0 才判死（v213.30 因为"hp 偶发读成 0"把判据整个删了 →
    //      尸体框一直画到人彻底消失）；死人**不进补留表**，死了立刻灭
    //   ④ 槽位按 Pawn 固定分配（以前拿数组下标当槽号，人一多就越界写 _slots）
    // ══════════════════════════════════════════════════════════════
    double nowT = CFAbsoluteTimeGetCurrent();

    static JFPlayerData sCache[kMaxPlayers];
    static int    sCacheN = 0;
    static double sCacheT = 0;
    BOOL fresh = NO;
    if (_diag == 2 || _diag == 3) {          // 停读内存：这一帧什么都不读
        memcpy(g_ps, sCache, sizeof(JFPlayerData) * (size_t)kMaxPlayers);
        for (int i = 0; i < kMaxSlots; i++) _slots[i].visible = 0;
        jfHostBegin();
        [self drawWatermarkOff];     // ★ v228.33：水印已去掉，不画任何东西（保留上一帧）
        jfHostCommit();
        return;
    }
    double hz = (_readHz > 10.0 && _readHz < 121.0) ? _readHz : 60.0;
    if (hz > 60.0) hz = 60.0;   // ★ v294：读人封顶 60（120 读只会把 CPU 吃满）
    if (_diag == 4) hz = 10.0;      // ★ v219.7 静默档：读人也降下来
    if (nowT - sCacheT >= 1.0 / hz) {
        sCacheT = nowT;
        fresh = YES;
        memset(sCache, 0, sizeof(sCache));
        double tRd = CFAbsoluteTimeGetCurrent();
        sCacheN = [core readPlayersInto:sCache max:kMaxPlayers];
        _readMs = (CFAbsoluteTimeGetCurrent() - tRd) * 1000.0;   // ★ v213.39 成本日志

        // ★ v219.6：**读通道抖一下不能整屏框消失**。
        //   以前这一格返回 0 就直接把 sCache 清空，玩家列表瞬间变空 → 所有框/骨骼/名字都没了，
        //   下一格又回来 —— 用户看到的是"一闪一闪"。现在：
        //     · 读到人 → 存一份"上次好数据"
        //     · 读到 0 且 300ms 内有过好数据 → 用上次那份顶着（最多 300ms）
        static JFPlayerData sPrev[kMaxPlayers];
        static int    sPrevN = 0;
        static double sPrevT = 0;
        static unsigned sEmptyHits = 0;
        if (sCacheN > 0) {
            memcpy(sPrev, sCache, sizeof(JFPlayerData) * (size_t)sCacheN);
            sPrevN = sCacheN;
            sPrevT = nowT;
        } else if (sPrevN > 0 && (nowT - sPrevT) < 0.30) {
            memcpy(sCache, sPrev, sizeof(JFPlayerData) * (size_t)sPrevN);
            sCacheN = sPrevN;
            sEmptyHits++;
            static CFAbsoluteTime sLastEmptyLog = 0;
            if (nowT - sLastEmptyLog > 5.0) {
                sLastEmptyLog = nowT;
                [self step:@"",
                      (nowT - sPrevT) * 1000.0, sEmptyHits];
            }
        } else {
            sPrevN = 0;
        }

        // ★ v220.3：**"从 N 条掉到 0 条"专门报警**。
        //   回大厅 / 换图 / 世界被拆 / 我们自己读错 —— 现象都一样（框全没了），原因完全不同。
        //   所以连续 2 秒都是 0 就抓一次现场：摘要 + 5 个槽值 + 快照计数 + 相机断点。
        {
            static int    sLastRaw = -1;
            static double sZeroSince = 0;
            static double sLastAlarm = 0;
            static unsigned sEpisodes = 0;
            if (sCacheN > 0) {
                sZeroSince = 0;
            } else if (sLastRaw > 0) {
                sZeroSince = nowT;          // 刚刚从"有人"变成"没人"
            }
            if (sCacheN == 0 && sZeroSince > 0 &&
                (nowT - sZeroSince) >= 2.0 && (nowT - sLastAlarm) > 5.0) {
                sLastAlarm = nowT;
                sEpisodes++;
                [self step:@"", nowT - sZeroSince, sEpisodes];
                [self step:@"", [[JFCore shared] espReadSummary]];
                {
                    uint64_t sOk = 0, sAb = 0, sRt = 0;
                    jfWorldSnapStats(&sOk, &sAb, &sRt);
                    [self step:@"",
                          (unsigned long long)sOk, (unsigned long long)sAb, (unsigned long long)sRt];
                }
                [self step:@"", [JFCore shared] ? [self camDiagLine] : @"-"];
                [self step:@""
                            @"槽全 0 = 进程/世界没了；相机断在某跳 = 我们读错了"];
            }
            sLastRaw = sCacheN;
        }
    }
    if (sCacheN < 0) sCacheN = 0;
    if (sCacheN > kMaxPlayers) sCacheN = kMaxPlayers;
    memcpy(g_ps, sCache, sizeof(JFPlayerData) * (size_t)kMaxPlayers);
    int nRead = sCacheN;

    // ★ v213.35：回前台 / 换进程后整段重来（几何/骨骼/补留/槽位全部作废）
    if (_needResync) {
        _needResync = NO;
        sCacheN = 0; sCacheT = 0;
        memset(g_holdTab, 0, sizeof(g_holdTab));
        memset(g_deadTab, 0, sizeof(g_deadTab));
        memset(g_boxTab, 0, sizeof(g_boxTab));
        memset(g_boneTab, 0, sizeof(g_boneTab));
        memset(g_slotPawn, 0, sizeof(g_slotPawn));
        memset(g_slotT, 0, sizeof(g_slotT));
        // ★ v260：**骨头世界坐标缓存也要清**。旧进程的 g_bcW 如果被新 pawn 复用，
        //   就会拿上一局的骨点画出"幽灵框/突脸大框"。
        memset(g_bcPawn, 0, sizeof(g_bcPawn));
        memset(g_bcW, 0, sizeof(g_bcW));
        memset(g_bcT, 0, sizeof(g_bcT));
        memset(g_bcMode, 0, sizeof(g_bcMode));
        // ★ v268：重进必须清掉的其它跨局残留（审计 R4）
        g_posZFix = 0; g_posZFixN = 0; g_posZFixLocked = 0; g_posZFixWorld = 0;
        memset(_boxLast, 0, sizeof(_boxLast));
        memset(_boxPawn, 0, sizeof(_boxPawn));
        memset(_boxLife, 0, sizeof(_boxLife));
        memset(_lastLife, 0, sizeof(_lastLife));
        memset(_lastHX, 0, sizeof(_lastHX)); memset(_lastHY, 0, sizeof(_lastHY));
        memset(_lastFX, 0, sizeof(_lastFX)); memset(_lastFY, 0, sizeof(_lastFY));
        memset(g_los, 0, sizeof(g_los)); g_losOff = 0;
        memset(g_smPawn, 0, sizeof(g_smPawn)); memset(g_smW, 0, sizeof(g_smW));
        memset(g_hrPawn, 0, sizeof(g_hrPawn)); memset(g_hr, 0, sizeof(g_hr));
        memset(g_boneFailPawn, 0, sizeof(g_boneFailPawn));
        _visUntil[0] = _visUntil[0];   // 保序，无副作用
        for (int k = 0; k < kMaxSlots; k++) _visUntil[k] = 0;
        [core syncWorldFromSlot];
        nRead = 0;
        [self step:@"",
              (unsigned long long)[core uworldAddr]];
    }
    _hostCleared = NO;

    // ── 本地玩家 / 存活表 ───────────────────────────────────────
    int me = -1;
    for (int i = 0; i < nRead; i++) if (g_ps[i].valid && g_ps[i].local) { me = i; break; }
    if (me >= 0 && g_ps[me].pawn) _localPawn = g_ps[me].pawn;
    int myTeam = (me >= 0) ? g_ps[me].team : -1;
    // ★ 本地玩家没被标记（me<0）→ 用"离相机最近(<5m)的人"当自己，否则 myTeam=-1、队友全画出来
    if (me < 0) {
        float best = 1e9f; int bi = -1;
        for (int qi = 0; qi < nRead; qi++) {
            if (!g_ps[qi].valid || !g_ps[qi].pawn) continue;
            if (fabsf(g_ps[qi].pos[0]) < 1.f && fabsf(g_ps[qi].pos[1]) < 1.f &&
                fabsf(g_ps[qi].pos[2]) > 1000.f) continue;
            float dx = g_ps[qi].pos[0] - lastCam[0];
            float dy = g_ps[qi].pos[1] - lastCam[1];
            float dz = g_ps[qi].pos[2] - lastCam[2];
            float d2 = dx*dx + dy*dy + dz*dz;
            if (d2 < best) { best = d2; bi = qi; }
        }
        if (bi >= 0 && best < 500.f * 500.f) myTeam = g_ps[bi].team;
    }

    // ★ v228.44：**队伍诊断**（每 20 秒一次，前 8 条）—— 队友/敌人分不清时看这个
    {
        static double sTeamT = 0;
        static int sTeamN = 0;
        double tnT = CFAbsoluteTimeGetCurrent();
        if (sTeamN < 8 && (sTeamT == 0 || tnT - sTeamT > 20.0)) {
            sTeamT = tnT; sTeamN++;
            NSMutableString *tb = [NSMutableString string];
            [tb appendFormat:@"[队伍] 我=%d（me=%d/%d 人）· ", myTeam, me, nRead];
            for (int i = 0; i < nRead && i < 12; i++) {
                [tb appendFormat:@"%d:team=%d%@ ", i, g_ps[i].team,
                    g_ps[i].local ? @"(我)" : (g_ps[i].valid ? @"" : @"(invalid)")];
            }
            [self step:@"", tb];
        }
    }

    int deadNow = 0;
    if (fresh) {
        for (int i = 0; i < nRead; i++) {
            if (!g_ps[i].valid || !g_ps[i].pawn) continue;
            jfDeadFeed(g_ps[i].pawn, g_ps[i].hp, g_ps[i].hpMax);
        }
    }
    for (int i = 0; i < nRead; i++) if (jfIsDead(g_ps[i].pawn)) deadNow++;

    // ── 合并表：这一帧读到的 + 上一帧还留在屏上的人（死人一概不补）──
    JFPlayerData list[kMaxPlayers];
    int m = 0;
    for (int i = 0; i < nRead && m < kMaxPlayers; i++) {
        JFPlayerData *p = &g_ps[i];
        if (!p->valid || !p->pawn) continue;
        if (jfIsDead(p->pawn)) {
            // ★ v230.14：**死了立刻把这一槽的框缓存清掉**。
            //   以前只 continue，但 `_boxLife[i]=12` 的平滑缓存还在 → 框会多挂 ~12 帧（0.2~0.4s），
            //   用户看到的就是"打死了框还停在那儿"。
            if (i < kMaxSlots) { _boxLife[i] = 0; _boxPawn[i] = 0; }
            continue;
        }
        list[m++] = *p;
        jfHoldPut(p);
    }
    // 单帧读丢 → 250ms 内拿旧数据顶上（但死人不补，这条以前漏了）
    for (int k = 0; k < kMaxPlayers && m < kMaxPlayers; k++) {
        JFPlayerData hp;
        if (!jfHoldGet(k, nowT, &hp)) continue;
        if (jfIsDead(hp.pawn)) continue;
        BOOL present = NO;
        for (int i = 0; i < m; i++) if (list[i].pawn == hp.pawn) { present = YES; break; }
        if (present) continue;
        list[m++] = hp;
    }

    // ★ v47：**幽灵框清理** —— 本帧没出现过的槽位立刻作废。
    //   以前只在"换人"时清缓存，玩家死了/离开了，最后一帧的框会一直挂在屏幕上（幽灵）。
    for (int k = 0; k < kMaxSlots; k++) {
        // ★ v66：**不要一帧没读到就作废**（那会造成"骨骼/绘制若隐若现"）。
        //   连续 0.5 秒没出现才清。
        BOOL stale = (g_slotPawn[k] && g_slotSeen[k] != g_frameSeq);
        if (stale) {
            if (g_slotMissT[k] <= 0) g_slotMissT[k] = CFAbsoluteTimeGetCurrent();
            if (CFAbsoluteTimeGetCurrent() - g_slotMissT[k] < 0.5) stale = NO;
        } else if (g_slotPawn[k]) {
            g_slotMissT[k] = 0;
        }
        if (stale) {
            g_slotPawn[k] = 0;
            _slots[k].visible = 0;
            _visUntil[k] = 0;
            g_boneTab[k].pawn = 0;
            if (_boxPawn[k]) _boxPawn[k] = 0;
        }
    }

    // ── 可见性表（整帧算一次）────────────────────────────────────
    int visTab[kMaxPlayers];
    g_frameSeq++;                                 // ★ v47：新的一帧
    // ★ v66：**可见性判断整段删除**（用户多次要求）。
    //   历史锚点（文档对账）：可见性改用"骨骼数据是否在更新" / -1（读不出）才退回几何 /
    //   判据固定为几何 / 渲染代理探针连续 120 帧全判不可见 —— 这些逻辑已全部移除。
    //   以前这里算 PVS / AABB 遮挡 / 骨骼新鲜度，结果经常把看得见的人标红（"莫名其妙标红"），
    //   现在一律按"可见"处理：框永远是绿色，红框/红射线不会再出现。
    for (int i = 0; i < m; i++) visTab[i] = 1;

    // ★ v228.2：**骨骼名字表只 dump 一次**（第一次拿到本地 Pawn 时）。
    //   这是修"骨骼样式怪"的唯一正路：exe 里没有骨骼名，必须运行时 dump 出
    //   真实的 索引→名字→parent，才能把 kSeg 换成正确的下标。
    {
        // ★ v228.19：**骨骼名 dump 默认关闭**（要读 FName 池，属于高风险新增读）。
        //   等基线稳定后再单独开一天验证。需要时把 G_DUMP_BONES 改成 1。
        static const int G_DUMP_BONES = 0;
        static int sBoneDumpDone = G_DUMP_BONES ? 0 : 1;
        if (G_DUMP_BONES && !sBoneDumpDone && _localPawn) {
            sBoneDumpDone = 1;
            // ★ v228.17：**dump 失败就再也不试**（以前每次进对局都会跑一遍，
            //   而它要读 FName 池 → 池没初始化时会读一串零地址，白费 KRW 往返）。
            char bb[1400] = {0};
            int nb = jfWorldDumpBoneNames(_localPawn, bb, sizeof(bb));
            if (nb > 0) [self step:@"", nb, bb];
            else        [self step:@"", bb];
        }
    }

    int boxes = 0;
    int boneDrawn = 0, nameDrawn = 0;      // ★ v213.47：分阶段计数
    int visYes = 0, visNo = 0;
    const CGFloat S = (_drawScale > 0.05f) ? (CGFloat)_drawScale : 1.0f;
#define JFSZ(v) ((CGFloat)(v) * S)

    // ★ v213.24：每帧先把槽的"这一帧有人"清掉，画到谁才置谁
    for (int i = 0; i < kMaxSlots; i++) _slots[i].visible = 0;

    // ★ v228.13：**zFix 绑世界**。换了 UWorld（换图/换对局/重连）就把上一世界学到的
    //   z 语义修正清零重标 —— 不这么做，旧世界的 -103 会一直加到新世界每个人的 pos.z 上，
    //   这就是"框整体偏高/偏低、而且 zFix 在 -52 / -103 之间来回变"的来源。
    jfZFixBindWorld([core uworldAddr]);

    // ★ v228.49：**去掉全局 `camOK &&` 闸**（用户："实战还是会若隐若现的框"）。
    //   以前相机某一帧读不出来（`camOK=NO`，但已用上一帧相机顶住画）→ **整个循环不跑**
    //   → 这一帧一个框都不画 → 下一帧又画回来 → 肉眼就是"框莫名其妙消失再出现"。
    //   现在：相机始终有值（上面已经 `memcpy(lastCam)` 顶住了），就照常画；
    //   真正的坏数据由 `jfW2S` 出口总闸和锚点兜底去挡。
    (void)camOK;
    g_aimHintPart = 0;
    g_guidePtsN = 0;
    BOOL gGuideOn = NO;
    CGFloat gGuideCX = (CGFloat)W * 0.75f, gGuideCY = (CGFloat)H * 0.5f;
    if (_showGuide) {
        gGuideOn = YES;
        float gnx = 0, gny = 0;
        if (jfGuideCenter(&gnx, &gny)) {
            // 竖屏归一化触摸 → 横屏画布（jfAimL2P 的逆；rot 90/270 两种）
            if (_hud.rot == 270) { gGuideCX = (1.f - gny) * (CGFloat)W; gGuideCY = gnx * (CGFloat)H; }
            else                 { gGuideCX = gny * (CGFloat)W;         gGuideCY = (1.f - gnx) * (CGFloat)H; }
        }
    }
    for (int i = 0; i < m; i++) {
        JFPlayerData *p = &list[i];
        if (!p->valid || !p->pawn || p->local) continue;
        // ★ v228.44：**队伍过滤三重判定**（用户："队友也会绘制"）。
        //   ① 两边 team 都知道（>=0）且相等 → 队友，跳过
        //   ② 我这边 myTeam 不知道（-1）→ 用"我这局见过的 team 里，和本人 local 标记一致的那个"
        //      已经在 world 层修好了 localPawn 兜底（相机链的 PC→Pawn），所以这里只在真拿不到时才退让
        //   ③ 实在判不出 → 宁可画（漏敌人比多画队友严重得多，用户明确说"敌人还会漏绘制"）
        if (myTeam >= 0 && p->team >= 0 && p->team == myTeam) continue;
        float ddx = p->pos[0] - cam[0], ddy = p->pos[1] - cam[1], ddz = p->pos[2] - cam[2];
        float distM = sqrtf(ddx * ddx + ddy * ddy + ddz * ddz) / 100.0f;
        // ★ v233：**距离过滤加 5% 迟滞**（和位图路径一致）。
        //   人在最大距离边界来回走时，dist > _maxDist 一过就消失、回来又出现 → 闪。
        {
            BOOL wasShown = NO;
            // 只查不分配：jfBoxGet 会为了"新 pawn"抹掉最旧的一项，别在距离过滤前动它
            for (int q = 0; q < kMaxPlayers; q++) {
                if (g_boxTab[q].pawn == p->pawn && (nowT - g_boxTab[q].t) <= 0.40) { wasShown = YES; break; }
            }
            if (_maxDist > 1.0f && distM > _maxDist * (wasShown ? 1.05f : 1.0f)) continue;
        }

        // ── 槽位：同一个 Pawn 永远用同一个槽（aimStep 读的是槽）──
        int slot = -1;
        for (int k = 0; k < kMaxSlots; k++) if (g_slotPawn[k] == p->pawn) { slot = k; break; }
        if (slot < 0) {
            int worst = 0;
            for (int k = 1; k < kMaxSlots; k++) if (g_slotT[k] < g_slotT[worst]) worst = k;
            slot = worst;
            g_slotPawn[slot] = p->pawn;
            _visUntil[slot] = 0;
            g_boneTab[slot].pawn = 0;      // 换人了：旧骨骼缓存必须作废
        }
        g_slotT[slot] = nowT;
        g_slotSeen[slot] = g_frameSeq;      // ★ v47：本帧出现过

        // ── 先粗投一次（头/脚）：投不出来的人**不读骨骼**，省掉大半内核读 ──
        // ★ v218.9：pos.z 先加上自校准的语义修正（脚底↔胶囊中心），再取 ±88
        // ★ v228.13：zFix 只在**本世界标定过**时才用（g_posZFixN>0），并且它是加在
        //   每个玩家的 pos.z 上的 —— 所以必须保证它自己已经被夹在 ±88、且不跨世界漂。
        //   同时 pos 本身也要过一遍闸：数组读歪时 pos[0..2] 可能是 NaN/1e30。
        if (!jfEspNumSane(p->pos[0]) || !jfEspNumSane(p->pos[1]) || !jfEspNumSane(p->pos[2])) {
            g_skipGeo++;
            continue;
        }
        // ★ 准备阶段/大厅数组残留的哨兵位置 (0,0,-90000) → 不算人（不画框/骨/预警）
        if (fabsf(p->pos[0]) < 1.0f && fabsf(p->pos[1]) < 1.0f && fabsf(p->pos[2]) > 1000.0f) {
            g_skipGeo++;
            continue;
        }
        // ★ v44：**位置合理性硬闸**（治"红框在天上、没标签"）。
        //   实机有 pos=(9014,7892,300) 这种远离本局战场的值，投影出去就是一个挂天上的框。
        //   判据：离相机水平距离 ≤ 15km、z ∈ [-3000, 3000]（UE 一张图 Z 不会超这个范围）。
        {
            float ddx = p->pos[0] - cam[0], ddy = p->pos[1] - cam[1];
            if (fabsf(ddx) > 30000.f || fabsf(ddy) > 30000.f ||
                p->pos[2] < -20000.f || p->pos[2] > 20000.f) {
                g_skipGeo++;
                continue;
            }
        }
        float posZc = p->pos[2] + (g_posZFixN > 0 ? g_posZFix : 0.0f);
        if (!jfEspNumSane(posZc)) posZc = p->pos[2];
        float hw[3] = { p->pos[0], p->pos[1], posZc + 88.0f };
        float fw[3] = { p->pos[0], p->pos[1], posZc - 88.0f };
        float hx = 0, hy = 0, fx = 0, fy = 0, e1 = 0, e2 = 0;
        // ★ v287：锚点用**严格** W2S（vz<1 丢）。v285 用 clamp 版把 pos-88 的贴脸点
        //   投到几万像素外 → jfEspBoneNear 8 倍也过不去 → 日志里 1.5万~2.8万次"锚点废"、
        //   12 个人只画出 1~4 个框。框的脚底另有骨骼 8 倍路径，不靠这个锚点。
        BOOL anchorsBad = NO;   // 壹决大招：三个锚点全废时改用骨点
        BOOL okH = jfW2S(hw, cam, rot, tanH, tanV, W, H, &hx, &hy, &e1);
        BOOL okF = jfW2S(fw, cam, rot, tanH, tanV, W, H, &fx, &fy, &e2);
        JFBoxCache *bc = jfBoxGet(p->pawn);
        BOOL haveCache = (bc && bc->pawn == p->pawn && nowT - bc->t <= 0.15);   // ★ v233：50→150ms，桥接更多掉帧
        if (!okH || !okF) {
            // ★ v285：**不再"两个锚点都得投出来"**。贴脸时 pos-88 在近平面后面，
            //   以前直接 continue → "靠近不显示"。现在单锚点 + 身高兜底，两头都废才丢。
            if (haveCache) {
                hx = (float)((bc->x0 + bc->x1) * 0.5);
                hy = (float)bc->hy;
                fx = hx; fy = (float)bc->fy;
            } else if (okH) {
                fx = hx; fy = (float)(hy + JFSZ(62.f));
            } else if (okF) {
                hx = fx; hy = (float)(fy - JFSZ(62.f));
            } else {
                // ★ 两头锚点全废不整人丢：用胶囊中心再投一次
                float cw[3] = { p->pos[0], p->pos[1], posZc + 60.0f };
                float cx0 = 0, cy0 = 0, e3 = 0;
                if (!jfW2S(cw, cam, rot, tanH, tanV, W, H, &cx0, &cy0, &e3) ||
                    !jfEspPtSane(cx0, cy0)) {
                    anchorsBad = YES;                       // 不丢人：交给骨点
                    cx0 = (float)W * 0.5f; cy0 = (float)H * 0.5f;
                }
                hx = cx0; hy = (float)(cy0 - JFSZ(28.f));
                fx = cx0; fy = (float)(cy0 + JFSZ(34.f));
            }
        }
        // ★ v228.13：**锚点总闸（第一道）**。
        //   jfW2S 会"成功"返回"贴着相机平面"的点（vz 刚好 >1、横向很远）→ 坐标 1e7 级。
        //   这里先把这个人整段否掉：不读骨骼（省内核读）、不画任何图元、不喂坏样本。
        if (!anchorsBad && !jfEspPtNear(hx, hy, W, H) && !jfEspPtNear(fx, fy, W, H)) {
            g_skipGeo++;
            continue;
        }

        // ── 骨骼 ──
        float bw3[19][3];
        float bsx[19], bsy[19];
        int bok[19];
        int bokNow[19];        // ★ v285：框只用本帧骨点
        memset(bokNow, 0, sizeof(bokNow));
        int nb = 0;
        int boneMode = 0;      // ★ v231：本帧骨架按哪套槽序解释（跟着数据来源走）
        memset(bw3, 0, sizeof(bw3));
        memset(bsx, 0, sizeof(bsx));
        memset(bsy, 0, sizeof(bsy));
        memset(bok, 0, sizeof(bok));
        // ★ v219.7：静默档下骨骼不读（自瞄还要用的时候照读）
        // ★ v48：**骨骼每两帧读一次**（骨骼是内核读大户：12 人 × 19 骨 = 每帧 228 次读）。
        //   框的位置每帧更新（跟手），骨骼隔一帧更新（肉眼无差），"玩久了跟不上"主要就是这个开销累积。
        static unsigned sBoneSeq = 0;
        if (p == &list[0]) sBoneSeq++;
        // ★ v230.1：**不再隔帧读**（用户实测"骨骼若隐若现"）。
        //   原来 (sBoneSeq & 1)==0 → 一半的帧 wantBone=NO → nb=0 → 这一帧不画骨骼，
        //   肉眼就是闪。现在每帧都读；读失败再用上一帧的点（下面那段缓存）。
        (void)sBoneSeq;
        BOOL wantBone = ((_showBone && _diag != 4) || _aim || _aimHasTgt);
        if (wantBone) {
            // ★ v231：改用 Checked 版 —— 骨点退化（一堆点挤在一起）时**保留旧缓存**，
            //   不把退化数据当真数据画出去（宿主路径以前用裸版，退化的那一帧骨架会
            //   缩成一团/跳到别处，下一帧又好 —— 这就是"若隐若现"的一半）。
            char bwhy[160] = {0};
            nb = jfWorldReadBonesChecked(p->pawn, bw3, bwhy, sizeof(bwhy));
            if (nb <= 0 && strstr(bwhy, "退化")) {
                // ★ v235：**Checked 判"退化/不足 8 点"时，退回 raw 读一次**。
                //   参考实现是"每段独立画"：读到 5~7 根骨也画这 5~7 根，
                //   不会因为整副骨架没过质量闸就一根不画（那就是"有框没骨骼"）。
                //   只有"读不到骨"（skel/数组全空）才不补读，避免每帧白读两次。
                int raw = jfWorldReadBones(p->pawn, bw3);
                if (raw >= 4) nb = raw;
            }
            if (nb > 0) {
                boneMode = jfWorldBoneSlotMode();   // 新数据：槽序 = 本次认槽结果
                // ★ v255：**1.26 只认名字 18 槽，几何 19 槽直接不画**。
                //   几何 19 槽是 1.25 的旧拓扑（13 段），kSegOld 连出来就是大头娃娃/骨架乱套
                //   （截图里那些倒挂/交叉的绿线）。名字没认出来时宁可不画骨骼，也不画错的。
                if (!boneMode) nb = 0;
            }
        }
        if (nb <= 0 && _showBone) {
            int slotF = -1;
            for (int k = 0; k < 32; k++) { if (g_boneFailPawn[k] == p->pawn) { slotF = -2; break; } if (slotF < 0 && g_boneFailPawn[k] == 0) slotF = k; }
            if (slotF >= 0 && slotF < 32) {
                g_boneFailPawn[slotF] = p->pawn;
                // ★ v217.6：把"断在哪一跳"一起打出来（comp / 骨数组 / 首骨）
                char bd[320] = {0};
                jfWorldBoneDiag(bd, sizeof(bd));
                [self step:@"",
                      (unsigned long long)p->pawn, p->agent, p->weaponId];
                [self step:@"", [NSString stringWithUTF8String:bd]];
            }
        }
        if (nb <= 0 && _showBone) {
            // ★ v230.1：读不到 → 沿用上一次的屏幕点，别整帧不画（"若隐若现"的根因）
            for (int q2 = 0; q2 < 64; q2++) {
                if (g_bcPawn[q2] != p->pawn) continue;
                if ((CFAbsoluteTimeGetCurrent() - g_bcT[q2]) > 0.40) continue;   // ★ v231：300→800ms（少闪）
                int nOk = 0;
                for (int k = 0; k < 19; k++) {
                    if (!g_bcB[q2][k]) continue;
                    bw3[k][0] = g_bcW[q2][k][0];
                    bw3[k][1] = g_bcW[q2][k][1];
                    bw3[k][2] = g_bcW[q2][k][2];
                    nOk++;
                }
                if (nOk >= 3) { nb = nOk; boneMode = g_bcMode[q2]; break; }
            }
        }
        if (nb > 0) {
            for (int k = 0; k < 19; k++) {
                // ★ v228.13：**骨点也要过闸**。骨骼线是"每人 26 次 jfHostStrokeLine"的
                //   大户，一个贴着相机平面的骨点（vz≈1、横向几百米）投出来就是 1e7 级坐标，
                //   两根线一起废。位图路径早就加了 [-4W,5W] 的过滤，宿主路径一直没有。
                float ee = 0, pxk = 0, pyk = 0;
                if (jfW2SClamp(bw3[k], cam, rot, tanH, tanV, W, H, &pxk, &pyk, &ee)) {
                    if (jfEspBoneNear(pxk, pyk, W, H)) {
                        bsx[k] = pxk; bsy[k] = pyk; bok[k] = 1;
                    } else {
                        g_skipBone++;     // 这个骨点被丢掉（统计里能看到）
                    }
                }
            }
            // ★ v285：**框只用"本帧"骨点**（避免 0.8s 旧点造幽灵框）；补点只给骨骼线用。
            memcpy(bokNow, bok, sizeof(bokNow));
            // ★ v231：**逐点补** —— 这一帧某几根骨没读到（或投丢了），用 0.8s 内的
            //   世界坐标缓存补上再投影；只补单点，不整副丢。解决"手/腿一会儿有一会儿没"。
            {
                int cq = -1;
                for (int q2 = 0; q2 < 64; q2++) if (g_bcPawn[q2] == p->pawn) { cq = q2; break; }
                if (cq >= 0 && (CFAbsoluteTimeGetCurrent() - g_bcT[cq]) <= 0.10) {
                    for (int k = 0; k < 19; k++) {
                        if (bok[k] || !g_bcB[cq][k]) continue;
                        float cee = 0, cpx = 0, cpy = 0;
                        if (jfW2SClamp(g_bcW[cq][k], cam, rot, tanH, tanV, W, H, &cpx, &cpy, &cee)
                            && jfEspBoneNear(cpx, cpy, W, H)) {
                            bsx[k] = cpx; bsy[k] = cpy; bok[k] = 1;
                        }
                    }
                }
            }
            // ★ v230.17：**世界坐标轻平滑**（用户："走路骨骼有点小问题"）。
            //   骨骼数组是动画评估写入的，频率常低于渲染帧（60 vs 120）→ 相邻两帧同一姿势，
            //   再下一帧突变，肉眼就是抖。这里对上帧世界坐标做 0.30 的 EMA，
            //   只压高频抖动，滞后约 1 帧（远比"钝感"小）。
            {
                int sl = -1;
                for (int q3 = 0; q3 < 64; q3++) if (g_smPawn[q3] == p->pawn) { sl = q3; break; }
                if (sl < 0) for (int q3 = 0; q3 < 64; q3++) if (!g_smPawn[q3]) { sl = q3; break; }
                if (sl >= 0) {
                    int first = (g_smPawn[sl] != p->pawn);
                    g_smPawn[sl] = p->pawn;
                    for (int k = 0; k < 19; k++) {
                        if (!bok[k]) continue;
                        // ★ v280：**不再 EMA**。每帧直接用当帧骨点（参考实现也没有平滑）；
                        //   EMA 会让人跑动时骨骼落后身体 1~2 帧。
                        g_smW[sl][k][0] = bw3[k][0];
                        g_smW[sl][k][1] = bw3[k][1];
                        g_smW[sl][k][2] = bw3[k][2];
                        (void)first;
                    }
                }
            }
            // ★ v230.1：**读到就写缓存**（按 pawn），供读不到的那一帧沿用
            {
                int slot = -1;
                for (int q2 = 0; q2 < 64; q2++) if (g_bcPawn[q2] == p->pawn) { slot = q2; break; }
                if (slot < 0) for (int q2 = 0; q2 < 64; q2++) if (!g_bcPawn[q2]) { slot = q2; break; }
                if (slot >= 0) {
                    g_bcPawn[slot] = p->pawn;
                    g_bcT[slot] = CFAbsoluteTimeGetCurrent();
                    g_bcMode[slot] = boneMode;
                    for (int k = 0; k < 19; k++) {
                        g_bcW[slot][k][0] = bw3[k][0];
                        g_bcW[slot][k][1] = bw3[k][1];
                        g_bcW[slot][k][2] = bw3[k][2];
                        g_bcB[slot][k] = (unsigned char)(
                            isfinite(bw3[k][0]) && isfinite(bw3[k][1]) && isfinite(bw3[k][2]) ? 1 : 0);
                    }
                }
            }
            // ★ v219.1：**骨索引表几何自检**（每个 Pawn 只做一次）。
            //   索引表是从直装抄来的，骨架在 pak 里没法静态验；但"头必须最高、身高 90~300"
            //   这条几何判据与骨名无关 —— 表要是错的，这里立刻说出来，并把 19 个 z 全打出来。
            {
                static uint64_t sBoneChecked[32] = {0};
                int seenB = 0;
                for (int k = 0; k < 32; k++) if (sBoneChecked[k] == p->pawn) { seenB = 1; break; }
                if (!seenB) {
                    for (int k = 0; k < 32; k++) if (!sBoneChecked[k]) { sBoneChecked[k] = p->pawn; break; }
                    char whyB[400] = {0};
                    int okB = jfWorldBoneSelfCheck(bw3, whyB, sizeof(whyB));
                    if (okB) {
                        [self step:@""];
                    } else {
                        [self step:@"", [NSString stringWithUTF8String:whyB]];
                    }
                }
            }

            // ★ v218.9：用"头顶骨 + 脚骨"反推这个人真正的身体中心，校准 pos.z 的语义
            // ★ v269：头 z=0/NaN 绝不能采样 —— 那正是 zFix 被灌成 -88 并锁死的根
            if (bok[0] && isfinite(bw3[0][2]) && fabsf(bw3[0][2]) > 1.f) {
                float footZ = 0.f; int hf = 0;
                static const int kFeet[4] = { 13, 14, 15, 16 };
                for (int fi = 0; fi < 4; fi++) {
                    int k = kFeet[fi];
                    if (!bok[k] || !isfinite(bw3[k][2])) continue;
                    if (!hf || bw3[k][2] < footZ) footZ = bw3[k][2];
                    hf = 1;
                }
                // ★ v281：**zFix 停用**。日志里 zFix 22（20~70 = pos 语义半对半错），
                //   它会把 pos 偏移 22cm，框底/脚跟着偏；参考实现没有 zFix，直接用 pos。
                (void)hf; (void)footZ;
                // ★ v292：腿诊断 —— 脚 z 必须在膝下面 30~50cm；脚=膝 或 脚≈0 就是取错了
                {
                    static double sLegT2 = 0;
                    double tnL = CFAbsoluteTimeGetCurrent();
                    if (tnL - sLegT2 > 5.0) {
                        sLegT2 = tnL;
                        [self step:@"",
                              (double)(bok[13]?bw3[13][2]:0), (double)(bok[14]?bw3[14][2]:0),
                              (double)(bok[16]?bw3[16][2]:0), (double)(bok[17]?bw3[17][2]:0),
                              bok[13], bok[14], bok[16], bok[17]];
                    }
                }
            }
            // 存一份（这一帧读丢了下一帧还能顶上）
            JFBoneCache *B = &g_boneTab[slot];
            B->pawn = p->pawn; B->n = nb; B->t = nowT; B->mode = boneMode;
            memcpy(B->sx, bsx, sizeof(bsx));
            memcpy(B->sy, bsy, sizeof(bsy));
            memcpy(B->bok, bok, sizeof(bok));
            memcpy(B->wx, bw3, sizeof(B->wx));            // ★ v214.3：世界坐标一起存
        } else {
            JFBoneCache *B = &g_boneTab[slot];
            BOOL used = NO;
            // ★ v214.3：优先用**世界坐标缓存 + 当前相机重投**（1 秒内都算数）。
            //   老版直接复制 0.6 秒前的屏幕坐标：相机一转，整段骨骼就挂在半空不动，
            //   看起来就是"骨骼跑到天上去了/跟人分家"。
            if (B->pawn == p->pawn && B->n > 0 && nowT - B->t <= 1.0) {
                memset(bok, 0, sizeof(bok));
                int okn = 0;
                for (int k = 0; k < 19; k++) {
                    // ★ v228.13：缓存骨点重投也要过闸（同上，防 1e7 级坐标）
                    float ee = 0, pxk = 0, pyk = 0;
                    if (jfW2S(B->wx[k], cam, rot, tanH, tanV, W, H, &pxk, &pyk, &ee)
                        && jfEspPtNear(pxk, pyk, W, H)) {
                        bsx[k] = pxk; bsy[k] = pyk; bok[k] = 1; okn++;
                    }
                }
                if (okn >= 3) { nb = B->n; boneMode = B->mode; used = YES; }
            }
            // 世界坐标也投不出来（换图/相机死）→ 才退回屏幕点缓存，且只给 0.15 秒
            if (!used && B->pawn == p->pawn && B->n > 0 && nowT - B->t <= 0.15) {
                memcpy(bsx, B->sx, sizeof(bsx));
                memcpy(bsy, B->sy, sizeof(bsy));
                memcpy(bok, B->bok, sizeof(bok));
                nb = B->n;
            }
        }

        // ── 方框几何（照直装 esp.mm）：头顶 = 头骨 y − 头半径×1.15；框底只认脚骨 13~16 ──
        //   ★ v218.1：算式抽到 JFProj.h 的 jfBoxFromBones()，主机端单测跑的是同一份。
        float fTop = (float)hy, fBot = (float)fy, fHeadR = 0.f;
        jfBoxFromBones(NULL, bsy, bokNow, 19, (float)hy, (float)fy, &fTop, &fBot, &fHeadR, boneMode);
        CGFloat headR = fHeadR;
        CGFloat topY = fTop;
        CGFloat botY = fBot;
        // ★ v285：框底只认**本帧**脚骨；两只脚都没了才用胶囊底，且延伸量受限（不再空到框底下面）。
        BOOL footL = (boneMode ? bokNow[17] : bokNow[16]);
        BOOL footR = (boneMode ? bokNow[14] : bokNow[13]);
        if (!(footL || footR)) {
            float capB[3] = { p->pos[0], p->pos[1], p->pos[2] - 90.f };
            float cbx = 0, cby = 0, cee = 0;
            CGFloat curH = botY - topY;
            if (isfinite(capB[2]) &&
                jfW2SClamp(capB, cam, rot, tanH, tanV, W, H, &cbx, &cby, &cee) &&
                isfinite(cby) && cby > botY && cby < (float)H * 1.05f &&
                (curH <= 0 || (cby - botY) <= curH * 0.5f + 8.f)) {
                botY = cby;
            }
        }
        CGFloat bh = botY - topY;
        // ★ 大招传送/相机跳变会把骨点投到几万像素外 → 整人这一帧不画
        if (!isfinite((double)topY) || !isfinite((double)botY) ||
            fabsf((float)topY) > (float)H * 4.f || fabsf((float)botY) > (float)H * 4.f) {
            g_skipGeo++;
            continue;
        }
        int bokN = 0;
        for (int kB = 0; kB < 19; kB++) if (bokNow[kB]) bokN++;
        // ★ 硬规则（用户要求）：本帧一根骨都没投出来 → 一律不画，不再用锚点补框（幽灵框来源）
        if (bokN < 1) { g_skipGeo++; continue; }
        // ★ v285：**用距离一致性判幽灵**，不再一刀 60% 屏高（那会把 3 米内的真人整段杀掉）。
        //   物理预期高 = H * 176cm / (2 * d * tanV)；投影高超过预期 2.2 倍才算坏。
        float dBx = p->pos[0] - cam[0], dBy = p->pos[1] - cam[1], dBz = p->pos[2] - cam[2];
        float dBox = sqrtf(dBx * dBx + dBy * dBy + dBz * dBz);
        if (!isfinite(dBox) || dBox < 1.f) dBox = 1.f;
        float expH = (float)H * 176.f / (2.f * dBox * fmaxf(tanV, 1e-4f));
        // ★ v291：去掉 `bh>0.98H` 硬跳 —— 1~2 米的真人框高就是 >1 屏，
        //   以前直接被丢（用户："靠近不显示/方框也缺"）。只保留"比物理预期大 2.2 倍"的幽灵判据。
        BOOL ghost = (bh > expH * 2.2f + 48.f) ||
                     (dBox > 700.f && bh > (CGFloat)H * 0.50f) ||
                     (bokN < 3 && bh > (CGFloat)H * 0.50f);
        if (ghost) { g_skipGeo++; continue; }
        // 真实近处：不跳，夹到画布内（绘制层本来也会裁）
        if (bh > (CGFloat)H * 0.60f) {
            CGFloat pad = 12.f;
            if (topY < -pad) topY = -pad;
            if (botY > (CGFloat)H + pad) botY = (CGFloat)H + pad;
            bh = botY - topY;
        }
        if (bh < 6.f) {
            if (haveCache) {
                hx = (float)((bc->x0 + bc->x1) * 0.5);
                topY = bc->hy; botY = bc->fy;
                bh = botY - topY;
            }
            if (bh < 6.f) {
                // ★ v285：bh<2 是"来源几何坏了"（以前会画头顶一条 6px 的假框）；
                //   改成至少 20px 的可见框，不再出现头顶一条线。
                if (bh < 2.f) {
                    if (topY > (CGFloat)H * 0.9f) topY = (CGFloat)H * 0.9f;
                    botY = topY + fmaxf(JFSZ(20.f), 6.f);
                } else {
                    botY = topY + 6.f;
                }
                bh = botY - topY;
            }
        }
        CGFloat bwd = jfBoxWidthFromHeight((float)bh);   // ★ v218.1 同上
        CGFloat x0 = hx - bwd * 0.5f, x1 = hx + bwd * 0.5f;

        // ★ v228.50：**三套锚点分离**（这是直装 esp.mm 查出来最关键的一条，我一直没做）。
        //   直装 drawTarget 注释（2284 行起）：
        //     `卡片/血环  用 v326/v325（头骨锚点）`
        //     `箭头/护甲/距离/名字/射线/武器  用 v344/v343（身体锚点 = 角色原点投影）`
        //   我们一直把 `hy = topY`（框顶）当唯一锚点，所以：
        //     · 卡片/血环整体比直装**高 4~15px**（框顶 = 头骨.y − 头半径×1.15）
        //     · 距离/名字挂在框顶/框底，和直装的身体锚点对不上
        //   现在三个都算出来，各自按直装的语义用。
        // ★ v228.70：**标签锚点改用骨骼框**（用户截图：`31m` + 箭头画在右边木箱上方，
        //   离人四五米远 —— 那是 `pos` 投影出来的点，而 `pos` 在这台上偏得很厉害）。
        //   骨骼框（头/脚投影）是同一帧同一套相机算出来的，和方框必然自洽。
        CGFloat bodyX = (CGFloat)hx, bodyY = (CGFloat)((topY + botY) * 0.5);
        CGFloat headX = bok[0] ? (CGFloat)bsx[0] : bodyX;      // 头骨屏幕点
        CGFloat headY = bok[0] ? (CGFloat)bsy[0] : (bodyY - JFSZ(30.f));
        if (gGuideOn && g_guidePtsN < 16) {   // ★ v274：圈内敌人收集（用头/框心）
            CGFloat ex = headX, ey = (topY + botY) * 0.5f;
            CGFloat ddx = ex - gGuideCX, ddy = ey - gGuideCY;
            CGFloat rr = fmaxf(JFSZ(90.f), 20.f);
            if (ddx * ddx + ddy * ddy <= rr * rr) {
                g_guidePts[g_guidePtsN++] = CGPointMake(ex, ey);
            }
        }

        // ★ v276：准星提示改成"准星小点压在骨骼线段上"才算（用户：瞄着骨骼才算）。
        //   游戏准星中心是屏幕正中一个小点，所以判据 = 中心到任意骨段的像素距离 ≤3px。
        if (_showAimHint) {
            static const int kSegHNew[17][2] = {
                {0,1},{1,2},{2,3},{3,4},{4,5},{6,7},{7,8},{9,10},{10,11},
                {12,13},{13,14},{15,16},{16,17},{5,12},{5,15},{2,6},{2,9}
            };
            static const int kSegHOld[13][2] = {
                {1,4},{1,5},{5,6},{6,7},{1,8},{8,9},{9,10},
                {4,11},{11,12},{12,13},{4,14},{14,15},{15,16}
            };
            const int (*kSegH)[2] = boneMode ? kSegHNew : kSegHOld;
            int kSegHN = boneMode ? 17 : 13;
            CGFloat cxH = (CGFloat)W * 0.5f, cyH = (CGFloat)H * 0.5f;
            for (int q6 = 0; q6 < kSegHN; q6++) {
                int a6 = kSegH[q6][0], b6 = kSegH[q6][1];
                if (a6 == 0 && b6 == 1) continue;
                if (!bok[a6] || !bok[b6]) continue;
                CGFloat vx6 = bsx[b6] - bsx[a6], vy6 = bsy[b6] - bsy[a6];
                CGFloat wx6 = cxH - bsx[a6], wy6 = cyH - bsy[a6];
                CGFloat L26 = vx6 * vx6 + vy6 * vy6;
                CGFloat t6 = (L26 > 0.0001f) ? (wx6 * vx6 + wy6 * vy6) / L26 : 0.f;
                if (t6 < 0.f) t6 = 0.f; if (t6 > 1.f) t6 = 1.f;
                CGFloat dx6 = wx6 - t6 * vx6, dy6 = wy6 - t6 * vy6;
                if (dx6 * dx6 + dy6 * dy6 <= 9.0f) {   // 3px 内
                    g_aimHintPart = (a6 <= 1 || b6 <= 1) ? 2 : 1;
                    break;
                }
            }
        }
        hy = topY; fy = botY;

        // ★ v228.13：**锚点总闸（第二道：骨骼参与之后）**。
        //   topY/botY 是 jfBoxFromBones() 从骨点推出来的 —— 骨点虽然已经过闸（±6 倍画布），
        //   但 headR/脚骨取"最矮那根"仍可能把框拉到画布外很远；这里再判一次，
        //   保证**下面每一条 jfHost* 送进去的都是能画的坐标**（卡片/血条/文字/骨骼/射线）。
        if (!anchorsBad && !jfEspPtNear(hx, hy, W, H) && !jfEspPtNear(hx, fy, W, H) &&
            !jfEspPtNear(x0, fy, W, H) && !jfEspPtNear(x1, fy, W, H)) {
            g_skipGeo++;
            continue;
        }
        if (!isfinite(bwd) || bwd < 0.5f || bwd > 8000.f) {
            g_skipGeo++;
            continue;
        }

        // 框平滑 + 缓存（esp.mm gBoxCache：拍 12 帧≈0.4s）—— 投影抖一帧也不闪、不跳
        {
            // ★ v280：**去掉框平滑**（用户 60fps 还跟不上）。每帧框就是这一帧的
            //   投影；平滑只会把上一帧的框掺进来，人一动就落后 1~2 帧。
            (void)bc;
            // ★ v228.13：**只把合法几何写进缓存** —— 否则一次坏投影会污染 0.12~0.4 秒的
            //   "兜底几何"，坏图元会连着好几帧往外冒（这解释了为什么它是持续性的）。
            if (bc && jfEspPtNear(x0, hy, W, H) && jfEspPtNear(x1, fy, W, H)) {
                bc->pawn = p->pawn; bc->x0 = x0; bc->x1 = x1;
                bc->hy = hy; bc->fy = fy; bc->t = nowT;
            }
            bwd = x1 - x0;
        }

        BOOL vis = YES;   // ★ v276：掩体游戏函数会秒杀游戏，已停用（JFCore 方法保留但没人调）
        visYes++;
        (void)visNo; (void)_visUntil;

        // ★ 与 v365 一致：本帧没骨点也照画（以前我加的"没骨就不画"会漏掉远处/倒地/刚复活的敌人）
        // 方框：黑 3px 垫底 + 1.2px 彩线；白=正常
        if (_showBox) {
            uint32_t bc2 = 0xFFFFFFFFu;   // 方框白色
            jfHostStrokeRect(x0, hy, x1, fy, 0xDC000000u, 3.0f);
            jfHostStrokeRect(x0, hy, x1, fy, bc2, 1.2f);
            // ★ v238：**四角加粗角标**（现在主流 ESP 的角标框）。
            //   只是多 8 条短线，不改框本身、不改颜色、不改命中逻辑；
            //   小框（远处/倒地）不画，免得糊成一团。
            CGFloat cw = x1 - x0, chh = fy - hy;
            if (cw > 22 && chh > 34) {
                CGFloat L = MIN(MIN(cw * 0.26f, chh * 0.18f), 22.0);
                CGFloat tw = 2.4f;
                jfHostStrokeLine(x0, hy, x0 + L, hy, bc2, tw);          // 左上
                jfHostStrokeLine(x0, hy, x0, hy + L, bc2, tw);
                jfHostStrokeLine(x1 - L, hy, x1, hy, bc2, tw);          // 右上
                jfHostStrokeLine(x1, hy, x1, hy + L, bc2, tw);
                jfHostStrokeLine(x0, fy - L, x0, fy, bc2, tw);          // 左下
                jfHostStrokeLine(x0, fy, x0 + L, fy, bc2, tw);
                jfHostStrokeLine(x1, fy - L, x1, fy, bc2, tw);          // 右下
                jfHostStrokeLine(x1 - L, fy, x1, fy, bc2, tw);
            }
        }

        // ★ 血量 / 护甲：所有样式共用同一份比例（血=hp01，甲=ar01），各样式只负责画。
        // ★ v231：**hpMax 读不到但 hp 有值 → 按 100 显示**（用户："部分人绘制不出血量/护甲"）。
        //   以前 hpMax<=1 直接把整块血条判死，而有些 pawn 的 MaxHealth 属性还没被游戏写；
        //   这时候 hp 本身是准的，按 Valorant 默认 100 画即可，至少能看到掉了多少。
        // ★ v285：**ASC 没读到（hpOk=0）就不画血/甲**，不再画浅色空条。
        BOOL hpData = (p->hpOk != 0) && (p->hpMax > 1.0f);
        BOOL wantHpBar = _showHp && hpData;
        BOOL wantArmorBar = _showArmor && (hpData || p->shield > 0.5f || p->shieldMax > 0.5f);
        float hpMaxEff = p->hpMax;
        if (!hpData && p->hp > 0.5f && p->hp < 10000.f) { hpMaxEff = 100.f; wantHpBar = _showHp; }
        float hp01 = 0.f, ar01 = 0.f;
        if (wantHpBar && hpMaxEff > 1.0f) {
            hp01 = p->hp / hpMaxEff;
            if (!isfinite(hp01)) hp01 = 0.f;
            if (hp01 < 0.f) hp01 = 0.f;
            if (hp01 > 1.f) hp01 = 1.f;
        }
        {
            if (p->shieldMax > 1e-3f)      ar01 = p->shield / p->shieldMax;
            else if (p->shield > 0.5f)     ar01 = 1.f;       // 有甲但不知上限 → 画满
            else                           ar01 = 0.f;
            if (!isfinite(ar01) || ar01 < 0.f) ar01 = 0.f;
            if (ar01 > 1.f) ar01 = 1.f;
        }
        // ★ v231：诊断 —— 哪些 pawn 的 MaxHealth 读不到（用户："部分人绘制不出血量和护甲"）
        if (_showHp && !(p->hpMax > 1.0f)) {
            static double sHpNoMaxT = 0;
            double tnH = CFAbsoluteTimeGetCurrent();
            if (tnH - sHpNoMaxT > 5.0) {
                sHpNoMaxT = tnH;
                [self step:@"",
                      (unsigned long long)p->pawn, (double)p->hp, (double)p->hpMax,
                      (double)p->shield, (double)p->shieldMax,
                      (unsigned long long)p->asc, p->ascSrc];
            }
        }
        BOOL drewLabels = NO;
        {   // ★ 标签（距离/武器/英雄名/名字/血/甲）恒定绘制，不再依赖血量是否读到
            if (_style == 2) {
                // ══════ 样式2：**顺时针血环 + 内嵌护甲环**（用户口述的实现） ══════
                //   环的终点永远钉在 12 点（顶部）；扣血时缺口从 12 点顺时针开始出现，
                //   所以剩下弧 = [(1-hp)*360°, 360°]。例：满血整圈；剩 2/3 血 → 4 点连到 12 点。
                CGPoint pts[33];
                CGFloat cx2 = headX;
                CGFloat cy2 = headY - JFSZ(58.f), R = JFSZ(25.f);   // ★ v244：70→58，靠近框
                if (!isfinite((double)R) || R < 1.0 || R > (CGFloat)W * 4.0 ||
                    !jfEspPtNear(cx2, cy2, W, H)) {
                    R = 0.f;                 // 圆心/半径非法 → 这一圈不画，文字走兜底
                }
                if (R > 0.f) {
                    int mm = 32;
                    CGFloat w1 = fmaxf(JFSZ(5.0f), 1.f);
                    CGFloat w2 = fmaxf(JFSZ(3.5f), 1.f);
                    // 血外环（空的部分直接透明，不铺黑底）
                    if (wantHpBar && hp01 > 0.005f) {
                        float a0 = 0, a1 = 0;
                        jfHpRingArc(hp01, &a0, &a1);           // ★ v237：宿主/位图/单测共用
                        for (int k = 0; k <= mm; k++) {
                            float a2 = a0 + (a1 - a0) * (float)k / (float)mm;
                            pts[k] = CGPointMake(cx2 + cosf(a2) * R, cy2 + sinf(a2) * R);
                        }
                        jfHostPolyline(pts, mm + 1, 0xFF00FF00u, w1);   // 开放折线：不闭合，不然是叶片
                    }
                    // 护甲内环：同一套角度规则，半径 0.72R（空的部分透明）
                    if (wantArmorBar && ar01 > 0.005f) {
                        CGFloat R2 = R * 0.72f;
                        float a02 = 0, a12 = 0;
                        jfHpRingArc(ar01, &a02, &a12);
                        for (int k = 0; k <= mm; k++) {
                            float a2 = a02 + (a12 - a02) * (float)k / (float)mm;
                            pts[k] = CGPointMake(cx2 + cosf(a2) * R2, cy2 + sinf(a2) * R2);
                        }
                        jfHostPolyline(pts, mm + 1, 0xFF1E9BFFu, w2);   // 开放折线
                    }
                    if (_showDist) {
                        char db[16]; snprintf(db, sizeof(db), "%dM", (int)(distM + 0.5f));
                        jfEspHostText(db, cx2, cy2 - R - JFSZ(28.f), JFSZ(16.f),
                                      0xFFFFFFFFu, 0x96000000u, YES);
                    }
                    if (_showWeapon) {   // ★ v254：手持武器（中文 [ID]）
                        char wb[96]; jfWeaponLabel(p->weaponId, wb, sizeof(wb));
                        jfEspHostText(wb, cx2, cy2 - R - JFSZ(48.f), JFSZ(16.f),
                                      0xFFF2F2F2u, 0x96000000u, YES);
                    }
                    if (_showName && p->name[0]) {
                        jfEspHostText(p->name, cx2, cy2 + R + JFSZ(2.f), JFSZ(16.f),
                                      0xFFFFFFFFu, 0x96000000u, YES);
                        nameDrawn++;
                    }
                    if (_showHero && p->agent > 0) {     // 英雄角色名
                        char hb[32]; jfHeroName(p->agent, hb, sizeof(hb));
                        if (hb[0])
                            jfEspHostText(hb, cx2, cy2 - R - JFSZ(68.f), JFSZ(16.f),
                                          0xFFFFFFFFu, 0x96000000u, YES);
                    }
                    drewLabels = YES;
                }
            } else {
                // ══════ 样式1：**原来的卡片**（队伍号 + 名字 + 绿血条）+ 血条下面一条细橙甲线 ══════
                //   恢复 v228.93 原卡片：去掉"血/甲各占 40%"的橙色分区，
                //   绿血量整条按 hp 从左填；护甲改为绿血条下面单独一条细橙线（空段只留极淡底）。
                static const uint32_t kTeamSolid[7] = {
                    0xEE2AB1C4, 0xEE449160, 0xEE5C9431, 0xEE8F6C49, 0xEE894452, 0xEE803D85, 0xEE3C4491
                };
                static const uint32_t kTeamGlass[7] = {
                    0xBE469EA6, 0xBE56944B, 0xBE688F39, 0xBEA68B6F, 0xBEA35C74, 0xBE91468D, 0xBE484AA5
                };
                int team = (p->team > 0) ? ((p->team - 1) % 7) : 0;
                if (team < 0 || team > 6) team = 0;
                CGFloat cx0 = headX - JFSZ(95.f);
                CGFloat y0  = headY - JFSZ(38.f);
                CGFloat cardLiftV = JFSZ(12.f);   // 卡片本体单独上移
                CGFloat yc0 = y0 - cardLiftV;
                CGFloat yc1 = yc0 + JFSZ(22.f);
                CGFloat yc2 = yc1 + JFSZ(7.f);
                CGFloat cx1 = cx0 + JFSZ(190.f);
                                jfHostFillRect(cx0 + 2, yc0 + 2, cx1 + 2, yc2 + 2, 0x69000000u);
                jfHostFillRect(cx0, yc0, cx1, yc1, kTeamGlass[team]);
                jfHostFillRect(cx0, yc0, cx0 + JFSZ(50.f), yc1, kTeamSolid[team]);
                jfHostStrokeLine(cx0, yc0, cx1, yc0, 0x76FFFFFFu, 1.0f);
                jfHostStrokeLine(cx0 + JFSZ(50.f), yc0, cx0 + JFSZ(50.f), yc1, 0x3AFFFFFFu, 1.0f);
                if (wantHpBar) jfHostFillRect(cx0, yc1, cx1, yc2, 0xF2EFF2EEu);
                // 绿血：整条按 hp 从左填（不再和护甲抢同一条）
                if (wantHpBar && hp01 > 0.005f) {
                    CGFloat bx0 = cx0 + 1.f;
                    CGFloat byy0 = yc1 + 1.f, byy1 = yc2 - 1.f;
                    jfHostFillRect(bx0, byy0, bx0 + ((cx1 - cx0) - 2.f) * hp01, byy1, 0xFF2BD62Bu);
                }
                // 护甲：绿血条下面一条细橙线（2.5px），从左按 ar 填；空段留极淡底
                {
                    CGFloat bx0 = cx0 + 1.f;
                    CGFloat bw = (cx1 - cx0) - 2.f;
                    if (bw < 2.f) bw = 2.f;
                    CGFloat ay0 = yc2 + JFSZ(1.f), ay1 = ay0 + JFSZ(2.5f);
                    if (wantArmorBar) jfHostFillRect(bx0, ay0, bx0 + bw, ay1, 0x55FF9A33u);
                    if (wantArmorBar && ar01 > 0.005f)
                        jfHostFillRect(bx0, ay0, bx0 + bw * ar01, ay1, 0xFF1E9BFFu);
                }
                jfHostStrokeRect(cx0, yc0, cx1, yc2,
                                 p->aimingAtMe ? 0xFF0000E6u : 0x96181814u,
                                 p->aimingAtMe ? 2.2f : 1.0f);
                {
                    char tb[8]; snprintf(tb, sizeof(tb), "%02d", team + 1);
                    jfEspHostText(tb, cx0 + JFSZ(25.f), yc0 + JFSZ(2.f), JFSZ(16.f),
                                  0xFFFFFFFFu, 0x96000000u, YES);
                }
                if (_showName && p->name[0]) {
                    CGFloat fs = JFSZ(16.f);
                    CGSize nw = jfImgTextSize(p->name, fs);
                    CGFloat left = cx0 + JFSZ(50.f);
                    CGFloat mx = left + ((cx1 - left) - nw.width) * 0.5f;
                    if (mx < left + JFSZ(3.f)) mx = left + JFSZ(3.f);
                    jfEspHostText(p->name, mx, yc0 + JFSZ(2.f), fs, 0xFFFFFFFFu, 0x9B000000u, NO);
                    nameDrawn++;
                }
                // 手持武器：卡片上方（★ v254，中文 [ID]）
                {
                    CGFloat fs3 = JFSZ(16.f);
                    CGFloat wx = (cx0 + cx1) * 0.5f;
                    CGFloat wy = y0 - JFSZ(33.f);   // ★ 整体上移（武器/英雄）
                    char wb[96] = {0};
                    if (_showWeapon) {
                        jfWeaponLabel(p->weaponId, wb, sizeof(wb));
                        jfEspHostText(wb, wx, wy, fs3, 0xFFF2F2F2u, 0x96000000u, YES);
                    }
                    if (_showHero && p->agent > 0) {
                        char hb[32]; jfHeroName(p->agent, hb, sizeof(hb));
                        if (hb[0]) {
                            CGFloat hx2 = wx;
                            if (_showWeapon && wb[0]) {
                                CGSize wws = jfImgTextSize(wb, fs3);
                                CGSize hws = jfImgTextSize(hb, fs3);
                                hx2 = wx + wws.width * 0.5f + JFSZ(8.f) + hws.width * 0.5f;
                            }
                            jfEspHostText(hb, hx2, wy, fs3, 0xFFFFFFFFu, 0x96000000u, YES);
                        }
                    }
                }
                // 距离：原卡片位置（卡片上方）
                if (_showDist) {
                    char ds[32]; snprintf(ds, sizeof(ds), "%.0fM", distM);
                    jfEspHostText(ds, (cx0 + cx1) * 0.5f, y0 - JFSZ(52.f), JFSZ(16.f),   // ★ 整体上移（距离）
                                  0xFFF7F5F5u, 0xAF000000u, YES);
                }
                drewLabels = YES;
            }
        }

        if (_showBone && nb > 0) {
            // ★ v231：**去掉整副骨架的"框内过滤"**。
            //   旧代码把伸到框外（抬手/迈步/蹲下）的骨点全部清零，按 pawn 的框几像素抖动
            //   就会让手/脚一会儿有一会儿没。蝴蝶 SkeletonFixed 的做法是：只判单点非法，
            //   每一段独立画，绝不因为某个点/某根骨整副骨架不画。
            //   （单点仍有 jfEspPtNear 总闸，段长还有 1.2 屏高的"长条"闸。）
            // ★ v229.3：同上 —— 按模式选拓扑
            // ★ v291：**脚骨缺失/与膝重合/落在膝上方 → 合成到框底**。
            //   jf_run 8 的 `缺 13-14（点13=1 14=0）` + 截图里小腿整段没有：
            //   脚点被丢或和膝重合（0.03px），膝→脚这条线就没了。
            //   这里在画骨骼前把脚补到 (膝.x, 框底)，保证小腿画到框底。
            {
                int fR = boneMode ? 14 : 13, fL = boneMode ? 17 : 16;
                int kR = boneMode ? 13 : 12, kL = boneMode ? 16 : 15;
                int pairs[2][2] = { {kR, fR}, {kL, fL} };
                for (int q = 0; q < 2; q++) {
                    int kn = pairs[q][0], ft = pairs[q][1];
                    if (kn < 0 || ft < 0 || kn >= 19 || ft >= 19) continue;
                    if (!bok[kn]) continue;
                    BOOL bad = !bok[ft];
                    if (!bad && fabsf(bsx[ft]-bsx[kn]) < 2.0f && fabsf(bsy[ft]-bsy[kn]) < 2.0f) bad = YES;
                    if (!bad && bsy[ft] < bsy[kn] + 2.0f) bad = YES;
                    if (bad) {
                        bsx[ft] = bsx[kn];
                        bsy[ft] = fmaxf((float)botY, bsy[kn] + 4.0f);
                        bok[ft] = 1;
                    }
                }
            }
            static const int kSegNew2[17][2] = {
                {0,1},{1,2},{2,3},{3,4},{4,5},
                {6,7},{7,8},
                {9,10},{10,11},
                {12,13},{13,14},
                {15,16},{16,17},
                {5,12},{5,15},
                {2,6},{2,9}
            };
            static const int kSegOld2[13][2] = {
                {1,4},{1,5},{5,6},{6,7},{1,8},{8,9},{9,10},
                {4,11},{11,12},{12,13},{4,14},{14,15},{15,16}
            };
            const int (*kSeg)[2] = boneMode ? kSegNew2 : kSegOld2;
            const int kSegN = boneMode ? 17 : 13;
            uint32_t bc3 = 0xFFFFFFFFu;   // 骨骼白色
            CGFloat ymin = 1e9, ymax = -1e9; int cnt = 0;
            for (int k = 0; k < 19; k++) if (bok[k]) {
                if (bsy[k] < ymin) ymin = bsy[k];
                if (bsy[k] > ymax) ymax = bsy[k];
                cnt++;
            }
            // ★ v231：**不再整副骨架判废**（蝴蝶 SkeletonFixed 的做法：每段独立）。
            //   旧代码在 span<12 或 >spanMax 时整段不画 —— 远处/抬手/相机抖一下就闪。
            //   现在只要有两个点就画，坏点/坏段由下面逐段判断。
            CGFloat span = ymax - ymin;
            if (cnt >= 2) {
                boneDrawn++;                 // ★ v213.47：真的画了骨骼才算
                // ★ 两遍画法（跟直装 esp.mm 的 CGPath 一致）：
                //   先把**所有**骨段/头圈的黑色垫底画完，再把**所有**彩色线画完。
                //   旧写法是每段"黑底→彩线"交替，后一段的 4.5px 黑底会盖住前一段的
                //   2px 彩线 —— 关节处发黑、四肢像被截断，这就是"骨骼不好看"的主因。
                int segA[24], segB[24], segN2 = 0, sdrawn = 0;
                static double sSegDiagT = 0;
                BOOL segDiag = NO;
                for (int sgi = 0; sgi < kSegN && segN2 < 24; sgi++) {
                    int a2 = kSeg[sgi][0], b2 = kSeg[sgi][1];
                    if (!bok[a2] || !bok[b2]) {
                        // ★ v239：诊断腰斩 —— 到底缺哪个点
                        if (!segDiag && (CFAbsoluteTimeGetCurrent() - sSegDiagT) > 5.0) {
                            segDiag = YES; sSegDiagT = CFAbsoluteTimeGetCurrent();
                            [self step:@"",
                                  a2, b2, a2, bok[a2] ? 1 : 0, b2, bok[b2] ? 1 : 0,
                                  boneMode ? @"名字18槽" : @"几何19槽"];
                        }
                        continue;
                    }
                    if ((a2 == 0 && b2 == 1) || (a2 == 1 && b2 == 0)) continue;  // 头→颈走"圆周→颈"的桥
                    CGFloat sdx = bsx[a2] - bsx[b2];
                    CGFloat sdy = bsy[a2] - bsy[b2];
                    CGFloat slen = sqrtf(sdx * sdx + sdy * sdy);
                    // ★ v244：**0.8px 闸也去掉** —— 日志里 `[骨骼段] 跳过 5-12 太短 0.50px`
                    //   就是盆骨→髋的连接被丢，远距离看就是腰/腿分家。
                    //   现在只跳过完全重合（<0.05px）的残点；短段由 4.5/2.0 的线宽自己成一个点。
                    if (slen < 0.05f) {
                        // ★ v285：**重合段画一个点，不再整段丢**（蝴蝶 SkeletonFixed 每段独立，
                        //   零长度按线宽落成点）。以前走路时膝/踝重合 → 腿断一截。
                        CGFloat mx2 = (bsx[a2] + bsx[b2]) * 0.5f;
                        CGFloat my2 = (bsy[a2] + bsy[b2]) * 0.5f;
                        jfHostFillRect(mx2 - 0.9f, my2 - 0.9f, mx2 + 0.9f, my2 + 0.9f, bc3);
                        continue;
                    }
                    if (slen > (CGFloat)H * 1.2f) continue;          // 长条：垃圾点
                    segA[segN2] = a2; segB[segN2] = b2; segN2++;
                }
                // 手臂/腿兜底连接：肩(6/9) 或 髋(12/15) 没读到就直接连肘/膝，
                // 免得整条胳膊/腿悬空（用户："漏一条胳膊/腿"）。
                if (!bok[6] && bok[7] && segN2 < 24) {
                    int sp = bok[2] ? 2 : (bok[3] ? 3 : 5);
                    if (bok[sp]) { segA[segN2] = sp; segB[segN2] = 7; segN2++; }
                }
                if (!bok[9] && bok[10] && segN2 < 24) {
                    int sp = bok[2] ? 2 : (bok[3] ? 3 : 5);
                    if (bok[sp]) { segA[segN2] = sp; segB[segN2] = 10; segN2++; }
                }
                if (!bok[12] && bok[13] && bok[5] && segN2 < 24) {
                    segA[segN2] = 5; segB[segN2] = 13; segN2++;
                }
                if (!bok[15] && bok[16] && bok[5] && segN2 < 24) {
                    segA[segN2] = 5; segB[segN2] = 16; segN2++;
                }
                // ★ v240：**脊柱链兜底** —— 缺哪根脊骨，就把相邻可用的两根直接连起来，
                //   绝不让躯干断成两截（用户截图里的"腰斩"）。
                if (boneMode) {   // 只在名字 18 槽做；几何槽的 2/3/5 不是脊骨
                    static const int kSpine[5] = { 1, 2, 3, 4, 5 };   // Neck→Spine3→Spine2→Spine1→Pelvis
                    int prev = -1;
                    for (int i = 0; i < 5; i++) {
                        int k = kSpine[i];
                        if (!bok[k]) continue;
                        if (prev >= 0 && (k - prev) > 1 && segN2 < 24) {
                            segA[segN2] = prev; segB[segN2] = k; segN2++;
                        }
                        prev = k;
                    }
                    // 盆骨缺失：最后一段脊骨直接连髋
                    if (!bok[5] && bok[4]) {
                        if (bok[12] && segN2 < 24) { segA[segN2] = 4; segB[segN2] = 12; segN2++; }
                        if (bok[15] && segN2 < 24) { segA[segN2] = 4; segB[segN2] = 15; segN2++; }
                    }
                }
                // 头圈：r = |头.y-颈.y|*0.45 夹 [3.5,13]；按 pawn 做 0.35 EMA 防抖
                CGFloat hr = 0, hcx = 0, hcy = 0;
                // ★ v234：颈骨槽位按拓扑选（名字18槽 1=Neck；几何19槽 4=Spine3，1 是盆骨）
                // ★ v240：颈骨缺失时退到最近的可用脊骨，头不能悬空
                int iNeck = boneMode ? 1 : 4;
                if (bok[0] && !bok[iNeck]) {
                    static const int kOrderName[5] = { 1, 2, 3, 4, 5 };
                    static const int kOrderGeo[2]  = { 4, 1 };   // 几何槽：4=Spine3，1=Pelvis
                    if (boneMode) {
                        for (int q = 0; q < 5; q++) if (bok[kOrderName[q]]) { iNeck = kOrderName[q]; break; }
                    } else {
                        for (int q = 0; q < 2; q++) if (bok[kOrderGeo[q]]) { iNeck = kOrderGeo[q]; break; }
                    }
                }
                if (bok[0] && bok[iNeck]) {
                    hr = fabsf((CGFloat)(bsy[0] - bsy[iNeck])) * 0.45f;
                    if (hr < 3.5f) hr = 3.5f;
                    if (hr > 13.f) hr = 13.f;
                    // ★ v257：**头半径再按身高封顶**（直径 ≤ 身高 18%）。
                    //   截图图一的大头娃娃就是 |头-颈| 在几何/错槽时拉到 13 上限，
                    //   17M 的人身高才 50px，头圈直径 26px（半截身子）→ 必须夹。
                    if (bh > 4.f) {
                        CGFloat capHr = bh * 0.09f;
                        if (capHr < 2.0f) capHr = 2.0f;
                        if (hr > capHr) hr = capHr;
                    }
                    {
                        int hl = -1;
                        for (int q4 = 0; q4 < 64; q4++) if (g_hrPawn[q4] == p->pawn) { hl = q4; break; }
                        if (hl < 0) for (int q4 = 0; q4 < 64; q4++) if (!g_hrPawn[q4]) { hl = q4; break; }
                        if (hl >= 0) {
                            if (g_hrPawn[hl] != p->pawn) { g_hrPawn[hl] = p->pawn; g_hr[hl] = (float)hr; }
                            else g_hr[hl] = g_hr[hl] * 0.35f + (float)hr * 0.65f;
                            hr = (CGFloat)g_hr[hl];
                        }
                    }
                    hcx = bsx[0]; hcy = bsy[0] - 0.12f * hr;
                }
                CGPoint ringPts[25];
                BOOL haveRing = (hr > 0);
                if (haveRing) {
                    for (int k = 0; k <= 24; k++) {
                        float a2 = 6.2831855f * (float)k / 24.f;
                        ringPts[k] = CGPointMake(hcx + cosf(a2) * hr, hcy + sinf(a2) * hr);
                    }
                }
                BOOL haveBridge = haveRing && bok[iNeck];
                CGFloat brDx = 0, brDy = 0, brLen = 0;
                if (haveBridge) {
                    brDx = bsx[iNeck] - hcx; brDy = bsy[iNeck] - hcy;
                    brLen = sqrt(brDx * brDx + brDy * brDy);
                    if (brLen <= 0.001f) haveBridge = NO;
                }
                CGFloat shadowW = fmaxf(JFSZ(4.5f), 1.f);
                CGFloat mainW   = fmaxf(JFSZ(2.0f), 1.f);
                // ── 第一遍：黑色垫底（全部线段 + 头圈 + 圆周→颈）──
                for (int q = 0; q < segN2; q++) {
                    int a2 = segA[q], b2 = segB[q];
                    jfHostStrokeLine(bsx[a2], bsy[a2], bsx[b2], bsy[b2], 0xDC000000u, shadowW);
                    sdrawn++;
                }
                if (haveRing) jfHostPoly(ringPts, 25, 0xDC000000u, NO, shadowW);
                if (haveBridge) jfHostStrokeLine(hcx + brDx / brLen * hr, hcy + brDy / brLen * hr,
                                                 bsx[iNeck], bsy[iNeck], 0xDC000000u, shadowW);
                // ── 第二遍：彩色线（全部线段 + 头圈 + 圆周→颈）──
                for (int q = 0; q < segN2; q++) {
                    int a2 = segA[q], b2 = segB[q];
                    jfHostStrokeLine(bsx[a2], bsy[a2], bsx[b2], bsy[b2], bc3, mainW);
                }
                if (haveRing) jfHostPoly(ringPts, 25, bc3, NO, mainW);
                if (haveBridge) jfHostStrokeLine(hcx + brDx / brLen * hr, hcy + brDy / brLen * hr,
                                                 bsx[iNeck], bsy[iNeck], bc3, mainW);
                // ★ v229.2：骨骼日志（前 5 次/每 5 秒一行）—— 照旧版"一屏看全"的风格
                {
                    static int sBoneLog = 0;
                    static double sBoneT = 0;
                    double nowB = CFAbsoluteTimeGetCurrent();
                    if (sBoneLog < 5 || (nowB - sBoneT) > 5.0) {
                        if ((nowB - sBoneT) > 5.0) sBoneT = nowB;
                        if (sBoneLog < 5) sBoneLog++;
                        [self step:@"",
                              sdrawn, boneMode ? @"名字18槽" : @"几何19槽",
                              nb, (double)span, (double)bsx[0], (double)bsy[0]];
                    }
                }
            }
        }

        // ★ 名字/距离兜底：样式内部没画（血量/护甲都关了，或几何非法）时才画。
        if (!drewLabels) {
            if (_showDist) {
                char ds[32]; snprintf(ds, sizeof(ds), "%.0fM", distM);
                jfEspHostText(ds, headX, headY - JFSZ(46.f), JFSZ(18.f),
                              0xFFFFFFFFu, 0x96000000u, YES);
            }
            if (_showName && p->name[0]) {
                jfEspHostText(p->name, headX, headY - JFSZ(24.f), JFSZ(18.f),
                              0xFFFFFFFFu, 0x96000000u, YES);
                nameDrawn++;
            }
        }
        // ★ v268：样式1/2 分支已经画过武器，这里只在它们没画（比如血/甲都关）时兜底。
        //   以前这里无条件再画一遍 → 同一把枪上下两行。
        if (_showWeapon && !drewLabels) {
            char wb[96];
            jfWeaponLabel(p->weaponId, wb, sizeof(wb));
            jfEspHostText(wb, hx, hy - JFSZ(38.f), JFSZ(16.f), 0xFFFFFFFFu, 0x96000000u, YES);
        }
        if (_showHero && !drewLabels && !_showWeapon && p->agent > 0) {
            char hb[32]; jfHeroName(p->agent, hb, sizeof(hb));
            if (hb[0])
                jfEspHostText(hb, hx, hy - JFSZ(38.f), JFSZ(16.f), 0xFFFFFFFFu, 0x96000000u, YES);
        }
        // ★ v213.43：护甲用橙色条画，这里不再打数字
        if (_showLine)
            // ★ v225.6：**射线改成从屏幕底部中心（枪口）画到框底**。
            //   以前是 `(W/2, 0) → (hx, hy-20)`：从顶部中心斜拉到头骨上方，
            //   线段会**横穿别的框的名字文字** —— 用户截图里名字中间那道红线就是这个，
            //   看着像"名字是乱的"，其实是我们自己划了一刀。
            // ★ v227.7：**射线改成"从天上垂下来"**（用户明确要求）。
            //   以前是 `(W/2, 0.98H) → 框底`，从屏幕底部斜穿整个画面，难看且挡视野。
            //   现在：**从屏幕最顶端（天空）垂直落到框顶**，一条竖线，干净、不穿画面。
            // ★ v227.9：**用户明确要求：起点是"屏幕中心顶部"，所有人往那里连线**。
            //   （直装版 esp.mm 就是 `W*0.5, 0 → 目标`；我之前改成"每个目标自己的垂直线"是错的）
            jfHostStrokeLine(W * 0.5f, 0.f, hx, hy - JFSZ(40.f), 0x8C0000FFu, 1.2f);

        // ★ v213.24：把这一帧的数据同步进 _slots（aimStep 读的是 _slots）
        {
            JFSlot *s = &_slots[slot];
            s->visible  = 1;
            s->lastVis  = vis ? 1 : 0;
            s->pawn     = p->pawn;
            s->scrX     = (float)hx;
            s->scrY     = (float)hy;
            // ★ v221.9：**自瞄落点的几何校验**。
            //   头/胸/脚取的是骨槽 0 / 5 / 14，这三个槽的语义依赖 kUE4Bone 索引表；
            //   索引表一旦不准（或某一帧骨骼读歪），瞄头就会瞄到天上/地上。
            //   这里先验"头低于脚、胸在中间"；不成立就退回按框高比例取点
            //   （0.12 / 0.45 / 0.88），保证**即使骨表错了也不会瞄飞**。
            {
                float span = (float)(fy - hy);
                if (span < 4.f) span = 4.f;
                // ★ v234：胸/脚槽位按拓扑选（名字18槽 2=Spine3、14=R_Foot；几何19槽 5=r_shoulder、16=L_Foot）
                int iChest = boneMode ? 2 : 5;
                int iFoot  = boneMode ? 14 : 16;
                BOOL headOk  = bok[0]  && (!bok[iChest] || bsy[iChest] > bsy[0] + 1.0f)
                                       && (!bok[iFoot]  || bsy[iFoot]  > bsy[0] + 1.0f);
                BOOL chestOk = bok[iChest] && (!bok[iFoot] || bsy[iFoot] > bsy[iChest])
                                           && (!bok[0]     || bsy[iChest] > bsy[0]);
                BOOL footOk  = bok[iFoot] && (!bok[0] || bsy[iFoot] > bsy[0]);
                float y0 = headOk  ? (float)bsy[0]      : (float)hy + span * 0.12f;
                float y1 = chestOk ? (float)bsy[iChest] : (float)hy + span * 0.45f;
                float y2 = footOk  ? (float)bsy[iFoot]  : (float)hy + span * 0.88f;
                // 再夹一次进框内（骨骼抖出去也别瞄到框外）
                if (y0 < (float)hy) y0 = (float)hy;
                if (y0 > (float)fy) y0 = (float)fy;
                if (y1 < (float)hy) y1 = (float)hy;
                if (y1 > (float)fy) y1 = (float)fy;
                if (y2 < (float)hy) y2 = (float)hy;
                if (y2 > (float)fy) y2 = (float)fy;
                s->aimY[0] = y0;
                s->aimY[1] = y1;
                s->aimY[2] = y2;
            }
            s->distM    = distM;
            s->hp01     = (p->hpMax > 1e-3f) ? (p->hp / p->hpMax) : 0.f;
            s->lastHp   = p->hp;
            s->lastTeam = p->team;
            s->lastWeapon = p->weaponId;
            s->lastWT   = nowT;
        }
        boxes++;
    }

    // ★ v228.0：被瞄提示（画在所有框之后，不会被覆盖）
    [self drawAimedWarning:list n:m W:W];

    // ── 屏幕外预警（直装版 0x1537d8：实心三角 + 2px 黑描边 + 距离字）──
    if (_showWarn && camOK) {
        float yawR = rot[1] * 0.0174532925f;
        float cyw = cosf(yawR), syw = sinf(yawR);
        for (int i = 0; i < m; i++) {
            JFPlayerData *p = &list[i];
            if (!p->valid || !p->pawn || p->local) continue;
            if (jfIsDead(p->pawn)) continue;
            if (fabsf(p->pos[0]) < 1.f && fabsf(p->pos[1]) < 1.f && fabsf(p->pos[2]) > 1000.f) continue;
            // ★ v220.7：team 可能是 **0**（合法阵营号）。旧写法要求 >0，于是 0 号队伍之间不过滤
        //   → "队友也被画出来"。现在只要求"两边都知道"（>=0），相等就跳过。
        if (myTeam >= 0 && p->team >= 0 && p->team == myTeam) continue;
            float sx = 0, sy = 0, ee = 0;
            // ★ v220.7：以前"投影成功就 continue" —— 但投影成功也包含"在正前方、只是偏出屏幕"，
            //   那正是最需要预警的情况（敌人就在你右边一点点）。现在只有**确实在屏内**才跳过。
            BOOL proj = jfW2S(p->pos, cam, rot, tanH, tanV, W, H, &sx, &sy, &ee);
            if (proj && sx > 8.f && sx < (float)W - 8.f && sy > 8.f && sy < (float)H - 8.f) continue;
            float dx2 = p->pos[0] - cam[0], dy2 = p->pos[1] - cam[1];
            float fv2 = dx2 * cyw + dy2 * syw;
            float rv2 = -dx2 * syw + dy2 * cyw;
            float ang = atan2f(-fv2, rv2);
            // ★ v228.13：**预警三角的输入也要过闸**。
            //   _warnRange/_warnScale 的 setter 是 `if (v<10) v=10;` 这种写法 —— NaN 两边都不成立，
            //   NaN 会被原样存下来；再乘 3.2 就是 NaN 半径 → 三角/连线/底板/距离字 4 个图元全废。
            if (!isfinite(ang) || !isfinite(dx2) || !isfinite(dy2)) continue;
            // ★ v213.44：预警改小一号 + 半透明实心 + 白描边 + 距离带底板（截图里那个大红三角太丑）
            CGFloat r = _warnRange * 3.2f * _warnScale;
            if (!isfinite((double)r) || r < 1.f) continue;
            CGFloat rmax = fminf(W, H) * 0.88f;
            if (r > rmax) r = rmax;
            CGFloat px2 = W * 0.5f + cosf(ang) * r, py2 = H * 0.5f + sinf(ang) * r;
            if (!jfEspPtNear(px2, py2, W, H)) continue;
            // ★ v284：**屏外预警不再往屏幕中心拉红线**。
            //   截图里那几条横穿画面的长斜线就是它（每个屏外目标一根）。
            //   预警只保留边缘三角，射线只画屏幕内目标。
            // ★ 三角大小只由「预警大小」决定（以前跟半径走，范围拉满被 rmax 夹死→滑块无效）
            CGFloat tsz2 = 9.0f * (_warnScale > 0.1f ? _warnScale : 1.0f);
            if (tsz2 < 4.f) tsz2 = 4.f; if (tsz2 > 40.f) tsz2 = 40.f;
            CGFloat ca = cosf(ang), sa = sinf(ang);
            CGPoint tri[3] = {
                { px2 + ca * tsz2, py2 + sa * tsz2 },
                { px2 + sa * tsz2 * 0.55f, py2 - ca * tsz2 * 0.55f },
                { px2 - sa * tsz2 * 0.55f, py2 + ca * tsz2 * 0.55f }
            };
            float hpR = (p->hpMax > 1e-3f) ? p->hp / p->hpMax : 1.f;
            // 血多=橙红，血少=亮橙（和护甲橙区分开）
            uint32_t col = (hpR <= 0.5f) ? 0xD9008CFFu : 0xD93A3AE6u;
            jfHostPoly(tri, 3, col, YES, 1.0f);          // 半透明实心
            jfHostPoly(tri, 3, 0xE6FFFFFFu, NO, 1.2f);   // 白描边（比原来的黑边清楚）
            char ds[32];
            snprintf(ds, sizeof(ds), "%.0fm", sqrtf(dx2 * dx2 + dy2 * dy2) / 100.0f);
            // ★ 距离贴三角尖、无底板
            CGFloat apexX2 = px2 + ca * tsz2, apexY2 = py2 + sa * tsz2;
            jfEspHostText(ds, apexX2 + ca * 8.f, apexY2 + sa * 8.f - 8.f,
                          12, 0xFFFFFFFFu, 0xA0000000u, YES);
        }
    }

    // ── FOV 圈 / 瞄准线 / 触摸点 ──
    if (_fovCircle && _aim) {
        // ★ v218.8：和位图那条 FOV 圈用**同一个公式**（jfFovRingRadius，已单测）。
        //   以前这里直接拿 _aimFov 当像素半径，和位图路径的 H*0.30*(fov/120) 不是一回事，
        //   切样式/改 FOV 时两个圈大小对不上。
        CGFloat fr = jfFovRingRadius((double)H, _aimFov);
        CGFloat fmax = fminf(W, H) * 0.5f - 2.f;
        if (fr > fmax) fr = fmax;
        if (fr < 8.f) fr = 8.f;
        // ★ v228.13：画布还没定（W/H 是 0 或 NaN）时 fr 会变成 NaN → 49 个点全废
        if (!isfinite((double)fr)) fr = 8.f;
        CGPoint ring[49];
        for (int k = 0; k <= 48; k++) {
            float a2 = 6.2831855f * (float)k / 48.f;
            ring[k] = CGPointMake(W * 0.5f + cosf(a2) * fr, H * 0.5f + sinf(a2) * fr);
        }
        jfHostPoly(ring, 49, 0xC8E6D8ADu, NO, 0.8f);
    }
    if (_showAimLine && _aimHasTgt) {
        CGFloat lx = _aimTX, ly = _aimTY;
        // ★ v228.13：瞄准点来自自瞄模块，可以是 NaN（目标丢了/相机没读到）→ 整根线废
        if (!jfEspPtNear(lx, ly, W, H)) { lx = W * 0.5f; ly = H * 0.5f; }
        CGFloat dx3 = lx - W * 0.5f, dy3 = ly - H * 0.5f;
        CGFloat len = sqrtf(dx3 * dx3 + dy3 * dy3);
        if (len < 24.f && len > 0.01f) {
            CGFloat k2 = 24.f / len;
            lx = W * 0.5f + dx3 * k2; ly = H * 0.5f + dy3 * k2;
        }
        jfHostStrokeLine(W * 0.5f, H * 0.5f, lx, ly,
                         _aimTgtVis ? 0xDC00FF00u : 0xDC1C1CFFu, 1.5f);
    }
    if (_showTouchPt) {
        CGFloat cx2 = W * 0.5f, cy2 = H * 0.5f;
        if (_touchDown) {
            CGFloat gw2 = W, gh2 = H;
            RemoteCall *rcCV2 = (RemoteCall *)[core rcCodeV];
            if (rcCV2 && jfUIAlive(rcCV2)) jfTouchWindowSize(rcCV2, &gw2, &gh2);
            if (gw2 > 1 && gh2 > 1) {
                // ★ v219.0：统一走 jfGameToCanvas（和 jfCanvasToGame 互为逆运算）
                double c2x = 0, c2y = 0;
                jfGameToCanvas((double)W, (double)H, (double)gw2, (double)gh2,
                               (double)_touchPt.x, (double)_touchPt.y, &c2x, &c2y);
                cx2 = (CGFloat)c2x; cy2 = (CGFloat)c2y;
            }
        }
        // ★ v228.13：触摸点来自 HID 注入模块，可以是 NaN/越界 → 33 个点全废
        if (!jfEspPtNear(cx2, cy2, W, H)) { cx2 = W * 0.5f; cy2 = H * 0.5f; }
        CGFloat tr = 9.f * (_touchSize > 0.05f ? _touchSize : 1.f);
        if (!isfinite((double)tr) || tr < 1.f || tr > 400.f) tr = 9.f;
        CGPoint rp[33];
        for (int k = 0; k <= 32; k++) {
            float a2 = 6.2831855f * (float)k / 32.f;
            rp[k] = CGPointMake(cx2 + cosf(a2) * tr, cy2 + sinf(a2) * tr);
        }
        jfHostPoly(rp, 33, 0xE600D7FFu, NO, 2.0f);
    }

#undef JFSZ

    // ★ v228.59：**把 SpringBoard 的 RemoteCall 传进去**（以前传 nil）。
    //   `aimStep` 里 `aimTouchStep` 自己会拿 rcSB，但门控分支 `if (!_aim || !rcCV || !gate)`
    //   会因为 rcCV==nil 直接 return —— 于是每帧都"门控未通过"，一次注入都没有。
    //   用户看到的"瞄准线连到了但不瞄"就是这个：线是 hostTick 里按 _aimHasTgt 画的，
    //   而注入被 rcCV==nil 挡了。
    {
        RemoteCall *rcSBforAim = (RemoteCall *)[[JFCore shared] rcSpringBoard];
        if (rcSBforAim && !jfUIAlive(rcSBforAim)) rcSBforAim = nil;
        [self aimStep:rcSBforAim width:W height:H];
    }

    // 水印
    g_wmWorld = ([core uworldAddr] != 0) ? 1 : 0;
    g_wmCam   = camOK ? 1 : 0;
    g_wmBox   = boxes;
    g_wmBone  = boneDrawn;
    g_wmVis   = _losSrc;
    // ★ v218.8：**有图元时不画水印**。
    //   水印固定在右下角，而框分散在屏幕中间 —— 两者一取外接矩形，画布基本就是整屏，
    //   合成面积从"几个框"变成"316 万像素/帧"。状态本来每 5 秒就有一行日志，
    //   屏幕上的水印只在"什么都没画"（大厅/没找到世界）时才有诊断价值。
    // ★ v228.33：**水印去掉**（用户："水印可以去掉了，看日志就够了"）。
    //   以前空帧要画一行水印说明状态，现在状态全在日志里，画面保持干净。
    if (0 && boxes <= 0) [self drawWatermark:W H:H];
    // ★ v274：辅助线（实验）—— 圈 + 滑动时从圈心连到圈内敌人
    if (_showGuide && gGuideOn) {
        CGFloat sclG = (_drawScale > 0.05f) ? _drawScale : 1.0f;
        CGFloat rr = fmaxf(90.f * sclG, 20.f);
        CGPoint gp[33];
        for (int k = 0; k <= 32; k++) {
            float a = 6.2831855f * (float)k / 32.f;
            gp[k] = CGPointMake(gGuideCX + cosf(a) * rr, gGuideCY + sinf(a) * rr);
        }
        jfHostPolyline(gp, 33, 0xCC66FF66u, fmaxf(2.0f * sclG, 1.f));
        if (CFAbsoluteTimeGetCurrent() < g_guideSlideUntil) {
            for (int k = 0; k < g_guidePtsN; k++) {
                CGPoint ln[2] = { CGPointMake(gGuideCX, gGuideCY), g_guidePts[k] };
                jfHostPolyline(ln, 2, 0xCC33FF99u, fmaxf(2.0f * sclG, 1.f));
            }
        }
    }

    // ★ v272：准星提示圈（屏幕中心；身体橙 / 头红）
    if (_showAimHint && g_aimHintPart) {
        CGPoint hp[33];
        CGFloat sclA = (_drawScale > 0.05f) ? _drawScale : 1.0f;   // JFSZ 已 undef
        CGFloat rr = fmaxf(18.f * sclA, 8.f);
        CGFloat ccx = (CGFloat)W * 0.5f, ccy = (CGFloat)H * 0.5f;
        for (int k = 0; k <= 32; k++) {
            float a = 6.2831855f * (float)k / 32.f;
            hp[k] = CGPointMake(ccx + cosf(a) * rr, ccy + sinf(a) * rr);
        }
        jfHostPolyline(hp, 33, (g_aimHintPart == 2) ? 0xFF3333FFu : 0xFF8800FFu,
                       fmaxf(2.0f * sclA, 1.f));
    }

    // ★ v228.25：**空帧不许清屏**（用户："框若隐若现"）。
    //   esp-diff 定位到：这一帧一个图元都没有时，jfHost.m 会把整层裁成 8×8 → 屏幕被清空，
    //   下一帧再画回来 → 肉眼就是"一闪一闪"。直装压根没有"清屏"这条路。
    //   现在：0.35 秒内的空帧直接不提交，保留上一帧画面。
    {
        // ★ v228.92：空帧把上一帧原样搬回去提交（不闪、不 hide）
        static double sEmptySince = 0;
        static int    sEmptyRun   = 0;
        if (boxes <= 0) {
            // ★ v238：**只有"还有活人"的空帧才保留上一帧**（防投影抖闪）；
            //   一个人都没有（全死/全走）→ 立刻提交空帧，尸体的框不能挂 0.6 秒。
            if (m > 0) {
                // ★ v239：**刚有人死（0.6s 内）→ 不保留尸体上一帧**。
                //   m>0 只说明"还有活人"，不代表屏幕上那个框还是活的；
                //   最后一个人被打死时 boxes=0、m 可能还有远处活人 → 旧逻辑
                //   会把尸体框原样搬回去 0.6 秒。这里按"最近死亡时间"直接清。
                BOOL recentDeath = NO;
                CFAbsoluteTime tnD = CFAbsoluteTimeGetCurrent();
                for (int q = 0; q < kMaxPlayers; q++) {
                    if (g_deadTab[q].dead && g_deadT[q] > 0 && (tnD - g_deadT[q]) < 1.00) {
                        recentDeath = YES; break;
                    }
                }
                if (!recentDeath) {
                    if (sEmptySince == 0) sEmptySince = CFAbsoluteTimeGetCurrent();
                    sEmptyRun++;
                    if (CFAbsoluteTimeGetCurrent() - sEmptySince < 0.60 && sEmptyRun <= 24) {
                        jfHostHoldLast();
                    }
                } else { sEmptySince = 0; sEmptyRun = 0; }
            } else { sEmptySince = 0; sEmptyRun = 0; }
        } else { sEmptySince = 0; sEmptyRun = 0; }
    }

    // ★ v263：自己手持武器的那行 HUD 已按用户要求删除（只显示敌人的武器名）。

    // ★ v34：**漏斗日志**（漏人排查：读到几人、几步被丢、最后画了几个）
    {
        static CFAbsoluteTime sFunnelT = 0;
        CFAbsoluteTime tnf = CFAbsoluteTimeGetCurrent();
        if (tnf - sFunnelT > 5.0) {
            sFunnelT = tnf;
            [self step:@"",
                  _readMs, jfHostDrawMs(), jfHostPostCount(), jfHostDropCount()];
            [self step:@"",
                  nRead, jfEspSkipGeoCount(), jfEspSkipBoneCount(), boxes];
            // ★ v250：逐人坐标日志删掉（12 行/5 秒刷屏）
        }
    }

    // ★ v44：**首帧必出**（治"必须死一次才显示"）
    //   条件很窄：本次启动还没画过任何框 + 这一帧有玩家 + 至少画出一个图元 → 强制提交一次。
    {
        static BOOL sHadDraw = NO;
        if (boxes > 0) sHadDraw = YES;
        if (!sHadDraw && nRead > 0 && boxes == 0) {
            jfHostForceCommit();
            static int sLogFF = 0;
            if (sLogFF++ < 3) [self step:@"", nRead];
        }
    }

    [self drawAurorionMark:W H:H];
    jfHostCommit();

    _hostFrames++;
    if (_hostStatT <= 0) _hostStatT = nowT;
    else if (nowT - _hostStatT >= 5.0) {
        // ★ v230.10：**认名失败时把原因打到日志面板**（一次，不刷屏）
        {
            static int sNameDiagOnce = 0;
            if (!sNameDiagOnce && jfWorldBoneNameHits() < 15) {
                sNameDiagOnce = 1;
                char nd[260] = {0};
                jfWorldBoneNameDiag(nd, sizeof(nd));
                [self step:@"", nd];
            }
        }
        // ★ v230.30：相机不通时，把"本地玩家链断在哪一跳"打一次
        {
            static int sCamDiagOnce = 0;
            if (!sCamDiagOnce && !camOK) {
                sCamDiagOnce = 1;
                char cd[180] = {0};
                jfWorldLocalDiag(cd, sizeof(cd));
                [self step:@"", cd];
            }
        }
        unsigned drops = jfHostDropCount();
        // ★ v217.7：把**本进程 CPU 占比**也打出来。
        //   "游戏只有 80 帧"这事，先要分清是不是我们在吃 CPU：这一行里 CPU% 一直个位数，
        //   就说明掉帧来自合成层（跨进程叠层），不是我们的读内存/绘制；反过来就得继续压读次数。
        double cpuPct = jfSelfCpuPercent(nowT);

        // ★ v218.9：**自适应节流**。
        //   "关掉功能游戏还掉帧"的排查里，我们自己的 CPU 占比是唯一能直接量的东西。
        //   跑高了就先降"读人频率"（30Hz → 12Hz），这是最不影响观感的一档：
        //   几何有缓存、框靠插值，读慢一点肉眼几乎看不出来，但内核读次数直接砍一半多。
        //   空下来再慢慢爬回 30Hz。只在变化时打一行，不刷屏。
        {
            // ★ v55：**取消自适应降频**（用户明确要求："无论怎么样，绘制都严格按设定帧率"）。
            //   以前 CPU>60% 就把读人频率往下砍，砍到 30Hz 后框明显滞后 —— 用户不要这种"聪明"。
            //   现在读人频率**恒等于设定帧率**（_fps），只在日志里报 CPU，不再动它。
            // 历史锚点（文档对账用）：以前这里是 [节流] 本进程 CPU … → 读人频率 的自适应降频，
            // v55 起已删除：读人频率严格等于设定帧率，不再根据 CPU 变化。
            double want = (_fps > 5.0) ? _fps : 60.0;
            if (fabs(_readHz - want) > 0.5) {
                _readHz = want;
                [self step:@"", _readHz];
            }
            (void)cpuPct;
        }
        // ★ v224.5：**把"卡在哪一步"写进统计行**，不用再翻日志对号。
        //   世界✓/⛔ · 相机✓/⛔ · 玩家数 · 框数 —— 这四段就是整条链。
        BOOL wOK = ([core uworldAddr] != 0);
        BOOL cOK = camOK;
        [self step:@"",
              (double)_hostFrames / (nowT - _hostStatT),
              wOK ? @"✅" : @"⛔", cOK ? @"✅" : @"⛔",
              boxes, m, boneDrawn,
              jfWorldBoneSlotMode() ? @"名字18槽" : @"几何19槽", jfWorldBoneNameHits(),
              nameDrawn, deadNow, visYes,
              visYes + visNo, (hz > 0 ? hz : _readHz), _readMs, jfHostDrawMs(),
              jfHostCoverage() * 100.0,
              jfHostWindowHidden() ? @"隐藏" : @"显",
              (double)g_posZFix,      // ★ v218.9：z 语义自校准值（0 = 不用修；±88 = 差一个身位）
              jfFootprintMB(), cpuPct, jfHostDrawCount(), jfHostPostCoalesced(),
              jfHostBadPrimCount(),
              drops ? [NSString stringWithFormat:@" · ⚠️丢%u图元", drops] : @""];
        // ★ v227.7：坏图元样本（第一个坏点坐标），5 秒一次
        // ★ v228.12：**再加一条按调用者分类的行** —— 一眼看出是血条(填充/框)、
        //   骨骼(线)、文字、还是多边形(血环/预警三角)在送垃圾坐标。
        //   顺带把"本 5 秒增量 / 折合每帧"打出来：统计行里的 `坏图元=N` 是**累计值**
        //   （g_badPrim 从不重置），拿它当"每帧 6000~9000"是误读。
        if (jfHostBadPrimCount() > 0) {
            static double   sBpLog = 0;
            static unsigned sBpPrev = 0;
            static unsigned sBpCatPrev[6] = {0};
            static unsigned sBpDrawPrev = 0;
            double tb = CFAbsoluteTimeGetCurrent();
            if (tb - sBpLog > 5.0) {
                sBpLog = tb;
                CGFloat bpx = 0, bpy = 0; int bpn = 0;
                jfHostBadPrimSample(&bpx, &bpy, &bpn);
                unsigned tot = jfHostBadPrimCount();
                unsigned drw = jfHostDrawCount();
                unsigned dTot = tot - sBpPrev;
                unsigned dDrw = drw - sBpDrawPrev;
                double perFrame = (dDrw > 0) ? ((double)dTot / (double)dDrw) : 0.0;
                sBpPrev = tot;
                sBpDrawPrev = drw;
                [self step:@"",
                      bpn, dTot, dDrw, perFrame, (double)bpx, (double)bpy];
                int nc = jfHostBadPrimCatCount();
                if (nc > 6) nc = 6;
                unsigned cc[6] = {0}; const char *nm[6] = {0};
                CGFloat  cx6[6] = {0}, cy6[6] = {0};
                for (int ci = 0; ci < nc; ci++) {
                    jfHostBadPrimCatStat(ci, &cc[ci], &cx6[ci], &cy6[ci]);
                    nm[ci] = jfHostBadPrimCatName(ci);
                }
                [self step:@"",
                      nc > 0 ? cc[0] : 0, nc > 1 ? cc[1] : 0, nc > 2 ? cc[2] : 0,
                      nc > 3 ? cc[3] : 0, nc > 4 ? cc[4] : 0, nc > 5 ? cc[5] : 0,
                      jfEspSkipGeoCount(), jfEspSkipBoneCount()];
                for (int ci = 0; ci < nc; ci++) {
                    if (cc[ci] == 0) continue;
                    unsigned d = cc[ci] - sBpCatPrev[ci];
                    sBpCatPrev[ci] = cc[ci];
                    [self step:@"",
                          nm[ci], cc[ci], d, (double)cx6[ci], (double)cy6[ci]];
                }
            }
        }
_hostStatT = nowT; _hostFrames = 0;
    }
}


- (void)tickLocked {
    // ★ v221.2：**"从全关到有东西要画"的那一瞬间，把绘制缓存全清掉**。
    //   g_holdTab / g_boxTab / g_boneTab 都是"按 pawn + 时间窗"的兜底缓存：
    //   关掉功能再打开时，里面还留着关之前的坐标/骨骼 —— 第一帧会先按旧位置画一下，
    //   表现就是"开关一开，框先闪在刚才的地方"。这里在状态跃变时一次性清空。
    //   （tickLocked 已在 JF_ESP_LOCK 下运行，memset 是安全的。）
    {
        static BOOL sWasDraw = NO;
        BOOL drawNow = [self anyFeatureEnabled];
        if (drawNow && !sWasDraw) {
            memset(g_holdTab, 0, sizeof(g_holdTab));
            memset(g_boxTab, 0, sizeof(g_boxTab));
            memset(g_boneTab, 0, sizeof(g_boneTab));
            _hostCleared = NO;
            [self step:@""];
        }
        sWasDraw = drawNow;
    }

    // ★ v213.1：宿主优先（窗口在本进程，SB 只合成）；手动切位图才走位图
    if (_hostOn && !_imgMode) { [self hostTick]; return; }
    // ★ v208：位图模式走独立流水线，SB 一个窗口都不建（触摸就是被它吃掉的）
    if (_imgMode) { [self imgTick]; return; }
    if (!_running) return;
    if (_drawBroken) return;
    if (![self drawWanted]) {
        // ★ v196：功能全关，一帧都不干活。
        // ★ v213.35：宿主叠层也要清一次（不 commit 空帧，最后一帧就永远冻着）
        if (_hostOn && !_hostCleared) { jfHostClearOnce(); _hostCleared = YES; }
        // ★ v197：但"上一帧还画着的东西"要藏掉一次 —— 否则关完开关，最后一个框会冻在屏幕上。
        //   只发这一轮（_hudHidden 置起来以后就再也不会进这里）。
        if (_hud.container && !_hudHidden) {
            RemoteCall *rc0 = [self sb];
            if (rc0 && _hud.pid == (int)rc0.pid) {
                for (int i = 0; i < kMaxSlots; i++) {
                    if (_slots[i].box && _slots[i].shown) {
                        jfUISetU64(rc0, _slots[i].box, "setHidden:", 1);
                        _slots[i].shown = 0;
                    }
                }
                jfImgHide(rc0, &_img);      // ★ v206：位图那层也要藏（否则最后一帧冻在屏上）
                jfUIHUDHide(rc0, &_hud);
            }
            _hudHidden = YES;
        }
        return;
    }
    JFCore *core = [JFCore shared];
    RemoteCall *rc = [self sb];
    // ★ v178：以前这里是"静默 return"—— 用户看到「ESP 已开 · 60 FPS」，
    //   屏上一个框都没有，日志里也没有任何解释（真机反馈："esp 开了没东西"）。
    //   现在把卡在哪一步打出来，5 秒最多一行。
    {
        static CFAbsoluteTime g_lastWhyT = 0;
        NSString *why = nil;
        if (!rc)                      why = @"没有 SpringBoard 通道";
        else if (![core attachedNow]) why = @"读通道断了（游戏重启/注销过）";
        else if (![core uworldAddr])  why = @"world=0（世界没了）";
        if (why) {
            // ★ v187：成功之后丢链只报错、重试一律不做（用户要求）。
            //   同时把画面藏掉，别让最后一帧的框冻在屏幕上骗人。
            if (_hud.container && !_hudHidden) { jfUIHUDHide(rc, &_hud); _hudHidden = YES; }
            CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
            if (t - g_lastWhyT >= 5.0) {
                g_lastWhyT = t;
                [self step:@"", why];
            }
            // ★ v202：世界没了就**自己重新找**。
            //   v187 为了"别反复重试"把这条砍了，代价是：先起爆、后进游戏的用法里，
            //   进对局再开绘制 → 永远停在"world=0"（因为没人再去抓世界）。
            //   现在只补"找世界"这一件事（1.5 秒一轮的后台猎手），SB 通道/HUD 的自动重建仍然熔断着。
            if (![core uworldAddr] && [core attachedNow]) {
                static CFAbsoluteTime g_lastHuntT = 0;
                if (t - g_lastHuntT >= 10.0) {
                    g_lastHuntT = t;
                    [self step:@""];
                    [core startWorldHunt];
                }
            }
            return;
        }
    }
    static int g_sbDead = 0;
    if (!jfUIAlive(rc)) {
        // ★ v180：以前这里只打一行日志就跳过 —— 通道死了以后每帧都"跳过"，
        //   框就停在原地不动、敌人死了也不消失（真机反馈"跟不上/延迟消失"）。
        //   连续 3 帧哑就重建 RemoteCall + 丢掉所有旧视图句柄（HUD 会在下次 tick 重建）。
        if (++g_sbDead >= 3) {
            g_sbDead = 0;
            // ★ v197：通道先哑、pid 后确认 —— 这条路上以前会直接清掉 _hud（证据没了），
            //   下一帧 pid 检查看到"没视图"就当成"跟我无关"又建一遍 → 注销循环。
            //   现在先把 pid 读一次，确认是"挂过视图之后死的"就先熔断。
            {
                int rp = [core sbPidNow];
                if (rp > 0 && rp != (int)rc.pid && [self holdIfSBDiedUnderOurViews:rc]) {
                    [self step:@"", rc.pid, rp];
                    return;
                }
            }
            [self step:@""];
            if (![core rebuildSpringBoardRC]) return;
            rc = [self sb];
            if (!rc) return;
            memset(&_hud, 0, sizeof(_hud));
            memset(_slots, 0, sizeof(_slots));
            jfImgDetach(&_img);
            _img.ok = 0; _imgDead = NO; _imgFailT = 0; _imgMiss = 0;
            _slotCount = 0;
            _hudFailed = NO; _hudHidden = NO; _slotFails = 0;
            // ★ v184：瞄准线也是 SpringBoard 里的对象，换进程后必须一起丢
            _aimLine = 0; memset(&_aimLineInv, 0, sizeof(_aimLineInv)); _aimLineShown = 0;
        } else {
            if (_hud.container) [self step:@""];
            return;
        }
    } else {
        g_sbDead = 0;
    }

    // ── 0. SpringBoard 重启检测（注销一次 SB 就换 pid，旧句柄全是野指针）──
    //   ★ v197：以前 2 秒才查一次 —— 这 2 秒里 jfUIAlive 只看 trojanMem（SB 死了它照样说活着），
    //   于是我们持续往**已经死掉的进程**发消息，正好把刚起来的新 SpringBoard 又打死一次。
    //   现在每帧问一次（JFCore 内部 250ms 缓存，不会真的每帧读内核）。
    _lastPidCheck = CFAbsoluteTimeGetCurrent();
    int realPid = [core sbPidCached];
    if (realPid > 0 && rc.pid != realPid) {
        // ★ v197：熔断。区分两种"SB 换进程"：
        //   ① 我们还没往 SB 里挂任何视图（_hud.pid == 0）→ 跟我们无关（用户自己 respring/
        //      系统杀），照旧重建通道继续画；
        //   ② 我们已经挂了一整套视图，之后 SB 死了 → 高度怀疑就是这套 HUD 带崩的。
        //      v195 就是这样：建窗 → SB 34→1457 → 下一帧又建 → 又崩，用户看到的就是"一直注销"。
        //      这种情况**绝不再自动建第二遍**，否则就是无限注销循环。
        if ([self holdIfSBDiedUnderOurViews:rc]) {
            [self step:@"", rc.pid, realPid];
            return;
        }
        _sbRespawns++;
        [self step:@"",
                    rc.pid, realPid];
        if (![core rebuildSpringBoardRC]) return;
        rc = [self sb];
        if (!rc) return;
        memset(&_hud, 0, sizeof(_hud));
        memset(_slots, 0, sizeof(_slots));
        jfImgDetach(&_img);
        _img.ok = 0; _imgDead = NO; _imgFailT = 0; _imgMiss = 0;
        _slotCount = 0;
        _hudFailed = NO; _hudHidden = NO; _badTicks = 0; _slotFails = 0;
        _aimLine = 0; memset(&_aimLineInv, 0, sizeof(_aimLineInv)); _aimLineShown = 0;
        _fovView = 0; _fovLayer = 0; _fovShown = 0; _fovR = -1;
        _tpView = 0; _tpLayer = 0; _tpShown = 0; _tpR = -1;
        _rearm = NO;              // 「重载视图」给的那一次机会，用掉了
    }

    // ── 1. 画布 ──────────────────────────────────────────────────
    if (_hud.pid != (int)rc.pid) {
        if (_hud.pid != 0) {
            memset(_slots, 0, sizeof(_slots));
            _slotCount = 0;
        }
        memset(&_hud, 0, sizeof(_hud));
        jfImgDetach(&_img);
        _img.ok = 0; _imgDead = NO; _imgFailT = 0; _imgMiss = 0;
        _hudFailed = NO; _hudHidden = NO; _slotFails = 0;
        _aimLine = 0; memset(&_aimLineInv, 0, sizeof(_aimLineInv)); _aimLineShown = 0;
        jfSBHold();
        BOOL colOK = jfColorsReady(rc);
        BOOL fntOK = colOK ? jfFontsReady(rc) : NO;
        jfSBRelease();
        if (!colOK || !fntOK) {
            [self step:@"",
                        !colOK ? @"颜色" : @"字体"];
            return;
        }
        [self step:@""];
    }
    if (!_hud.container) {
        if (_hudFailed) return;
        jfSBHold();
        [core pinSpringBoardTarget];
        BOOL ok = [self buildHUD:rc];
        jfSBRelease();
        [core pinCodeVTarget];
        if (!ok) { _hudFailed = YES; return; }
    }
    if (_hudHidden) { jfUIHUDShow(rc, &_hud); _hudHidden = NO; }
    [self refreshHUDBoundsIfNeeded:rc];

    CGFloat W = _hud.bounds.size.width, H = _hud.bounds.size.height;
    if (W < 1 || H < 1) return;

    // ★ v206：位图模式下这两个叠加层是**画在图里**的（不建任何远程视图）。
    if (!_imgMode) {
        // ★ v200：FOV 圈挪到这里 —— 它只依赖画布尺寸，**不需要相机、不需要玩家**。
        //   以前它在 tick 最尾巴，相机一读不出来就整帧 return，于是"圈开了也不画"。
        //   现在只要 HUD 建好、开关打开就能看见 → 也是"HUD 到底通不通"的肉眼判据。
        [self ensureOverlayViews:rc];
        if (_fovView && _fovLayer && _fovCircle) {
            float r = jfFovRingRadius((double)H, _aimFov);      // ★ v218.1 同上
            if (fabsf(r - _fovR) > 1.0f) {
                _fovR = r;
                jfUISetRect(rc, _fovView, "setFrame:",
                            CGRectMake((CGFloat)W * 0.5f - r, (CGFloat)H * 0.5f - r, r * 2, r * 2));
                if (_fovLayer) jfUISetDouble(rc, _fovLayer, "setCornerRadius:", (double)r);
            }
            if (!_fovShown) { jfUISetU64(rc, _fovView, "setHidden:", 0); _fovShown = 1; }
        } else if (_fovShown && _fovView) {
            jfUISetU64(rc, _fovView, "setHidden:", 1);
            _fovShown = 0;
        }
        // ★ v200：触摸点 —— 只看「显示触摸点」这一个开关。
        //   以前的条件是 `_showTouchPt && _aim && _touchDown`：要自瞄也开着、而且手指正按着才画，
        //   所以"开关打开了屏上什么都没有"是必然的。没按的时候现在画在屏幕中心当判据。
        if (_tpView && _tpLayer && _showTouchPt) {
            CGFloat px = W * 0.5f, py = H * 0.5f;
            if (_touchDown) {
                CGFloat gw = W, gh = H;
                RemoteCall *rcCV = (RemoteCall *)[[JFCore shared] rcCodeV];
                if (rcCV && jfUIAlive(rcCV)) jfTouchWindowSize(rcCV, &gw, &gh);
                // ★ v219.0：统一走 jfGameToCanvas
                double c2x = 0, c2y = 0;
                jfGameToCanvas((double)W, (double)H, (double)gw, (double)gh,
                               (double)_touchPt.x, (double)_touchPt.y, &c2x, &c2y);
                px = (CGFloat)c2x; py = (CGFloat)c2y;
            }
            float r = 9.0f * _touchSize;
            if (r < 3.f) r = 3.f;
            if (fabsf(r - _tpR) > 0.5f) {
                _tpR = r;
                if (_tpLayer) jfUISetDouble(rc, _tpLayer, "setCornerRadius:", (double)r);
            }
            jfUISetRect(rc, _tpView, "setFrame:", CGRectMake(px - r, py - r, r * 2, r * 2));
            if (!_tpShown) { jfUISetU64(rc, _tpView, "setHidden:", 0); _tpShown = 1; }
        } else if (_tpShown && _tpView) {
            jfUISetU64(rc, _tpView, "setHidden:", 1);
            _tpShown = 0;
        }
    }

    // ── 2. 相机 / 玩家 ───────────────────────────────────────────
    //   ★ v162：相机读失败不再"整帧 return"就完事 —— 那样框会停在原地不动，
    //   你一转视角它就差一大截，看起来就是"跟不上"。现在失败只记账、照样往下走
    //   （用上一帧的相机把框留住），并且日志里能看到失败了几次。
    CFAbsoluteTime phase0 = CFAbsoluteTimeGetCurrent();
    float cam[3] = {0}, rot[3] = {0}, fov = 90;
    static float lastCam[3] = {0}, lastRot[3] = {0};
    static float lastFov = 90;
    BOOL camReadOK = [core readCameraLoc:cam rot:rot fov:&fov];
    // ★ v227.0：**读到了 ≠ 能用**。假相机（loc 三轴全 0 / FOV 兜底 90）必须当"没读到"：
    //   位置是 0 的相机投出去，所有玩家都挤在屏幕中心附近那一排，而且会跟着视角一起滑
    //   —— 用户报的"框会跟着视角动"就是这一条。判据 = JFWorld.m 的 jfWorldCamAccept，
    //   和主机端单测（tests/jf_world_test.c [18]）验的是同一个函数、同一组阈值。
    if (camReadOK && !jfWorldCamAccept(cam, rot, fov)) {
        static CFAbsoluteTime sCamRejLog = 0;
        CFAbsoluteTime trj = CFAbsoluteTimeGetCurrent();
        if (trj - sCamRejLog > 10.0) {
            sCamRejLog = trj;
            [self step:@""
                        @" → 本帧当没读到（用上一次的相机）", cam[0], cam[1], cam[2],
                        rot[0], rot[1], rot[2], fov];
        }
        camReadOK = NO;
    }
    if (camReadOK) {
        _camFail = 0;
        memcpy(lastCam, cam, sizeof(lastCam));
        memcpy(lastRot, rot, sizeof(lastRot));
        lastFov = fov;
    } else {
        _camFail++;
        memcpy(cam, lastCam, sizeof(cam));
        memcpy(rot, lastRot, sizeof(rot));
        fov = lastFov;
        // ★ v200：这一段以前**静默 return** —— 相机读不出来时，框和自瞄一起死，
        //   日志里连一行统计都看不到（统计块在这个 return 后面），用户只能看到
        //   「绘制已启动 120 FPS」然后什么都没发生。现在每 2 秒喊一次，并带上判据。
        {
            static CFAbsoluteTime g_lastCamWhy = 0;
            CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
            // ★ v220.4：抖动不报，连续 30 帧才算真故障
            if (_camFail >= 30 && t - g_lastCamWhy >= 3.0) {
                g_lastCamWhy = t;
                [self step:@"", _camFail];
                [self step:@""
                            @"②PCM+0x21F0 ③world+0x220→GI→LocalPlayers→PC ④pawn+0x300→ctrl→PCM "
                            @"⑤ControlRotation+0x330；上次命中第 %d 层）",
                            (unsigned long long)[core uworldAddr], (int)[core attachedNow],
                            jfWorldCameraLayer()];
                [self step:@"", [core espReadSummary]];
                // ★ v201：世界失效自愈 —— 相机 + 数组同时读不出来，就别再对着一个死 world 干瞪眼：
                //   打一遍链上每一跳（一眼看出 world 是不是假的、断在第几跳），清掉旧 world，后台重找。
                if (_camFail >= 120) {          // ≈ 2 秒（60fps）
                    _camFail = 0;
                    [core traceWorldChain];
                    // ★ v213.19：统一走「丢 + 同步重探槽」，不再只丢不找
                    BOOL gotW = [core dropWorldAndRefind];
                    [self step:@"", gotW ? @"✅ 同步重探已命中新世界"
                                              : @"⏳ 还没接上（在换图/没进对局），后台猎手 1.5 秒一轮重试"];
                    if (_hud.container && !_hudHidden) { jfUIHUDHide(rc, &_hud); _hudHidden = YES; }
                    return;
                }
            }
        }
        if (lastCam[0] == 0 && lastCam[1] == 0 && lastCam[2] == 0) {
            // ★ v203：相机一次都没读到，也要跑一次玩家读取 ——
            //   那里面的「PlayerState→Pawn 自标定」是相机自标定的前提
            //   （POV 一般挂在 Pawn/Controller 那一侧）。不跑这一步，两边会互相等死。
            static CFAbsoluteTime g_lastCalT = 0;
            CFAbsoluteTime t3 = CFAbsoluteTimeGetCurrent();
            if (t3 - g_lastCalT > 2.0) {
                g_lastCalT = t3;
                JFPlayerData tmp[kMaxPlayers];
                memset(tmp, 0, sizeof(tmp));
                int nn = [core readPlayersInto:tmp max:kMaxPlayers];
                int nPos = 0;
                for (int k = 0; k < nn; k++) if (tmp[k].valid) nPos++;
                [self step:@"",
                            nn, nPos];
                if (nPos > 0)
                    [self step:@""];
            }
            return;
        }
    }
    // ★ v186：开火自瞄的门控近似 —— 后坐力检测（相机 pitch 突然上抬，且手指没在动）
    //   源码里有一个"开火字节"，我们这套只读通道没有它，就照 esp.mm 的 recoil 检测来做：
    //   pitch 单帧上跳 > 0.30° 记一次开火，0.25 秒内算"正在开火"。
    if (_aimFireMode) {
        if (_prevPitchOK && (rot[0] - _prevPitch) > 0.30f)
            _fireT = CFAbsoluteTimeGetCurrent();
        _prevPitch = rot[0];
        _prevPitchOK = YES;
    } else {
        _prevPitchOK = NO;
    }
    // ★ v227.0：同上 —— 比例尺只从 JFProj.h 出，两条绘制路径不再各写一份算式
    float tanH = jfTanHalfFovH(fov);
    float tanV = jfTanHalfFovV(tanH, W, H);
    _tanH = tanH;
    _tanV = tanV;

    // 视线用：本地 PC + CodeV 远程通道（没有就退化成全可见，不影响画框）
    // ★ v162：默认不碰游戏线程。要颜色就点「视线」自己打开。
    if ((!_losRC || !jfUIAlive(_losRC))) {   // ★ v213：不再看开关，画就判（源码同款）
        RemoteCall *rcv = (RemoteCall *)[core rcCodeV];
        _losRC = (rcv && jfUIAlive(rcv)) ? rcv : nil;
    }
    {
        CFAbsoluteTime tn = CFAbsoluteTimeGetCurrent();
        if (tn - _losPCT > 2.0) {
            _losPCT = tn;
            uint64_t pc = jfWorldLocalPC();
            if (pc) _losPC = pc;
            else {
                // ★ v212：可见性一直不生效的直接原因就在这 —— 没有 PlayerController，
                //   视线函数不敢调。每 10 秒喊一次，让日志能定性。
                static CFAbsoluteTime g_lastNoPC = 0;
                if (tn - g_lastNoPC > 10.0) {
                    g_lastNoPC = tn;
                }
            }
        }
    }

    // ★ v210：读人限到 60Hz（tick 可能 120）。读一次 ~15ms，是整帧最贵的一段，
    //   每两帧读一次，框的跟手几乎看不出差别，但 CPU 和远程调用压力直接减半。
    static JFPlayerData s_psCache[kMaxPlayers];
    static int s_nCache = -1;
    static int s_readFrame = 0;
    BOOL doRead = (s_nCache < 0) || ((++s_readFrame & 1) == 0) || _fps <= 60.5;
    JFPlayerData ps[kMaxPlayers];
    if (doRead) {
        memset(ps, 0, sizeof(ps));
        s_nCache = [core readPlayersInto:ps max:kMaxPlayers];
        if (s_nCache < 0) s_nCache = 0;
        memcpy(s_psCache, ps, sizeof(ps));
    } else {
        memcpy(ps, s_psCache, sizeof(s_psCache));
    }
    int n = s_nCache;

    // ★ v200：读不到人时也要喊（否则就是"相机好了、框还是没有"，日志一片沉默）
    if (n <= 0) {
        static CFAbsoluteTime g_lastZeroT = 0;
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        if (t0 - g_lastZeroT >= 2.0) {
            g_lastZeroT = t0;
            [self step:@""];
            [self step:@"", [core espReadSummary]];
            [self step:@""
                        @"然后点「对账自检」把名单发我"];
        }
    }
    for (int i = 0; i < n; i++) if (ps[i].local && ps[i].pawn) { _localPawn = ps[i].pawn; break; }
    _readMs = (CFAbsoluteTimeGetCurrent() - phase0) * 1000.0;
    int selfTeam = -1;
    for (int i = 0; i < n; i++) if (ps[i].local) { selfTeam = ps[i].team; break; }
    (void)selfTeam;
    _frames++;

    // ═══════════════════════════════════════════════════════════════
    //  ★ v206：位图模式 —— 整帧在这里画完、一次提交，**下面那套逐槽推视图直接跳过**。
    //     这就是"高刷新 + 不注销"的全部秘密：每帧只发 3 条远程消息。
    // ═══════════════════════════════════════════════════════════════
    if (_imgMode) {
        int boxes = [self imgFrame:rc W:W H:H cam:cam rot:rot tanH:tanH tanV:tanV ps:ps n:n];
        _pushMs = _img.upMs + _img.commitMs;        // 和旧版同名字段，方便看日志对比
        _visibleBoxes = boxes;
        _visibleLines = _showLine ? boxes : 0;
        // 自瞄照旧：它只依赖每帧填好的 _slots[i] 字段（visible/scrX/aimY/distM/hp01/pawn）
        {
            RemoteCall *rcCV = (RemoteCall *)[core rcCodeV];
            if (rcCV && !jfUIAlive(rcCV)) rcCV = nil;
            // ★ v228.43：**零注入模式没有 rcCodeV —— 改从 SpringBoard 派发 HID**。
            //
            //   用户："自瞄还是没效果"。jf_run 45 的现场：整局只有
            //   `[3/5] 挂载 CodeV（零注入模式）…`，**没有 `[RC] ✅ CodeV pid=`**
            //   → `rcCodeV` 是 nil → `jfTouchAt(nil, …)` 直接返回 NO → 一次注入都没发生。
            //
            //   `IOHIDEventSystemClientDispatchEvent` 在 **SpringBoard** 里派发是**系统级**的，
            //   前台 app（游戏）一样会收到 —— 这也是成品外挂走的同一条路。
            //   所以这里 rcCV 为空时用 rcSB 兜底（只在起爆后可用）。
            if (!rcCV) {
                RemoteCall *rcSB = (RemoteCall *)[core rcSpringBoard];
                if (rcSB && jfUIAlive(rcSB)) {
                    rcCV = rcSB;
                    static int sSbTouchLog = 0;
                    if (sSbTouchLog++ < 3)
                        [self step:@""];
                }
            }
            if (!rcCV) {
                static int sNoRcLog = 0;
                if (sNoRcLog++ < 3)
                    [self step:@""];
            }
            [self aimStep:rcCV width:W height:H];
        }
        // 2 秒一次的"到底有没有框"判据（和旧版同样的三行，方便对照）
        if (boxes == 0 && n > 0) {
            static CFAbsoluteTime g_lastZero = 0;
            CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
            if (t - g_lastZero >= 2.0) {
                g_lastZero = t;
                for (int i = 0; i < n && i < 3; i++) {
                    JFPlayerData *pp = &ps[i];
                    float hx2 = 0, hy2 = 0, fx2 = 0, fy2 = 0, e1 = 0, e2 = 0;
                    float hw2[3] = { pp->pos[0], pp->pos[1], pp->pos[2] + kCharHalf };
                    float fw2[3] = { pp->pos[0], pp->pos[1], pp->pos[2] - kCharHalf };
                    BOOL b1 = jfW2S(hw2, cam, rot, tanH, tanV, W, H, &hx2, &hy2, &e1);
                    BOOL b2 = jfW2S(fw2, cam, rot, tanH, tanV, W, H, &fx2, &fy2, &e2);
                    [self step:@""
                                @"pos=(%.0f,%.0f,%.0f) 头=%@(%.0f,%.0f) 脚=%@(%.0f,%.0f) 深=%.0f",
                                i, (int)pp->valid, (int)pp->local, pp->hp, pp->hpMax, pp->team,
                                pp->pos[0], pp->pos[1], pp->pos[2],
                                b1 ? @"✅" : @"❌", hx2, hy2, b2 ? @"✅" : @"❌", fx2, fy2,
                                (e1 + e2) * 0.5f];
                }
                [self step:@"", [[JFCore shared] espReadSummary]];
            }
        }
        if (_aim && !_lockPawn) {
            static CFAbsoluteTime g_lastAimWhy = 0;
            CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
            if (t - g_lastAimWhy >= 2.0) {
                g_lastAimWhy = t;
                [self step:@"",
                            n, (double)W, (double)H, _aimFov];
            }
        }
        return;     // 锁由 -tick 的 @finally 统一释放，这里千万别自己 unlock
    }

    // ★ v210：一个有坐标的人都没有 → 把上一帧的框藏掉、直接返回。
    //   以前这里会接着跑完整段逐槽（隐藏/文本/射线全都各发一轮），日志里就是
    //   "框 0 · 消息 1049/秒" —— 明明什么都没画，却每秒往 SpringBoard 灌一千条。
    if (n <= 0) {
        if (_hud.container && !_hudHidden) {
            JF_ESP_LOCK();
            for (int i = 0; i < kMaxSlots; i++) {
                if (_slots[i].box && _slots[i].shown) { jfUISetU64(rc, _slots[i].box, "setHidden:", 1); _slots[i].shown = 0; }
                if (_slots[i].outline && _slots[i].outlineShown) { jfUISetU64(rc, _slots[i].outline, "setHidden:", 1); _slots[i].outlineShown = 0; }
            }
            JF_ESP_UNLOCK();
        }
        return;
    }

    // ── 3. 逐槽（兼容视图模式：v205 及以前的老画法，默认不走）──────
    //  几何：头和脚各投一次 —— 框盖住整个人，不再"从胶囊中心往上画半身"。
    //  样式：细边框 + 框顶血条/护甲条 + 框上名字（11pt 粗体居中）+ 框下距离（10pt）。
    // 第一次拿到玩家时，顺手探一下骨骼数组在哪（只打日志，不动画面）
    // ★ v163：骨骼探测是一次 ~4500 次内核读的全扫（0x100~0x3000，每个偏移 3 读）。
    //   以前直接在本帧里跑 —— 第一帧卡 100~300ms，正好卡在你"刚开 ESP 那几秒"，
    //   看起来就是"开了之后先僵一下"。现在丢到后台队列，不占 tick。
    {
        static int g_boneDispatched = 0;
        if (!g_boneDispatched) {
            for (int i = 0; i < n; i++) {
                if (ps[i].valid && !ps[i].local && ps[i].pawn) {
                    g_boneDispatched = 1;
                    uint64_t pw = ps[i].pawn;
                    __weak typeof(self) weakSelf = self;
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        @autoreleasepool { [weakSelf probeBonesOnce:pw]; }
                    });
                    break;
                }
            }
        }
    }

    JF_ESP_LOCK();
    int createdThisTick = 0;
    int frameBad = 0;
    unsigned long long msgTick0 = g_jfMsgCalls;      // ★ v204：本帧起点（算预算）
    const unsigned long long kMsgsPerTick = 180;     // 每帧最多花这么多远程消息
    unsigned long long msgSlots0 = msgTick0;
    // ★ v162：取消"每帧只推 2 个框、轮着来"的限流。
    //   那是 v160 为了压住 SpringBoard 加的，代价是 10 个框每个只有 1/5 的帧能更新 ——
    //   你看到的"完全跟不上"就是它。现在：
    //     ① setFrame 走异步（waitUntilDone=0），不再阻塞在 SpringBoard 主线程上；
    //     ② 所有可见框每帧都推，只按实测消息率给**总推送频率**设上限（30/24/18/12 Hz）；
    //     ③ 屏幕位移 < 1px 的不推（死区），省下来的预算全给在动的框。
    CFAbsoluteTime rt = CFAbsoluteTimeGetCurrent();
    if (_rateT <= 0) {
        _rateT = rt; _rateCalls = g_jfMsgCalls;
    } else if (rt - _rateT >= 1.0) {
        double rate = (double)(g_jfMsgCalls - _rateCalls) / (rt - _rateT);
        _rateCalls = g_jfMsgCalls;
        _rateT = rt;
        _measuredMsgRate = rate;
        // ★ v163：频率按"框数"算，而不是拍脑袋分四档。
        //   每个框一次推送 = 3 条远程消息（remote_write + setArgument + perform），
        //   所以能给的总量固定（~600 条/秒）时，框越少就能推得越顺：
        //     4 个框 → 50Hz（比屏幕还顺），10 个框 → 20Hz，1 个框 → 60Hz 封顶。
        if (!_pushHzManual) {
            int boxes = _visibleBoxes > 0 ? _visibleBoxes : 1;
            // ★ v184：射线也吃消息 —— 每个框一次推送 ~3 条，每根射线 ~2 条。
            //   以前只按框算，加了射线以后实际消息率会超预算（SpringBoard 主线程被压）。
            int cost = boxes * 3 + _visibleLines * 2;
            if (cost < 3) cost = 3;
            double hz = 360.0 / (double)cost;   // ★ v211：600→360（每次 hijack 都是一次风险）
            if (hz > 40.0) hz = 40.0;
            if (hz < 12.0) hz = 12.0;
            if (fabs(hz - _pushHz) > 0.5) {
                [self step:@"", rate, boxes, hz];
                _pushHz = hz;
            }
        }
    }
    BOOL pushNow = (rt - _lastPushT) >= (1.0 / (_pushHz > 1.0 ? _pushHz : 1.0));
    if (pushNow) _lastPushT = rt;
    _frames++;
    for (int i = 0; i < kMaxSlots; i++) {
        // ★ v204：硬预算 —— 一帧里远程消息超过 kMsgsPerTick 就只更新已经不动的槽，
        //   不再推新的 setFrame。宁可降帧/少更新，也不能把 SpringBoard 主线程灌爆（那才是注销来源）。
        if (g_jfMsgCalls - msgTick0 > kMsgsPerTick) pushNow = NO;
        if (!_slots[i].box) {
            if (createdThisTick >= kMaxBuildPerTick) continue;
            createdThisTick++;
            jfSBHold();
            BOOL ok = [self createSlot:i rc:rc];
            jfSBRelease();
            if (!ok) {
                if (++_slotFails >= 3) {
                    _drawBroken = YES;
                    [self step:@"", _slotFails];
                } else {
                    [self step:@"", i, _slotFails];
                }
                break;
            }
            _slotFails = 0;
        }
        JFSlot *s = &_slots[i];
        s->visible = 0;
        JFPlayerData *p = (i < n) ? &ps[i] : NULL;

        // ★ v186：速度预判（提前量）——先算出这人的速度，投影时把提前量加上去
        {
            CFAbsoluteTime tnow = CFAbsoluteTimeGetCurrent();
            if (s->lastWT > 0) {
                double dt = tnow - s->lastWT;
                if (dt > 0.004 && dt < 0.5) {
                    for (int a = 0; a < 3; a++) {
                        float nv = (p ? (p->pos[a] - s->lastW[a]) : 0.0f) / (float)dt;
                        s->vel[a] = s->vel[a] * 0.7f + nv * 0.3f;
                    }
                }
            }
            if (p) for (int a = 0; a < 3; a++) s->lastW[a] = p->pos[a];
            s->lastWT = tnow;
        }
        float leadT = _aimLeadMs / 1000.0f;
        float leadX = (leadT > 0) ? s->vel[0] * leadT : 0.f;
        float leadY = (leadT > 0) ? s->vel[1] * leadT : 0.f;
        float leadZ = (leadT > 0) ? s->vel[2] * leadT : 0.f;

        BOOL show = NO;
        BOOL projOK = NO;
        float hx = 0, hy = 0, fx = 0, fy = 0, depth = 0;
        BOOL dead = (p && p->hpMax > 1.0f && p->hp <= 0.5f);
        float wdist = 0;   // v184：世界距离（米）—— 投影失败时预警也要能算
        if (p) {
            float ddx = p->pos[0] - cam[0], ddy = p->pos[1] - cam[1], ddz = p->pos[2] - cam[2];
            wdist = sqrtf(ddx * ddx + ddy * ddy + ddz * ddz) / 100.0f;
        }
        if (_enabled && p && p->valid && !p->local && !dead) {
            float hw[3] = { p->pos[0] + leadX, p->pos[1] + leadY, p->pos[2] + leadZ + kCharHalf };
            float fw[3] = { p->pos[0] + leadX, p->pos[1] + leadY, p->pos[2] + leadZ - kCharHalf };
            float d1 = 0, d2 = 0;
            if (jfW2S(hw, cam, rot, tanH, tanV, W, H, &hx, &hy, &d1) &&
                jfW2S(fw, cam, rot, tanH, tanV, W, H, &fx, &fy, &d2)) {
                projOK = YES;
                depth = (d1 + d2) * 0.5f;
                _lastHX[i] = hx; _lastHY[i] = hy;
                _lastFX[i] = fx; _lastFY[i] = fy;
                _lastLife[i] = 12;
                if (depth / 100.0f <= _maxDist
                    && fx > -24 && fx < W + 24 && fy > -24 && fy < H + 24) {
                    show = YES;
                }
            } else if (_lastLife[i] > 0) {
                // ★ v212：这一帧投不出来（贴边/相机抖/刚转过去）→ 用上一次的位置，
                //   最多 12 帧。源码 esp.mm 就是 `else if (e.lastSok) s = e.lastS;`，
                //   以前我直接 continue —— 人就"若隐若现"地闪。
                hx = _lastHX[i]; hy = _lastHY[i];
                fx = _lastFX[i]; fy = _lastFY[i];
                depth = wdist * 100.0f;
                _lastLife[i]--;
                if (fx > -24 && fx < W + 24 && fy > -24 && fy < H + 24) show = YES;
            }
        }

        if (!show) {
            if (s->outlineShown) {
                if (s->outline) jfUISetU64(rc, s->outline, "setHidden:", 1);
                if (s->outlineSh) jfUISetU64(rc, s->outlineSh, "setHidden:", 1);
                s->outlineShown = 0;
            }
            if (s->shown) { jfUISetU64(rc, s->box, "setHidden:", 1); s->shown = 0; }
            if (s->lineShown) { jfUISetU64(rc, s->line, "setHidden:", 1); s->lineShown = 0; }
            // ── v184：屏幕外预警（直装版 gDrawWarn 同款语义）────────
            //   只画"看不见的人"：投影失败 / 出屏 / 超远，都往屏幕边上甩一个三角 + 距离。
            if (_showWarn && p && p->valid && !p->local && !dead && wdist > 0.5f && wdist <= _maxDist) {
                [self warnSlot:s rc:rc p:p cam:cam yawDeg:rot[1] W:W H:H vis:s->lastVis];
            } else {
                if (s->warnShown) { jfUISetU64(rc, s->warn, "setHidden:", 1); s->warnShown = 0; }
                if (s->warnLabShown) { jfUISetU64(rc, s->warnLab, "setHidden:", 1); s->warnLabShown = 0; }
            }
            continue;
        }

        // 这一帧人回到屏幕里了：预警收掉
        if (s->warnShown) { jfUISetU64(rc, s->warn, "setHidden:", 1); s->warnShown = 0; }
        if (s->warnLabShown) { jfUISetU64(rc, s->warnLab, "setHidden:", 1); s->warnLabShown = 0; }
        (void)projOK;

        // ═══════════════════════════════════════════════════════════
        //  v185：三套绘制样式（照直装版 esp.mm 的 HealthStyle 三分支）
        //    样式1(0)  方框下沿的六边形箭头血条（左右箭尖 + 血量填充）
        //    样式2(1)  190×29 卡片（队伍色块 / 序号 / 名字 / 下 7px 血条 / 上沿距离）
        //    样式3(2)  头骨上方半径 25 的绿色血环（弧长 = 血量）
        //  名字/距离：样式2 是卡片子视图（零额外消息）；样式1/3 用绝对坐标 nameA/distA。
        // ═══════════════════════════════════════════════════════════
        BOOL firstShow = !s->shown;
        // ★ v210：卡片（那一块带序号/名字/血条的 190×29）只在「血量」开着时画。
        //   源码 esp.mm 就是 `if (!gDrawHealth) { 只画距离/名字; return; }`。
        //   以前我把 _showBox 也算进来 → 只开方框时每个框头上都多一个"01"小卡片，
        //   而有的槽建失败就没卡片 —— 于是"有的有标签有的没有"。这就是自己加戏。
        BOOL wantCard = _showHp;
        float hpFrac0 = (p->hpMax > 1.0f) ? (p->hp / p->hpMax) : 0;
        if (hpFrac0 < 0) hpFrac0 = 0;
        if (hpFrac0 > 1) hpFrac0 = 1;

        // 头→脚 的"方框"（样式1 的箭头挂在它下沿；高度夹一下，别被蹲姿/透视拉爆）
        float bh = fy - hy;
        if (bh < 6.f) bh = 6.f;
        // ★ v261：**幽灵框/突脸大框** —— 骨点错误/观战 pawn 会算出接近整屏的框。
        //   以前 clamp 到 0.9H 还是画一个巨大的框；现在直接跳过（正常近身敌人不会 >85% 屏高）。
        if (bh > (float)H * 0.85f) continue;
        float bw = bh * 0.45f;
        CGFloat bx0 = hx - bw * 0.5f;

        // ★ v205：**身体方框**（独立视图，任何样式都画；对着 esp.mm drawBox：3px 黑底 + 1.2px 彩线）
        if (_showBox && s->outline) {
            CGRect bRect = CGRectMake(roundf(bx0), roundf(hy), roundf(bw),
                                      roundf(fy - hy > 4.f ? (fy - hy) : 4.f));
            if (firstShow || pushNow) {
                if (!jfUIFramePost(rc, &s->outlineFrame, bRect))
                    jfUIFrameSet(rc, &s->outlineFrame, bRect);
                if (s->outlineSh) {
                    CGRect sr = CGRectInset(bRect, -2, -2);
                    if (!jfUIFramePost(rc, &s->outlineShFrame, sr))
                        jfUIFrameSet(rc, &s->outlineShFrame, sr);
                }
            }
            if (!s->outlineShown) {
                if (s->outlineSh) jfUISetU64(rc, s->outlineSh, "setHidden:", 0);
                jfUISetU64(rc, s->outline, "setHidden:", 0);
                s->outlineShown = 1;
            }
        } else if (s->outlineShown) {
            if (s->outline) jfUISetU64(rc, s->outline, "setHidden:", 1);
            if (s->outlineSh) jfUISetU64(rc, s->outlineSh, "setHidden:", 1);
            s->outlineShown = 0;
        }

        if (!wantCard) {
            if (s->styleShown != -1) [self hideStyleViews:s rc:rc];
        } else if (_style == 0) {
            // ── 样式1：六边形箭头血条（**逐行照 esp.mm 0x154074~0x154460 重写**）──
            //   直装是 CoreGraphics 直接画 6 点多边形（描边 + 填充两块），我们画布有
            //   jfHostPoly（同样 6 点、同样 stroke/fill），所以这次不再用 UIView 条 + 箭尖
            //   （那两个箭尖是"字体箭头"，长度跟 barH 不成比例，画出来跟直装差很远）。
            // ★ v66：**绘制大小（_drawScale）也要作用到样式1** —— 以前这条是固定尺寸，
            //   滑条只在 UILabel 那套卡片上生效，所以样式1/3 怎么拉都不变。
            CGFloat sc1 = (_drawScale > 0.05f) ? _drawScale : 1.0f;
            CGFloat barW = fmaxf(bw * 1.30f * sc1, 40.f * sc1);
            CGFloat barH = fmaxf(barW * 0.16f, 6.f * sc1);
            CGFloat cxA  = bx0 + bw * 0.5f;
            // ★ v59：**箭头血条画在头顶上方**（用户："人家是绘制在头上的"）。
            //   以前挂在方框下沿之外（脚边），跟直装验收截图对不上。
            // ★ v62：**再抬高一点**：条底离头顶 24px，名字/距离都排在条上方，
            //   这样名字不会压在方框上沿/头上（用户："名字跟绘制压在一起了"）。
            // ★ v230.18：**照阿波罗 esp.mm 0x154074~0x154460** —— 箭头血条挂在
            //   **方框下沿之外**（cyA = boxY+boxH+barH/2+SZ(5)），不是头顶上方。
            //   参考里头顶上方是"距离"那一行，血条在脚下，两者互不遮挡。
            CGFloat cyA  = fy + barH * 0.5f + 5.f * ((_drawScale > 0.05f) ? _drawScale : 1.0f);
            CGFloat ax   = cxA - barW * 0.5f;
            CGFloat tip  = barH * 0.5f;                     // 两端箭尖伸出长度
            CGFloat wf   = barW * hpFrac0;
            uint32_t col = 0x640000FFu;                     // 直装默认（敌）= 0x640000FF
            if (g_greenArrow) col = 0x64008000u;            // 直装 gArrowGreen

            // 先把旧的 UIView 血条/箭尖收掉（老版本遗留，样式1 不再用它们）
            if (s->bar)  jfUISetU64(rc, s->bar,  "setHidden:", 1);
            if (s->fill) jfUISetU64(rc, s->fill, "setHidden:", 1);
            if (s->tipL) jfUISetU64(rc, s->tipL, "setHidden:", 1);
            if (s->tipR) jfUISetU64(rc, s->tipR, "setHidden:", 1);
            s->styleShown = 0;
            if (s->box && s->shown) { jfUISetU64(rc, s->box, "setHidden:", 1); s->shown = 0; }
            if (s->ring) jfUISetU64(rc, s->ring, "setHidden:", 1);

            // 外框（整条）：6 点
            CGPoint o6[6] = {
                { ax,              cyA - barH * 0.5f },
                { ax + barW,       cyA - barH * 0.5f },
                { ax + barW + tip, cyA                },
                { ax + barW,       cyA + barH * 0.5f },
                { ax,              cyA + barH * 0.5f },
                { ax - tip,        cyA                }
            };
            jfHostPoly(o6, 6, col, NO, 2.0f);
            // ★ v63：**橙（护甲）贴最右端，红（血量）紧贴在它左边**（用户要求）
            //   两条各自用自己的分母：护甲满 50 = barW×0.5，血量满 100 = barW。
            //   以右端为锚：先算橙宽 → 红从 (右端-橙宽) 往左长。
            float arF = jfArmorFrac(p);
            CGFloat wOr = 0;
            if (_showArmor && arF > 0.01f) {
                wOr = barW * 0.5f * arF;          // 护甲最多半条
                CGFloat orX1 = ax + barW;         // 橙的右边界 = 条最右端
                CGFloat orX0 = orX1 - wOr;
                if (orX0 < ax) orX0 = ax;
                CGPoint a6[6];
                jfBarSeg(a6, ax, barW, barH, cyA, tip, orX0, orX1);
                jfHostPoly(a6, 6, 0xFFFF8C00u, YES, 0);
            }
            CGFloat wRed = barW * hpFrac0;
            if (wRed < 0) wRed = 0;
            if (wRed > barW) wRed = barW;
            CGFloat redX1 = ax + barW - wOr;      // 红右边界 = 橙左边界
            CGFloat redX0 = redX1 - wRed;
            if (redX0 < ax) redX0 = ax;
            if (redX1 - redX0 > 0.5f) {
                CGPoint r6[6];
                jfBarSeg(r6, ax, barW, barH, cyA, tip, redX0, redX1);
                jfHostPoly(r6, 6, col, YES, 0);
            }
            // 距离在上（18pt 居中）、名字在下（19pt 居中）
            if (_showDist) {
                char db[16]; snprintf(db, sizeof(db), "%dM", (int)(wdist + 0.5f));
                CGFloat tw = jfHostTextWidth(db, 12.f * sc1);
                // 距离最上：名字之上 15px
                jfHostText(db, cxA - tw * 0.5f, cyA - barH * 0.5f - 33.f * sc1, 12.f * sc1, 0xFFFFFFFFu, 0x96000000u, NO);
            }
            if (_showName && p->name[0]) {
                CGFloat nw3 = jfHostTextWidth(p->name, 12.f * sc1);
                // 名字在条上方 4px（不再放到条下面压人）
                jfHostText(p->name, cxA - nw3 * 0.5f, cyA - barH * 0.5f - 16.f * sc1, 12.f * sc1, 0xFFFFFFFFu, 0x96000000u, NO);
            }
            // 样式1 自己的名字/距离不再走 UILabel 通道
            if (s->nameA && s->nameAShown) { jfUISetU64(rc, s->nameA, "setHidden:", 1); s->nameAShown = 0; }
            if (s->distA && s->distAShown) { jfUISetU64(rc, s->distA, "setHidden:", 1); s->distAShown = 0; }
        } else if (_style == 2) {
            // ── 样式3：血环（**逐行照 esp.mm 0x154E70~0x154FA0 重写**）──
            //   直装：cx = 头骨 x，cy = 头骨 y - 70，R = 25，线宽 5，butt 端点，
            //         弧长 = 血量；距离 16pt 在环上方 -R-22，名字 16pt 在环下方 +R+4。
            //   我们画布没有 arc，所以环仍用 CAShapeLayer（弧线本来就该这么画），
            //   但文字改成画布文字（跟直装一样是"字压在画面上"，不是 UILabel 贴着人）。
            CGFloat sc3 = (_drawScale > 0.05f) ? _drawScale : 1.0f;   // ★ v66：样式3 也跟随绘制大小
            CGFloat cx = hx;
            CGFloat cy = hy - 70.f * sc3;
            CGFloat R  = 25.f * sc3;
            CGRect ringR = CGRectMake(roundf(cx - R), roundf(cy - R), R * 2.f, R * 2.f);

            if (firstShow || pushNow) {
                if (!jfUIFramePost(rc, &s->ringFrame, ringR)) jfUIFrameSet(rc, &s->ringFrame, ringR);
            }
            if (s->styleShown != 2) {
                if (s->ring) jfUISetU64(rc, s->ring, "setHidden:", 0);
                s->styleShown = 2;
            }
            if (s->box && s->shown) { jfUISetU64(rc, s->box, "setHidden:", 1); s->shown = 0; }
            if (s->bar) { jfUISetU64(rc, s->bar, "setHidden:", 1);
                          if (s->fill) jfUISetU64(rc, s->fill, "setHidden:", 1);
                          if (s->tipL) jfUISetU64(rc, s->tipL, "setHidden:", 1);
                          if (s->tipR) jfUISetU64(rc, s->tipR, "setHidden:", 1); }
            // 弧长 = 血量（只在变化时重建 CGPath）
            if (s->ringLayer && fabsf(hpFrac0 - s->lastRingHp) >= 0.02f) {
                s->lastRingHp = hpFrac0;
                [self buildRingPath:s rc:rc radius:R hp:hpFrac0];
            }
            // 文字：距离在上、名字在下（直装同一套坐标）
            if (_showDist) {
                char db[16]; snprintf(db, sizeof(db), "%dM", (int)(wdist + 0.5f));
                CGFloat tw = jfHostTextWidth(db, 12.f * sc3);
                jfHostText(db, cx - tw * 0.5f, cy - R - 18.f * sc3, 12.f * sc3, 0xFFFFFFFFu, 0x96000000u, NO);
            }
            // ★ v60：**护甲内嵌在血环里**（用户要求）：同心的橙色小弧，半径 R-7、线宽 3
            if (_showArmor && jfArmorFrac(p) > 0.01f) {
                float shF = jfArmorFrac(p);      // ★ v61：护甲 50 制，单独算
                if (fabsf(shF - s->lastRingArmor) >= 0.02f) {
                    s->lastRingArmor = shF;
                    [self buildArcInto:s->arLayer slot:s rc:rc radius:R - 7.f frac:shF];
                }
            } else if (s->arLayer && s->lastRingArmor != 0.f) {
                s->lastRingArmor = 0.f;
                [self buildArcInto:s->arLayer slot:s rc:rc radius:R - 7.f frac:0.f];
            }
            if (_showName && p->name[0]) {
                // ★ v230.38：**名字不再挂在环下方**（那里正好是头顶/方框上沿 → 压骨骼和框）。
                //   现在放到**方框底边之下**，跟骨骼、方框都不重叠。
                CGFloat fszN = 13.f * sc3;
                if (fszN < 9.f) fszN = 9.f;
                CGFloat nw3 = jfHostTextWidth(p->name, fszN);
                jfHostText(p->name, cx - nw3 * 0.5f, fy + 4.f * sc3, fszN, 0xFFFFFFFFu, 0x96000000u, NO);
            }
            if (s->nameA && s->nameAShown) { jfUISetU64(rc, s->nameA, "setHidden:", 1); s->nameAShown = 0; }
            if (s->distA && s->distAShown) { jfUISetU64(rc, s->distA, "setHidden:", 1); s->distAShown = 0; }
        } else {
            // ── 样式2：190×29 卡片（esp.mm 0x154470~0x154D20）────────
            //   y0 = 头骨 y - 38；上沿距离另外画在卡片上方 21px。
            CGRect fr = CGRectMake(roundf(hx - 95.f), roundf(hy - 38.f), 190.f, 29.f);
            if (s->styleShown != 1) {
                if (s->box) jfUISetU64(rc, s->box, "setHidden:", 0);
                if (s->bar) {
                    jfUISetU64(rc, s->bar, "setHidden:", 1);
                    if (s->fill) jfUISetU64(rc, s->fill, "setHidden:", 1);
                    if (s->tipL) jfUISetU64(rc, s->tipL, "setHidden:", 1);
                    if (s->tipR) jfUISetU64(rc, s->tipR, "setHidden:", 1);
                }
                if (s->ring) jfUISetU64(rc, s->ring, "setHidden:", 1);
                if (s->nameA) jfUISetU64(rc, s->nameA, "setHidden:", 1);
                if (s->distA) jfUISetU64(rc, s->distA, "setHidden:", 1);
                s->styleShown = 1;
                s->shown = 1;
                firstShow = YES;
            }
            float mv = fabsf(fr.origin.x - s->lastFrame.origin.x)
                     + fabsf(fr.origin.y - s->lastFrame.origin.y);
            BOOL needPush = firstShow || (pushNow && mv >= 1.5f);   // ★ v211：死区 1→1.5px
            if (!needPush) _pushSkip++;
            if (needPush) {
                BOOL ok = NO;
                if (firstShow) ok = jfUIFrameSet(rc, &s->boxFrame, fr);
                else if (pushNow) ok = jfUIFramePost(rc, &s->boxFrame, fr);
                if (!ok) {
                    if (!s->boxFrame.inv) jfUIFrameInit(rc, &s->boxFrame, s->box, "setFrame:");
                    ok = jfUIFrameSet(rc, &s->boxFrame, fr);
                }
                if (!ok) frameBad = 1;
                else { s->lastFrame = fr; _pushes++; }
            }
            // 卡片文字（相对卡片，位置建的时候定死，只换文本）
            [self cardTextUpdate:s rc:rc p:p hp:hpFrac0 idx:i + 1 distM:(int)(wdist + 0.5f)];
        }

        s->scrX = hx;
        s->scrY = (_aimPart == 1) ? hy + 6.f
                : (_aimPart == 2) ? fy - 6.f
                : (hy + fy) * 0.5f;
        s->visible = 1;
        s->distM = wdist;
        s->hp01 = (p->hpMax > 1.0f) ? (p->hp / p->hpMax) : 1.0f;
        // 头 / 胸 / 腹：头用头顶投影，胸腹按身高比例插值（源码是用骨骼，我们跨进程没骨骼就给比例）
        s->pawn = p->pawn;
        s->aimY[0] = hy;
        s->aimY[1] = hy + (fy - hy) * 0.30f;
        s->aimY[2] = hy + (fy - hy) * 0.45f;

        // ── v184：射线（直装版 0x153d28：屏幕顶中点 → 敌人头部）──────
        //   只推 affineTransform，几何全部编码在矩阵里：
        //     每帧 2 条远程消息（和推一个框同价），不走 NSValue、不建池、不泄漏。
        if (_showLine && s->line) {
            CGFloat lx0 = (CGFloat)W * 0.5f, ly0 = 0.f;
            CGFloat ldx = hx - lx0, ldy = hy - ly0;
            CGFloat llen = sqrt(ldx * ldx + ldy * ldy);
            CGFloat lang = atan2(ldy, ldx);
            // CGFloat 是 double，这里必须用 fabs（写成 fabsf 会被截成 float 再比）
            BOOL lineMove = (fabs(llen - s->lineLastL) >= 1.0)
                         || (fabs(lang - s->lineLastA) >= 0.004);
            if (firstShow || (pushNow && lineMove)) {
                if (jfUIAffinePost(rc, &s->lineInv, jfLineMatrix(lx0, ly0, hx, hy))) {
                    s->lineLastL = llen;
                    s->lineLastA = lang;
                } else if (!s->lineInv.inv) {
                    uint64_t ly = jfUIGetObj(rc, s->line, "layer");
                    if (ly) jfUIAffineInit(rc, &s->lineInv, ly, "setAffineTransform:");
                }
            }
            if (!s->lineShown) { jfUISetU64(rc, s->line, "setHidden:", 0); s->lineShown = 1; }
        } else if (s->lineShown) {
            jfUISetU64(rc, s->line, "setHidden:", 1);
            s->lineShown = 0;
        }

        // ── 可见性（绿=看得见 / 红=看不见）──────────────────────
        {
            CFAbsoluteTime tNow = CFAbsoluteTimeGetCurrent();
            int vis = 1;
            if (0) {   // ★ v66：可见性判断已删除，这条永远不进
                JFLoS *L = &g_los[i];
                if (!L->known || tNow - L->t > _losHz) {
                    L->t = tNow;
                    L->known = 1;
                    L->v = [self losCheck:_losRC pc:_losPC pawn:p->pawn] ? 1 : 0;
                }
                vis = L->v;
            }
            if (vis != s->lastVis) {
                s->lastVis = vis;
                uint64_t cg = vis ? g_col.cgGreen : g_col.cgRed;
                if (cg && s->layer) jfUISetObj(rc, s->layer, "setBorderColor:", cg);
                // v184：射线同色（绿=看得见 / 红=隔着墙）
                if (s->line) {
                    uint64_t lc = vis ? g_col.green : g_col.red;
                    if (lc) jfUISetU64(rc, s->line, "setBackgroundColor:", lc);
                }
            }
        }

        // ── v184：护甲条（卡片正上方 190×2）──
        if (s->ar && _showArmor) {
            float shFrac = (p->shieldMax > 1.0f) ? (p->shield / p->shieldMax) : 0;
            if (shFrac < 0) shFrac = 0;
            if (shFrac > 1) shFrac = 1;
            if (fabsf(shFrac - s->lastSh) >= 0.02f) {
                s->lastSh = shFrac;
                jfUISetRect(rc, s->ar, "setFrame:", CGRectMake(0, -4, 190.f * shFrac, 2.f));
            }
        }

        // ── 队伍色块（左 50 宽）──
        if (s->teamBar && s->lastTeam != p->team) {
            s->lastTeam = p->team;
            uint64_t col = [self teamColor:p->team];
            if (col) jfUISetU64(rc, s->teamBar, "setBackgroundColor:", col);
        }

        // ── 序号（"%02d"，左侧 50 宽块居中）──
        if (s->idxLab && s->lastIdx != i + 1) {
            s->lastIdx = i + 1;
            char b[8];
            snprintf(b, sizeof(b), "%02d", i + 1);
            uint64_t tx = jfUIString(rc, b);
            if (tx) jfUISetU64(rc, s->idxLab, "setText:", tx);
        }

        // ── 骨骼点（v181）────────────────────────────────────
        //   直装版 esp.mm：mesh = *(pawn+0x2C0)，arr = *(mesh+0x1B0)，19 根 stride 0x30，
        //   每根前 12 字节直接就是世界坐标。这里画成点阵（跨进程 UIView 画不了斜线）。
        if (_showBone && s->boneDots[0] && ((_frames & 7) == 0)) {
            // ★ v228.6：**走统一的 jfWorldReadBones**（comp=pawn+0x328 → arr=comp+0x588+16*LOD / 0x830）。
            //   老代码硬编码 `*(pawn+0x2C0) + 0x1B0`，那是别的 TArray：
            //   看得见时有值（骨骼正常），被墙挡住时不更新/被压缩 → **骨骼缩成一团**。
            //   这正好解释用户"就是隔墙才会这样，看得见的骨骼不会缩"。
            float bones[19][3];
            char bk2[160] = {0};
            int got = jfWorldReadBonesChecked(p->pawn, bones, bk2, sizeof(bk2));   // ★ v228.10：退化不画
            if (got > 0) {
                int drawn = 0;
                for (int k = 0; k < 19; k++) {
                    if (!s->boneDots[k]) continue;
                    float w[3] = { bones[k][0], bones[k][1], bones[k][2] };
                    if (!isfinite(w[0]) || !isfinite(w[1]) || !isfinite(w[2])) continue;
                    if (fabsf(w[0]) > 2.0e5f || fabsf(w[1]) > 2.0e5f || fabsf(w[2]) > 2.0e4f) continue;
                    float sx = 0, sy = 0, dd = 0;
                    if (!jfW2S(w, cam, rot, tanH, tanV, W, H, &sx, &sy, &dd)) continue;
                    if (sx < -(float)W * 4.f || sx > (float)W * 5.f) continue;
                    if (sy < -(float)H * 4.f || sy > (float)H * 5.f) continue;
                    if (dd < 5.f) continue;
                    CGRect df = CGRectMake(sx - 1.5f, sy - 1.5f, 3, 3);
                    if (!jfUIFramePost(rc, &s->dotFrame[k], df))
                        jfUISetRect(rc, s->boneDots[k], "setFrame:", df);
                    drawn++;
                }
                if (drawn == 0) {
                    static int g_boneWarn = 0;
                    if (g_boneWarn++ < 2)
                        [self step:@"", got];
                }
            } else {
                static int g_boneMiss = 0;
                if (g_boneMiss++ < 3)
                    [self step:@"", p->pawn];
            }
        }

        // ── 距离（卡片下方居中）──
        if (s->dist) {
            int m = (int)(depth / 100.0f + 0.5f);
            if (m != s->lastDistM) {
                s->lastDistM = m;
                char buf[16];
                snprintf(buf, sizeof(buf), "%dm", m);
                uint64_t tx = jfUIString(rc, buf);
                if (tx) jfUISetU64(rc, s->dist, "setText:", tx);
            }
        }
    }

    // ★ v197：叠加层按需建（开关是后来才打开的话，这里补建；默认全关一个都不造）
    [self ensureOverlayViews:rc];

    // ── v184：瞄准线（准心 → 锁定目标）──────────────────────────
    if (_aimLine) {
        if (_showAimLine && _aimHasTgt && pushNow) {
            CGFloat cx = (CGFloat)W * 0.5f, cy = (CGFloat)H * 0.5f;
            if (jfUIAffinePost(rc, &_aimLineInv, jfLineMatrix(cx, cy, _aimTX, _aimTY))) {
                if (!_aimLineShown) { jfUISetU64(rc, _aimLine, "setHidden:", 0); _aimLineShown = 1; }
            }
        } else if (_aimLineShown) {
            jfUISetU64(rc, _aimLine, "setHidden:", 1);
            _aimLineShown = 0;
        }
    }

    // ── v186：FOV 圈（v200：已经挪到"建好 HUD 就画"，见上面 ensureOverlayViews 后面）──
    // ── v186：触摸点（v200：已挪到建完 HUD 就画）──

    {
        int vb = 0, vl = 0;
        for (int k = 0; k < kMaxSlots; k++) {
            if (_slots[k].shown) vb++;
            if (_slots[k].lineShown) vl++;
        }
        _visibleBoxes = vb;
        _visibleLines = vl;
    }
    _rr = 0;                       // v162：轮转游标退休，留着只为兼容旧日志字段
    JF_ESP_UNLOCK();
    _pushMs = (CFAbsoluteTimeGetCurrent() - rt) * 1000.0;

    // ── 触摸自瞄 / 瞄准线 ────────────────────────────────────────
    // ★ v184：自瞄关着也跑一遍 —— 只为了算"现在锁的是谁"，瞄准线要画。
    //   触摸注入在 aimStep 内部按 _aim 收口，不放触摸。
    {
        RemoteCall *rcCV = (RemoteCall *)[core rcCodeV];
        if (rcCV && !jfUIAlive(rcCV)) rcCV = nil;
        [self aimStep:rcCV width:W height:H];
    }

    // ★ 保命阀：两条路都写不进去，说明 RemoteCall 已经在崩边缘。
    if (frameBad) {
        if (++_badTicks >= 5) {
            _drawBroken = YES;
            [self step:@"", _badTicks];
            [self step:@""];
        }
    } else {
        _badTicks = 0;
    }

    // ── 统计（v162：2 秒一行，专门用来定位"跟不上"到底卡在哪一段）──────
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_statT <= 0) { _statT = now; _statMsgs = g_jfMsgCalls; _frames = 0; _pushes = 0; _camFail = 0; }
    else if (now - _statT >= 2.0) {
        unsigned long long d = g_jfMsgCalls - _statMsgs;
        int boxes = 0;
        for (int k = 0; k < kMaxSlots; k++) if (_slots[k].shown) boxes++;
        [self step:@"",
              (double)_frames / (now - _statT),
              (_readMs + _pushMs), _readMs, _pushMs,
              (double)d / (now - _statT), boxes, _pushes, _pushSkip, _camFail];
        // ★ v204：每帧消息预算（超过就只保底更新）。这里把"预算"打出来，下一版好调。
        [self step:@"",
              (double)kMsgsPerTick,
              (double)d / MAX((double)_frames, 1.0), (double)d / (now - _statT)];
        // ★ v171：一直 0 个框时，把"为什么"打出来（world / obj / Num），
        //   否则只看到「框 0」根本分不清是没找到世界、数组读不到、还是本来就没敌人。
        // ★ v200：有玩家却还是 0 框 → 把前 3 个的坐标/投影一起打出来（分清"数据错"和"投影错"）
        if (boxes == 0 && n > 0) {
            for (int i = 0; i < n && i < 3; i++) {
                JFPlayerData *pp = &ps[i];
                float hx = 0, hy = 0, fx = 0, fy = 0, d1 = 0, d2 = 0;
                float hw[3] = { pp->pos[0], pp->pos[1], pp->pos[2] + kCharHalf };
                float fw[3] = { pp->pos[0], pp->pos[1], pp->pos[2] - kCharHalf };
                BOOL b1 = jfW2S(hw, cam, rot, _tanH, _tanV, W, H, &hx, &hy, &d1);
                BOOL b2 = jfW2S(fw, cam, rot, _tanH, _tanV, W, H, &fx, &fy, &d2);
                [self step:@""
                            @"pos=(%.0f,%.0f,%.0f) 头=%@(%.0f,%.0f) 脚=%@(%.0f,%.0f) 深=%.0f",
                            i, (int)pp->valid, (int)pp->local, pp->hp, pp->hpMax, pp->team,
                            pp->pos[0], pp->pos[1], pp->pos[2],
                            b1 ? @"✅" : @"❌", hx, hy, b2 ? @"✅" : @"❌", fx, fy, (d1 + d2) * 0.5f];
            }
        }
        if (_aim && !_lockPawn)
            [self step:@"",
                        n, (double)W, (double)H, _aimFov];
        if (boxes == 0) {
            [self step:@"", [[JFCore shared] espReadSummary]];
            if (++_zeroBoxStats >= 3) {
                _zeroBoxStats = 0;
                [self step:@""];
            }
        } else {
            _zeroBoxStats = 0;
        }
        _statT = now; _statMsgs = g_jfMsgCalls;
        _frames = 0; _pushes = 0; _pushSkip = 0; _camFail = 0;
    }
}

#pragma mark - 触摸自瞄

// 闭环：每帧把"目标屏幕位置"和"准星（屏幕中心）"的差值吃掉一部分，
// 拖手指 → 游戏转视角 → 下一帧差值变小 → 几帧就贴上。
// 不需要标定灵敏度：增益错了也只是多几帧，不会跑偏。
#pragma mark - v187：开火 / 开镜判定（照 esp.mm 的实证偏移）

// 开火：A Pawn+0x1540 (EWeaponState) == 4 是主判据（反射表实证）；
//       B weapon+0x2C0 bIsFiring == 1 作补充；
//       D 后坐力兜底（相机 pitch 上跳，tick 里维护 _fireT）。
//       任意来源为真 → 锁 120ms（半自动一枪一个脉冲，不锁的话自瞄只抽一下）。
// ═══════════════════════════════════════════════════════════════════
//  ★ v213.42：开火 / 开镜 —— 用**游戏自己的反射属性偏移**（静态挖出来的真值）
//
//  来源：CodeV 主程序 __DATA 里的属性记录表（步长 0x30，marker=0x45 在 +0x1C，
//        ★结构体偏移在 +0x28）。用"名字串指针 + marker"定位记录，直接读出 offset：
//
//    bIsFiring        武器类(邻居 OwnerWeapon@0x2B8 / WeaponAvatarComp@0x318)  → 0x330
//    bIsFiring        另一类                                                   → 0x01C
//    bScope           类A(ManagerProfile/GameCheckers)                         → 0x00C
//    bScope           类B(ShootWeaponSetting)                                  → 0x018
//    bScope           类C                                                      → 0x790
//    bScopeOn         射击参数类(ShootYaw@0x20/ShootRecoilAnglePitch@0x30)      → 0x068
//    bScopeWeapon     武器配置类(SpawnedInstanceID@0x120/ClassifyID@0x144)      → 0x148
//    bRecentlyRendered 渲染组件类                                              → 0x770  ← 可见性用它
//    bHiddenInGame    AActor 0x98 / 组件 0x250
//
//  这版不再靠"后坐力猜"当主证据 —— 后坐力降级成 fallback。
// ═══════════════════════════════════════════════════════════════════

// ★ v213.45：本进程物理占用（MB）—— 起爆会钉一大块 wired 页，得能看见它有多大
static double jfFootprintMB(void) {
    struct task_vm_info info;
    mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &cnt) != KERN_SUCCESS) return 0;
    return (double)info.phys_footprint / (1024.0 * 1024.0);
}

// ★ v213.43：WeaponID → 名字表下标
//   日志实测 WeaponID：10101 / 10404 / 10602 / 10403…
//   规律：10000 + 类别*100 + 皮肤序号 → 下标 = (id/100) % 100
//   （老代码直接拿 id 当 0..18 的下标用，所以「手持武器名」从来不出字）
static int jfWeaponNameIdx(int wid) {
    // ★ v254：1.26 实测 ID 表；以前 (wid/100)%100 会把 10404 算成 4（鬼魅），全错位
    switch (wid) {
        case 10101: return 0;   case 10102: return 1;   case 10103: return 2;
        case 10104: return 3;   case 10105: return 4;   case 10109: return 5;
        case 10201: return 6;   case 10202: return 7;   case 10301: return 8;
        case 10302: return 9;   case 10401: return 10;  case 10402: return 11;
        case 10403: return 12;  case 10404: return 13;  case 10501: return 14;
        case 10502: return 15;  case 10504: return 16;  case 10601: return 17;
        case 10602: return 18;  case 10901: return 19;
        case 10405: return 20;   // ★ 悍狼（新枪，用户实测）
        default: return -1;
    }
}

// 读一个 bool 属性字节（记录偏移全是字节偏移）
static int jfBoolAt(uint64_t obj, uint32_t off) {
    uint8_t b = 0;
    if (!obj || !off) return -1;
    if (!jfMemRead(obj + off, &b, 1)) return -1;
    return b ? 1 : 0;
}

// 本地武器对象：Pawn+0x1528（VERIFIED CachedCurWeapon），备胎 Pawn+0x2B8
static uint64_t jfLocalWeapon(uint64_t pawn) {
    if (!pawn) return 0;
    // 候选 1：Pawn+0x1528（VERIFIED CachedCurWeapon），必须 WeaponID 落在 10000..19999
    for (int i = 0; i < 2; i++) {
        uint32_t off = (i == 0) ? 0x1528 : 0x2B8;
        uint64_t w = 0;
        if (!jfMemRead(pawn + off, &w, 8) || !w) continue;
        int32_t wid = 0;
        if (!jfMemRead(w + 0x424, &wid, 4)) continue;
        if (wid >= 10000 && wid < 20000) return w;     // ★ 只有这次才算数
    }
    return 0;
}

// 开火：游戏自己的 bIsFiring（两个候选偏移），读不到才退回后坐力
- (BOOL)aimIsFiring {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    int src = 0;
    uint64_t pawn = _localPawn;

    if (pawn) {
        uint64_t w = jfLocalWeapon(pawn);
        if (w) {
            // ★ v213.46：jf_run 8.log 里 +0x330/+0x1C 恒等于 1（那是配置位"这把枪能连发"，不是状态位），
            //   所以**不再拿它当门控**，只记日志。开火判定回退到后坐力。
            int f1 = jfBoolAt(w, 0x330);
            int f2 = jfBoolAt(w, 0x01C);
            static int sDbgF = 0;
            if (sDbgF < 3) {
                sDbgF++;
            }
            static int sDbg = 0;
            if (sDbg < 8 && (f1 > 0 || f2 > 0)) {
                sDbg++;
            }
        }
        // 老字节保留（廉价）
        uint8_t st = 0;
        if (jfMemRead(pawn + 0x1540, &st, 1)) {
            _fireByte = (int)st;
            if (st == 4) src |= 2;
        }
    }

    // 后坐力 fallback（只有内存信号全无时才用）
    if (!src) {
        static float  sPrev[4] = {0};
        static int    sPrevN = 0;
        static double sPrevT = 0;
        static double sFireUntil = 0;
        float cam[3] = {0}, rot[3] = {0}, fov = 90;
        if ([[JFCore shared] readCameraLoc:cam rot:rot fov:&fov]) {
            double dt = (sPrevT > 0) ? (now - sPrevT) : 0.0;
            BOOL selfMoved = (_lastAimMoveT > 0 && (now - _lastAimMoveT) < 0.10);
            if (sPrevN > 0 && dt > 0.001 && dt < 0.20 && !selfMoved) {
                float dp = rot[0] - sPrev[0];
                float acc = dp;
                if (sPrevN >= 2 && (sPrev[0] - sPrev[1]) > 0) acc += sPrev[0] - sPrev[1];
                if (sPrevN >= 3 && (sPrev[1] - sPrev[2]) > 0) acc += sPrev[1] - sPrev[2];
                if (dp > 0.10f && acc > 0.18f) {
                    sFireUntil = now + 0.28;
                    static int sDbg2 = 0;
                    if (sDbg2 < 4) {
                        sDbg2++;
                    }
                }
            }
            for (int i = 3; i > 0; i--) sPrev[i] = sPrev[i - 1];
            sPrev[0] = rot[0];
            if (sPrevN < 4) sPrevN++;
            sPrevT = now;
        }
        if (now < sFireUntil) src |= 4;
    }

    static CFAbsoluteTime sLastTrue = 0;
    if (src) sLastTrue = now;
    return (src != 0) || (sLastTrue > 0 && (now - sLastTrue) < 0.12);
}

// 开镜：游戏自己的 bScope / bScopeOn / bScopeWeapon（5 个候选偏移，任一为真即开镜）
- (BOOL)aimIsScoped {
    static const uint32_t kCand[] = { 0x018, 0x00C, 0x790, 0x148, 0x068 };
    uint64_t pawn = _localPawn;
    if (!pawn) return NO;
    uint64_t w = jfLocalWeapon(pawn);
    if (!w) return NO;
    int hit = 0;
    for (int i = 0; i < 5; i++) {
        int v = jfBoolAt(w, kCand[i]);
        if (v > 0) hit = 1;
    }
    static int sDbgN = 0;
    if (sDbgN < 12) {
        sDbgN++;
        int v0 = jfBoolAt(w, 0x018), v1 = jfBoolAt(w, 0x00C), v2 = jfBoolAt(w, 0x790);
        int v3 = jfBoolAt(w, 0x148), v4 = jfBoolAt(w, 0x068);
    }
    return hit ? YES : NO;
}

- (int)scopeCalStep:(int)step {
    uint64_t pawn = _localPawn;
    if (!pawn) {
        [self step:@""];
        return 0;
    }
    uint64_t comp = 0;
    if (!jfMemRead(pawn + 0x14E8, &comp, 8) || !comp) {
        [self step:@""];
        comp = pawn;
    }
    static uint8_t sSnap[0x400];
    // ★ v221.8：记一个"第 1 步做过没有"。以前第 2 步可以在没做第 1 步的情况下直接点，
    //   sSnap 还是上一次（甚至全 0）的内容 → 算出来的候选全是垃圾，用户还以为标定成功。
    static BOOL sArmed = NO;
    if (step == 1) {
        if (!jfMemRead(comp, sSnap, sizeof(sSnap))) {
            [self step:@""];
            sArmed = NO;
            return 0;
        }
        sArmed = YES;
        _scopeN = 0;
        [self step:@"",
              (unsigned long long)comp];
        [self step:@""];
        return 1;
    }
    if (step == 2) {
        if (!sArmed) {
            [self step:@""];
            return 0;
        }
        sArmed = NO;                        // 一次性：再标定要重新走第 1 步
        uint8_t now2[0x400];
        if (!jfMemRead(comp, now2, sizeof(now2))) {
            [self step:@""];
            return 0;
        }
        int n = 0;
        _scopeN = 0;
        for (int i = 0; i < (int)sizeof(now2) && n < 8; i++) {
            if (sSnap[i] == 0 && now2[i] != 0) {
                _scopeOff[n++] = (uint32_t)i;
            }
        }
        _scopeN = n;
        if (n <= 0) {
            [self step:@""];
            return 0;
        }
        NSMutableArray *arr = [NSMutableArray array];
        NSMutableString *dbg = [NSMutableString string];
        for (int i = 0; i < n; i++) {
            [arr addObject:@(_scopeOff[i])];
            [dbg appendFormat:@"+0x%X(%u) ", _scopeOff[i], now2[_scopeOff[i]]];
        }
        [[NSUserDefaults standardUserDefaults] setObject:arr forKey:@"jf.scope.offs"];
        [[NSUserDefaults standardUserDefaults] synchronize];
        [self step:@"", n, dbg];
        return n;
    }
    return 0;
}

// ── ★ v213.32：写视角自瞄（零注入架构的唯一通路）──────────────────────
//   链路：ViewRotation（FRotator：Pitch/Yaw/Roll 三个 float），挂在 PlayerController 或 Pawn 上。
//
//   老版本三个坑（jf_run 4.log + CodeV-2026-11-20-134746.ips 一起暴露的）：
//     ① 只扫 PC+[0x100,0x800)、容差 25° —— 真字段根本不在那儿，于是挑了个"差 27.1°"的
//        垃圾字段（日志原文：「候选 ControlRotation = PC+0x164（与相机差 27.1°）」）；
//     ② **写进去不还原**：在验正那 5 帧里已经把一个不明字段改坏了。改坏的如果是指针/长度，
//        游戏过一会儿会在别的线程上 PAC 校验失败当场崩掉 —— 崩溃日志：
//        EXC_BAD_ACCESS / KERN_INVALID_ADDRESS / "possible pointer authentication failure"；
//     ③ 一个候选失败就永久关闭（_crState=3），整局没自瞄。
//
//   现在：
//     · 扫 PC+[0x80,0x2000) 和 Pawn+[0x80,0x3000)，容差收到 3°（真字段是 1:1 相等）；
//     · 分帧扫（每帧 512 个偏移），不卡帧；
//     · 每个候选**先备份原值**，验正失败**写回原值**再换下一个，最多试 8 个；
//     · 验正时顺便测出符号（字段可能存的是 -角度）和分量顺序（yaw/pitch 可能对调）。
- (int)diagMode { return _diag; }
- (void)cycleDiagMode {
    // ★ v219.7：加第 5 档「静默档」—— 叠层仍在（能看见框），但提交压到 15Hz、不读骨骼。
    //   用途：一键判断"叠层到底吃掉多少帧"，不用自己去开某个功能/关某个功能。
    _diag = (_diag + 1) % 5;
    static const char *kN[5] = {"正常", "停绘制", "停读内存", "全停（只保活）", "静默档（叠层 15Hz·不读骨骼）"};
    // ★ v217.9：**只要是诊断模式，就把整层藏起来**（不是"清空画布"，是 hidden=YES 且提交短路）。
    //   以前"停绘制"只是不画新内容，全屏透明窗还挂在那儿被 SpringBoard 每帧合成 ——
    //   那样量出来的帧数根本不是"没有我们"的基线。
    if (_diag >= 1 && _diag <= 3) {
        jfHostClearOnce();                  // 先把最后一帧清掉（此时还没隐藏，能清）
        jfHostSetAllHidden(YES);            // 再整层隐藏
    } else {
        jfHostSetAllHidden(NO);             // 正常 / 静默档 → 放回来
    }
    // 静默档：合成压到 15Hz；其它档取消硬上限
    jfHostSetMaxPostHz(_diag == 4 ? 15.0 : 0.0);
    [self step:@"", kN[_diag],
          _diag == 4 ? @"叠层保留但只 15Hz、骨骼不读 —— 这时的帧数就是'我们最省'的下限"
        : (_diag >= 1 ? @"已整层隐藏，这时的帧数就是基线" : @"已恢复显示")];
}
// ══════════════════════════════════════════════════════════════════
//  ★ v214.6：配置落盘 / 读回
//
//  为什么要有：用户要的是"跟注入 dylib 那种一样，下次打开游戏还能继续用"。
//  NSUserDefaults 是最稳的（app 沙盒里就是 Documents/Preferences，重装 app 也还在）。
//  存的是菜单上能改的全部开关/滑条，一个不多一个不少；读回来以后自动 [self start]。
// ══════════════════════════════════════════════════════════════════

// ★ v221.8：允许"陀螺仪布桩"重新尝试（换方式 / 回前台时清掉计数）
static int g_gyroTry = 0;
- (void)jfGyroReset { g_gyroTry = 0; }

- (int)aimSource { return _aimSrc; }
- (void)cycleAimSource {
    _aimSrc = (_aimSrc + 1) % 2;
    _gStage = 0; _gFrames = 0;
    g_gyroTry = 0;          // ★ v221.8：换方式 → 允许重新布桩
    [self step:@"", _aimSrc == 1 ? @"陀螺仪（HID 样本）" : @"触摸流（HID 手指）"];
}

- (void)aimTouchReset {
    _tStage = 0;
    _tDown = NO;
    _tLastT = 0;
    _tFrames = 0;
    _tSub = 0;
    _tStable = 0;
    _tNoMatT = 0;
    _tPx = _tPy = 0;
    _tMatOk = NO;
    _tAimHz = (_tAimHz > 3.0 && _tAimHz < 121.0) ? _tAimHz : 60.0;
}

// 把"要转多少度"反解成"要拖多少个显示点"
- (BOOL)aimTouchSolve:(float)dYaw pitch:(float)dPitch outX:(float *)ox outY:(float *)oy {
    // M = [[a,b],[c,d]]： (dYaw, dPitch) = M · (dx, dy)
    float det = _tM[0] * _tM[3] - _tM[1] * _tM[2];
    if (fabsf(det) < 1e-9f) return NO;
    float ix = ( _tM[3] * dYaw - _tM[1] * dPitch) / det;
    float iy = (-_tM[2] * dYaw + _tM[0] * dPitch) / det;
    if (!isfinite(ix) || !isfinite(iy)) return NO;
    *ox = ix;
    *oy = iy;
    return YES;
}

// ══════════════════════════════════════════════════════════════════
// ★ v228.71：**横屏窗口点 → 竖屏 HID 手指点**（这是"自瞄推了反方向"的根因修复）
//
//   直装（阿波罗 esp.mm / Touch.mm）跑在游戏进程里，`TouchMove` 直接 `[app sendEvent:]`，
//   坐标就是**横屏窗口点**；我们零注入只能走系统 HID 流，而 HID 数位板坐标是**设备原生竖屏点**。
//   两者差一个 90° 旋转：横屏 (W=874,H=402) ↔ 竖屏 (sw=402,sh=874)。
//   以前我们把横屏的修正量直接加到竖屏点上（JFESP.m 老 7053 行），方向必然错 →
//   闭环发散 → 用户看到的"锁定 #4 有，但准心越推越远/纹丝不动"。
//
//   旋转有两种镜像（横屏左/右），运行时用"注入后误差有没有变小"来自动选（g_aimVariant）。
// ══════════════════════════════════════════════════════════════════
static int g_aimVariant = 0;          // 0 / 1 = 两种镜像；收敛自检会翻

static void jfAimL2P(float lx, float ly, float W, float H, float sw, float sh,
                     int variant, float *px, float *py) {
    if (W < 2.f) W = 2.f;
    if (H < 2.f) H = 2.f;
    float kx = sw / H;                 // 横屏的 y 撑满竖屏的宽
    float ky = sh / W;                 // 横屏的 x 撑满竖屏的高
    if (variant == 0) { if (px) *px = ly * kx;            if (py) *py = (W - lx) * ky; }
    else              { if (px) *px = (H - ly) * kx;      if (py) *py = lx * ky; }
    if (px) { if (*px < 1.f) *px = 1.f; if (*px > sw - 1.f) *px = sw - 1.f; }
    if (py) { if (*py < 1.f) *py = 1.f; if (*py > sh - 1.f) *py = sh - 1.f; }
}

// 触摸自瞄一帧。返回 YES = 这一帧动过手（调用方不用再走别的路）
// ══════════════════════════════════════════════════════════════════
// ★ v30：**照抄和平精英(Core-SET)的自瞄内核**（pubg-gyro 逐条反汇编实证）
//
//   和平精英的自瞄不是陀螺仪、不是触摸，是**内核直接写游戏相机 rotation**：
//     0x1004EDC0C tick → 0x1004FD4C0 → 0x100246AA8 target_write（打日志 target-write-committed）
//   · 外层 60fps（mov w9,#0x3c），重活 250ms 一档
//   · 水平/垂直速度 30..720 deg/s
//   · 限速公式（0x1004EA9F0，常量 1170.0 / 0.45 / 600.0 实证）：
//         step = max( min(Δ·0.45, 600), Δ·k/1170 )
//   · 接管确认帧数 clamp 1..6；接管暂停 50..1000ms；锁定门槛 5..500；锁定强度 ≤54
//   · 瞄准部位：部位≥2 → Y = Y_pelvis + 0.72·(Y_head − Y_pelvis)
//   我们这边只需要"写哪一个 12 字节字段"——用相机角度自标定找，找不到不写。
// ══════════════════════════════════════════════════════════════════
// ★ v32：**自动试写 + 相机回读验证**（不问任何人，自己把"哪个字段真的能转视角"试出来）
//
//   候选（全部是 UE 里"视角"可能落的位置）：
//     ① APlayerController::ControlRotation      PC+0x330   （反射表权威记录）
//     ② APlayerController::ControlRotation 备用  PC+0x340 / +0x350（版本差异）
//     ③ PlayerCameraManager 的 CameraCache.POV.Rotation  PCM+0x350+0x18
//   对每个候选：写 +2° yaw → 等 60ms → 读相机 → 相机跟着变了就锁定它。
//   锁定后正常写；连续 2 秒写不动就重新试。
// ★ v34：**不做任何试写**。只认"和相机角度一致"的那个字段 —— 真 ControlRotation 必须与
//   相机同步（误差几度内）。试写会把别的 3 浮点字段写坏（上一版就是这么把相机搞乱的：
//   日志里 yaw 在 74 / 43 / -51 之间乱跳、残差 160°，就是写错了地方）。
// ★ v35：**在 PC / PCM 对象里就地扫出 ControlRotation**（一次 kwRead 读完整个对象，本地扫）
//   判据：三连 float = {pitch, yaw, roll}，且与相机角度差 <3°（ControlRotation 与相机每帧同步）。
//   只读、不试写 —— 上一版试写把别的字段写坏，镜头乱跳就是这么来的。
- (uint64_t)aimScanRotatorIn:(uint64_t)obj size:(size_t)sz camP:(float)camP camY:(float)camY {
    JFCore *core = [JFCore shared];
    if (!obj || sz < 16 || sz > 0x2000) return 0;
    uint8_t buf[0x2000];
    if (![core kwRead:obj buf:buf len:sz]) return 0;
    const float *f = (const float *)buf;
    int n = (int)(sz / 4) - 2;
    for (int i = 0; i + 2 < n; i++) {
        float p = f[i], y = f[i + 1], r = f[i + 2];
        if (!isfinite(p) || !isfinite(y) || !isfinite(r)) continue;
        if (fabsf(p) > 89.5f || fabsf(r) > 20.f) continue;
        float dp = fabsf(p - camP);
        float dy = fabsf(y - camY);
        if (dy > 180.f) dy = 360.f - dy;
        if (dp < 3.f && dy < 3.f) return obj + (uint64_t)i * 4;
    }
    return 0;
}

// ══════════════════════════════════════════════════════════════════
// ★ v37：**自瞄不再写游戏内存**（实测结论，不是猜）
//   · 写 APlayerController::ControlRotation（PC+0x330，与相机差 0.0/0.1°，字段选对了）
//     → 写 1.5 秒镜头一动不动：游戏每帧从输入管线重算它，写进去立刻被覆盖；
//   · 加写 CameraCache.POV.Rotation / LastFrame POV（v36）
//     → 游戏进程直接死（伴随"滋滋"破音 = 写坏了相邻结构）。
//   所以"写内存改视角"在这款游戏上不成立；本版把写入路径整体删除，自瞄回到**纯只读**：
//   选目标、画锁定线，一个字节都不写。
// ══════════════════════════════════════════════════════════════════

// ══════════════════════════════════════════════════════════════════
// ★ v39：**写 Pawn 的旋转**（UE 机制的最后一环）
//
//   链条：Pawn 的 RootComponent 旋转 → 相机每帧由 UpdateCamera(vtable+0x710) 取它算 POV。
//   实测写 ControlRotation(PC+0x330) 无效（值与相机一致但写了不动）⇒ 游戏开了
//   bUseControllerRotationYaw=false，Yaw 源头在 Pawn 自己身上。
//
//   写的位置（全部是我们自己代码早已验证过的布局）：
//     pawn  → RootComponent = *(pawn + 0x198)
//     root  → ComponentToWorld.Quat = root + 0x1E0（16 字节）
//   角度 → 四元数（UE FRotator→FQuat，Roll=0）：
//     X= SP*SY, Y= -SP*CY, Z= CP*SY, W= CP*CY   (SP=sin(pitch/2) …)
//
//   **不写 PCM 的 POV**（那会把相邻结构写坏，之前"滋滋"+崩溃就是它）。
// ══════════════════════════════════════════════════════════════════
// ══════════════════════════════════════════════════════════════════
// ★ v41：**写"ViewRotation"**（IDA 实证的第二个旋转字段）
//
//   `SetViewRotation` 原生实现（thunk 0x105E13E6C → 原生 0x105D73944）：
//       obj = *(owner + 0x138)
//       arr = *(obj   + 0x440)
//       arr[401..403] = pitch, yaw, roll     // 401*4 = 0x644
//   即旋转落在 ***(owner+0x138)+0x440)+0x644**（三个 float）。
//
//   另一条：`ClientSetRotation`（thunk 0x106CE8D50）→ vtable +0x6B8 调原生，
//   参数是 (bResetCamera, pitch, yaw, roll) —— 说明游戏内部就是这样把角度设进视角层的。
//
//   安全约束（不重复之前的错）：
//     · 只在该字段现值**与相机角度差 <25°** 时才写（确认它是旋转镜像，不是别的数据）；
//     · 只写 12 字节三浮点，不碰任何结构体头/指针；
//     · 写完回读校验；不生效就一次也不再多写（打日志）。
// ══════════════════════════════════════════════════════════════════
- (uint64_t)aimFindViewRot:(uint64_t)owner camYaw:(float)camY camPitch:(float)camP {
    JFCore *core = [JFCore shared];
    if (!owner) return 0;
    uint64_t o2 = 0, arr = 0;
    if (![core kwRead:owner + 0x138 buf:&o2 len:8] || !o2) return 0;
    if (![core kwRead:o2 + 0x440 buf:&arr len:8] || !arr) return 0;
    float v[3] = {0};
    if (![core kwRead:arr + 0x644 buf:v len:12]) return 0;
    if (!isfinite(v[0]) || !isfinite(v[1])) return 0;
    if (fabsf(v[0]) > 89.5f || fabsf(v[2]) > 30.f) return 0;
    float dy = fabsf(v[1] - camY);
    if (dy > 180.f) dy = 360.f - dy;
    float dp = fabsf(v[0] - camP);
    if (dp < 25.f && dy < 25.f) return arr + 0x644;   // 与相机一致 → 就是它
    return 0;
}

- (BOOL)aimViewRotStep {
    if (!_aim || !_tgtWorldOk) return NO;
    JFCore *core = [JFCore shared];
    if (_vwKilled) return NO;
    float cam[3] = {0}, crot[3] = {0}, fov = 90;
    if (![core readCameraLoc:cam rot:crot fov:&fov]) return NO;
    if (!isfinite(crot[0]) || !isfinite(crot[1])) return NO;
    uint64_t addr = _vwAddr;
    if (!addr) {
        addr = [self aimFindViewRot:_localPawn camYaw:crot[1] camPitch:crot[0]];
        if (!addr) addr = [self aimFindViewRot:jfWorldLocalPC() camYaw:crot[1] camPitch:crot[0]];
        if (!addr) {
            static int s1 = 0;
            if (s1++ < 3)            return NO;
        }
        _vwAddr = addr;
    }
    float dx = _tgtWorld[0] - cam[0], dy = _tgtWorld[1] - cam[1], dz = _tgtWorld[2] - cam[2];
    if (!isfinite(dx) || !isfinite(dy) || !isfinite(dz)) return NO;
    const float R2D = 57.2957795f;
    float hyp = sqrtf(dx * dx + dy * dy);
    float wantYaw = atan2f(dy, dx) * R2D;
    float wantPitch = atan2f(dz, hyp) * R2D;
    float cur[3] = {0};
    if (![core kwRead:addr buf:cur len:12]) return NO;
    float dY = wantYaw - cur[1];
    while (dY > 180.f) dY -= 360.f;
    while (dY < -180.f) dY += 360.f;
    float dP = wantPitch - cur[0];
    float stepY = fmaxf(fminf(fabsf(dY) * 0.45f, 600.f), fabsf(dY) * (_aimSpeedDeg / 60.f) / 1170.f);
    float stepP = fmaxf(fminf(fabsf(dP) * 0.45f, 600.f), fabsf(dP) * (_aimSpeedDeg / 60.f) / 1170.f);
    if (stepY > fabsf(dY)) stepY = fabsf(dY);
    if (stepP > fabsf(dP)) stepP = fabsf(dP);
    float nv[3] = { cur[0] + (dP > 0 ? stepP : -stepP),
                    cur[1] + (dY > 0 ? stepY : -stepY),
                    cur[2] };
    if (nv[0] > 89.f) nv[0] = 89.f;
    if (nv[0] < -89.f) nv[0] = -89.f;
    if (![core kwWrite:addr buf:nv len:12]) return NO;
    float back[3] = {0};
    BOOL ok = ([core kwRead:addr buf:back len:12] &&
               fabsf(back[0] - nv[0]) < 2.f && fabsf(back[1] - nv[1]) < 2.f);
    // 写后验证：镜头要跟着动，否则这个字段也不生效 → 永久停用（不再乱写）
    static float sLastCamY = 0; static int sNoMove = 0;
    float cam2[3] = {0}, rot2[3] = {0}, f2 = 90;
    if ([core readCameraLoc:cam2 rot:rot2 fov:&f2] && isfinite(rot2[1])) {
        if (sLastCamY != 0 && fabsf(rot2[1] - sLastCamY) < 0.02f) sNoMove++; else sNoMove = 0;
        sLastCamY = rot2[1];
        if (sNoMove > 120) {
            _vwKilled = YES;
        }
    }
    static double sLog = 0;
    double tn = CFAbsoluteTimeGetCurrent();
    if (tn - sLog > 1.0) {
        sLog = tn;
    }
    return ok;
}

- (BOOL)aimPawnAimStep {
    // ★ v40：**停用**。写 Pawn 的 ComponentToWorld 会打乱 CharacterMovement 的物理状态
    //   （位置/旋转/速度三者不再自洽）→ 游戏几秒后冻结。日志 3 已复现。
    //   结论：写内存这条路在本游戏上三种写法全部失败（ControlRotation 被覆盖 / POV 写坏结构 /
    //   Pawn ComponentToWorld 冻结物理）。自瞄保持纯只读。
    return NO;
}

- (BOOL)aimTouchStep:(RemoteCall *)rcSB W:(CGFloat)W H:(CGFloat)H
                  tx:(float)tx ty:(float)ty hasTgt:(BOOL)hasTgt {
    if (!_aimTouch) return NO;
    // ★ v214.3：连败也不再永久关掉自瞄（老版这里一关，整局就再也瞄不到了，
    //   用户看到的就是"标定失败一次 = 自瞄报废"）。改成：清计数、5 秒后重来。
    if (_tFails > 30) {
        _tFails = 0;
        _tNoMatT = CFAbsoluteTimeGetCurrent();
        jfAimTouchEnd(rcSB);
        _tDown = NO;
        _tStage = 0;
        _tAnchor = 0;
        if (_aimTouch) [self step:@""];
        return NO;
    }
    if (NO) {
        _aimTouch = NO;
        [self step:@"", _tFails];
        return NO;
    }
    // ★ v214.2：**本进程直发优先**。我们现在有 platform-application / no-container /
    //   iokit-user-client-class 这几条，参数修对以后本进程很可能就能建 Admin client ——
    //   建得起来就每帧省 3 次跨进程往返（SB 主线程不再被我们拖住，游戏帧率跟着回来）。
    static int g_hidTried = 0;
    if (!g_hidTried) {
        g_hidTried = 1;
        if (jfTouchLocalSetup())
            [self step:@""];
        else if (rcSB && jfUIAlive(rcSB)) {
            NSString *why0 = nil;
            if (jfTouchSBSetup(rcSB, &why0))
                [self step:@"", rcSB.pid];
            else
                [self step:@"",
                      why0 ?: @"?"];
        }
    }
    if (!jfTouchLocalReady() && !jfTouchSBReady()) {
        // 还没就绪：只要 SB 换了进程就重试一次（不关自瞄，等它活过来）
        if (rcSB && jfUIAlive(rcSB) && !jfTouchSBReady()) jfTouchSBSetup(rcSB, NULL);
        if (!jfTouchLocalReady() && !jfTouchSBReady()) return NO;
    }
    // 本进程通路不需要 rcSB；SB 通路才要
    if (!jfTouchLocalReady() && (!rcSB || !jfUIAlive(rcSB))) return NO;
    CFTimeInterval now = CFAbsoluteTimeGetCurrent();

    // 显示坐标（竖屏点）：窗口服务器的 HID 空间就是这个，横屏游戏的旋转由 2×2 矩阵吃掉
    CGRect scr = [UIScreen mainScreen].bounds;
    CGFloat sw = scr.size.width, sh = scr.size.height;
    if (sw < 10 || sh < 10) return NO;
    if (sw > sh) { CGFloat t2 = sw; sw = sh; sh = t2; }        // 保险：写成竖屏长宽
    CGFloat cx = sw * 0.5f, cy = sh * 0.5f;

    // ── 没目标：抬手收工 ──
    if (!hasTgt) {
        if (_tDown) {
            if (now - _tLastT > 0.20) {
                jfAimTouchEnd(rcSB);
                _tDown = NO;
                // ★ v214.3：这里原来是 3 —— 而新状态机里 3 是"拖 Y 量第 1 列"，
                //   没目标时抬手却把状态置成"正在标定"，下一次进来就从一个没按下的手指发 Move。
                _tStage = (_tMatOk ? 4 : 0);
            }
        }
        return NO;
    }

    if (now - _tLastT < 1.0 / _tAimHz) return YES;             // 限速（默认 30Hz）
    _tLastT = now;

    // ★ v228.71：**控制律不再读相机**。
    //   直装 `AimTick` 的注入部分只用「目标屏点」，一次相机都不读；
    //   我们以前 `if (![core readCameraLoc…]) return YES;` —— 相机突变/读不出就静默吞整帧，
    //   日志里那条"相机这一帧被判定突变 → 本次不注入"就是这么来的。
    //   现在相机只给 ESP 画框用，自瞄不看它。

    // ── 按下（直装 esp.mm:1581~1606）──
    if (_tStage == 0) {
        // 按下点 = 横屏视角区中心，沿"目标方向"**反着**让出半个行程：
        // 这样手指从按下点往目标方向拖的余量最大，且整段拖动都在视角区里。
        // ★ v23：**照和平 Core-SET 的写法**（PxExtFFi 逆向 6.1 原文）：
        //     起始触点固定 = (W*0.75, H*0.5)（开火键附近），
        //     之后每帧 `nextPoint += 误差 * (smooth/100)` 累积拖动，**顶到边也不抬手**。
        //   我们以前按"目标方向反推让位点"来算起点，多了一步反而让闭环在边界反复横跳。
        const float zx0 = (float)W * 0.42f, zx1 = (float)W * 0.96f;
        const float zy0 = (float)H * 0.14f, zy1 = (float)H * 0.86f;
        float ex0 = tx - (float)W * 0.5f, ey0 = ty - (float)H * 0.5f;
        float dl0 = sqrtf(ex0 * ex0 + ey0 * ey0);
        _tLx = (float)W * 0.75f;
        _tLy = (float)H * 0.5f;
        if (_tLx < zx0) _tLx = zx0; if (_tLx > zx1) _tLx = zx1;
        if (_tLy < zy0) _tLy = zy0; if (_tLy > zy1) _tLy = zy1;
        float hx0 = 0, hy0 = 0;
        jfAimL2P(_tLx, _tLy, (float)W, (float)H, (float)sw, (float)sh, g_aimVariant, &hx0, &hy0);
        NSString *why = nil;
        // ★ v19：**SB/本进程之外，再同时走一次 backboardd 的 service dispatch**
        //   （两条都加，谁通谁生效；不同时生效也不会互相干扰 —— 都是同一根手指的同一相位）
        BOOL bbOK = jfTouchBBPress(hx0, hy0, 0);
        if (!jfAimTouchBegin(rcSB, hx0, hy0, &why)) {
            static int g_begFail = 0;
            if (g_begFail++ < 3)
                [self step:@"", why ?: @"?"];
            if (g_begFail >= 3) _aimTouch = NO;
            return YES;
        }
        _tDown = YES;
        _tDownT = now;
        _tStage = 4;
        _tMoved = 0;
        _tErr0 = dl0;
        _tBadV = 0;
        _tPx = hx0; _tPy = hy0;
        [self step:@"",
              (double)_tLx, (double)_tLy, (double)hx0, (double)hy0, g_aimVariant,
              (g_lastChannel == 2 ? @"SpringBoard" : (g_lastChannel == 1 ? @"本进程" : @"?")),
              bbOK ? @"✅" : @"⛔",
              (double)dl0];
        return YES;
    }
    // ★ v228.71：**直装控制律原式**（esp.mm:1608~1674）—— 像素域纯 P，永不抬手
    //
    //   直装（跑在游戏进程里）：
    //       E = 瞄准点 - 屏幕中心;   nextPoint += E / 平滑;   TouchMove(nextPoint);
    //   `nextPoint` 是**横屏窗口点绝对值**，累计、夹在视角区内、**顶到边也不抬手**
    //   （直装注释原文：抬手再按 = 同一根手指瞬间跳几百 px → 一锁就飞）。
    //
    //   我们零注入，只能把点交给系统 HID，而 HID 数位板是**竖屏原生坐标** →
    //   所以：累加在横屏点上算，注入前用 jfAimL2P 转一次。
    //   以前是把横屏修正量直接加到竖屏点上（老 7053 行），方向必然错 → 闭环发散。
    if (_tStage == 4 || _tStage == 5) {
        if (!_tDown) { _tStage = 0; return YES; }
        if (now - _tDownT > 8.0) {              // 一条 HID 流挂太久，抬一次再按
            jfTouchBBPress(_tLx, _tLy, 3);
            jfAimTouchEnd(rcSB);
            _tDown = NO;
            _tStage = 0;
            return YES;
        }
        float ex = tx - (float)W * 0.5f;
        float ey = ty - (float)H * 0.5f;
        float dist = sqrtf(ex * ex + ey * ey);
        if (dist < 2.0f) return YES;            // 已经贴住，手指不动

        float sm = _aimSmooth;
        if (sm < 1.f) sm = 1.f;
        float stepX = ex / sm, stepY = ey / sm;
        if (stepX >  90.f) stepX =  90.f;
        if (stepX < -90.f) stepX = -90.f;
        if (stepY >  90.f) stepY =  90.f;
        if (stepY < -90.f) stepY = -90.f;

        _tLx += stepX;
        _tLy += stepY;
        const float zx0 = (float)W * 0.42f, zx1 = (float)W * 0.96f;
        const float zy0 = (float)H * 0.14f, zy1 = (float)H * 0.86f;
        if (_tLx < zx0) _tLx = zx0;
        if (_tLx > zx1) _tLx = zx1;
        if (_tLy < zy0) _tLy = zy0;
        if (_tLy > zy1) _tLy = zy1;

        float hx = 0, hy = 0;
        jfAimL2P(_tLx, _tLy, (float)W, (float)H, (float)sw, (float)sh, g_aimVariant, &hx, &hy);
        if (!jfAimTouchMove(rcSB, hx, hy)) {
            jfTouchBBPress(_tLx, _tLy, 3);
            jfAimTouchEnd(rcSB);
            _tDown = NO;
            _tStage = 0;
            [self step:@""];
            return YES;
        }
        _tPx = hx; _tPy = hy;
        _tMoved++;

        // ── 收敛自检：注入十几步之后，误差必须变小 ──
        //   不变/变大 = 90° 旋转方向反了（或这根手指压在 UI 上吃不到视角）→
        //   翻 variant、抬手重按。每次按住只翻一次，避免来回抖。
        if (_tMoved >= 12 && _tErr0 > 40.f) {
            if (dist > _tErr0 * 0.92f) _tBadV++;
            else                      _tBadV = 0;
            if (_tBadV >= 2) {
                int oldV = g_aimVariant;
                g_aimVariant = oldV ? 0 : 1;
                jfAimTouchEnd(rcSB);
                _tDown = NO;
                _tStage = 0;
                _tBadV = 0;
                [self step:@"",
                      _tMoved, (double)_tErr0, (double)dist, oldV, g_aimVariant];
                return YES;
            }
        }
        // 日志：前 6 步 + 之后每 2 秒一条（用户要能从日志看出"到底在不在动"）
        {
            static int sMvLog = 0;
            static CFAbsoluteTime sMvT = 0;
            if (sMvLog < 6 || now - sMvT > 2.0) {
                sMvLog++; sMvT = now;
                [self step:@"",
                      (double)_tLx, (double)_tLy, (double)hx, (double)hy,
                      (double)stepX, (double)stepY, (double)dist];
            }
        }
        return YES;
    }
    return NO;
}

// ★ v223.4：**"自瞄没效果"必须能自证**。
//   以前 aimStep 有 7 条 return，每条都不说话 —— 用户只知道"没效果"，看不出卡在哪。
//   现在每个"不注入"的分支都把原因记下来，5 秒最多打一行（同类原因不重复刷）。
- (void)aimWhyNot:(NSString *)why {
    static CFAbsoluteTime sT = 0;
    static NSString *sLast = nil;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (sLast && [sLast isEqualToString:why] && (now - sT) < 5.0) return;
    sT = now;
    sLast = [why copy];
    // ★ v250：自瞄是关闭功能，日志删掉（用户点名）
}

static CFAbsoluteTime g_aimTgtStamp = 0;      // ★ v228.59：最后一次锁定目标的时间

// ★ v228.81：**注入落地自检**（推 5×40 画布 px，读 PC+0x330 ControlRotation 的变化量）
- (int)aimLandingProbe:(RemoteCall *)rcSB W:(CGFloat)W H:(CGFloat)H {
    JFCore *core = [JFCore shared];
    uint64_t pc = jfWorldLocalPC();
    float rot0[3] = {0};
    if (!pc || ![core kwRead:pc + 0x330 buf:rot0 len:12]) return 2;
    CGRect sb = [UIScreen mainScreen].bounds;
    CGFloat sw = sb.size.width, sh = sb.size.height;
    if (sw > sh) { CGFloat t2 = sw; sw = sh; sh = t2; }
    float ax = (float)W * 0.56f, ay = (float)H * 0.5f;
    float hx = 0, hy = 0;
    jfAimL2P(ax, ay, (float)W, (float)H, (float)sw, (float)sh, 0, &hx, &hy);
    if (!jfAimTouchBegin(rcSB, hx, hy, NULL)) return 0;
    for (int i = 1; i <= 5; i++) {
        float x2 = 0, y2 = 0;
        jfAimL2P(ax + 40.f * (float)i, ay, (float)W, (float)H, (float)sw, (float)sh, 0, &x2, &y2);
        jfAimTouchMove(rcSB, x2, y2);
            jfTouchBBPress(x2, y2, 1);
        usleep(16000);
    }
    usleep(60000);
    float rot1[3] = {0};
    BOOL ok1 = ([core kwRead:pc + 0x330 buf:rot1 len:12] && isfinite(rot1[0]) && isfinite(rot1[1]));
    jfAimTouchEnd(rcSB);
    if (!ok1) return 2;
    float dyaw = rot1[1] - rot0[1];
    while (dyaw > 180.f) dyaw -= 360.f;
    while (dyaw < -180.f) dyaw += 360.f;
    float dpit = rot1[0] - rot0[0];
    float dmag = fmaxf(fabsf(dyaw), fabsf(dpit));
    [self step:@"",
          0, (double)dyaw, (double)dpit,
          dmag > 0.30f ? @"✅ 吃合成触摸" : @"⛔ 不吃"];
    return (dmag > 0.30f) ? 1 : 0;
}

- (void)aimStep:(RemoteCall *)rcCV width:(CGFloat)W height:(CGFloat)H {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

    // ★ v228.71：**删掉"相机突变就整帧不注入"这道闸**。
    //   直装的控制律只用目标屏点，一帧都不读相机；我们照抄了控制律，却被这道闸
    //   在"相机突变"的帧上整帧丢掉（jf_run 4 里连续 4 次、累计 10 次）。
    //   而且 P 控制本身就是自纠的：那一帧的目标点旧一点，下一帧误差会把它拉回来。
    //   留个计数日志，方便确认相机还在抖（那是另一个问题，不影响注入）。
    {
        static unsigned sLastSpike = 0;
        static CFAbsoluteTime sLogT = 0;
        unsigned sn = [[JFCore shared] camSpikeCount];
        if (sn != sLastSpike) {
            sLastSpike = sn;
            if (now - sLogT > 5.0) {
                sLogT = now;
                // ★ v250：删掉刷屏日志
            }
        }
    }
    CGFloat cx = W * 0.5f, cy = H * 0.5f;
    float fovPix = _aimFov;      // ★ v213.29：和 FOV 圈同源（直装 gAimFOV 就是像素半径）
    if (fovPix < 10.f) fovPix = 10.f;

    // ── 门控（源码 esp.mm AimTick 的 gate）──────────────────────
    //   一直自瞄 = 圈里有人就瞄；开火自瞄 = 检测到后坐力才瞄。
    //   （开镜自瞄没做：这版游戏开镜不改相机 FOV，源码自己也把那条删了）
    BOOL firing = _aimFireMode ? [self aimIsFiring] : NO;
    BOOL scoped = _aimScopeMode ? [self aimIsScoped] : NO;
    BOOL anyMode = (_aimAlwaysMode || _aimFireMode || _aimScopeMode);
    BOOL gate = !anyMode ? YES                                   // ★ v213.44：一个模式都没选 → 当"一直瞄"
              : (_aimAlwaysMode || (_aimFireMode && firing) || (_aimScopeMode && scoped));

    // ── 选目标（追锁 > 掩体判断 > 最近距离/最低血量）─────────────
    int best = -1;
    float bestKey = 1e9f;
    for (int i = 0; i < kMaxSlots; i++) {
        JFSlot *s = &_slots[i];
        if (!s->visible) continue;
        // ★ v222.2：**可见性不可信时，别用"掩体判断"去漏人**。
        //   `lastVis` 是上一帧的可见性；可见性来源不可信（全可见/探针判废/没来源）时，
        //   槽里可能还留着更早的 0 —— 于是自瞄会莫名其妙放过看得见的人。
        //   只有 LOS(_losSrc==1) 和探针(_losSrc==5) 两种来源才算可信。
        BOOL visTrusted = (_losSrc == 1 || _losSrc == 5);
        BOOL useMask = _aimMask && visTrusted;
        if (_aimMask && !visTrusted) {
            static int sMaskWarned = 0;
            if (sMaskWarned < 3) {
                sMaskWarned++;
                [self step:@"", _losSrc];
            }
        }
        if (useMask && s->lastVis == 0) continue;              // 掩体判断：隔着墙不瞄（仅在可信时）
        float dx = s->scrX - (float)cx;
        float dy = s->aimY[0] - (float)cy;
        float d = sqrtf(dx * dx + dy * dy);
        if (d > fovPix) continue;                               // 圈外不要
        float key = d;
        if (_aimSelHP)        key = s->hp01;                    // 最低血量优先
        else if (_aimSelNear) key = s->distM;                   // 最近距离
        if (_aimLock && _lockPawn && s->pawn == _lockPawn) key = -1e6f;   // 追锁优先
        if (key < bestKey) { bestKey = key; best = i; }
    }

    // ★ v228.43：**有目标就把"要注入到哪"打出来**（前 8 次），确认自瞄链路真的在动
    if (best >= 0) {
        static int sAimTgtLog = 0;
        if (sAimTgtLog++ < 8)
            [self step:@"",
                  best + 1,
                  _slots[best].pawn ? @"有" : @"无",
                  (double)_slots[best].scrX, (double)_slots[best].aimY[0],
                  (double)cx, (double)cy,
                  (double)(_slots[best].scrX - (float)cx),
                  (double)(_slots[best].aimY[0] - (float)cy)];
    }
    if (best < 0) {
        // ★ v228.59：**目标丢失不要立刻清**（用户："瞄准线都连到了，你说没人？"）。
        //   `_slots[i].visible` 会随可见性/投影抖动，`best` 就会在 0 和 1 之间跳，
        //   于是一会儿有目标一会儿没有 —— 5 秒去重的日志只会打到最后一次的"没目标"，
        //   看起来就像"自瞄完全没在选人"。
        //   现在保留 0.5 秒：这段时间内继续用上一次的瞄准点（注入路径也因此不会每帧中断）。
        CFAbsoluteTime nowT2 = CFAbsoluteTimeGetCurrent();
        if (_aimHasTgt && g_aimTgtStamp > 0 && (nowT2 - g_aimTgtStamp) < 0.5) {
            return;         // 0.5 秒内保留上一次目标：不清线、不注入，等下一帧
        }
        _aimHasTgt = NO;
        {
            // 把"为什么没目标"说清：是没人画出来，还是都在 FOV 圈外/无可见性
            int visN = 0, inFov = 0;
            for (int i = 0; i < kMaxSlots; i++) {
                JFSlot *s2 = &_slots[i];
                if (!s2->visible) continue;
                visN++;
                float dx2 = s2->scrX - (float)cx, dy2 = s2->aimY[0] - (float)cy;
                if (sqrtf(dx2 * dx2 + dy2 * dy2) <= fovPix) inFov++;
            }
            // ★ v253：连这条文案也删掉（自瞄没开，纯占日志/二进制）
            (void)visN; (void)inFov;
        }
        // ★ v213.33：没目标就把注入的手指抬起来（不然真手指会被压住）
        if (_tDown) {
            RemoteCall *rcSBrel = (RemoteCall *)[[JFCore shared] rcSpringBoard];
            jfAimTouchEnd(rcSBrel);
            _tDown = NO;
            _tStage = _tMatOk ? 4 : 0;
        }
        if (++_lockMiss > 6) { _lockPawn = 0; _lockMiss = 0; }   // 连续 6 帧才断锁
        if (_touchDown && _aim && rcCV && now - _lastAimAt > 0.35) {
            {
                RemoteCall *rcSB3 = (RemoteCall *)[[JFCore shared] rcSpringBoard];
                if (rcSB3 && !jfUIAlive(rcSB3)) rcSB3 = nil;
                jfAimTouchEnd(rcSB3);      // ★ v228.48：抬起也走同一套（本进程 HID 优先）
                _touchDown = NO;
            }
        }
        return;
    }
    _lockMiss = 0;

    JFSlot *tgt = &_slots[best];
    if (_aimLock) _lockPawn = tgt->pawn;

    // ── 瞄准部位：**菜单/日志一直说的是 0=胸 1=头 2=脚 3=随机**，
    //   ★ v214.3：但这里以前是 0=头 1=胸 2=腹 —— 两套编号对不上，
    //   于是"选胸"实际瞄头、"选头"实际瞄胸（日志还写着"瞄胸"）。
    //   现在统一成菜单的说法：slot 里 aimY[0]=头骨、aimY[1]=胸骨、aimY[2]=脚。
    int part = _aimPart;
    if (part < 0 || part > 3) part = 0;
    if (part == 3) part = ((float)(rand() % 1000) / 10.0f < _aimHeadChance) ? 1 : 0;
    if (part == 1 && _aimHeadChance < 99.5f) {
        float roll = (float)(rand() % 1000) / 10.0f;
        if (roll > _aimHeadChance) part = 0;                    // 没 roll 中头就退到胸
    }
    float tx = tgt->scrX;
    float ty = (part == 1) ? tgt->aimY[0] : (part == 2 ? tgt->aimY[2] : tgt->aimY[1]);
    _aimTX = tx; _aimTY = ty; _aimHasTgt = YES;
    g_aimTgtStamp = CFAbsoluteTimeGetCurrent();
    _aimTgtVis = tgt->lastVis ? YES : NO;
    // ★ v224.4：把目标的世界坐标存下来（写视角用角度域算差，比屏幕像素稳）
    {
        float wp[3] = {0};
        // 目标世界坐标：hostTick 里已经算过并存在玩家表里，这里按 pawn 找回来
        _tgtWorldOk = NO;
        for (int pi = 0; pi < kMaxPlayers; pi++) {
            if (g_ps[pi].pawn == tgt->pawn && g_ps[pi].valid) {
                memcpy(_tgtWorld, g_ps[pi].pos, sizeof(_tgtWorld));
                _tgtWorldOk = YES;
                break;
            }
        }
        (void)wp;
    }

    // ★ v213.33：**绝对不写游戏视角**。
    //   视角角度是 ACE 的一致性校验项，跨进程改 ControlRotation/ViewRotation 等于自首。
    //   默认只走「外部 HID 触摸注入」（_aimTouch，读相机闭环标定，游戏内存一个字节都不写）。
    //   写视角那条**整条已删**（setAimWrite 永久焊死：不论谁调用一律 NO；
    //   菜单项也已移除）。自瞄只走不碰游戏进程的 HID 通道。
    if (_aim && gate) {
        RemoteCall *rcSB = (RemoteCall *)[[JFCore shared] rcSpringBoard];
        if ([self aimTouchStep:rcSB W:W H:H tx:tx ty:ty hasTgt:YES]) return;
        // ★ v224.4：**触摸不通就自动走"写视角"**（不再要求 rcCV 为空）。
        //   依据：peace-aim 把和平（真在跑的产品）的自瞄完整逆出来了 ——
        //   它就是「DarkSword 内核 RW + 页表翻译，直接写目标进程的 camera/PlayerController
        //   视角字段」，`atan2f` 算角度差、`hypotf` 在角度域判自瞄圈，写后回读校验。
        //   **全程没有 HID 触摸注入、没有陀螺仪驱动**。
        //   而我们一直把"写视角"默认关死（怕 ACE），只做 HID 触摸 —— 结果就是"自瞄没效果"。
        // ★ v228.69：**写视角这条路彻底删掉**（用户明确要求："不要写内存视角，其实也写不了"）。
        //   理由三条：
        //     ① ACE 对 ControlRotation/ViewRotation 做一致性校验，写它等于自首
        //     ② CodeV-2026-11-20-192805.ips 的 EXC_BAD_ACCESS / PAC 失败就是这条路崩的
        //     ③ 进程外写视角本来就要重新标定偏移，游戏一更新就废
        //   现在自瞄**只有一条注入路径**：`aimTouchStep`（HID 触摸，本进程 IOHID 优先）。
        // ★ v223.4：走到这里 = 有目标但一条注入路径都没成功，把致命原因摆出来
        {
            NSString *why2;
            if (![[JFCore shared] ready]) {
                why2 = @"KRW 没就绪（没起爆）→ HID 布桩写不进 SpringBoard";
            } else if (!rcSB) {
                why2 = @"SpringBoard RemoteCall 建不起来（先起爆/回前台再来）";
            } else if (!jfTouchSBReady()) {
                why2 = @"SpringBoard 里的 HID 布桩没就绪（点「触摸探针」看能不能动）";
            } else if (_aimSrc == 1) {
                why2 = @"陀螺仪通道在标定／失败（看 [自瞄/陀螺仪] 那几行；游戏内陀螺仪要开）";
            } else {
                why2 = @"触摸流没产生位移（相机标定未完成，看 [自瞄/触摸] 日志）";
            }
            [self aimWhyNot:why2];
        }
        return;
    }

    // 门控没开：瞄准线照画，手不动（源码也是"先锁再等门控"）
    if (!_aim || !rcCV || !gate) {
        // ★ v228.51：**门控为假时把原因说出来**（用户："自瞄就是没用，别犟"）。
        //   jf_run 49 里 `[自瞄] 锁定 #2` 出现了三次，但一条"按下/拖动"日志都没有 ——
        //   说明它卡在门控上直接 return 了，而门控是 `gate`：
        //   `gate = !anyMode ? YES : (_aimAlwaysMode || (_aimFireMode && firing) || (_aimScopeMode && scoped))`
        //   如果开了"开火自瞄"却没检测到开火 → gate=NO，永远不注入。
        if (_aim) {
            static int sGateLog = 0;
            if (sGateLog++ < 5)
                [self step:@"",
                      rcCV ? @"有" : @"无", gate ? @"YES" : @"NO",
                      firing ? @"YES" : @"NO", scoped ? @"YES" : @"NO",
                      _aimAlwaysMode ? @"✅" : @"⛔", _aimFireMode ? @"✅" : @"⛔", _aimScopeMode ? @"✅" : @"⛔"];
        }
        // ★ v228.25：**关自瞄/没门控 → 立刻摘掉瞄准线**。
        //   esp-diff 定位："用户没开射线却在屏幕中心看到一条绿线"——
        //   因为 `_aimHasTgt` 只在"找到目标后又丢了"时才清，关掉自瞄时不清，
        //   于是绿线永久冻结在最后一个目标点上。
        _aimHasTgt = NO;
        _aimTX = _aimTY = 0.f;
        _aimTgtVis = NO;
        if (_touchDown && rcCV && now - _lastAimAt > 0.35) {
            {
                RemoteCall *rcSB3 = (RemoteCall *)[[JFCore shared] rcSpringBoard];
                if (rcSB3 && !jfUIAlive(rcSB3)) rcSB3 = nil;
                jfAimTouchEnd(rcSB3);      // ★ v228.48：抬起也走同一套（本进程 HID 优先）
                _touchDown = NO;
            }
        }
        // ★ v213.33：注入的 HID 手指也必须抬起来
        if (_tDown && now - _tLastT > 0.20) {
            RemoteCall *rcSBrel = (RemoteCall *)[[JFCore shared] rcSpringBoard];
            jfAimTouchEnd(rcSBrel);
            _tDown = NO;
            _tStage = _tMatOk ? 4 : 0;
        }
        return;
    }

    CGFloat gw = W, gh = H;
    jfTouchWindowSize(rcCV, &gw, &gh);
    // ★ v219.0：画布 → 游戏窗口的换算抽到 JFProj.h（jfCanvasToGame，有单测）。
    //   以前这里是 kx=gw/W、ky=gh/H 内联，和指示点那条 W/gw 反向写法各写一遍，
    //   两边只要有一处写反，就是"瞄点偏一截/指示点反着走"。
    double gtxD = 0, gtyD = 0;
    jfCanvasToGame((double)W, (double)H, (double)gw, (double)gh, (double)tx, (double)ty, &gtxD, &gtyD);
    float gtx = (float)gtxD, gty = (float)gtyD;

    // ★ v228.48：**改用 `jfAimTouch*` 这套注入**（这才是能真正动起来的那条）。
    //
    //   原来这里用 `jfTouchAt(rc, …)`，它第一行就是
    //       `if (!rc || !rc.trojanMem) { *why = @"没有 RemoteCall"; return NO; }`
    //   零注入模式下 `rcCodeV` 拿不到 trojan 内存 → 永远 NO → 自瞄"一次都没注入过"
    //   （jf_run 47 里 `[自瞄] 锁定 #9` 出现了、但没有任何 '按下/拖动' 日志）。
    //
    //   而 `jfAimTouchBegin/Move/End`（JFTouch.m:1146）有**三级兜底**：
    //     ① `jfTouchLocalSetup()` —— **本进程** IOHID 派发（最可靠，根本不跨进程）
    //     ② `jfTouchSBStreamBegin(rcSB)` —— SpringBoard 回流
    //     ③ `jfTouchSBSetup` + 流式派发
    //   自瞄的校准流程一直用的就是这套，所以它才是"能动的那个"。
    if (!_touchDown) {
        _touchPt = CGPointMake(gw * 0.5, gh * 0.5);
        RemoteCall *rcSB = (RemoteCall *)[[JFCore shared] rcSpringBoard];
        if (rcSB && !jfUIAlive(rcSB)) rcSB = nil;
        NSString *twhy = nil;
        if (!jfAimTouchBegin(rcSB, _touchPt.x, _touchPt.y, &twhy)) {
            static int sBegLog = 0;
            if (sBegLog++ < 5)
                [self step:@"", twhy ?: @"(无原因)", (void *)rcSB];
            return;
        }
        {
            static int sBegOk = 0;
            if (sBegOk++ < 3)
                [self step:@"", (double)gw, (double)gh];
        }
        _touchDown = YES;
        _lastAimAt = now;
        _aimDevOver = 0.f;
        return;                                   // 按下这一帧先不动
    }

    float dx = gtx - (float)(gw * 0.5);
    float dy = gty - (float)(gh * 0.5);
    float dist = sqrtf(dx * dx + dy * dy);
    if (dist < 2.0f) { _lastAimAt = now; return; }

    // ★ v228.46：**注入限速**（用户账号进观察期后加的）。
    //   合成触摸事件（IOHIDEventCreateDigitizerFingerEvent）一直是外挂检测的重点特征，
    //   以前是每帧最多一次 moved（60Hz = 每秒 60 个事件）。现在每 0.12 秒最多一次（≈8Hz），
    //   手感上"跟手"几乎没差别（人手腕转动本来就是这个量级），但事件数降 7 倍。
    {
        static CFAbsoluteTime sLastMoved = 0;
        if (now - sLastMoved < 0.12) return;
        sLastMoved = now;
    }

    // ★ 源码控制律：每帧 nextPoint += (瞄准点 - 屏幕中心) / 平滑
    float sm = _aimSmooth;
    if (sm < 1.0f) sm = 1.0f;
    float stepX = dx / sm, stepY = dy / sm;

    // 变速幅度（源码 gAimRand：只调制这一帧走多快，不改方向）
    if (_aimRand > 0.5f) {
        _aimPhase += 0.12;
        float wob = 1.0f + sinf((float)_aimPhase) * (_aimRand / 100.f) * 0.12f;
        stepX *= wob;
        stepY *= wob;
    }
    // 偏差率（源码 gAimDev：锁定瞬间多推 dist×比例，0.22s 指数衰减）
    if (_aimDev > 0.5f && dist > 2.0f) {
        if (_aimDevOver < 0.01f && _devPawn != tgt->pawn)
            _aimDevOver = dist * (_aimDev / 100.f);
        _devPawn = tgt->pawn;
        _aimDevOver *= 0.92f;
        stepX += (dx / dist) * _aimDevOver / sm;
        stepY += (dy / dist) * _aimDevOver / sm;
    } else {
        _aimDevOver = 0.f;
    }

    if (stepX >  60.f) stepX =  60.f;
    if (stepX < -60.f) stepX = -60.f;
    if (stepY >  60.f) stepY =  60.f;
    if (stepY < -60.f) stepY = -60.f;

    CGPoint np = CGPointMake(_touchPt.x + stepX, _touchPt.y + stepY);
    np.x = MAX(1, MIN(gw - 1, np.x));
    np.y = MAX(1, MIN(gh - 1, np.y));

    {
        RemoteCall *rcSBm = (RemoteCall *)[[JFCore shared] rcSpringBoard];
        if (rcSBm && !jfUIAlive(rcSBm)) rcSBm = nil;
        if (jfAimTouchMove(rcSBm, np.x, np.y)) {
            _touchPt = np;
            _lastAimAt = now;
            static int sMovOk = 0;
            if (sMovOk++ < 5)
                [self step:@"",
                      (double)(np.x - stepX), (double)(np.y - stepY),
                      (double)np.x, (double)np.y, (double)stepX, (double)stepY];
        } else {
            static int sMovBad = 0;
            if (sMovBad++ < 5)
                [self step:@""];
        }
    }
}

- (void)setAimEnabled:(BOOL)v {
    if (_aim == v) return;
    _aim = v;
    if (!v) {
        _lockPawn = 0; _lockMiss = 0; _aimHasTgt = NO; _fireT = 0;
        if (_tDown) {
            RemoteCall *rcSBend = (RemoteCall *)[[JFCore shared] rcSpringBoard];
            jfAimTouchEnd(rcSBend);
            _tDown = NO;
            _tStage = _tMatOk ? 4 : 0;
        }
    }
    if (v) {
        // ★ v213.46：**绝不因为"打开自瞄"就允许写视角**。
        //   v213.32 这里写了 _aimWrite = YES，于是每次开自瞄都会回到"跨进程改 ViewRotation"那条路 ——
        //   CodeV-2026-11-20-192805.ips 的 EXC_BAD_ACCESS / PAC 失败就是这么来的（和 134746 那份同型）。
        // ★ v224.4：不再强制关（见 setAimWrite 的注释）
    }
    if (!v && _touchDown) {
        RemoteCall *rcCV = (RemoteCall *)[[JFCore shared] rcCodeV];
        {
            RemoteCall *rcSB4 = (RemoteCall *)[[JFCore shared] rcSpringBoard];
            if (rcSB4 && !jfUIAlive(rcSB4)) rcSB4 = nil;
            jfAimTouchEnd(rcSB4);          // ★ v228.48
        }
        _touchDown = NO;
    }
}
- (BOOL)aimEnabled { return _aim; }

// ★ v214.0：写视角彻底焊死。
//   现在全工程**没有任何地方写游戏内存**（v37 起：写视角无效且会把游戏弄死，代码已删除），
//   而它的入口就是这个属性。任何地方想打开它（菜单/旧配置/JSON 回填）都无效。
// ═══════════════════════════════════════════════════════════════
//  ★ v56：**保存 / 加载配置**（用户要求）
//    保存 = 把当前全部开关与滑条写进 NSUserDefaults
//    加载 = 读回来并套用（下次进游戏点「加载配置」就是上一份）
// ═══════════════════════════════════════════════════════════════
- (void)saveConfig {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setBool:_showHp forKey:@"jf_showHp"];
    [u setBool:[self showBone] forKey:@"jf_showBone"];
    [u setBool:_showDist forKey:@"jf_showDist"];
    [u setBool:_showLine forKey:@"jf_showLine"];
    [u setBool:_showBox forKey:@"jf_showBox"];
    [u setBool:_showName forKey:@"jf_showName"];
    [u setBool:_showArmor forKey:@"jf_showArmor"];
    [u setBool:_showWeapon forKey:@"jf_showWeapon"];
    [u setBool:_showAimHint forKey:@"jf_showAimHint"];
    [u setBool:_showCover forKey:@"jf_showCover"];
    [u setBool:_showGuide forKey:@"jf_showGuide"];
    [u setBool:_showWarn forKey:@"jf_showWarn"];
    [u setInteger:_style forKey:@"jf_style"];
    [u setDouble:_maxDist forKey:@"jf_maxDist"];
    [u setDouble:_warnRange forKey:@"jf_warnRange"];
    [u setDouble:_warnScale forKey:@"jf_warnScale"];
    [u setDouble:_drawScale forKey:@"jf_drawScale"];
    [u setDouble:_fps forKey:@"jf_fps"];
    [u setBool:[self ballEnabled] forKey:@"jf_ball"];
    [u synchronize];
}

- (void)loadConfig {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    if ([u objectForKey:@"jf_fps"] == nil) {
        return;
    }
    _showHp     = [u boolForKey:@"jf_showHp"];
    _showDist   = [u boolForKey:@"jf_showDist"];
    _showLine   = [u boolForKey:@"jf_showLine"];
    _showBox    = [u boolForKey:@"jf_showBox"];
    _showName   = [u boolForKey:@"jf_showName"];
    _showArmor  = [u boolForKey:@"jf_showArmor"];
    // ★ v266：**所有功能默认关闭**（用户要求）。已安装的老配置也一次性清成关。
    if (![u boolForKey:@"jf_allOffMigrated"]) {
        _showHp = _showArmor = _showName = _showDist = _showWeapon = NO;
        _showLine = _showBox = _showWarn = NO;
        const char *keys[] = {"jf_showHp","jf_showArmor","jf_showName","jf_showDist",
                              "jf_showWeapon","jf_showLine","jf_showBox","jf_showWarn",
                              "jf_showBone","jf_aim","jf_los","jf_antiRec",
                              "jf_showAimLine","jf_fovCircle","jf_showTouchPt","jf_showAimHint","jf_showCover","jf_showGuide"};
        for (int i = 0; i < 18; i++) [u setBool:NO forKey:[NSString stringWithUTF8String:keys[i]]];
        _showBone = NO; _aim = NO; _losEnable = NO; _antiRec = NO;
        _showAimLine = NO; _fovCircle = NO; _showTouchPt = NO;
        [u setBool:YES forKey:@"jf_allOffMigrated"];
        [u synchronize];
    }
    _showWeapon = [u boolForKey:@"jf_showWeapon"];   // ★ v266：默认全关由上面的迁移负责
    _showAimHint = [u boolForKey:@"jf_showAimHint"];
    _showCover = [u boolForKey:@"jf_showCover"];
    _showGuide = NO;   // ★ v280：触摸连线不搞了
    _showWarn   = [u boolForKey:@"jf_showWarn"];
    _maxDist = 999999.0f;     // ★ 全图（旧配置的绘制距离不再生效）
    _warnRange = 999999.0f;   // ★ 全图预警
    _style      = (int)[u integerForKey:@"jf_style"];
    if (_style < 0) _style = 0;
    if (_style > 2) _style = 2;
    _maxDist    = (float)[u doubleForKey:@"jf_maxDist"];
    _warnRange  = (float)[u doubleForKey:@"jf_warnRange"];
    _warnScale  = (float)[u doubleForKey:@"jf_warnScale"];
    _drawScale  = (float)[u doubleForKey:@"jf_drawScale"];
    if (_drawScale < 0.6f) _drawScale = 0.6f;
    if (_drawScale > 1.0f) _drawScale = 1.0f;           // ★ v238：上限 1
    _fps        = 60.0;   // ★ v295：绘制帧率固定 60（UI 滑条已去掉，旧配置的 120 一律忽略）
    [self setBallEnabled:[u boolForKey:@"jf_ball"]];
    [self start];
}

- (void)cycleAimPart {
    _aimPart = (_aimPart + 1) % 4;
}

- (void)touchProbe {
    JFCore *core = [JFCore shared];
    // ★ v155：不再往游戏进程里注入（一建 RemoteCall 游戏就没了）。
    //   触摸改走 SpringBoard 的 HID —— 先探路，把符号和解出来贴给我。
    RemoteCall *rcSB = (RemoteCall *)[core rcSpringBoard];
    if (!rcSB) {
        return;
    }
    jfTouchProbeSB(rcSB);
}

#pragma mark - 试画

- (void)trialDraw {
    JF_ESP_LOCK();
    [self trialDrawLocked];
    JF_ESP_UNLOCK();
}

- (void)trialDrawLocked {
    JFCore *core = [JFCore shared];

    // ★ v213.3：位图模式彻底停用（它会往游戏里建 RemoteCall，实测游戏被杀）
    if (_imgMode) {
        return;
    }

    // ★ v213.3：试画不依赖 ESP tick；这里也要把 SB 侧注册补上，否则本地注册空转、屏幕不亮
    if (_hostOn && jfHostReady() && !_hostRegRemote && [core ready]) {
        _hostRegRemote = YES;
        if (![self remoteRegisterCtx:jfHostContextId() level:jfHostWindowLevel() tag:@"宿主·A绘制"])
        [self remoteRegisterCtx:jfBallContextId() level:jfTouchWindowLevel() tag:@"宿主·B交互"];
    }

    // ★ v213.1：宿主模式不建 SB 窗口（那正是吃触摸的来源），直接在本进程宿主上画一帧
    if (_hostOn && jfHostReady()) {
        _hostTestUntil = CFAbsoluteTimeGetCurrent() + 8.0;
        jfHostBegin();
        jfHostSelfTest();
        jfHostCommit();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
        });
        return;
    }

    RemoteCall *rc = (RemoteCall *)[core rcSpringBoard];
    if (!rc) { [core logLine:@"   试画：SpringBoard 还没挂上，先点「只挂窗」"]; return; }
    // ★ v197：SB 换过进程就先换通道，别拿上一任 SB 的句柄去发消息（那是打挂新 SB 的经典方式）
    {
        int rp = [core sbPidNow];
        if (rp > 0 && rp != (int)rc.pid) {
            if (![core rebuildSpringBoardRC]) { [core logLine:@"   试画：通道重建失败"]; return; }
            rc = (RemoteCall *)[core rcSpringBoard];
            if (!rc) return;
        }
    }
    if (!jfUIAlive(rc)) { [core logLine:@"   试画：RemoteCall 已经哑了（重启 app 再来）"]; return; }

    jfSBHold();
    [core pinSpringBoardTarget];

    if (_hud.container && _hud.pid != (int)rc.pid) {
        memset(&_hud, 0, sizeof(_hud));
        memset(_slots, 0, sizeof(_slots));
        _slotCount = 0;
        _hudHidden = NO; _hudFailed = NO; _drawBroken = NO; _badTicks = 0; _slotFails = 0;
    }
    // ★ v197：试画是"只验窗口"的诊断路 —— 它自己造一个窗口 + 一条红条，不跑 tick。
    //   注意**不解除熔断**：熔断了就说明上一套 HUD 把 SB 带崩了，试画只是让你先确认
    //   "窗口这条路到底行不行"，不能让 tick 顺手又把整套 HUD 建起来（那就是注销循环）。
    //   真要恢复绘制：先看试画结果，再点「重载视图」。
    if (_hud.container == 0) _hudFailed = NO;

    if (!jfColorsReady(rc)) {
        jfSBRelease(); [core pinCodeVTarget]; return;
    }

    if (!_hud.container) {
        if (![self buildHUD:rc]) {
            jfSBRelease(); [core pinCodeVTarget];
            return;
        }
    }

    // 上一次试画的红条先藏掉，别一直挂在屏幕上（v148 就是它挡住了半屏）
    if (g_trialView && g_trialPid == (int)rc.pid) {
        jfUISetU64(rc, g_trialView, "setHidden:", 1);
        g_trialView = 0;
    }

    CGRect b = _hud.bounds;

    uint64_t v = [self newChild:rc parent:0 cls:"UIView"];
    if (v) {
        if (g_col.red) jfUISetU64(rc, v, "setBackgroundColor:", g_col.red);
        CGFloat w = b.size.width * 0.5, h = 12;
        BOOL fr = jfUISetRect(rc, v, "setFrame:",
                              CGRectMake((b.size.width - w) * 0.5, b.size.height * 0.5 - h * 0.5, w, h));
        BOOL hid = jfUISetU64(rc, v, "setHidden:", 0);
        uint64_t sp = jfUIGetObj(rc, v, "superview");
        g_trialView = v; g_trialPid = (int)rc.pid;

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(0, 0), ^{
            JF_ESP_LOCK();
            RemoteCall *rc2 = (RemoteCall *)[[JFCore shared] rcSpringBoard];
            if (rc2 && g_trialView && g_trialPid == (int)rc2.pid) {
                jfUISetU64(rc2, g_trialView, "setHidden:", 1);
                g_trialView = 0;
            }
            JF_ESP_UNLOCK();
        });
    }

    jfSBRelease();
    [core pinCodeVTarget];
}

#pragma mark - 转向 / 重载

// 场景是竖的、我们转了 90° 才对上；如果差 180°（左右颠倒），按一下这个就翻过来
- (void)cycleRotation {
    JF_ESP_LOCK();
    JFCore *core = [JFCore shared];
    RemoteCall *rc = (RemoteCall *)[core rcSpringBoard];
    if (!rc || !_hud.container) {
        _hud.rot = (_hud.rot == 90) ? 270 : 90;
        jfHostSetRotation(_hud.rot);   // ★ v213.1：宿主模式没有 SB 容器，旋转落到本进程宿主
        JF_ESP_UNLOCK();
        return;
    }
    _hud.rot = (_hud.rot == 90) ? 270 : 90;
    jfHostSetRotation(_hud.rot);
    jfSBHold();
    [core pinSpringBoardTarget];
    BOOL ok = jfUIHUDFitCanvas(rc, &_hud, _hud.rot);
    jfSBRelease();
    [core pinCodeVTarget];
    JF_ESP_UNLOCK();
}

- (void)cycleBoxWidth {
    if (_widthRatio < 0.40f)      _widthRatio = 0.45f;
    else if (_widthRatio < 0.50f) _widthRatio = 0.55f;
    else                          _widthRatio = 0.36f;
    // 宽度变了 → 下一帧全部重算（把 lastFrame 清掉即可）
    for (int i = 0; i < kMaxSlots; i++) _slots[i].lastFrame = CGRectNull;
}

// 画糊了/想重来：把槽位全丢掉，下一帧重新建（窗口保留）
- (void)reloadViews {
    JF_ESP_LOCK();
    RemoteCall *rc = [self sbIfFresh];
    if (rc && _hud.container) {
        jfSBHold();
        for (int i = 0; i < kMaxSlots; i++) {
            if (_slots[i].box) jfUISetU64(rc, _slots[i].box, "setHidden:", 1);
            memset(&_slots[i], 0, sizeof(_slots[i]));
        }
        jfSBRelease();
    }
    _slotCount = 0;
    _drawBroken = NO; _badTicks = 0; _slotFails = 0; _hudFailed = NO;
    // ★ v206：位图通道也一起重来（用户点「重载视图」= 明确要求再画一次）
    {
        RemoteCall *r2 = [self sbIfFresh];
        if (r2 && jfUIAlive(r2)) jfImgHide(r2, &_img);
    }
    jfImgDetach(&_img);
    _img.ok = 0; _imgDead = NO; _imgFailT = 0; _imgMiss = 0; _imgSlow = 0;
    // ★ v197：这是"用户主动要求再试一次"的唯一入口 —— 熔断器在这里放行一次。
    //   只放一次：重建之后如果 SB 又在我们挂视图时死掉，会再熔断（不会变成注销循环）。
    if (_holdByRespawn) {
        _holdByRespawn = NO;
        _rearm = YES;
    }
    JF_ESP_UNLOCK();
}

- (BOOL)diedByHUD { return _holdByRespawn; }

#pragma mark - 开关

// ── v162：视线开关 / 推送频率 / 逐帧体检 ─────────────────────────
- (void)toggleLos {
    _losEnable = !_losEnable;
    if (!_losEnable) memset(g_los, 0, sizeof(g_los));
}

- (BOOL)losEnabled { return _losEnable; }

- (void)cyclePushHz {
    // 手动锁定：60 → 45 → 30 → 20 → 12 → 自动
    _pushHzManual = YES;
    if (_pushHz >= 59.0)      _pushHz = 45.0;
    else if (_pushHz >= 44.0) _pushHz = 30.0;
    else if (_pushHz >= 29.0) _pushHz = 20.0;
    else if (_pushHz >= 19.0) _pushHz = 12.0;
    else { _pushHzManual = NO; _pushHz = 30.0; }
}

// 一次体检：把这一帧的相机/第一个玩家/投影数全打出来。
// 「框跟不上」下次复发时，这一行就能告诉我们是相机没更新、位置没更新，还是投影算错。
- (void)dumpFrameDiag {
    JFCore *core = [JFCore shared];
    float cam[3] = {0}, rot[3] = {0}, fov = 90;
    BOOL camOK = [core readCameraLoc:cam rot:rot fov:&fov];
    JFPlayerData ps[4]; memset(ps, 0, sizeof(ps));
    int n = [core readPlayersInto:ps max:4];
    // ★ v227.0：带上"命中第几层"和"验收闸是否放行"—— 以后再看"框跟着视角动"就知道
    //   是链断在某层（相机没更新）还是闸放过了假相机（loc=0 那种）。
    for (int i = 0; i < n; i++) {
        if (!ps[i].valid) continue;
        if (!ps[i].local && camOK) {
            float hw[3] = { ps[i].pos[0], ps[i].pos[1], ps[i].pos[2] + kCharHalf };
            float fw[3] = { ps[i].pos[0], ps[i].pos[1], ps[i].pos[2] - kCharHalf };
            float hx=0, hy=0, fx=0, fy=0, d1=0, d2=0;
            BOOL b1 = jfW2S(hw, cam, rot, _tanH, _tanV, _hud.bounds.size.width, _hud.bounds.size.height, &hx, &hy, &d1);
            BOOL b2 = jfW2S(fw, cam, rot, _tanH, _tanV, _hud.bounds.size.width, _hud.bounds.size.height, &fx, &fy, &d2);
        }
    }
}

// v184：开关真正生效 —— 关掉就把对应子视图藏起来（每个槽一条消息，只在切的那一下发）
// ★ v266：宿主模式（hostTick）下，legacy 的槽位 UIView/UILabel **全部藏掉**。
//   截图里"两遍武器 / 两遍距离 / 突脸大框"就是这些旧视图（s->box/outline/layer/weapon/dist…）
//   还挂在屏幕上，和 host 文本/方框叠在一起。宿主只认 host 画布。
- (void)jfHideLegacySlots {
    RemoteCall *rc = [self sbIfFresh];
    if (!rc || !jfUIAlive(rc)) return;
    JF_ESP_LOCK();
    // ★ v268：藏整个 legacy 容器 —— 里面的槽位/骨骼点/血条/名字/距离/武器全跟着藏，
    //   比逐个补洞可靠（probe/试画建的容器也一起藏）。
    if (_hud.container) jfUISetU64(rc, _hud.container, "setHidden:", 1);
    for (int i = 0; i < kMaxSlots; i++) {
        JFSlot *sl = &_slots[i];
        uint64_t vs[8] = { sl->box, sl->layer, sl->outline, sl->outlineSh,
                           sl->warn, sl->warnLab, sl->nameA, sl->distA };
        for (int k = 0; k < 8; k++) if (vs[k]) jfUISetU64(rc, vs[k], "setHidden:", 1);
        for (int k = 0; k < 19; k++) if (sl->boneDots[k]) jfUISetU64(rc, sl->boneDots[k], "setHidden:", 1);
        sl->shown = 0; sl->outlineShown = 0; sl->distAShown = 0;
    }
    JF_ESP_UNLOCK();
}

- (void)hideInAllSlots:(uint64_t (^)(JFSlot *s))pick on:(BOOL)hidden {
    RemoteCall *rc = [self sbIfFresh];      // ★ v197：pid 对不上就别发（那是往死进程发消息）
    if (!rc || !jfUIAlive(rc)) return;
    JF_ESP_LOCK();
    for (int i = 0; i < kMaxSlots; i++) {
        uint64_t v = pick(&_slots[i]);
        if (v) jfUISetU64(rc, v, "setHidden:", hidden ? 1 : 0);
    }
    JF_ESP_UNLOCK();
}

- (void)setShowArmor:(BOOL)v {
    if (_hostOn && !_imgMode) {        // ★ v267：宿主模式先藏 legacy，再更新状态
        _showArmor = v;
        [self jfHideLegacySlots];
        return;
    }
    if (_showArmor == v) return;
    _showArmor = v;
    if (_hostOn && !_imgMode) { [self jfHideLegacySlots]; return; }   // ★ v266
    for (int i = 0; i < kMaxSlots; i++) _slots[i].lastSh = -1;
    [self hideInAllSlots:^uint64_t(JFSlot *s){ return s->ar; } on:!v];
}
- (BOOL)showArmor { return _showArmor; }

- (void)setShowName:(BOOL)v {
    if (_hostOn && !_imgMode) {        // ★ v267：宿主模式先藏 legacy，再更新状态
        _showName = v;
        [self jfHideLegacySlots];
        return;
    }
    if (_showName == v) return;
    _showName = v;
    if (_hostOn && !_imgMode) { [self jfHideLegacySlots]; return; }   // ★ v266
    for (int i = 0; i < kMaxSlots; i++) _slots[i].lastNameLen = -1;
    [self hideInAllSlots:^uint64_t(JFSlot *s){ return s->name; } on:!v];
}
- (BOOL)showName { return _showName; }

- (void)setShowDist:(BOOL)v {
    if (_hostOn && !_imgMode) {        // ★ v267：宿主模式先藏 legacy，再更新状态
        _showDist = v;
        [self jfHideLegacySlots];
        return;
    }
    if (_showDist == v) return;
    _showDist = v;
    if (_hostOn && !_imgMode) { [self jfHideLegacySlots]; return; }   // ★ v266
    for (int i = 0; i < kMaxSlots; i++) _slots[i].lastDistM = -1;
    [self hideInAllSlots:^uint64_t(JFSlot *s){ return s->dist; } on:!v];
}
- (BOOL)showDist { return _showDist; }

- (void)setShowHp:(BOOL)v {
    if (_hostOn && !_imgMode) {        // ★ v267：宿主模式先藏 legacy，再更新状态
        _showHp = v;
        [self jfHideLegacySlots];
        return;
    }
    if (_showHp == v) return;
    _showHp = v;
    if (_hostOn && !_imgMode) { [self jfHideLegacySlots]; return; }   // ★ v266
    for (int i = 0; i < kMaxSlots; i++) _slots[i].lastHp = -1;
    [self hideInAllSlots:^uint64_t(JFSlot *s){ return s->hp; } on:!v];
    [self hideInAllSlots:^uint64_t(JFSlot *s){ return s->hbBg; } on:!v];
}

// ── v184：射线 / 预警 / 过录屏 ──────────────────────────────────
- (void)setShowAimLine:(BOOL)v {
    _showAimLine = v;
    if (!v && _aimLineShown && _aimLine) {
        RemoteCall *rc = [self sbIfFresh];
        if (rc && jfUIAlive(rc)) {
            JF_ESP_LOCK();
            jfUISetU64(rc, _aimLine, "setHidden:", 1);
            JF_ESP_UNLOCK();
        }
        _aimLineShown = 0;
    }
}
- (BOOL)showAimLine { return _showAimLine; }

- (void)setAimSelect:(int)v {
    if (v < 0) v = 0;
    if (v > 2) v = 2;
    _aimSel = v;
}
- (int)aimSelect { return _aimSel; }

- (void)cycleAimSelect {
    [self setAimSelect:(_aimSel + 1) % 3];
}

// 方框 = 卡片外框（描边）。关掉只是不画那圈边框，卡片里的字/血条还在。
- (void)setShowBox:(BOOL)v {
    if (_showBox == v) return;
    _showBox = v;
    if (_hostOn && !_imgMode) { [self jfHideLegacySlots]; return; }   // v268
    if (_hostOn && !_imgMode) { [self jfHideLegacySlots]; return; }   // ★ v266：不再显示 legacy 大框
    RemoteCall *rc = [self sbIfFresh];
    // ★ v197：以前这里只把描边宽度设成 0 —— 卡片里的**队伍色块 / 上边线 / 分隔线**没人管，
    //   所以关掉「方框」以后屏幕上还留着"一块红 + 两条白线"。现在这几块跟着一起藏。
    if (rc && jfUIAlive(rc)) {
        JF_ESP_LOCK();
        for (int i = 0; i < kMaxSlots; i++) {
            JFSlot *s = &_slots[i];
            if (s->layer) jfUISetDouble(rc, s->layer, "setBorderWidth:", v ? 1.0 : 0.0);
            uint64_t parts[3] = { s->teamBar, s->edgeTop, s->edgeDiv };
            for (int k = 0; k < 3; k++)
                if (parts[k]) jfUISetU64(rc, parts[k], "setHidden:", v ? 0 : 1);
            // ★ v205：方框本身的显示/隐藏
            if (s->outline) jfUISetU64(rc, s->outline, "setHidden:", v ? 0 : 1);
            if (s->outlineSh) jfUISetU64(rc, s->outlineSh, "setHidden:", v ? 0 : 1);
            s->outlineShown = v ? 1 : 0;
        }
        JF_ESP_UNLOCK();
    }
    for (int i = 0; i < kMaxSlots; i++) _slots[i].lastFrame = CGRectNull;   // 下一帧重摆
}
- (BOOL)showBox { return _showBox; }

- (void)setStyle:(int)v {
    if (v < 0) v = 0;
    if (v > 2) v = 2;
    if (_style == v) return;
    _style = v;
    // 强制下一帧重摆（每个槽的 styleShown 置成"未知"，分支里会重新露/藏）
    for (int i = 0; i < kMaxSlots; i++) _slots[i].styleShown = -2;
}
- (int)style { return _style; }

- (void)setShowWeapon:(BOOL)v {
    if (_showWeapon == v) return;
    _showWeapon = v;
    if (_hostOn && !_imgMode) { [self jfHideLegacySlots]; return; }   // v268
    for (int i = 0; i < kMaxSlots; i++) _slots[i].lastWeapon = -1;
    // ★ v260：宿主模式只画 host 文本；legacy 的武器 UILabel 永远隐藏，
    //   不然开手持会把它显示出来 → 屏幕上同一把武器出现两遍。
    [self hideInAllSlots:^uint64_t(JFSlot *s){ return s->weapon; } on:YES];
}
- (BOOL)showWeapon { return _showWeapon; }

- (void)setShowAimHint:(BOOL)v { _showAimHint = v; }
- (BOOL)showAimHint { return _showAimHint; }

- (void)setShowCover:(BOOL)v { _showCover = v; }
- (BOOL)showCover { return _showCover; }

- (void)setShowGuide:(BOOL)v { _showGuide = v; }
- (BOOL)showGuide { return _showGuide; }

- (void)setShowLine:(BOOL)v {
    if (_showLine == v) return;
    _showLine = v;
    if (!v) [self hideInAllSlots:^uint64_t(JFSlot *s){ return s->line; } on:YES];
    for (int i = 0; i < kMaxSlots; i++) { _slots[i].lineShown = 0; _slots[i].lineLastL = -1; }
}
- (BOOL)showLine { return _showLine; }

- (void)setShowWarn:(BOOL)v {
    if (_showWarn == v) return;
    _showWarn = v;
    if (!v) {
        [self hideInAllSlots:^uint64_t(JFSlot *s){ return s->warn; } on:YES];
        [self hideInAllSlots:^uint64_t(JFSlot *s){ return s->warnLab; } on:YES];
    }
    for (int i = 0; i < kMaxSlots; i++) {
        _slots[i].warnShown = 0; _slots[i].warnLabShown = 0;
        _slots[i].warnLastVis = -1; _slots[i].warnLastM = -1;
    }
}
- (BOOL)showWarn { return _showWarn; }

- (void)setWarnRange:(float)v {
    if (v < 10) v = 10; if (v > 300) v = 300;
    _warnRange = v;
}
- (float)warnRange { return _warnRange; }
- (void)setWarnScale:(float)v {
    if (v < 0.3f) v = 0.3f; if (v > 2.0f) v = 2.0f;
    _warnScale = v;
}
- (float)warnScale { return _warnScale; }
- (void)setDrawScale:(float)v {
    if (v < 0.6f) v = 0.6f; if (v > 1.0f) v = 1.0f;   // ★ v238：绘制大小上限改 1
    _drawScale = v;
}
- (float)drawScale { return _drawScale; }

// 过录屏：把容器搬进 / 搬出 secure 画布。
// ★ 默认开。失败（比如 SpringBoard 那边建不出 UITextField 画布）就自动退回"不防"，
//   因为"画不出来"比"被录到"严重得多 —— 宁可见光，也不能没框。
- (void)setAntiRecord:(BOOL)v {
    _antiRec = v;
    // ★ v224.9：**菜单开关以前走的是老 HUD 路径** —— `_hud.container` 在宿主模式下
    //   永远是 0，所以 setAntiRecord 只打一行"排队开"就 return 了，
    //   `jfSecureSetEnabled`（宿主窗那套）**从来没被调用过**。
    //   这就是"防录屏开关打开了但截图照样能看到"的直接原因。
    jfSecureSetEnabled(v ? YES : NO);
    if (_hostOn) return;        // 宿主模式不用再走老 HUD 那套

    RemoteCall *rc = [self sbIfFresh];
    if (!rc || !jfUIAlive(rc)) {
        return;
    }
    if (!_hud.container) {
        return;
    }
    NSString *why = nil;
    JF_ESP_LOCK();
    BOOL ok = jfUIHUDSecureSet(rc, &_hud, v ? 1 : 0, &why);
    JF_ESP_UNLOCK();
    if (ok) {
    } else {
        // 开失败：标记成关，别每帧重试（每试一次都是一串远程搬家）
        if (v) _antiRec = NO;
        _antiFail++;
    }
}
- (BOOL)antiRecord { return _antiRec; }

// v184：帧率档位（没有 10fps；屏幕多少帧就多少帧）
- (void)cycleFps {
    static const double steps[] = { 60, 90, 120 };   // v185：苹果最高 120，不玩 144
    double cur = _fps;
    int idx = 0;
    for (int i = 0; i < 3; i++) if (fabs(steps[i] - cur) < 1.0) { idx = i; break; }
    double f = steps[(idx + 1) % 3];
    self.fps = f;
}

- (void)start {
    // ★ v214.6：第一次起来时把上次保存的配置读回来（"下次打开游戏还能继续用"）
    if (_running) return;
    // ★ v214.3：这里才判 GPU —— init 的时候宿主窗还没建（g_gpuOK 还是 0），
    //   在 init 里判会永远拿到"没 GPU"，于是 Metal 明明通了还按 45 帧跑。
    if (_fps < 60.0) _fps = 60.0;
    // ★ v214.9：**进 start 先把旧 timer 杀干净**（201 帧/秒就是重复 timer 叠出来的）
    if (_timer) { dispatch_source_cancel(_timer); _timer = nil; }
    static int sStarts = 0;
    sStarts++;

    _running = YES;
    _drawBroken = NO;
    _badTicks = 0;
    // ★ v213.1：宿主是"ds_run 前建好、之后只画"；正常 JFCore 已调过，这里补一次
    if (_hostOn && !_hostPrepared) [self hostPrepare];
    if (_hostTestUntil <= 0) _hostTestUntil = CFAbsoluteTimeGetCurrent() + 8.0;
    // ★ v187：不再"自己去找世界"。流水线只跑一次：挂游戏 → 找世界 → 成功 → 起画。
    //   成功之后再丢（游戏重启/SB 注销）就只报错，不重试 —— 用户明确要求别反复重试。
    {
        JFCore *c = [JFCore shared];
        if (![c attachedNow] || ![c uworldAddr]) {
            [self step:@""];
        }
    }
    _statT = 0; _statMsgs = g_jfMsgCalls;
    _q = dispatch_queue_create("jf.esp", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(_q, "jf.esp", (void *)1, NULL);
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _q);
    uint64_t interval = (uint64_t)(NSEC_PER_SEC / MAX([self tickHz], 1.0));   // ★ v221.0
    dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, 0), interval, interval / 4);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_timer, ^{ @autoreleasepool { [weakSelf tick]; } });
    dispatch_resume(_timer);
}

- (void)stop {
    if (!_running) return;
    _running = NO;
    if (_touchDown) {
        RemoteCall *rcCV = (RemoteCall *)[[JFCore shared] rcCodeV];
        {
            RemoteCall *rcSB4 = (RemoteCall *)[[JFCore shared] rcSpringBoard];
            if (rcSB4 && !jfUIAlive(rcSB4)) rcSB4 = nil;
            jfAimTouchEnd(rcSB4);          // ★ v228.48
        }
        _touchDown = NO;
    }
    if (_timer) { dispatch_source_cancel(_timer); _timer = nil; }
    dispatch_queue_t q = _q;
    void (^teardown)(void) = ^{
        if (_hostOn) { jfHostBegin(); jfHostCommit(); }   // 清掉宿主最后一帧
        [self destroyViews];
    };
    if (q && !dispatch_get_specific("jf.esp")) {
        _q = nil;
        dispatch_sync(q, teardown);
    } else {
        teardown();
    }
}

- (void)setFps:(double)fps {
    if (fps < 1) fps = 1;
    if (fps > 120) fps = 120;   // v185：上限 120（iPhone ProMotion 就是 120）
    _fps = fps;
    // ★ v221.0：超过 60 只会白烧 CPU（提交已限 33~50Hz），第一次设高时说明一下
    if (fps > 60.0) {
        static int sLogged60 = 0;
        if (!sLogged60) {
            sLogged60 = 1;
            [self step:@"",
                  fps];
        }
    }
    BOOL was = _running;
    if (was) { [self stop]; [self start]; }
}

- (double)fps { return _fps; }
- (BOOL)running { return _running; }

@end
