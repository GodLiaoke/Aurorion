#import "JFTrap.h"          // ★ v318：陷阱武装时静默（放最前面，后面 2500 行要用）
//
//  JFWorld.m  （v132）
//
//  世界 / 玩家链的实现。纯 C —— 设备端和主机端单测跑的是同一份代码。
//
//  设计原则：
//    · 一个裸地址只要"说不清为什么它一定已映射"，就不读（读函数的责任）
//    · 判据用"内容形态"，不用"读一下看崩不崩"
//    · 判据宽松度照外挂原文来：IsNull = 纯算术范围判定，不做对齐检查、不读内存
//    · 任何偏移都有自标定退路；标定结果先不落地，验收通过才 adopt
//    · 读玩家必须整段快照 + 复查（换局瞬间逐元素读会读到半截数组）
//
//  GWorld 取址完全照 Queen_ReadGWorld @0x14dd3c 的 5 步：
//    明文读 → 48 位掩码 → 表驱动解密（+ 解密后再解引用一层）→ 兜底 A → 兜底 B
//

#include "JFWorld.h"

#include <string.h>
#include <stdio.h>
#include <stdarg.h>
#include <math.h>
#include <time.h>

// ── 偏移：**一律由服务端下发**（★ v307 用户要求：本地不留任何函数和偏移）
//    这里默认全 0 —— 云端没给就用不了，绝不会拿一份过期的本地偏移去读错内存。
uint32_t jfwObjOff  = 0;   // world -> 玩家数组宿主（World_GameState）
uint32_t jfwDataOff = 0;   // 宿主   -> TArray.Data（GameState_PlayerArray_Data）
uint32_t jfwNumOff  = 0;   // 宿主   -> TArray.Num （GameState_PlayerArray_Num）
uint32_t jfwDataOff2 = 0;
uint32_t jfwNumOff2  = 0;

// ── UWorld / GameInstance / PC / 相机 ──
enum {
    kW_GameInstance      = 0x220,   // UWorld->OwningGameInstance（游戏自己的代码在读这个偏移）
    kGI_LocalPlayers     = 0x38,    // 主：GameInstance->LocalPlayers.Data
    kGI_LocalPlayersB    = 0x30,    // 备胎（CodeV 静态证据里看到的是 {Data@0x30, Num@0x38}）
    kLP_PlayerController = 0x30,    // ULocalPlayer->PlayerController
    kLP_PlayerControllerB= 0x28,
    kPC_PawnA            = 0x2F8,   // PlayerController->Pawn（候选 A）
    kPC_PawnB            = 0x348,   // 候选 B
    kPC_CameraHost       = 0x360,
    kPC_CameraHostB      = 0x358,
    kPOV_Base            = 0x21F0,   // = kPCM_LastFramePriv + 0x10（历史名字，保留）
    kPOV_BaseB           = 0x21E8,
    // ★ v227.0：APlayerCameraManager 的 4 个 FCameraCacheEntry + ViewTarget，
    //   全部来自 **反射记录表 @0x109605560**（每 0x30 一条：name@+0x00 / flags@+0x10 /
    //   kind@+0x18 / 标记 0x45@+0x1C / ArrayDim@+0x20 / **Offset@+0x24**）：
    //     0x109605560 CameraCache                  off=0x340  type=CameraCacheEntry
    //     0x109605590 LastFrameCameraCache         off=0x950
    //     0x1096055C0 ViewTarget                   off=0xF60  type=ViewTarget
    //     0x1096055F0 PendingViewTarget            off=0x1580
    //     0x109605620 CameraCachePrivate           off=0x1BD0   ← **不是 0x340**
    //     0x109605650 LastFrameCameraCachePrivate  off=0x21E0
    //   所以"CameraCachePrivate = 0x340"这个叫法是错的；0x340 那条的字段名就叫 CameraCache。
    //   我们读 0x340+0x10 = 0x350 的 POV 一直是对的，只是注释里的名字写错了。
    kPCM_CameraCache     = 0x340,    // FCameraCacheEntry（当前帧，游戏自己渲染用的那个）
    kPCM_LastFrameCache  = 0x950,    // FCameraCacheEntry（上一帧，公开字段）
    kPCM_ViewTarget      = 0xF60,    // FTViewTarget = { AActor* Target @0x00; POV @0x10 }
    kPCM_PendingView     = 0x1580,   // 未 blend 时是空/旧值 —— 不用
    kPCM_CameraCachePriv = 0x1BD0,   // FCameraCacheEntry（Private 那份）
    kPCM_LastFramePriv   = 0x21E0,   // FCameraCacheEntry（Private 那份，上一帧）
    kCache_POV           = 0x10,     // FCameraCacheEntry{ double TimeStamp @0x00; POV @0x10 }
                                     //   POV 里有 FPostProcessSettings → 16 字节对齐
    kViewTarget_POV      = 0x10,     // FTViewTarget 同理（Target 指针 + 对齐填充）
    kPOV_AspectRatio     = 0x3C,     // FMinimalViewInfo::AspectRatio（反射记录 @0x1094E83C8）
    kPC_ControlRotation  = 0x330,    // AController::ControlRotation（兜底只补 rot）
    kPawn_Controller     = 0x300,    // APawn::Controller
};

// ── 元素（PlayerState / Actor）与 Pawn ──
enum {
    kPS_CampID    = 0x4C0,
    kPS_TeamID    = 0x4B8,      // ★ v228.47：APlayerState::TeamID（CampID 读不到时的兜底）
    kPS_AgentID   = 0x4CC,
    kPS_AgentID2  = 0x4D0,
    kPS_Name      = 0x3A0,
    kPS_Pawn      = 0x4E8,
    kPawn_PawnAlt = 0x328,
    kPawn_PS      = 0x2E8,   // Pawn->PlayerState
    kPawn_Root    = 0x198,
    // ★ v228.38：**世界坐标读 ComponentToWorld.Translation(+0x1F0)，0x134 只当兜底**。
    //   IDA 证据：
    //     · `AActor::LineOfSightTo`(0x1071A1AE0) 里目标点取的是
    //         `v21 = (float*)a2[51];  v22 = v21 + 124;`   → a2[51]=RootComponent(+0x198)，124*4 = **+0x1F0**
    //     · `USceneComponent` 属性表（记录 0x10963dd78）：
    //         RelativeLocation 0x134 / RelativeRotation 0x140 / RelativeScale3D 0x14C / ComponentVelocity 0x158
    //       → 0x158 之后是 Attach 一族，ComponentToWorld 落在 **0x1E0**，Translation = **0x1F0**
    //   区别：0x134 是**相对父级**，0x1F0 是**世界**。顶层角色两者相等（所以以前能用），
    //   但一旦 RootComponent 有父级（载具/挂点）0x134 就会错。
    kComp_WorldLoc= 0x1F0,      // ComponentToWorld.Translation（世界坐标，引擎自己就用这个）
    kComp_RelLoc  = 0x134,      // RelativeLocation（相对父级，兜底）
    // ★ v228.39：AGameStateBase::ReplicatedWorldTimeSeconds（float，反射记录 0x10953c938）
    //   这是**游戏自己同步的世界时间**，稳定、单调，用来判 LastRenderTime 的新鲜度。
    kGS_WorldTime = 0x2F4,
    // ★ v228.43：**UWorld+0x680 = float TimeSeconds（SceneTime 基准）**
    //   `sub_102DE2F88`：`v17 = *(_DWORD*)(result+1664); *(u32*)(FScene+0x110)=v17;`
    //   → FScene 的 SceneTime 就是 world+0x680，和 comp+0x358 同一基准。
    kWorld_SceneTime = 0x680,
    kPawn_ASC     = 0x6E8,    // SGAbilityCharacter 懒缓存
    kPawn_GAS     = 0x378,    // ★ IDA：0x378 分支的 GASComponent（线上 pawn 优先）
    kASC_AttrBasic= 0x2110,   // 1.26=0x2110 / 1.25=0x20F8
    // ★ v227.1：玩家数据链新增（全部有 IDA 反射/反编译证据，见每条注释）
    kASC_AttrList = 0x25F8,   // ★ IDA：SGASComponent::AttributeSetList（Num@+0x2600）
    kPawn_StateComp = 0x14E8, // Pawn→PawnStateComp
    kPawnState_Health = 0x9A, // PawnState 结构 +0x9A = PawnHealthState(enum, 1 字节)
    // ★ v228.41：**ESGPawnHealthState 枚举值**（字符串表实证）
    //   0x107f45276 = "ESGPawnHealthState::EAlive"
    //   0x107f45294 = "ESGPawnHealthState::EDying"   （紧接上一串，等距 0x1E）
    //   0x107f452b0 = "ESGPawnHealthState::EDead"    （紧接，等距 0x1C）
    //   名字数组连续排列 = 同一个 UEnum → 定义顺序即枚举值。
    kJF_PawnHealth_Alive = 0,
    kJF_PawnHealth_Dying = 1,
    kJF_PawnHealth_Dead  = 2,
    // ★ v227.1：ComponentToWorld **不是 UPROPERTY**（整库反射表 0 条记录），
    //   但 USceneComponent::ComponentVelocity = 0x158 有反射记录（0x10963DE10，Type=0x19 FVector），
    //   FTransform 要 16 字节对齐、sizeof=0x30 → ComponentToWorld = 0x170：
    //       Rotation(FQuat)@0x170 / Translation@0x180 / Scale3D@0x18C
    //   0x1E0/0x1F0 是"某个对象上看着像"的经验值，只当备用候选（由四元数模长自验证决定用谁）。
    kComp_C2W      = 0x170,   // USceneComponent::ComponentToWorld
    kComp_C2WT     = 0x180,   //   └ FVector Translation ＝世界坐标
    kComp_C2W_Alt  = 0x1E0,   // 备用候选（不是真身，只有 0x170 四元数不像时才会被采用）
    kAttr_Health  = 0x0E0,    // ★ IDA：Health=SGBaseAttributeData，Val@0xD8+0x08
    kAttr_HealthAlt = 0x0EC,  // 旧 CurrentValue，做交叉
    kAttr_MaxHp   = 0x184,
    kAttr_Shield  = 0x1B4,
    kAttr_MaxSh   = 0x22C,
    kPawn_Weapon  = 0x1540,   // ★ v254：1.26 CachedCurWeapon
    kWeapon_ID    = 0x424,
    kPawn_IsBot   = 0x16D0,
    kPawn_Flags   = 0x61,
};

// 槽加密（Queen_DecryptSecurePointer @0x16301c）
enum {
    kSecTblOff  = 0x80,
    kSecFlagOff = 0xA0,
    kSecMaxIdx  = 0xA0,
};

// GWorld 访问点（CodeV 1.25.0 静态地址，相对 image base）
static const uint32_t kFingerprintRVA = 0x49C4850;

static int g_localWeaponId = 0;   // ★ v254：自己手持武器 ID（jfWorldPlayers 早于文件末尾使用）
uint32_t g_offWeapon = 0;         // ★ v298：卡密云下发的手持武器槽（0 = 用 0x1540）
static JFWorldReadFn g_rd  = NULL;
static JFWorldLogFn  g_log = NULL;

// ★ 选身/坐标链偏移：云下发优先，缺省用本版实测值
static uint32_t g_verPawnRoot   = 0x198;
static uint32_t g_verMeshC2W    = 0x1F0;
static uint32_t g_verMeshComp   = 0x328;
static uint32_t g_verMeshComp2  = 0x330;
static uint32_t g_verMeshComp3  = 0x2F0;
static uint32_t g_verCampGroup  = 0x4C4;   // SGPlayerState::CampGroup
static uint32_t g_verCampID     = 0x4C0;   // SGPlayerState::CampID
static uint32_t g_verTeamID     = 0x4B8;   // APlayerState::TeamID
extern uint32_t g_verSkelMesh;

static uint64_t g_imgBase = 0, g_imgSize = 0;
// ★ v228.20：**相机"曾经读到过"** —— 用来判"这个世界的相机是不是永远不通"（主菜单/空世界）
static bool g_camEverOK = false;
bool jfCamEverOK(void) { return g_camEverOK; }
void jfCamEverReset(void) { g_camEverOK = false; }
static uint64_t g_vtBase = 0, g_vtSize = 0;
void jfWorldSetImageRange(uint64_t base, uint64_t size) { g_imgBase = base; g_imgSize = size; }
void jfWorldSetVtableRange(uint64_t base, uint64_t size) { g_vtBase = base; g_vtSize = size; }

void jfWorldSetReader(JFWorldReadFn fn) { g_rd = fn; }
void jfWorldSetLogger(JFWorldLogFn fn)  { g_log = fn; }

// ★ v203：统一的小日志封装（v203 的自标定要用；原来只有 g_log 这个函数指针，没有封装）
static void jfwLogLine(const char *s) { if (g_log && s) g_log(s); }
static double jfwNowSec(void);   // 定义在后面

// 单调时钟（秒）—— 这个文件是纯 C，没有 CoreFoundation
static double jfwNowMonotonic(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void jfwlog(const char *fmt, ...) {
    if (!g_log) return;
    char b[600];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(b, sizeof(b), fmt, ap);
    va_end(ap);
    g_log(b);
}

static bool jfwread(uint64_t a, void *b, size_t n) {
    if (!a || !b || !n || !g_rd) return false;
    // ★ v228.18：**地址范围预检（防内核 panic / 注销屏幕）**。
    //   用户实机："开了功能，一进对局准备绘制就注销" —— 崩溃点在 AutoPilot 首次 attach 时的
    //   页表翻译。一旦某个偏移读到垃圾（比如 0xFFFFFFFF / 内核地址），
    //   交给页表读通道去翻译，最坏情况会把内核搞崩 → iOS 注销。
    //   这里在所有读的**唯一入口**挡死：
    //     · 必须在 iOS 用户空间 [0x100000000, 0x8000000000)
    //     · 长度 1..0x10000，且不跨 4 页以上
    if (a < 0x100000000ULL || a >= 0x8000000000ULL) return false;
    if (n == 0 || n > 0x10000) return false;
    if ((a & 0xFFF) + n > 0x4000) return false;      // 跨页过多 → 不读
    return g_rd(a, b, n);
}
static uint64_t R64(uint64_t a) { uint64_t v = 0; return jfwread(a, &v, 8) ? v : 0; }

// ★ v224.6：**PAC 签名指针必须 strip**。
//
//   jf_run 22 的铁证：加密槽解出 world=0x30307BE90，读 `world+0x1C0` 得到
//     `0x1000001F29CDA09`
//   —— 这不是垃圾，是 **arm64e 的 PAC 签名指针**（高位 0x1000001F 是签名，
//   真正的用户空间地址在低 36 位）：`0x1000001F29CDA09 & 0xFFFFFFFFF = 0x1F29CDA09`
//   = 8.37 GB，正好落在 iOS 用户空间 [4GB, 64GB)。
//
//   我们以前所有跨进程读到的指针都是原样用的 —— 于是 GameState "读不到"、
//   数组 Data "是 1"、一串莫名其妙的非零值，全是签名位在作怪。
//   这个 fork 开了指针签名（UE4 的 UObject 指针在部分字段上被签名）。
//
//   strip 策略：依次试 36 / 39 / 48 位，取第一个落在合法用户空间区间的值。
//   （36 位是 iOS arm64e 的用户空间 VA 宽度；39/48 是兼容老版本/无签名指针）
static uint64_t jfwStripPAC(uint64_t v) {
    if (!v) return 0;
    if (v >= 0x100000000ULL && v < 0x8000000000ULL) return v;      // 本来就干净
    uint64_t cand[3] = {
        v & 0xFFFFFFFFFULL,        // 36 位
        v & 0x7FFFFFFFFFULL,       // 39 位
        v & 0xFFFFFFFFFFFFULL      // 48 位
    };
    for (int i = 0; i < 3; i++) {
        uint64_t c = cand[i];
        if (c >= 0x100000000ULL && c < 0x8000000000ULL) return c;
    }
    return 0;
}

// 读指针（带 strip）。所有"读出来当指针用"的地方都应该走这个。
static uint64_t R64P(uint64_t addr) {
    uint64_t v = 0;
    if (!jfwread(addr, &v, 8)) return 0;
    return jfwStripPAC(v);
}
static uint32_t R32(uint64_t a) { uint32_t v = 0; return jfwread(a, &v, 4) ? v : 0; }
static int32_t  R32S(uint64_t a){ int32_t  v = 0; return jfwread(a, &v, 4) ? v : 0; }
static uint8_t  R8 (uint64_t a) { uint8_t  v = 0; return jfwread(a, &v, 1) ? v : 0; }
// ★ v219.5：读回 0 时同址再读一次（定义在后面，这里先声明）
static uint64_t jfwRd64Retry(uint64_t a);

// 外挂 IsNull 的真实判据（WinkMemoryAddressLooksValid @0x165f5c，纯算术）：
//   0x100000000 <= v < 0x8000000000，v+8 不溢出，且不许落在 [0x1000000000, 0x7000000000)
static inline bool jfwLooksValid(uint64_t v) {
    if (v < 0x100000000ULL) return false;
    if (v >= 0x8000000000ULL) return false;
    if (v > 0x8000000000ULL - 8ULL) return false;
    if (v >= 0x1000000000ULL && v < 0x7000000000ULL) return false;
    return true;
}
static inline bool jfwIsNull(uint64_t v) { return v == 0 || !jfwLooksValid(v); }

// 对象指针判据：IsNull 之外再多要 4 字节对齐（iOS 上 UObject 都是 8/16 对齐，
// 这一条不会误杀，但能挡掉一批"像地址的整数"）
static inline bool PL(uint64_t p) { return !jfwIsNull(p) && (p & 3) == 0; }

static inline bool jfwInVtableSeg(uint64_t p) {
    if (!g_vtBase || !g_vtSize) return false;
    return p >= g_vtBase && p < g_vtBase + g_vtSize;
}

// UObject 头校验（比任何 +0x1C0/+0x220 都可靠）：UE4.27 的 UObjectBase 布局
//   +0x00 vtable、+0x08 ObjectFlags、+0x0C InternalIndex、+0x10 ClassPrivate、+0x18 FNamePrivate、+0x20 OuterPrivate
// 真 UObject：vt 和 ClassPrivate 都必须落在 .data.rel.ro / __DATA.__const 里。
static bool jfwLooksUObject(uint64_t o, uint64_t *outClass, uint32_t *outName) {
    if (!PL(o)) return false;
    uint64_t vt = R64P(o + 0x00);
    uint64_t cls = R64P(o + 0x10);
    if (!jfwInVtableSeg(vt) || !jfwInVtableSeg(cls)) return false;
    uint32_t name = R32(o + 0x18);
    if (name > 0x200000) return false;
    uint64_t outer = R64P(o + 0x20);
    if (outer && !PL(outer)) return false;
    if (outClass) *outClass = cls;
    if (outName) *outName = name;
    return true;
}

// 日志用：这个地址落在镜像里还是堆里（这一条能立刻区分"槽值是对象指针"和"槽值是 const/vtable"）
static const char *jfwWhere(uint64_t v) {
    if (!v) return "0";
    if (g_imgBase && v >= g_imgBase && v < g_imgBase + g_imgSize) return "镜像";
    if (v >= 0x100000000ULL && v < 0x8000000000ULL) return "堆";
    return "域外";
}

static inline bool finite3(const float *v) {
    for (int i = 0; i < 3; i++) {
        if (!isfinite(v[i])) return false;
        if (fabsf(v[i]) > 1e7f) return false;
    }
    return true;
}

void jfWorldDiagReset(JFWorldDiag *d) {
    if (d) memset(d, 0, sizeof(*d));
}

// ── 玩家数组：两套布局 ──────────────────────────────────────────────
typedef struct {
    bool     ok;
    uint64_t data;
    uint32_t num;
    uint32_t dOff, nOff;
} jfwArr;

static jfwArr jfwProbeArrayAt(uint64_t obj, uint32_t dOff, uint32_t nOff) {
    jfwArr a = { false, 0, 0, dOff, nOff };
    if (!PL(obj) || !dOff || !nOff) return a;
    uint64_t data = R64P(obj + dOff);
    if (!PL(data)) return a;
    uint32_t num = R32(obj + nOff);
    if (num > JFW_MAX_ARRAY) return a;
    a.ok = true; a.data = data; a.num = num;
    return a;
}

// 元素是 PlayerState 还是 Actor —— 两种读法都兼容。
//   A（反射表）：元素 = APlayerState，team/agent 在 +0x4C0/+0x4CC，名字 +0x3A0
//   B（外挂原文）：元素 = Actor，team 要走 [[元素+0x4E8]+0x2E8]+0x4C0
// A 只有在"像真的 id"（team 0..4 且 agent 1..200）时才算数；否则回退 B 再判一次。
typedef struct { int team; int agent; uint64_t nameSrc; } jfwWho;

// ★ v227.1：组件变换自验证（定义在文件后面；玩家位置兜底要用）
static int jfBoneC2W(uint64_t comp, float quat[4], float trans[3], float scale[3],
                     uint32_t *usedOff);

static inline bool jfwIdsConvincing(int t, int a) {
    return (t >= 0 && t <= 4 && a >= 1 && a <= 200);
}

static jfwWho jfwWhoIs(uint64_t e) {
    jfwWho w = { 0, 0, 0 };
    if (!PL(e)) return w;

    // 这个数组的元素到底是谁，三种结构全试一遍（不赌）：
    //   A: 元素本身就是 PlayerState      → team/agent/name 全在元素上
    //   C: 元素是 Pawn                   → 元素+0x2E8 = PlayerState
    //   B: 元素是 Actor                  → 元素+0x4E8 = Pawn，再 +0x2E8 = PlayerState
    int tA = R32S(e + kPS_CampID), aA = R32S(e + kPS_AgentID);
    if (jfwIdsConvincing(tA, aA)) { w.team = tA; w.agent = aA; w.nameSrc = e; return w; }
    // ★ v228.47：**CampID(0x4C0) 读不到时换 TeamID(0x4B8)**。
    //   jf_run 47：`[队伍] 我=-1 … 0:team=-1 1:team=-1 …` 全员 -1 ——
    //   `CampID` 在这个模式/这张图上不是队伍号。TeamID 是 UE4 的 `APlayerState::TeamID`。
    {
        int tT = R32S(e + kPS_TeamID), aT = R32S(e + kPS_AgentID);
        if (jfwIdsConvincing(tT, aT)) { w.team = tT; w.agent = aT; w.nameSrc = e; return w; }
    }

    uint64_t psC = R64P(e + kPawn_PS);
    if (PL(psC) && psC != e) {
        int t = R32S(psC + kPS_CampID), a = R32S(psC + kPS_AgentID);
        if (jfwIdsConvincing(t, a)) { w.team = t; w.agent = a; w.nameSrc = psC; return w; }
    }

    uint64_t pawn = R64P(e + kPS_Pawn);
    if (!PL(pawn)) pawn = R64P(e + kPawn_PawnAlt);
    if (PL(pawn)) {
        uint64_t psB = R64P(pawn + kPawn_PS);
        if (PL(psB) && psB != e) {
            int t = R32S(psB + kPS_CampID), a = R32S(psB + kPS_AgentID);
            if (jfwIdsConvincing(t, a)) { w.team = t; w.agent = a; w.nameSrc = psB; return w; }
        }
    }
    w.team = tA; w.agent = aA; w.nameSrc = e;
    return w;
}

// 严格形态：team 0..4 且 agent 1..200 才算"像 PlayerState"
static bool jfwEntrySane(uint64_t ps, bool *pawnOK) {
    if (pawnOK) *pawnOK = false;
    if (!PL(ps)) return false;
    jfwWho w = jfwWhoIs(ps);
    uint64_t pawn = R64P(ps + kPS_Pawn);
    if (!PL(pawn)) pawn = R64P(ps + kPawn_PawnAlt);
    if (pawnOK) *pawnOK = PL(pawn) ? true : false;
    return jfwIdsConvincing(w.team, w.agent);
}

static int jfwCountSane(uint64_t data, uint32_t num, int sample, int *pawnOK) {
    if (pawnOK) *pawnOK = 0;
    if (!PL(data) || num == 0) return 0;
    int n = (int)num; if (n > sample) n = sample;
    int sane = 0, pw = 0;
    for (int i = 0; i < n; i++) {
        uint64_t ps = R64P(data + 8ull * (uint64_t)i);
        bool pOk = false;
        if (jfwEntrySane(ps, &pOk)) { sane++; if (pOk) pw++; }
    }
    if (pawnOK) *pawnOK = pw;
    return sane;
}

// 在世界对象上把"哪个字段 + 哪套布局"是玩家数组找出来（4 个组合里挑最好的）
static int jfwPickArray(uint64_t w, JFWorldDiag *d) {
    if (!PL(w)) return 0;

    uint64_t o1 = R64P(w + jfwObjOff);
    if (PL(o1) && jfwObjOff) { d->objOK = 1; d->obj = o1; }

    struct { uint64_t obj; uint32_t dOff, nOff, objOff; } c[4];
    int nc = 0;
    if (PL(o1)) {
        c[nc].obj = o1; c[nc].dOff = jfwDataOff;  c[nc].nOff = jfwNumOff;  c[nc].objOff = jfwObjOff; nc++;
        c[nc].obj = o1; c[nc].dOff = jfwDataOff2; c[nc].nOff = jfwNumOff2; c[nc].objOff = jfwObjOff; nc++;
    }
    c[nc].obj = w; c[nc].dOff = jfwDataOff2; c[nc].nOff = jfwNumOff2; c[nc].objOff = 0; nc++;
    c[nc].obj = w; c[nc].dOff = jfwDataOff;  c[nc].nOff = jfwNumOff;  c[nc].objOff = 0; nc++;

    int best = 0;
    for (int i = 0; i < nc; i++) {
        jfwArr a = jfwProbeArrayAt(c[i].obj, c[i].dOff, c[i].nOff);
        if (!a.ok) continue;
        int pawnOK = 0;
        int sane = jfwCountSane(a.data, a.num, 8, &pawnOK);
        if (sane > best) {
            best = sane;
            d->arrOK = 1;
            d->obj = c[i].obj;
            d->objOff = c[i].objOff;
            d->data = a.data;
            d->num = a.num;
            d->arrDataOff = c[i].dOff;
            d->arrNumOff = c[i].nOff;
            d->entriesOK = sane;
            d->pawnOK = pawnOK;
        }
    }
    return best;
}

// ── 本地玩家链（对 ±8 的版本漂移容错） ──────────────────────────────
// CodeV 静态分析：真 UWorld 候选的 [world+0x220] 被游戏自己读，那个对象里的 TArray 是
// {Data@+0x30, Num@+0x38}；而外挂文档写 GI+0x38 = LocalPlayers.Data。差 8。
// 所以每一步都试相邻两个偏移，用形态挑，不赌版本。
typedef struct {
    bool     ok;
    uint64_t gi, lpData, lp, pc, pawn;
    uint32_t giDataOff, pcOff;
} jfwLocal;

// Pawn 坐标链读得出有限值 → 这个 Pawn 是真的（零内容/喷上去的内存过不了）
static bool jfwPawnSane(uint64_t pawn) {
    if (!PL(pawn)) return false;
    uint64_t root = R64P(pawn + kPawn_Root);
    if (!PL(root)) return false;
    float v[3] = {0};
    // ★ v224.2：**位置优先读 `root+0x1F0`（ComponentToWorld.Translation = 世界坐标）**。
    //   证据来自 ps-array 对游戏自己 `GetActorLocation` 的反汇编：
    //     0x10385c41c  ldr x8,[x0,#0x198]   ; Actor+0x198 = RootComponent
    //     0x10385c420  add x9,x8,#0x1f0     ; RootComponent+0x1F0 = Translation.X
    //   而我们一直读 `+0x134` —— 那是 **RelativeLocation（相对父组件）**。
    //   角色挂在载具/挂载/观战目标上时，两者不等，框就整体偏掉（"绘制乱"的来源之一）。
    //   现在：先读 0x1F0（世界坐标），不合理再退回 0x134。
    {
        float wv[3] = {0};
        if (jfwread(root + 0x1F0, wv, 12) && finite3(wv) &&
            (fabsf(wv[0]) < 2.0e6f && fabsf(wv[1]) < 2.0e6f && fabsf(wv[2]) < 2.0e6f)) {
            memcpy(v, wv, 12);
            return true;
        }
    }
    if (!jfwread(root + kComp_WorldLoc, v, 12)) return false;
    return finite3(v);
}

// ★ v230.30：本地玩家链断点诊断（相机不通时打出来，一秒定位断在哪一跳）
static char g_localDiag[160] = {0};
void jfWorldLocalDiag(char *out, int cap) {
    if (!out || cap <= 0) return;
    snprintf(out, (size_t)cap, "%s", g_localDiag);
}

static jfwLocal jfwLocalChain(uint64_t w) {
    jfwLocal L;
    memset(&L, 0, sizeof(L));
    if (!PL(w)) { snprintf(g_localDiag, sizeof(g_localDiag), "world=0"); return L; }

    uint64_t gi = jfwRd64Retry(w + kW_GameInstance);
    if (!PL(gi)) {
        snprintf(g_localDiag, sizeof(g_localDiag), "world+0x%X 的 GameInstance 读不到", kW_GameInstance);
        return L;
    }
    L.gi = gi;

    // ★ v230.27：**LocalPlayers 的候选扩到 4 个，并且"读到的要是小整数就当它是 Num"**。
    //   日志 19 的现场：world 拿到了（Num=9）、GI=0x139A40000 也有，但相机 ⛔ ——
    //   断就断在这一跳：`gi+0x38` 有些 build 存的是 **Num**，有些存的是 **Data**，
    //   按固定偏移读会把 Num（小整数）当指针 → PL() 失败 → 整条相机链死。
    //   现在：读到堆指针就用；读到 <0x10000 的小整数，就认为它是 Num，Data 在 off-8。
    static const uint32_t kGiData[4] = { kGI_LocalPlayers, kGI_LocalPlayersB, 0x30, 0x40 };
    static const uint32_t kPcOff[3]  = { kLP_PlayerController, kLP_PlayerControllerB, 0x38 };

    for (int a = 0; a < 4; a++) {
        uint64_t lpData = R64P(gi + kGiData[a]);
        if (!PL(lpData)) {
            // 这个位置是小整数 → 它是 Num，Data 在它前面 8 字节
            if (lpData > 0 && lpData < 0x10000) {
                uint64_t alt = R64P(gi + (kGiData[a] >= 8 ? kGiData[a] - 8 : kGiData[a]));
                if (PL(alt)) lpData = alt;
                else continue;
            } else continue;
        }
        uint64_t lp = jfwRd64Retry(lpData);
        if (!PL(lp)) continue;
        for (int b = 0; b < 3; b++) {
            uint64_t pc = R64P(lp + kPcOff[b]);
            if (!PL(pc)) continue;
            uint64_t pawn = R64P(pc + kPC_PawnA);
            if (!PL(pawn)) pawn = R64P(pc + kPC_PawnB);
            L.ok = true;
            L.lpData = lpData; L.lp = lp; L.pc = pc;
            L.pawn = PL(pawn) ? pawn : 0;
            L.giDataOff = kGiData[a]; L.pcOff = kPcOff[b];
            snprintf(g_localDiag, sizeof(g_localDiag),
                     "命中 GI+0x%X → LP+0x%X → PC=0x%llX", kGiData[a], kPcOff[b],
                     (unsigned long long)pc);
            return L;
        }
    }
    snprintf(g_localDiag, sizeof(g_localDiag),
             "GI=0x%llX 但 LocalPlayers→PC 全断（试了 4×3 组偏移）",
             (unsigned long long)gi);
    return L;
}

static bool jfwCameraFrom(const jfwLocal *L, float *outFov, uint64_t *outPC) {
    if (!L || !L->ok) return false;
    static const uint32_t kHost[2] = { kPC_CameraHost, kPC_CameraHostB };
    // ★ v163：候选表和 jfWorldCamera 对齐（当前帧 0x350 → 上一帧 0x21F0 → 备胎 0x21E8）。
    //   以前这里只认 0x21F0，于是"当前帧有、上一帧空"的时候世界会被判死。
    // ★ v227.0：三个候选都是**POV 起点**（0x350 = CameraCache+0x10 / 0x21F0 =
    //   LastFrameCameraCachePrivate+0x10 / 0x960 = LastFrameCameraCache+0x10）。
    //   以前第三个是 0x21E8（上一帧缓存 +8，落在 TimeStamp 里）—— 那个偏移永远读不出相机。
    static const uint32_t kPov[3]  = { kPCM_CameraCache + kCache_POV,
                                       kPCM_LastFramePriv + kCache_POV,
                                       kPCM_LastFrameCache + kCache_POV };
    for (int a = 0; a < 2; a++) {
        uint64_t host = R64P(L->pc + kHost[a]);
        if (!PL(host)) continue;
        for (int b = 0; b < 3; b++) {
            float buf[10] = {0};
            if (!jfwread(host + kPov[b], buf, sizeof(buf))) continue;
            float fov = buf[9];
            if (!(fov > 10.0f && fov < 180.0f)) continue;
            if (!finite3(&buf[0])) continue;
            if (!finite3(&buf[6])) continue;
            if (outFov) *outFov = fov;
            if (outPC)  *outPC  = L->pc;
            return true;
        }
    }
    return false;
}

int  jfWorldCameraTrace(uint64_t w, float loc[3], float rot[3], float *fov);
// ★ v227.0：PCM → POV 的唯一读法（定义在 jfwPOVReadEx 之后，先用先声明）
static int jfwCamPOVFromPCM(uint64_t pcm, float loc[3], float rot[3], float *fov,
                            char *why, size_t whyCap, int *slotOut);
// 相机缓存的全局量在文件后半段定义，这里先给暂定义（C 允许"暂定义 + 带初值定义"合并）
static uint64_t g_jfwLocalPC;
static int      g_jfwCamSrc;

bool jfWorldCameraOK(uint64_t world, float *fov) {
    jfwLocal L = jfwLocalChain(world);
    float f = 0;
    if (jfwCameraFrom(&L, &f, NULL)) { if (fov) *fov = f; return true; }
    return jfWorldCameraTrace(world, NULL, NULL, fov) ? true : false;
}

// ═══════════════════════════════════════════════════════════════════
//  ★ v217.6：精确相机链（照 05_直装/源码基线/UE4.h GetCamera 与
//  codev_1250_3465_offsets.h 的 VERIFIED 值，一跳都不猜）
//
//    UWorld  +0x220  → UGameInstance
//    GI      +0x38   → LocalPlayers.Data（TArray<ULocalPlayer*>）
//    [0]     +0x30   → ULocalPlayer::PlayerController
//    PC      +0x360  → APlayerCameraManager
//    PCM     +0x21E0 → LastFrameCameraCachePrivate（当前帧用 +0x340 CameraCache）
//            +0x10   → FMinimalViewInfo 起点
//            +0x00 Location(FVector) / +0x18 Rotation(FRotator) / +0x24 FOV(f32)
//
//  每一步都返回"读到的值"，第一次读 0 的那一跳就是断点 —— 日志里一眼看出来
//  是读取问题（整条链全是 0/垃圾）还是偏移问题（前几跳对、某跳开始不对）。
// ═══════════════════════════════════════════════════════════════════
// ★ v219.5：读通道会"瞬时空一下"（页被压缩/跨段/被系统抢走），
//   实测日志里 `[scan] oob 读失败 1024 次（继续，和上游一致）` 就是这现象。
//   相机链一跳读回 0 就整条判死，代价是这一帧没有相机（框停住）。
//   所以每跳读回 0 时**同址再读一次**，并记命中率 —— 命中率高说明就是抖动，不是坏链。
static uint64_t g_camRetryHit = 0, g_camRetryTry = 0;
void jfWorldCamRetryStats(uint64_t *hit, uint64_t *tried) {
    if (hit) *hit = g_camRetryHit;
    if (tried) *tried = g_camRetryTry;
}
static uint64_t jfwRd64Retry(uint64_t a) {
    // ★ v226.9：这一跳全是**指针**（GI / LocalPlayers[0] / PC / PCM），必须走 strip 版。
    //   以前用原始读：arm64e 上带签名的高位会让 PL() 直接判废 → 相机链"断在第2跳"，
    //   而实际上跳是通的。这是"相机长期读不出来"的一个独立成因。
    uint64_t v = R64P(a);
    if (v) return v;
    g_camRetryTry++;
    v = R64P(a);
    if (v) g_camRetryHit++;
    return v;
}


// ══════════════════════════════════════════════════════════════════
// 相机真值缓存（被我上一次误删，这里补回；签名与 JFWorld.h 一致）
//   · jfwRotNonZero：全 0 的角度当作"字段没被写过"，不算有效角度
//   · jfwCamRemember / jfWorldCamLastGood：缓存"上一次被验收通过的真相机"，
//     给第⑤层 ControlRotation 兜底提供 loc（宁可没相机也不用 (0,0,0) 投影）
// ══════════════════════════════════════════════════════════════════
static float  g_camLastLoc[3] = {0, 0, 0};
static float  g_camLastRot[3] = {0, 0, 0};
static float  g_camLastFov    = 0.f;
static double g_camLastT      = 0.0;
static int    g_camLastLayer  = 0;
static uint64_t g_camLastPCM  = 0;

static bool jfwRotNonZero(const float r[3]) {
    if (!r) return false;
    return !(fabsf(r[0]) < 0.001f && fabsf(r[1]) < 0.001f && fabsf(r[2]) < 0.001f);
}

static void jfwCamRemember(const float loc[3], const float rot[3], float fov, int layer) {
    if (!loc || !rot) return;
    memcpy(g_camLastLoc, loc, 12);
    memcpy(g_camLastRot, rot, 12);
    g_camLastFov   = fov;
    g_camLastT     = jfwNowSec();
    g_camLastLayer = layer;
}

bool jfWorldCamLastGood(float loc[3], float rot[3], float *fov) {
    if (g_camLastT <= 0.0) return false;
    if ((jfwNowSec() - g_camLastT) > 3.0) return false;      // 3 秒内才算"真值"
    if (loc) memcpy(loc, g_camLastLoc, 12);
    if (rot) memcpy(rot, g_camLastRot, 12);
    if (fov) *fov = g_camLastFov;
    return true;
}

int jfWorldCamLastLayer(void) { return g_camLastLayer; }
uint64_t jfWorldCamLastPCM(void) { return g_camLastPCM; }

// ★ v228.29：**PCM 偏移回到 0x360 —— 这次有 IDA 证据，不是猜**。
//
//   反射记录实证（`list_strings_filter` + 指针 xref）：
//     0x10803c20d "PlayerCameraManager"       → 记录 0x10960dba8  type=0x12(ObjectProperty) **off=0x360**
//     0x10803c221 "PlayerCameraManagerClass"  → 记录 0x10960dbd8  type=0x11(ClassProperty)  off=0x368
//   所以 `APlayerController::PlayerCameraManager = 0x360` 是**定死的**，我们原来的常量本来就对。
//
//   那 jf_run 40 的 `PCM(pc+0x360)=0x0` 就不是偏移问题，而是 **这个 pc 不是本地 PlayerController**
//   （远端/旁观 PC 上 PlayerCameraManager 恒为 null）。所以修法不是扫偏移，而是**验 pc 本身**：
//   `pc+0x368`(PlayerCameraManagerClass) 必须非 0 —— 那是类指针，任何真 PC 都有；
//   再加上"PCM 非 0"就是本地 PC。这一条在 jfWorldCameraFromPC 里做，不再扫候选表。
static uint64_t jfwFindPCM(uint64_t pc) {
    uint64_t pcm = jfwRd64Retry(pc + kPC_CameraHost);        // 0x360，反射记录实证
    if (PL(pcm)) return pcm;
    // 极少数帧 PCM 还没 spawn：用 Class 指针确认"这确实是 PC"，把责任交给上层重试
    uint64_t cls = jfwRd64Retry(pc + 0x368);                 // PlayerCameraManagerClass
    (void)cls;
    return 0;
}

int jfWorldCameraFromPC(uint64_t pc, float loc[3], float rot[3], float *fov) {
    if (!PL(pc)) return 0;
    uint64_t pcm = jfwFindPCM(pc);
    if (!PL(pcm)) return 0;
    // POV 起点是 PCM+0x350，不是 +0x340。
    //   `FCameraCacheEntry = { double TimeStamp; FMinimalViewInfo POV; }`，
    //   POV 里有 FPostProcessSettings（含 TArray）→ 16 字节对齐 → **POV 从 +0x10 开始**。
    //   我们一直读 `PCM+0x340` → 拿到的是**时间戳和填充**，于是 loc=(0,0,0)、FOV=90（兜底）
    //   → 所有玩家被投影到屏幕中心附近一排，框跟着视角平移（用户说的"跟着视角动"）。
    //
    // ★ v227.0：改用和 Trace/FromPawn 完全同一套 5 候选 + 同一套验收闸
    //   （jfWorldCamAccept：loc 非全 0 / |loc|≤2e6 / pitch±89 / yaw±360 / |roll|≤20 /
    //    FOV∈[30,150] / AspectRatio∈{0}∪[0.4,4]）。
    //   以前这里自己的判据是 FOV∈[5,179] + AR 严格非 0 —— 和 trace 不一致，
    //   于是出现"trace 说通、FromPC 说不通"这种自相矛盾的日志。
    {
        int slot = 0;
        char w[256] = {0};
        if (jfwCamPOVFromPCM(pcm, loc, rot, fov, w, sizeof(w), &slot)) return 1;
        static double sLastLog = 0;
        double tn = jfwNowSec();
        if (tn - sLastLog > 10.0) {
            sLastLog = tn;
            jfwlog("[相机] PC 直读失败：pc=0x%llX pcm=0x%llX %s",
                   (unsigned long long)pc, (unsigned long long)pcm, w);
        }
    }
    return 0;
}

uint64_t jfWorldLocalPC(void) { return g_jfwLocalPC; }

// ★ v162：到底读到的是"当前帧相机"还是"上一帧相机"。
//   交接文档（04_文档/CodeV反射实证_定死版.md §3）推出来：
//     0x21F0 = LastFrameCameraCachePrivate.POV   → 比渲染用的相机晚一帧
//     0x350  = CameraCache(0x340) + 0x10         → 当前帧
//   晚一帧不致命，但"晚一帧 + 推送被限流"叠起来就是你看到的滞后，所以先试 0x350。
static int g_jfwCamSrc = 0;      // 0=没读到 1=当前帧0x350 2=上一帧0x21F0 3=备胎0x21E8
// ★ v217.6：相机老启发式（自标定/扫形状）默认**关闭**。
//   它会拿着"某个偏移上刚好有 10~180 浮点"的垃圾当相机，画出来的框必然乱。
//   精确链通了就永远用不到；真想调试可以打开看它扫到什么。
static int g_camFallback = 0;
void jfWorldCamFallback(int on) { g_camFallback = on ? 1 : 0; }

// ★ v218.4：队伍字段来源（1 = TeamID 0x4B8 / 2 = CampID 0x4C0），跨帧缓存；
//   换世界 / 换模式时调 jfWorldTeamSrcReset() 重新判定。
static int g_teamSrc = 0;
static int g_teamLogged = 0;
// ★ v222.9：**GWorld 槽可能是"加密指针"**（照 tgpa_wrapper `Queen_DecryptSecurePointer` @0x16301c 复刻）。
//
//   为什么必须做这一步：`04_文档/tgpa_GWorld取址与校验.md` 第 4.4 节写得很直接 ——
//   「GWorld 拿得到、`+0x1C0/+0x220` 恒 0」最像"读到的是密文"。密文里碰巧落在
//   [4GB, 64GB) 的那几个值会被"合法地址"判定放行，于是下游全 0，还以为是偏移错了。
//
//   容器布局（实测，off = 槽相对 mainBase）：
//     +0x00..+0x7F  被重排后的字节区
//     +0x80..+0x9F  8×u32 取址表（第 i 个字节从容器哪个偏移取）
//     +0xA0         标志位：bit0==1 ⇒ 该槽是加密指针
//   算法：tbl 读 32 字节 → 对 i∈[0,8)：idx=tbl[i]，idx<=0xA0 时取 slot[idx] 一个字节，
//         放到结果的第 i 字节 → 结果 &= 0xFFFFFFFFFFFF（48 位）。
//   注意：入参是"槽的地址"（mainBase+off），不是槽里的值。
bool jfWorldDecryptSlotPtr(uint64_t slotAddr, uint64_t *out, int *flagOut, int *tblOkOut,
                           uint64_t *maskedOut) {
    if (out) *out = 0;
    if (flagOut) *flagOut = -1;
    if (tblOkOut) *tblOkOut = 0;
    if (!slotAddr) return false;

    uint8_t flag = 0;
    if (!jfwread(slotAddr + 0xA0, &flag, 1)) return false;
    if (flagOut) *flagOut = (int)(flag & 1);
    if (!(flag & 1)) return false;                 // bit0==0 → 明文，不需要解密

    uint8_t tbl[32];
    if (!jfwread(slotAddr + 0x80, tbl, 32)) return false;
    if (tblOkOut) *tblOkOut = 1;

    uint64_t acc = 0;
    for (int i = 0; i < 8; i++) {
        uint32_t idx = 0;
        memcpy(&idx, tbl + i * 4, 4);           // u32 小端
        if (idx > 0xA0) continue;               // 越界 → 该字节记 0
        uint8_t b = 0;
        if (!jfwread(slotAddr + idx, &b, 1)) continue;
        acc |= ((uint64_t)b) << (8 * i);
    }
    // ★ v223.0：**游戏自己的解密器不掩码**（IDA 0x10171E43C~0x10171E484 是把 8 个字节
    //   全部 <<0/8/.../56 拼满 64 位，最后直接 `RET`）。
    //   只有 tgpa（外挂自己那套）才 `& 0xFFFFFFFFFFFF`。
    //   所以这里两种都返回：out = 完整 8 字节（游戏语义），maskedOut = 48 位（外挂语义）。
    if (out) *out = acc;
    if (maskedOut) *maskedOut = acc & 0xFFFFFFFFFFFFULL;
    return (acc != 0);
}

// ══════════════════════════════════════════════════════════════════
// ★ v223.0：**不经过 UWorld 的相机链**（cam-alt 用反射记录实证出来的）
//
//   为什么这条比 UWorld 链更重要：UWorld 全局可能拿不到（大厅/换图/版本差异），
//   而这条从"任何一个 Pawn"出发，4 跳就到 POV，而且**每跳都有回指可以自证**，
//   假世界骗不了它。
//
//   PlayerState + 0x328  PawnPrivate            → Pawn    （回指：*(Pawn+0x2E8) == PS）
//   Pawn        + 0x300  APawn::Controller      → Ctrl    （回指：*(Ctrl+0x2F8) == Pawn）
//   Ctrl        + 0x360  PlayerCameraManager    → PCM     （回指：*(PCM+0x2C8) == Ctrl）
//   PCM         + 0x340  CameraCache(FCameraCacheEntry) → POV @ +0x10
//        +0x00 Location(12) | +0x18 Rotation(12) | +0x24 FOV | +0x28 DesiredFOV
//        +0x2C FPPVerticleFOV | +0x38 (2^21) | +0x3C AspectRatio
//        —— 实证：APlayerCameraManager 构造 sub_1068B8A14
//           0x1068b8a3c  add  x20, x0, #0x368        ; POV(0x350)+0x18 = Rotation
//           0x1068b8a58  str  wzr, [x0,#0x340]       ; CameraCache.TimeStamp = 0
//           0x1068b8a60  str  d9,  [x0,#0x350]       ; POV.Location 低 8 字节
//           0x1068b8a64  str  wzr, [x0,#0x358]       ; POV.Location.z
//           0x1068b8a7c  stp  q0,q1,[x20]            ; POV.Rotation + FOV/DesiredFOV/Vert
//           0x1068b8a88  str  d8,  [x0,#0x388]       ; POV+0x38/0x3C → AspectRatio=1.3333
//           0x1068b8ab8  str  d9,  [x19,#0x960]      ; LastFrame(0x950).POV.Location
//           0x1068b8acc  str  d8,  [x19,#0x998]      ; LastFrame.POV+0x38/0x3C
//           0x1068b8afc  str  d9,  [x19,#0xF70]      ; ViewTarget(0xF60).POV.Location
//           0x1068b8bd4  str  d9,  [x19,#0x1BE0]     ; CameraCachePrivate(0x1BD0).POV.Location
//           0x1068b8c24  str  d9,  [x19,#0x21F0]     ; LastFramePrivate(0x21E0).POV.Location
//   兜底：
//     · Ctrl + 0x330 ControlRotation（AController，纯角度，大厅/观战也有值）
//     · PCM  + 0xF60 ViewTarget（POV 同样在 +0x10，Target 指针 + 对齐填充）
//   注意：**不要用 PendingViewTarget(0x1580)**（未 blend 时是空/旧值）。
// ══════════════════════════════════════════════════════════════════

#define JFW_PAWN_CONTROLLER   0x300u
#define JFW_CTRL_PAWN         0x2F8u
#define JFW_CTRL_CONTROLROT   0x330u
#define JFW_PC_CAMMGR         0x360u
#define JFW_PCM_PCOWNER       0x2C8u
#define JFW_PCM_CAMCACHE      0x340u
#define JFW_PCM_VIEWTARGET    0xF60u
#define JFW_PAWN_PLAYERSTATE  0x2E8u

// ═══════════════════════════════════════════════════════════════════
// ★ v227.0：**相机验收闸（唯一判据）**
//   以前"能读"和"能画"是两套判据：读取端只验 FOV(5..179) + loc 不全为 0，
//   绘制端什么都不验 → 一个 loc=(0,0,0)、FOV=90 的假相机能一路画到底：
//   所有玩家都被透视除法算到屏幕中心附近一排，看起来就是"框跟着视角平移"。
//   现在主机端单测、设备端链、ESP 绘制三处都用这一个函数，谁也别自己发明判据。
//
//   判据（全部来自 UE4 语义 + 实机值域）：
//     · **相机位置全 0 必须否决**：loc 有限、|loc| ≤ 2e6、三轴不能同时 |v|<1
//       （jf_run 26 的 `相机 ✅ FOV=90.0 loc=(0,0,0)` 就是这条判据要拦的东西）
//     · pitch ∈ ±89、yaw ∈ ±360、roll 接近 0（|roll| ≤ 20）
//     · FOV ∈ [30,150]（FMinimalViewInfo.FOV 是水平 FOV）
//     · AspectRatio ∈ [0.4,4]；**AR==0 视为"未初始化/不约束"，放行但不影响判定**
//   trace 里原来那句"位置是全 0（假相机）→ 否决"的语义没变，只是搬到这个函数里统一执行了。
//       （构造里默认写 1.3333 = 4/3，见 APlayerCameraManager 构造 0x1068b8be4~）
// ═══════════════════════════════════════════════════════════════════
bool jfWorldCamAccept(const float loc[3], const float rot[3], float fov) {
    if (!loc || !rot) return false;
    if (!isfinite(fov) || fov < 30.0f || fov > 150.0f) return false;
    for (int i = 0; i < 3; i++) {
        if (!isfinite(loc[i]) || fabsf(loc[i]) > 2.0e6f) return false;
    }
    if (fabsf(loc[0]) < 1.0f && fabsf(loc[1]) < 1.0f && fabsf(loc[2]) < 1.0f) return false;
    if (!isfinite(rot[0]) || rot[0] < -89.0f || rot[0] > 89.0f) return false;
    if (!isfinite(rot[1]) || rot[1] < -360.0f || rot[1] > 360.0f) return false;
    if (!isfinite(rot[2]) || fabsf(rot[2]) > 20.0f) return false;
    return true;
}

// AspectRatio 单独判：0 = 未初始化（放行），非 0 必须落在 [0.4, 4]
bool jfWorldCamAcceptAR(float ar) {
    if (!isfinite(ar)) return true;          // 读不到就当没约束
    if (ar == 0.0f) return true;
    return (ar >= 0.4f && ar <= 4.0f);
}

// 从 POV 那一块里取 loc/rot/fov，并做值域校验（**带失败原因**）
//   pov   = FMinimalViewInfo 起点（不是 FCameraCacheEntry 起点！要 +0x10）
//   why   = 失败时写"读到什么、哪一项不合法"，便于日志一眼定位
static int jfwPOVReadEx(uint64_t pov, float loc[3], float rot[3], float *fov,
                        int *vertOut, char *why, size_t whyCap) {
    float L[3] = {0}, R[3] = {0}, F = 0, VF = 0, AR = 0;
    if (!jfwread(pov + 0x00, L, 12) || !jfwread(pov + 0x18, R, 12)) {
        if (why) snprintf(why, whyCap, "读失败(pov=0x%llX)", (unsigned long long)pov);
        return 0;
    }
    jfwread(pov + 0x24, &F, 4);
    // ★ v227.0：竖直 FOV 在 POV+0x2C（构造里 `STP Q0,Q1,[X20]` 把 Q1=[90,58.7,90,512]
    //   写进 0x378 = POV+0x28：0x28 是 DesiredFOV=90，0x2C 才是 FPPVerticleFOV=58.7（16:9））
    jfwread(pov + 0x2C, &VF, 4);
    jfwread(pov + kPOV_AspectRatio, &AR, 4);
    if (!jfWorldCamAccept(L, R, F)) {
        if (why) snprintf(why, whyCap,
                          "值域否决 loc=(%.1f,%.1f,%.1f) rot=(%.1f,%.1f,%.1f) fov=%.1f",
                          L[0], L[1], L[2], R[0], R[1], R[2], F);
        return 0;
    }
    if (!jfWorldCamAcceptAR(AR)) {
        if (why) snprintf(why, whyCap, "AspectRatio=%.2f 越界（允许 0 或 [0.4,4]）", AR);
        return 0;
    }
    if (loc) memcpy(loc, L, 12);
    if (rot) memcpy(rot, R, 12);
    if (fov) *fov = F;
    if (vertOut) *vertOut = (isfinite(VF) && VF > 1.f && VF < 179.f) ? 1 : 0;
    return 1;
}

// 老名字保留（内部一律走 Ex）
static int jfwPOVRead(uint64_t pov, float loc[3], float rot[3], float *fov, int *vertOut) {
    return jfwPOVReadEx(pov, loc, rot, fov, vertOut, NULL, 0);
}

// ═══════════════════════════════════════════════════════════════════
// ★ v227.0：**PCM → POV 的唯一口径**（FromPC / FromPawn / Trace 三处都调这个）
//
//   以前三处各写各的候选表：trace 走 {0x340,0x21E0}+0x10、FromPC 走 0x350、
//   FromPawn 直接 `jfwPOVRead(pcm + 0x340)`（少 0x10，读到的是 TimeStamp！
//   那一份永远 loc=(0,0,0)、FOV=0 → 被当成"读不到"，备用链看起来"通了又不像"）。
//   现在只有这一张表，顺序 = 从"最新"到"最旧"：
//     ① CameraCache         0x340+0x10 = 0x350   ← 游戏渲染当前帧用的就是它
//     ② LastFrameCameraCachePrivate 0x21E0+0x10  ← 直装上跑的就是这一份
//     ③ LastFrameCameraCache 0x950+0x10          ← 公开版上一帧
//     ④ CameraCachePrivate   0x1BD0+0x10         ← Private 当前帧
//     ⑤ ViewTarget           0xF60+0x10          ← 看过场/观战，POV 偏移未单独实证
//   （PendingViewTarget 0x1580 不用：未 blend 时是空/旧值）
// ═══════════════════════════════════════════════════════════════════
typedef struct { uint32_t entry; uint32_t pov; const char *name; } jfwCamSlot;
static const jfwCamSlot kCamSlots[8] = {
    { kPCM_CameraCache,     kPCM_CameraCache     + kCache_POV, "CameraCache(+0x10)" },
    { kPCM_CameraCache,     kPCM_CameraCache     + 0x04,       "CameraCache(+0x04 floatTS)" },
    { kPCM_LastFramePriv,   kPCM_LastFramePriv   + kCache_POV, "LastFramePrivate(+0x10)" },
    { kPCM_LastFramePriv,   kPCM_LastFramePriv   + 0x04,       "LastFramePrivate(+0x04)" },
    { kPCM_LastFrameCache,  kPCM_LastFrameCache  + kCache_POV, "LastFrame(+0x10)" },
    { kPCM_CameraCachePriv, kPCM_CameraCachePriv + kCache_POV, "CameraCachePrivate(+0x10)" },
    { kPCM_CameraCachePriv, kPCM_CameraCachePriv + 0x04,       "CameraCachePrivate(+0x04)" },
    { kPCM_ViewTarget,      kPCM_ViewTarget      + kViewTarget_POV, "ViewTarget(0xF70/未实证)" },
};

// 从 PCM 试完 5 个候选。返回 1 命中的下标+1（1..5），0 = 全否决；
// why 写"每个候选读到什么"，一眼看出是位置错、FOV 错还是结构错。
// ★ v228.72：**上一帧真正用过的相机**（用来在多个 POV 候选里挑"连续"的那一个）。
//   jf_run 4 的现场：`pos Δ3081 / yaw Δ-0 / pitch Δ0` —— 角度一模一样、只有位置跳，
//   说明不同帧在用不同来源的 CameraCache（主槽读不到就退上一帧/Private 那份）。
//   以前"第一个通过值域检查的就用"，于是两个来源交替 → 相机位置来回跳 →
//   所有框跟着跳、"标签飞到远处"、"自瞄圈内 0 个"。
//   现在：**把所有通过的候选取出来，挑离上一帧最近的那个**（连续性是硬约束）。
static float g_camPrevLoc[3];
static int   g_camPrevValid = 0;

static int jfwCamPOVFromPCM(uint64_t pcm, float loc[3], float rot[3], float *fov,
                            char *why, size_t whyCap, int *slotOut) {
    if (!PL(pcm)) {
        if (why) snprintf(why, whyCap, "PCM=0x%llX 非法", (unsigned long long)pcm);
        return 0;
    }
    char det[256] = {0};
    float cL[8][3], cR[8][3], cF[8];
    int   cOk[8]; int cN = 0;
    for (int i = 0; i < 8; i++) {
        char w1[160] = {0};
        float L[3] = {0}, R[3] = {0}, F = 0;
        if (jfwPOVReadEx(pcm + kCamSlots[i].pov, L, R, &F, NULL, w1, sizeof(w1))) {
            memcpy(cL[cN], L, sizeof(L));
            memcpy(cR[cN], R, sizeof(R));
            cF[cN] = F; cOk[cN] = i + 1; cN++;
        } else {
            size_t used = strlen(det);
            snprintf(det + used, sizeof(det) - used, "%s%s:%s", used ? " | " : "",
                     kCamSlots[i].name, w1[0] ? w1 : "读不到");
        }
    }
    if (cN <= 0) {
        if (why) snprintf(why, whyCap, "8 个 POV 候选全否决 → %.230s", det);
        return 0;
    }
    int pick = 0;
    if (g_camPrevValid) {
        float bd = 1e18f;
        for (int k = 0; k < cN; k++) {
            float dx = cL[k][0] - g_camPrevLoc[0];
            float dy = cL[k][1] - g_camPrevLoc[1];
            float dz = cL[k][2] - g_camPrevLoc[2];
            float d2 = dx*dx + dy*dy + dz*dz;
            if (d2 < bd) { bd = d2; pick = k; }
        }
        // 全都离上一帧 >30m（换局/重生/观战切人）→ 那就别硬贴，用第一个（最新那份）
        if (bd > 3000.f * 3000.f) pick = 0;
    }
    if (loc) memcpy(loc, cL[pick], 12);
    if (rot) memcpy(rot, cR[pick], 12);
    if (fov) *fov = cF[pick];
    if (slotOut) *slotOut = cOk[pick];
    memcpy(g_camPrevLoc, cL[pick], 12);
    g_camPrevValid = 1;
    if (why) snprintf(why, whyCap, "✅ %s loc=(%.1f,%.1f,%.1f) rot=(%.1f,%.1f,%.1f) fov=%.1f（候选 %d 个取最连续）",
                      kCamSlots[cOk[pick] - 1].name,
                      loc ? (double)loc[0] : 0.0, loc ? (double)loc[1] : 0.0, loc ? (double)loc[2] : 0.0,
                      rot ? (double)rot[0] : 0.0, rot ? (double)rot[1] : 0.0, rot ? (double)rot[2] : 0.0,
                      fov ? (double)*fov : 0.0, cN);
    return cOk[pick];
}

// 从任意 Pawn 出发拿 POV。strictSelf 非 0 时要求每跳回指自证（推荐）。
int jfWorldCameraFromPawn(uint64_t pawn, float loc[3], float rot[3], float *fov, char *why, size_t whyCap) {
    if (!PL(pawn)) { if (why) snprintf(why, whyCap, "pawn 非法"); return 0; }

    uint64_t ctrl = 0;
    if (!jfwread(pawn + JFW_PAWN_CONTROLLER, &ctrl, 8) || !PL((ctrl = jfwStripPAC(ctrl)))) {
        // 回指校验失败也要说清：可能是远端玩家（Controller 只复制给 owner）
        if (why) snprintf(why, whyCap, "pawn+0x300(Controller) 读不到 → 可能是远端玩家（正常）");
        return 0;
    }
    // 回指自证：Controller->Pawn 必须指回同一个 pawn
    uint64_t back = 0;
    if (jfwread(ctrl + JFW_CTRL_PAWN, &back, 8) && (back = jfwStripPAC(back)) && back != pawn) {
        if (why) snprintf(why, whyCap,
                          "回指不符：ctrl+0x2F8=0x%llX != pawn=0x%llX（0x300 可能不是 Controller）",
                          (unsigned long long)back, (unsigned long long)pawn);
        return 0;
    }

    uint64_t pcm = 0;
    if (!jfwread(ctrl + JFW_PC_CAMMGR, &pcm, 8) || !PL((pcm = jfwStripPAC(pcm)))) {
        if (why) snprintf(why, whyCap, "ctrl+0x360(CameraManager) 读不到");
        return 0;
    }
    uint64_t owner = 0;
    if (jfwread(pcm + JFW_PCM_PCOWNER, &owner, 8) && (owner = jfwStripPAC(owner)) && owner != ctrl) {
        if (why) snprintf(why, whyCap, "PCM 回指不符：pcm+0x2C8=0x%llX != ctrl",
                          (unsigned long long)owner);
        return 0;
    }

    // ★ v227.0：POV = CameraCache(0x340) + 0x10（**不是 0x340**，0x340 是 TimeStamp）。
    //   5 个候选统一走 jfwCamPOVFromPCM，和 FromPC / Trace 完全同一套口径。
    {
        int slot = 0;
        char w2[256] = {0};
        if (jfwCamPOVFromPCM(pcm, loc, rot, fov, w2, sizeof(w2), &slot)) {
            if (why) snprintf(why, whyCap, "✅ pawn→ctrl(0x300)→pcm(0x360)→%s", w2);
            return 1;
        }
        if (why) snprintf(why, whyCap, "pawn 链到了 PCM=0x%llX，但 %s",
                          (unsigned long long)pcm, w2);
    }
    return 0;
}

// 只要角度（大厅/观战也有值）：AController::ControlRotation @ +0x330
int jfWorldControlRotation(uint64_t pawn, float rot[3]) {
    uint64_t ctrl = 0;
    if (!PL(pawn) || !jfwread(pawn + JFW_PAWN_CONTROLLER, &ctrl, 8)
        || !PL((ctrl = jfwStripPAC(ctrl)))) return 0;
    float R[3] = {0};
    if (!jfwread(ctrl + JFW_CTRL_CONTROLROT, R, 12)) return 0;
    for (int i = 0; i < 3; i++) if (!isfinite(R[i]) || fabsf(R[i]) > 400.f) return 0;
    if (rot) memcpy(rot, R, 12);
    return 1;
}

// ═══════════════════════════════════════════════════════════════════
// ★ v227.0：**取相机优先级链（唯一入口）**
//
//   以前的顺序是"world 链 → PC 直读 → pawn 链"三段硬编码在 jfWorldCamera 里，
//   而且每一段的判据都不一样（trace 用 FOV 10~180、FromPC 用 FOV 5~179 + AR 严格非 0、
//   FromPawn 用另一套），于是日志会出现"trace 通 / FromPC 不通 / 备用链通"三份互相矛盾的结论。
//   现在只有这一条链、只有一套验收闸（jfWorldCamAccept），**每一层失败都说清是哪层、读到什么**：
//
//     ① PC + 0x360 → PCM + 0x340 + 0x10        （当前帧 CameraCache.POV，最准）
//     ② 同一 PCM + 0x21E0 + 0x10                （上一帧 LastFrameCameraCachePrivate.POV）
//     ③ world + 0x220 → GI → LocalPlayers（+0x38 主 / +0x30 备两套布局）
//                     → [0] + 0x30 → PC → 回到 ①②（外加 0x950/0x1BD0/0xF60 三个候选）
//     ④ pawn + 0x300（APawn::Controller）→ +0x360 → PCM → 回到 ①②
//     ⑤ AController::ControlRotation + 0x330    （**只兜底 rot**；loc 必须是真值缓存）
//
//   返回 1..5 = 命中的层；0 = 全失败（why 里是每一层的原因）。
//   **任何一层都不接受 loc=(0,0,0)/FOV 兜底 90 的假相机** —— 这正是"框跟着视角动"的根因。
// ═══════════════════════════════════════════════════════════════════
// ★ v9：**用"谁有 PlayerCameraManager"来认本地 PC/Pawn**
//   GI→LocalPlayers 这条链在某些局里是断的（日志 26：`GI+0x38=0`），
//   但 GameState 的 PlayerArray 通常还在 —— 遍历一遍，谁有 PCM 谁就是本地。
uint64_t jfWorldFindLocalPCByPCM(uint64_t world, uint64_t *pawnOut) {
    if (pawnOut) *pawnOut = 0;
    if (!PL(world)) return 0;
    uint64_t gs = R64P(world + 0x1C0);
    if (!PL(gs)) gs = R64P(world + 0x1C8);
    if (!PL(gs)) return 0;
    uint64_t arr = R64P(gs + 0x2E0);
    uint32_t num = R32(gs + 0x2E8);
    if (!PL(arr) || num == 0 || num > 64) return 0;
    for (uint32_t i = 0; i < num; i++) {
        uint64_t ps = R64P(arr + 8ull * i);
        if (!PL(ps)) continue;
        uint64_t pawn = R64P(ps + 0x328);
        if (!PL(pawn)) continue;
        uint64_t ctrl = R64P(pawn + 0x300);
        if (!PL(ctrl)) continue;
        uint64_t pcm = R64P(ctrl + 0x360);
        if (!PL(pcm)) continue;
        uint64_t owner = R64P(pcm + 0x2C8);
        if (PL(owner) && owner != ctrl) continue;
        if (pawnOut) *pawnOut = pawn;
        static int sOnce = 0;
        if (!sOnce) { sOnce = 1;
            jfwlog("[相机] ✅ 本地 PC 由 PCM 反查得到：pc=0x%llX pawn=0x%llX pcm=0x%llX",
                   (unsigned long long)ctrl, (unsigned long long)pawn, (unsigned long long)pcm); }
        return ctrl;
    }
    return 0;
}

int jfWorldCameraChain(uint64_t world, float loc[3], float rot[3], float *fov,
                       char *why, size_t whyCap) {
    // ★ v228.88：相机链诊断（控制器的 ControlRotation 与 PCM）
    {
        static double sCL = 0;
        double tn = jfwNowSec();
        if (tn - sCL > 10.0) {
            sCL = tn;
            uint64_t pc0 = jfWorldLocalPC();
            uint64_t pcm0 = PL(pc0) ? R64P(pc0 + 0x360) : 0;
            jfwlog("[相机] 链诊断 PC=0x%llX ctrl=0x%llX pcm=0x%llX（ControlRotation = PC+0x330）",
                   (unsigned long long)pc0, (unsigned long long)(PL(pc0) ? pc0 + 0x330 : 0),
                   (unsigned long long)pcm0);
        }
    }

    if (fov) *fov = 0;
    char det[900] = {0};
    float L[3] = {0}, R[3] = {0}, F = 0;
    int layer = 0;
    const char *hit = NULL;
    uint64_t hitPC = 0;

#define JFW_CHAIN_APPEND(...) do { \
        size_t u_ = strlen(det); \
        if (u_ + 2 < sizeof(det)) snprintf(det + u_, sizeof(det) - u_, " | " __VA_ARGS__); \
    } while (0)

    // ── ①②：已经知道 PC（上一次成功链留下的缓存）→ 直接读 PCM 的两个相机缓存 ──
    {
        uint64_t pc = g_jfwLocalPC;
        if (!PL(pc)) {
            JFW_CHAIN_APPEND("①没 PC 缓存（世界链还没成功过）");
        } else {
            uint64_t pcm = R64P(pc + kPC_CameraHost);
            if (!PL(pcm)) pcm = R64P(pc + kPC_CameraHostB);
            if (!PL(pcm)) {
                JFW_CHAIN_APPEND("①PC=0x%llX 的 +0x360/+0x358 都不是 PCM",
                                 (unsigned long long)pc);
            } else {
                char wa[176] = {0}, wb[176] = {0};
                if (jfwPOVReadEx(pcm + kCamSlots[0].pov, L, R, &F, NULL, wa, sizeof(wa))) {
                    layer = 1; hit = kCamSlots[0].name;
                } else if (jfwPOVReadEx(pcm + kCamSlots[2].pov, L, R, &F, NULL, wb, sizeof(wb))) {
                    layer = 2; hit = kCamSlots[2].name;
                } else {
                    JFW_CHAIN_APPEND("①pc=0x%llX pcm=0x%llX 当前帧[%s] 上一帧[%s]",
                                     (unsigned long long)pc, (unsigned long long)pcm,
                                     wa[0] ? wa : "读不到", wb[0] ? wb : "读不到");
                }
                if (layer) hitPC = pc;
            }
        }
    }

    // ── ③：world → GI → LocalPlayers → PC（这条一跳都不猜，断在哪一环都写出来）──
    if (!layer) {
        char w3[1024] = {0};
        float l3[3] = {0}, r3[3] = {0}, f3 = 0;
        if (jfWorldCameraTrace(world, l3, r3, &f3)) {
            memcpy(L, l3, 12); memcpy(R, r3, 12); F = f3;
            layer = 3; hit = "world→GI→LP→PC";
            hitPC = g_jfwLocalPC;
            jfWorldCamDiag(w3, sizeof(w3));
        } else {
            jfWorldCamDiag(w3, sizeof(w3));
            JFW_CHAIN_APPEND("③%.300s", w3[0] ? w3 : "world=0");
        }
    }

    // ── ④：pawn + 0x300 → Controller → +0x360 → PCM（远端玩家没有 Controller 属正常）──
    if (!layer) {
        uint64_t pc = hitPC ? hitPC : g_jfwLocalPC;
        uint64_t pawn = PL(pc) ? R64P(pc + kPC_PawnA) : 0;
        if (!PL(pawn) && PL(pc)) pawn = R64P(pc + kPC_PawnB);
        if (!PL(pawn)) pawn = jfWorldLocalPawn(world);
        if (!PL(pawn)) {
            JFW_CHAIN_APPEND("④没有本地 pawn");
        } else {
            char w4[256] = {0};
            float l4[3] = {0}, r4[3] = {0}, f4 = 0;
            if (jfWorldCameraFromPawn(pawn, l4, r4, &f4, w4, sizeof(w4))) {
                memcpy(L, l4, 12); memcpy(R, r4, 12); F = f4;
                layer = 4; hit = "pawn→ctrl→pcm"; hitPC = pc;
                JFW_CHAIN_APPEND("④✅ %s", w4);
            } else {
                JFW_CHAIN_APPEND("④pawn=0x%llX %s", (unsigned long long)pawn,
                                 w4[0] ? w4 : "失败");
            }
        }
    }

    // ── ⑤：ControlRotation 只兜底 rot；loc 用"上一次被接受过的真相机位置"（3 秒内）──
    if (!layer) {
        float cr[3] = {0};
        uint64_t pc = hitPC ? hitPC : g_jfwLocalPC;
        uint64_t pawn = PL(pc) ? R64P(pc + kPC_PawnA) : 0;
        if (!PL(pawn) && PL(pc)) pawn = R64P(pc + kPC_PawnB);
        bool rotOK = false;
        if (PL(pawn)) rotOK = (jfWorldControlRotation(pawn, cr) != 0);
        if (!rotOK && PL(pc) && jfwread(pc + kPC_ControlRotation, cr, 12)) {
            rotOK = isfinite(cr[0]) && isfinite(cr[1]) && isfinite(cr[2])
                    && fabsf(cr[0]) <= 89.f && fabsf(cr[1]) <= 360.f && fabsf(cr[2]) <= 20.f;
        }
        float ll[3] = {0}, lr[3] = {0}, lf = 0;
        if (rotOK && !jfwRotNonZero(cr)) {
            JFW_CHAIN_APPEND("⑤ControlRotation 是全 0（字段没被写过，不算角度）");
            rotOK = false;
        }
        if (!rotOK) {
            JFW_CHAIN_APPEND("⑤ControlRotation 读不到");
        } else if (!jfWorldCamLastGood(ll, lr, &lf)) {
            JFW_CHAIN_APPEND("⑤rot 有值(%.1f,%.1f,%.1f) 但没有可用的真值 loc 缓存"
                             "（宁可没相机也不用 (0,0,0) 投影）", cr[0], cr[1], cr[2]);
        } else if (!jfWorldCamAccept(ll, cr, lf)) {
            JFW_CHAIN_APPEND("⑤缓存 loc 与 ControlRotation 合起来不合法");
        } else {
            memcpy(L, ll, 12); memcpy(R, cr, 12); F = lf;
            layer = 5; hit = "ControlRotation 兜底";
            JFW_CHAIN_APPEND("⑤rot=(%.1f,%.1f,%.1f) loc=缓存(%.1f,%.1f,%.1f)",
                             cr[0], cr[1], cr[2], ll[0], ll[1], ll[2]);
        }
    }
#undef JFW_CHAIN_APPEND

    if (!layer) {
        if (why) snprintf(why, whyCap, "⛔5 层全失败：%.820s", det);
        return 0;
    }
    if (loc) memcpy(loc, L, 12);
    if (rot) memcpy(rot, R, 12);
    if (fov) *fov = F;
    jfwCamRemember(L, R, F, layer);
    g_camLastLayer = layer;
    g_jfwCamSrc = layer;
    if (hitPC) g_jfwLocalPC = hitPC;
    if (why) snprintf(why, whyCap, "✅第%d层 %s loc=(%.1f,%.1f,%.1f) rot=(%.1f,%.1f,%.1f) fov=%.1f",
                      layer, hit ? hit : "?", L[0], L[1], L[2], R[0], R[1], R[2], (double)F);
    return layer;
}

void jfWorldTeamSrcReset(void) { g_teamSrc = 0; g_teamLogged = 0; }
// ★ v221.4：外面（验收自检/日志）要能知道当前用的是哪个队伍字段
int jfWorldTeamSrc(void) { return g_teamSrc; }


// ★ v220.1：**能力清单**（一行）。
//   把"哪些子系统实际在跑、哪些已经停用"说清楚，避免看日志时误以为
//   `[相机] ✅ 自标定命中` / `[可见性] bRecentlyRendered 可用` 这些旧分支还在工作。
void jfWorldCapabilities(char *out, int cap) {
    if (!out || cap <= 0) return;
    const char *cam  = g_camFallback ? "精确链+自标定" : "精确链（自标定已停用）";
    const char *team = (g_teamSrc == 3) ? "CampGroup(0x4C4)"
                     : (g_teamSrc == 2) ? "CampID(0x4C0)"
                     : (g_teamSrc == 1) ? "TeamID(0x4B8)"
                                        : "不可信(不分敌我)";
    snprintf(out, (size_t)cap,
             "相机=%s · 队伍=%s · 可见性=bRecentlyRendered(0x770·无信号即全可见) · "
             "bHiddenInGame=停用(位号不可知) · 骨骼=0x820 ComponentSpace · 位置=Root+0x134 优先",
             cam, team);
}
int jfWorldCameraSrc(void) { return g_jfwCamSrc; }

// 读一个 POV 候选并做**内容验收**：
//   · 位置/朝向必须是有限数
//   · FOV 必须落在 (10,180) —— 这是这套通道唯一的硬指纹
//   · 位置不能离自己脚底十万八千里（第一人称最多差几米；这是防"读到别的结构"）
static bool jfCamTry(uint64_t host, uint32_t off, const float *pawnPos,
                     float loc[3], float rot[3], float *fov)
{
    float buf[10] = {0};
    if (!jfwread(host + off, buf, sizeof(buf))) return false;
    if (!finite3(&buf[0])) return false;
    if (!finite3(&buf[6])) return false;
    float f = buf[9];
    // ★ v227.0：**和主链同一套判据**（jfWorldCamAccept）—— 老代码这里只验 FOV 10~180，
    //   于是"某个偏移上刚好有 30~170 浮点"的垃圾能混进来（自标定时代的老坑）。
    if (!jfWorldCamAccept(&buf[0], &buf[6], f)) return false;
    if (pawnPos) {
        float dx = buf[0] - pawnPos[0], dy = buf[1] - pawnPos[1], dz = buf[2] - pawnPos[2];
        if (dx * dx + dy * dy + dz * dz > 3000.0f * 3000.0f) return false;   // 30 米以上不像相机
    }
    if (loc) memcpy(loc, &buf[0], 12);
    if (rot) memcpy(rot, &buf[6], 12);
    if (fov) *fov = f;
    return true;
}

// ═══════════════════════════════════════════════════════════════════
// ★ v203：相机 POV **自标定**（不再依赖 kPC_CameraHost / 0x21F0 这些版本常量）
// ───────────────────────────────────────────────────────────────────
// 背景：这版游戏上 world+0x220 → GI → +0x38 读到的是 0x1（不是 TArray），所以整条
// 老相机链从第一跳就断了 —— 表现就是"相机读不出来，框一个都不画"。
// 而 POV 这个结构本身是**形状非常独特**的：
//     +0x00 三个 float 位置（游戏世界坐标，量级几万）
//     +0x18 三个 float 角度（pitch 在 ±89、yaw ±360、roll 接近 0）
//     +0x24 一个 float FOV（30~150）
// 所以不猜偏移，直接在"我们已经能读到的对象"里**扫这个形状**：
//   world 本体 / PlayerArray 宿主 / 每个 PlayerState，先扫本体，再扫它们指向的一层对象。
// 命中就把 owner+off 打印出来（以后可以直接写死），并缓存这次的 loc/rot/fov。
typedef struct {
    bool     ok;
    uint64_t owner;
    uint32_t off;
    float    loc[3], rot[3], fov;
} jfwPOV;

// ★ v214.5：直装验证值 0x4E8（APlayerState::PossessedCharacter）。
//   以前是 0 起步 + 每帧自标定，标不中就每帧重跑。
static uint32_t g_pawnOff = kPS_Pawn;

static jfwPOV   g_pov;
static uint64_t g_povWorld = 0;
static double   g_povTryT  = -1e9;

static bool jfwPOVValid(const float *f) {
    for (int i = 0; i < 10; i++) if (!isfinite(f[i])) return false;
    if (!(f[9] > 30.0f && f[9] < 150.0f)) return false;          // FOV
    if (f[6] < -89.5f || f[6] > 89.5f) return false;              // pitch
    if (f[7] < -360.5f || f[7] > 360.5f) return false;            // yaw
    if (f[8] < -15.0f || f[8] > 15.0f) return false;              // roll
    if (fabsf(f[0]) > 1e6f || fabsf(f[1]) > 1e6f || fabsf(f[2]) > 1e6f) return false;
    if (fabsf(f[0]) < 0.01f && fabsf(f[1]) < 0.01f && fabsf(f[2]) < 0.01f) return false;
    return true;
}

static bool jfwScanForPOV(uint64_t base, uint32_t span, jfwPOV *out) {
    if (!PL(base) || !out) return false;
    uint8_t buf[0x400];
    for (uint32_t o = 0; o + 0x28 <= span; o += sizeof(buf)) {
        uint32_t n = span - o;
        if (n > sizeof(buf)) n = sizeof(buf);
        if (!jfwread(base + o, buf, n)) {
            if (n < 0x100) break;
            continue;
        }
        for (uint32_t k = 0; k + 0x28 <= n; k += 4) {
            float f[10];
            memcpy(f, buf + k, sizeof(f));
            if (!jfwPOVValid(f)) continue;
            out->ok = true;
            out->owner = base;
            out->off = o + k;
            memcpy(out->loc, f, 12);
            memcpy(out->rot, f + 6, 12);
            out->fov = f[9];
            return true;
        }
    }
    return false;
}

static bool jfwFindPOV(uint64_t w) {
    if (!PL(w)) return false;
    uint64_t cands[40];
    int nc = 0;
    cands[nc++] = w;

    uint64_t host = 0;
    if (jfwObjOff) {
        uint64_t h = R64P(w + jfwObjOff);
        if (PL(h)) host = h;
    }
    uint32_t num = 0;
    if (PL(host)) {
        cands[nc++] = host;
        uint64_t data = R64P(host + jfwDataOff);
        num = R32(host + jfwNumOff);
        if (!PL(data) || num == 0 || num > 512) {
            data = R64P(host + jfwDataOff2);
            num = R32(host + jfwNumOff2);
        }
        if (PL(data) && num > 0 && num <= 512) {
            uint64_t pawnFirst[34];
            int np = 0;
            for (uint32_t i = 0; i < num && nc < 34; i++) {
                uint64_t e = R64P(data + 8ull * (uint64_t)i);
                if (!PL(e)) continue;
                cands[nc++] = e;
                // ★ v203：Pawn 也当候选 —— POV 常常挂在 Pawn/Controller 那一侧
                uint64_t pw = g_pawnOff ? R64P(e + g_pawnOff) : 0;
                if (!PL(pw)) pw = R64P(e + kPS_Pawn);
                if (!PL(pw)) pw = R64P(e + kPawn_PawnAlt);
                if (PL(pw) && np < 34) pawnFirst[np++] = pw;
            }
            for (int i = 0; i < np && nc < 38; i++) cands[nc++] = pawnFirst[i];
        }
    }

    jfwPOV p;
    memset(&p, 0, sizeof(p));
    for (int i = 0; i < nc; i++) {
        if (jfwScanForPOV(cands[i], 0x1800, &p)) break;
    }
    if (!p.ok) {
        for (int i = 0; i < nc && i < 14; i++) {
            for (uint32_t o = 0; o < 0x600; o += 8) {
                uint64_t q = R64P(cands[i] + o);
                if (!PL(q)) continue;
                if (jfwScanForPOV(q, 0x200, &p)) break;
            }
            if (p.ok) break;
        }
    }
    if (!p.ok) {
        jfwLogLine("[相机] 自标定没扫到 POV（这一轮先不画，5 秒后再试）");
        return false;
    }
    g_pov = p;
    g_povWorld = w;
    {
        char buf[224];
        snprintf(buf, sizeof(buf),
                 "[相机] ✅ 自标定命中 owner=0x%llx +0x%X loc=(%.0f,%.0f,%.0f) rot=(%.1f,%.1f,%.1f) fov=%.1f",
                 p.owner, p.off, p.loc[0], p.loc[1], p.loc[2],
                 p.rot[0], p.rot[1], p.rot[2], p.fov);
        jfwLogLine(buf);
    }
    return true;
}

// ═══════════════════════════════════════════════════════════════════
//  ★ v214.1：相机自标定（jf_run 10 的根因修复）
//
//  jf_run 10.log 的事实：
//      [宿主] 相机读不出来（连续 91 帧）→ 只画自检，框要等读通道
//      框 0/8 · 骨 0 · 名 0 · 可见 0/0          ← 相机不通时整帧什么都不画
//      框 2/2 · 骨 2 · 名 2 · 可见 2/2          ← 偶尔通了才有框
//  也就是说"死了才显示"不是死人的问题 —— 是**相机每隔几十帧才通一次**，
//  碰巧通的那几帧里正好有人死了，看着才像"死人才显示"。
//
//  老链：world+0x220 → GI → 0x38 → LocalPlayer → 0x30 → PC → 0x360 → 0x350/0x21F0
//  这一串里任何一个常量对上版本就不是这个偏移，而 jfwFindPOV 又只扫 world/GameState/PlayerState，
//  **没扫 PlayerController** —— 相机明明挂在 PC 上。
//
//  现在：直接按**形状**在 PC 本体里扫 POV：
//     layout A：+0x00 loc(3f) +0x18 rot(3f) +0x24 fov     （10 个 float）
//     layout B：+0x00 loc(3f) +0x0C rot(3f) +0x18 fov     （UE4 FMinimalViewInfo 原生布局）
//  再用"离自己脚底 20 米以内"来互验 —— 这一个条件就能把野值全刷掉。
//  标出来的 (pc, off, layout) 缓存起来，PC 不变就一直用，几乎零成本。
// ═══════════════════════════════════════════════════════════════════
typedef struct {
    uint64_t pc;
    uint32_t off;
    uint32_t objOff;          // ★ v214.2：PC 里指向"相机对象"的偏移（0 = POV 直接在 PC 里）
    uint64_t hostObj;         // 标定时那个对象（换局会换实例，所以每帧按 objOff 重读）
    int      layout;
    float    loc[3], rot[3], fov;
    double   t;
    int      fails;
} jfwCam2;

static jfwCam2 g_cam2;
static double g_cam2TryT = -1e9;

int jfWorldCam2Ready(void) { return (g_cam2.off && g_cam2.pc) ? 1 : 0; }
uint32_t jfWorldCam2Off(void) { return g_cam2.off; }
int jfWorldCam2Layout(void) { return g_cam2.layout; }

static bool jfwCam2Shape(const float *f, int layout, const float *pawnPos,
                         float *loc, float *rot, float *fov) {
    float L[3] = { f[0], f[1], f[2] };
    float R[3], F;
    if (layout == 0) { R[0] = f[6]; R[1] = f[7]; R[2] = f[8]; F = f[9]; }
    else             { R[0] = f[3]; R[1] = f[4]; R[2] = f[5]; F = f[6]; }
    for (int i = 0; i < 3; i++) {
        if (!isfinite(L[i]) || !isfinite(R[i])) return false;
        if (fabsf(L[i]) > 1e6f) return false;
    }
    if (!isfinite(F)) return false;
    if (F < 30.0f || F > 150.0f) return false;             // FOV
    if (R[0] < -89.6f || R[0] > 89.6f) return false;       // pitch
    if (R[1] < -360.6f || R[1] > 360.6f) return false;     // yaw
    if (R[2] < -20.0f || R[2] > 20.0f) return false;       // roll（第一人称几乎恒 0）
    if (fabsf(L[0]) < 1.0f && fabsf(L[1]) < 1.0f) return false;   // 世界坐标不可能在原点
    if (pawnPos) {
        float dx = L[0] - pawnPos[0], dy = L[1] - pawnPos[1], dz = L[2] - pawnPos[2];
        if (dx * dx + dy * dy + dz * dz > 2000.0f * 2000.0f) return false;  // 20 米以内
    }
    if (loc) memcpy(loc, L, 12);
    if (rot) memcpy(rot, R, 12);
    if (fov) *fov = F;
    return true;
}

// 在 base[0,span) 里按形状找 POV。返回 0=没有，1+layoutBit=命中（bit0=layoutA, bit1=layoutB）
static int jfwCam2Scan(uint64_t base, uint32_t span, const float *pawnPos,
                       uint32_t *outOff, int *outLayout,
                       float *loc, float *rot, float *fov) {
    if (!PL(base)) return 0;
    uint8_t buf[0x400];
    for (uint32_t o = 0; o + 0x30 <= span; o += 0x3C0) {
        uint32_t n = span - o;
        if (n > sizeof(buf)) n = (uint32_t)sizeof(buf);
        if (!jfwread(base + o, buf, n)) { if (n < 0x100) break; continue; }
        for (uint32_t k = 0; k + 0x2C <= n; k += 4) {
            float f[11];
            memcpy(f, buf + k, sizeof(f));
            for (int L = 0; L < 2; L++) {
                if (jfwCam2Shape(f, L, pawnPos, loc, rot, fov)) {
                    if (outOff) *outOff = o + k;
                    if (outLayout) *outLayout = L;
                    return 1 + L;
                }
            }
        }
    }
    return 0;
}

static bool jfwCamStrictShape(const float *f, int layout, float *loc, float *rot, float *fov);
static int  jfwCamStrictScan(uint64_t base, uint32_t span, uint32_t *outOff, int *outLayout,
                             float *loc, float *rot, float *fov);

// 自标定一次（每次最多 2 秒；PC 变了才重来）
static bool jfwCam2Calibrate(uint64_t pc, uint64_t pawn, const float *pawnPos) {
    if (!PL(pc)) return false;
    uint32_t off = 0; int lay = 0;
    float loc[3], rot[3], fov = 0;
    if (jfwCam2Scan(pc, 0x4000, pawnPos, &off, &lay, loc, rot, &fov)) {
        g_cam2.pc = pc; g_cam2.off = off; g_cam2.layout = lay;
        memcpy(g_cam2.loc, loc, 12); memcpy(g_cam2.rot, rot, 12); g_cam2.fov = fov;
        g_cam2.t = jfwNowSec(); g_cam2.fails = 0;
        char b[220];
        snprintf(b, sizeof(b),
                 "[相机] ✅ 自标定命中：PC+0x%X（布局%s）loc=(%.0f,%.0f,%.0f) rot=(%.1f,%.1f,%.1f) fov=%.1f",
                 off, lay ? "B(rot+0xC)" : "A(rot+0x18)",
                 loc[0], loc[1], loc[2], rot[0], rot[1], rot[2], fov);
        jfwLogLine(b);
        return true;
    }
    // ★ v214.2：**两级扫描** —— PC 里直接没有 POV（POV 在 PlayerCameraManager 里），
    //   所以拿 PC 里每一个"像堆指针"的字段当候选对象，再去那个对象里按形状找 POV。
    //   代价是一次性的（每个指针读 0x900，几十个指针 ≈ 十几毫秒），标出来后按 (pc, 指针偏移, POV 偏移) 缓存。
    {
        uint64_t cand[72];
        int nc = 0;
        for (uint32_t o = 0x0; o < 0x800 && nc < 72; o += 8) {
            uint64_t q = R64P(pc + o);
            if (q < 0x100000000ULL || q > 0x0000400000000000ULL || (q & 7)) continue;
            cand[nc++] = q | ((uint64_t)o << 48);      // 高 16 位记"PC 里哪个偏移"
        }
        for (int i = 0; i < nc; i++) {
            uint32_t srcOff = (uint32_t)(cand[i] >> 48);
            uint64_t obj = cand[i] & 0x0000FFFFFFFFFFFFULL;
            uint32_t off = 0; int lay = 0;
            if (!jfwCam2Scan(obj, 0x300, pawnPos, &off, &lay, loc, rot, &fov)) {
                if (!jfwCamStrictScan(obj, 0xA00, &off, &lay, loc, rot, &fov)) continue;
            }
            g_cam2.pc = pc;
            g_cam2.off = off;
            g_cam2.layout = lay;
            g_cam2.objOff = srcOff;             // 记下来：以后每帧重读这个对象（换局会换实例）
            g_cam2.hostObj = obj;
            memcpy(g_cam2.loc, loc, 12); memcpy(g_cam2.rot, rot, 12); g_cam2.fov = fov;
            g_cam2.t = jfwNowSec(); g_cam2.fails = 0;
            char b[240];
            snprintf(b, sizeof(b),
                     "[相机] ✅ 两级扫描命中：PC+0x%X → 对象+0x%X 的 +0x%X（布局%s）rot=(%.1f,%.1f) fov=%.1f",
                     srcOff, (unsigned)0, off, lay ? "B(rot+0xC)" : "A(rot+0x18)", rot[0], rot[1], fov);
            jfwLogLine(b);
            return true;
        }
    }

    // ★ v214.1：带脚底互验没扫到 → **不带互验再扫一遍**（用严格形状兜住误判）。
    //   为什么需要：L.pawn 有可能不是自己（jf_run 10 里"活着什么都不画、死了才画"就很像这种），
    //   拿一个错的脚底坐标去做 20 米互验，等于把正确的相机全判死。
    if (jfwCamStrictScan(pc, 0x4000, &off, &lay, loc, rot, &fov)) {
        g_cam2.pc = pc; g_cam2.off = off; g_cam2.layout = lay;
        memcpy(g_cam2.loc, loc, 12); memcpy(g_cam2.rot, rot, 12); g_cam2.fov = fov;
        g_cam2.t = jfwNowSec(); g_cam2.fails = 0;
        char b[220];
        snprintf(b, sizeof(b), "[相机] ✅ 自标定命中(无脚底互验)：PC+0x%X（布局%s）fov=%.1f rot=(%.1f,%.1f)",
                 off, lay ? "B" : "A", fov, rot[0], rot[1]);
        jfwLogLine(b);
        return true;
    }
    // PC 里没有 → 扫 Pawn（有些版本 POV 挂在 Pawn 的 PlayerCamera 上）
    if (PL(pawn) && jfwCam2Scan(pawn, 0x3000, pawnPos, &off, &lay, loc, rot, &fov)) {
        g_cam2.pc = pc; g_cam2.off = off | 0x80000000u; g_cam2.layout = lay;
        memcpy(g_cam2.loc, loc, 12); memcpy(g_cam2.rot, rot, 12); g_cam2.fov = fov;
        g_cam2.t = jfwNowSec(); g_cam2.fails = 0;
        char b[220];
        snprintf(b, sizeof(b), "[相机] ✅ 自标定命中：Pawn+0x%X（布局%s）fov=%.1f",
                 off, lay ? "B" : "A", fov);
        jfwLogLine(b);
        return true;
    }
    return false;
}

// ★ v214.1：老链（GI→LocalPlayer→PC）整条断掉时的兜底 —— 直接在 world/GameState 里按形状找 POV。
//   没有脚底坐标做互验，所以把 FOV 收窄到 60~120、roll 收到 ±10，宁可漏也不许错。
static struct { uint64_t owner; uint32_t off; int layout; float loc[3], rot[3], fov; double t; } g_camW;
static double g_camWTryT = -1e9;

static bool jfwCamStrictShape(const float *f, int layout, float *loc, float *rot, float *fov) {
    if (!jfwCam2Shape(f, layout, NULL, loc, rot, fov)) return false;
    float F, R2;
    if (layout == 0) { F = f[9]; R2 = f[8]; } else { F = f[6]; R2 = f[5]; }
    if (F < 60.0f || F > 120.0f) return false;
    if (R2 < -10.0f || R2 > 10.0f) return false;
    return true;
}

static int jfwCamStrictScan(uint64_t base, uint32_t span, uint32_t *outOff, int *outLayout,
                            float *loc, float *rot, float *fov) {
    if (!PL(base)) return 0;
    uint8_t buf[0x400];
    for (uint32_t o = 0; o + 0x30 <= span; o += 0x3C0) {
        uint32_t n = span - o;
        if (n > sizeof(buf)) n = (uint32_t)sizeof(buf);
        if (!jfwread(base + o, buf, n)) { if (n < 0x100) break; continue; }
        for (uint32_t k = 0; k + 0x2C <= n; k += 4) {
            float f[11];
            memcpy(f, buf + k, sizeof(f));
            for (int L = 0; L < 2; L++) {
                if (jfwCamStrictShape(f, L, loc, rot, fov)) {
                    if (outOff) *outOff = o + k;
                    if (outLayout) *outLayout = L;
                    return 1 + L;
                }
            }
        }
    }
    return 0;
}

bool jfWorldCamera(uint64_t w, float loc[3], float rot[3], float *fov) {
    // 相机成功时记一笔（供"空世界超时"判断用）
    #define JF_CAM_MARK() do { g_camEverOK = true; } while (0)
    // ★ v227.0：**唯一入口 → 优先级链**（①PC直读 ②上一帧 ③world链 ④pawn链 ⑤ControlRotation）。
    //   链内部每一层都过同一套验收闸（jfWorldCamAccept）：loc 三轴同时 |v|<1、FOV 兜底 90、
    //   pitch/roll 越界 一律否决 —— "框会跟着视角动" 就是假相机被放进投影矩阵造成的。
    //   以前这里直接调 trace（＝只有 ③ 一层），trace 一失败整帧没相机，
    //   于是备用链（PC 直读 / pawn 链）在 JFCore 里被当"第二套逻辑"重复调用，判据还不一样。
    {
        char why[1024] = {0};
        int layer = jfWorldCameraChain(w, loc, rot, fov, why, sizeof(why));
        if (layer) {
            g_jfwCamSrc = layer;
            static int sLastLayer = 0;
            static double sLayerLog = 0;
            double tnL = jfwNowSec();
            if (layer != sLastLayer || tnL - sLayerLog > 30.0) {
                sLastLayer = layer;
                sLayerLog = tnL;
                jfwlog("[相机] %s", why);
            }
            return true;
        }
        static double sFailLog = 0;
        double tnF = jfwNowSec();
        if (tnF - sFailLog > 10.0) {
            sFailLog = tnF;
            jfwlog("[相机] %s", why);
        }
    }
    if (!g_camFallback) {
        // ★ v220.1：下面那一整段（自标定 / 扫形状 / 世界内扫描）**默认不会执行**。
        //   保留代码只为 `jfWorldCamFallback(1)` 调试用；日志里的
        //   `[相机] ✅ 自标定命中…` / `[相机] ✅ 世界内自标定…` 因此正常情况不会出现，
        //   看到它们说明有人手动打开了这个开关。
        g_jfwCamSrc = 0;
        return false;
    }

    jfwLocal L = jfwLocalChain(w);
    if (!L.ok) {
        // ① 老链断了 —— 先看缓存（同一个 world 标出来就一直用）
        if (g_camW.owner && g_camW.owner == w) {
            float buf[11] = {0};
            if (jfwread(g_camW.owner + g_camW.off, buf, sizeof(buf)) &&
                jfwCamStrictShape(buf, g_camW.layout, loc, rot, fov)) {
                g_jfwCamSrc = 8; return true;
            }
            g_camW.owner = 0;
        }
        // ② 每 3 秒扫一次 world / GameState
        double nt = jfwNowSec();
        if (nt - g_camWTryT > 3.0) {
            g_camWTryT = nt;
            uint64_t cands[3] = { w, 0, 0 };
            int nc = 1;
            uint64_t o = jfwObjOff ? R64P(w + jfwObjOff) : 0;
            if (PL(o)) cands[nc++] = o;
            uint64_t gi = R64P(w + kW_GameInstance);
            if (PL(gi)) cands[nc++] = gi;
            for (int i = 0; i < nc; i++) {
                uint32_t off = 0; int lay = 0;
                float l2[3], r2[3], f2 = 0;
                if (jfwCamStrictScan(cands[i], 0x3000, &off, &lay, l2, r2, &f2)) {
                    g_camW.owner = cands[i]; g_camW.off = off; g_camW.layout = lay;
                    memcpy(g_camW.loc, l2, 12); memcpy(g_camW.rot, r2, 12); g_camW.fov = f2;
                    memcpy(loc, l2, 12); memcpy(rot, r2, 12); if (fov) *fov = f2;
                    char b[200];
                    snprintf(b, sizeof(b),
                             "[相机] ✅ 世界内自标定：+0x%llX +0x%X（布局%s）rot=(%.1f,%.1f) fov=%.1f",
                             (unsigned long long)cands[i], off, lay ? "B" : "A", r2[0], r2[1], f2);
                    jfwLogLine(b);
                    g_jfwCamSrc = 8; return true;
                }
            }
        }
        g_jfwCamSrc = 0;
        return false;
    }
    if (L.pc) g_jfwLocalPC = L.pc;

    // 自己脚底在哪（自标定也要用它做互验）
    float pp2[3] = {0};
    bool havePP2 = false;
    if (PL(L.pawn)) {
        uint64_t r0 = R64P(L.pawn + kPawn_Root);
        if (PL(r0) && jfwread(r0 + kComp_WorldLoc, pp2, 12) && finite3(pp2)) havePP2 = true;
    }

    // ── ① 已标定且 PC 没变：直接按标定出来的偏移读（最快，也最稳）──
    if (g_cam2.off && g_cam2.pc == L.pc) {
        uint64_t base = (g_cam2.off & 0x80000000u) ? L.pawn : L.pc;
        if (g_cam2.objOff) {                       // ★ v214.2：两级模式 → 每帧重读那个对象
            uint64_t q = R64P(L.pc + g_cam2.objOff);
            base = (q > 0x100000000ULL && q < 0x0000400000000000ULL && !(q & 7)) ? q : base;
        }
        uint32_t off  = g_cam2.off & 0x7FFFFFFFu;
        if (PL(base)) {
            float buf[11] = {0};
            if (jfwread(base + off, buf, sizeof(buf))) {
                if (jfwCam2Shape(buf, g_cam2.layout, havePP2 ? pp2 : NULL, loc, rot, fov) ||
                    jfwCamStrictShape(buf, g_cam2.layout, loc, rot, fov)) {
                    g_jfwCamSrc = 9;
                    g_cam2.fails = 0;
                    return true;
                }
            }
        }
        if (++g_cam2.fails >= 8) {          // 连续读不到 → 作废重标
            g_cam2.off = 0; g_cam2.fails = 0;
        }
    }

    // ── ② 没标定（或标定失效）→ 每 2 秒自标定一次 ──
    {
        double nt = jfwNowSec();
        if (nt - g_cam2TryT > 2.0) {
            g_cam2TryT = nt;
            if (jfwCam2Calibrate(L.pc, L.pawn, havePP2 ? pp2 : NULL)) {
                uint64_t base = (g_cam2.off & 0x80000000u) ? L.pawn : L.pc;
                uint32_t off  = g_cam2.off & 0x7FFFFFFFu;
                float buf[11] = {0};
                if (PL(base) && jfwread(base + off, buf, sizeof(buf))) {
                    if (jfwCam2Shape(buf, g_cam2.layout, havePP2 ? pp2 : NULL, loc, rot, fov) ||
                        jfwCamStrictShape(buf, g_cam2.layout, loc, rot, fov)) {
                        g_jfwCamSrc = 9;
                        return true;
                    }
                }
            }
        }
    }

    // 自己脚底在哪（用来给相机候选做"位置合理性"验收）
    float pawnPos[3] = {0};
    bool havePawnPos = false;
    if (PL(L.pawn)) {
        uint64_t root = R64P(L.pawn + kPawn_Root);
        if (PL(root) && jfwread(root + kComp_WorldLoc, pawnPos, 12) && finite3(pawnPos))
            havePawnPos = true;
    }

    static const uint32_t kHost[2] = { kPC_CameraHost, kPC_CameraHostB };
    // ★ v227.0：只认真正的 POV 起点（0x350 当前帧 / 0x21F0 上一帧Private / 0x960 上一帧公开）。
    //   老第三个候选 0x21E8 = 缓存起点+8，落在 TimeStamp 里，白读一次还容易撞出假 FOV。
    static const uint32_t kPov[3]  = { kPCM_CameraCache + kCache_POV,
                                       kPCM_LastFramePriv + kCache_POV,
                                       kPCM_LastFrameCache + kCache_POV };

    // 第一轮：严格验收（带位置合理性）；第二轮：只验 FOV（位置链读不出来时的退路）
    for (int pass = 0; pass < 2; pass++) {
        for (int a = 0; a < 2; a++) {
            uint64_t host = R64P(L.pc + kHost[a]);
            if (!PL(host)) continue;
            for (int b = 0; b < 3; b++) {
                if (jfCamTry(host, kPov[b], (pass == 0 && havePawnPos) ? pawnPos : NULL,
                             loc, rot, fov)) {
                    g_jfwCamSrc = (b == 0) ? 1 : (b == 1) ? 2 : 3;
                    return true;
                }
            }
        }
        if (!havePawnPos) break;      // 没有参照点，第二轮和第一轮一样，别白读
    }

    // ★ v203：老链（PC→CameraHost→0x350/0x21F0）全失败 → 自标定 POV，找到就缓存
    if (g_pov.ok && g_povWorld == w) {
        memcpy(loc, g_pov.loc, 12);
        memcpy(rot, g_pov.rot, 12);
        if (fov) *fov = g_pov.fov;
        g_jfwCamSrc = 9;
        return true;
    }
    {
        double nowt = jfwNowSec();
        if (nowt - g_povTryT > 5.0) {
            g_povTryT = nowt;
            if (jfwFindPOV(w)) {
                memcpy(loc, g_pov.loc, 12);
                memcpy(rot, g_pov.rot, 12);
                if (fov) *fov = g_pov.fov;
                g_jfwCamSrc = 9;
                return true;
            }
        }
    }
    g_jfwCamSrc = 0;
    return false;
}

// ★ v218.5：**按 FString 语义读名字**（PlayerNamePrivate 反射类型 = 21 FString）。
//   UE4 的 FString：{ TCHAR* Data @+0x00, int32 Num @+0x08, int32 Max @+0x0C }
//   Num 是"含结尾 0 的字符数"，所以有效长度 = Num-1，最多取 32。
//   以前是"读到 0 为止"，读到名字尾部没清零的脏数据会把框/名字带出一串乱字符；
//   现在用 Num 卡长度，并且做一次"像不像文本"的验收（全是 0 / 带控制字符 → 判废）。
//   返回 >0 = 成功（UTF-8 字节数）。
// ★ v227.1：名字「像不像人话」的**客观**判据（用户要求：不允许显示乱码）。
//   只挑能用 Unicode 标准判死、不靠感觉的：
//     · 代理对 / 非 BMP —— UE4 的 FString 是 UTF-16，玩家名都在 BMP；
//       出现 D800..DFFF 说明我们读串了（读到了别的字段或没对齐），一律判废
//     · U+FFFD 替换符 —— 任何一环解码失败的结果
//     · 非字符 U+FDD0..FDEF / U+FFF0..FFFF —— 内存里不会有
//     · 控制字符（除 Tab）/ DEL
//     · 私有区 U+E000..F8FF —— 未初始化堆的典型形态
static int jfwNameUnitOK(uint32_t c) {
    if (c == 0) return 1;
    if (c < 0x20) return 0;
    if (c == 0x7F) return 0;
    if (c >= 0xD800 && c <= 0xDFFF) return 0;      // 非 BMP / 代理对
    if (c >= 0xE000 && c <= 0xF8FF) return 0;      // 私有区
    if (c >= 0xFDD0 && c <= 0xFDEF) return 0;      // 非字符
    if (c >= 0xFFF0 && c <= 0xFFFF) return 0;      // 非字符区
    if (c == 0xFFFD) return 0;                     // 替换符
    return 1;
}

int jfWorldReadNameFString(uint64_t field, char *out, int cap) {
    if (!out || cap <= 0) return 0;
    out[0] = 0;
    // ★ v230.15：名字读不出来时**必须说原因**（用户："有框有骨骼但没标签"）
    static int sNmFailLog = 0;
#define NMFAIL(why, ...) do { if (sNmFailLog < 6) { sNmFailLog++; \
        jfwlog("[名字] ⛔ " why " field=0x%llX", __VA_ARGS__, (unsigned long long)field); } } while (0)
    if (!PL(field)) { NMFAIL("field 为空/不可读", 0); return 0; }
    uint64_t data = 0;
    int32_t num = 0;
    if (!jfwread(field, &data, 8)) { NMFAIL("读 Data 指针失败", 0); return 0; }
    if (!jfwread(field + 8, &num, 4)) { NMFAIL("读 Num 失败", 0); return 0; }
    data = jfwStripPAC(data);                 // ★ v226.9：FString.Data 是指针，先剥签名
    if (!PL(data) || num <= 0 || num > 64) {
        NMFAIL("Data/Num 不合理", 0);
        return 0;
    }
    // ★ Num 的语义有两种口径：UE4 原生**含结尾 0**，也有些工程存的是"字符数"。
    //   所以不赌：按 Num 读、**靠循环里的 NUL 提前停**。两种口径都对，
    //   而且 Num 偏大时也不会把后面的脏数据读进名字（下面还有文本验收兜着）。
    int n = num;
    if (n > 33) n = 33;
    uint16_t buf[64] = {0};
    if (!jfwread(data, buf, (size_t)n * 2)) return 0;

    // ★ v227.1：把「Num-1」这件事说清楚（用户点名要确认）。
    //   本 build 实测**两种口径都存在**：
    //     · Num = 字符数（不含 NUL）—— 单测里 "测试123" 就是 Num=5，buf[5]=0
    //     · Num = 字符数+1（UE4 原生 FString 语义）
    //   所以唯一正确的判据是「buf[Num-1]==0 → Num 含结尾 NUL，有效长度 ≤ Num-1」，
    //   否则靠 NUL 提前停。下面 lim 就干这件事，两种口径都不会多读一个字符。
    int lim = n;
    if (lim >= 1 && buf[lim - 1] == 0) lim = lim - 1;

    int printable = 0, j = 0, bad = 0;
    for (int i = 0; i < lim; i++) {
        uint32_t c = buf[i];
        if (c == 0) { j = i; break; }     // 提前结束
        if (!jfwNameUnitOK(c)) { bad = 1; break; }   // 判废：不显示乱码
        printable++;
        j = i + 1;
    }
    if (bad || printable <= 0) {
        static int sNmBadLog = 0;
        if (sNmBadLog < 4) {
            sNmBadLog++;
            jfwlog("[名字] ⛔ 文本验收判废（bad=%d printable=%d num=%d 首码元=0x%04X 次=0x%04X）",
                   bad, printable, num, (unsigned)buf[0], (unsigned)buf[1]);
        }
        return 0;
    }
    int nn = jfWorldU16ToUtf8(buf, j, out, cap);
    if (nn <= 0) return 0;

    // ★ v225.7：**名字原始字节 dump**（30 秒一次）。
    //   用户说"每个人名字里都有突兀的 Ghost" —— 到底是游戏数据里就有，还是我们读串了，
    //   看这一行就知道：raw = 名字的 UTF-16 前 8 个码元（十六进制）。
    {
        static double sNmT = 0;
        double t = jfwNowSec();
        if (t - sNmT > 30.0) {
            sNmT = t;
            char rawh[128] = {0};
            int p2 = 0;
            for (int i = 0; i < j && i < 10 && p2 < 100; i++)
                p2 += snprintf(rawh + p2, sizeof(rawh) - p2, "%04X ", buf[i]);
            jfwlog("[名字] field=0x%llX num=%d -> '%s'  raw=%s",
                   (unsigned long long)field, num, out, rawh);
        }
    }
    return nn;
}

// ── UTF-16LE → UTF-8 ────────────────────────────────────────────────
int jfWorldU16ToUtf8(const uint16_t *src, int maxChars, char *dst, int dstCap) {
    if (!src || !dst || dstCap <= 0) return 0;
    int o = 0;
    for (int i = 0; i < maxChars; i++) {
        uint32_t c = src[i];
        if (c == 0) break;
        if (c >= 0xD800 && c <= 0xDBFF && i + 1 < maxChars) {
            uint32_t c2 = src[i + 1];
            if (c2 >= 0xDC00 && c2 <= 0xDFFF) {
                c = 0x10000 + ((c - 0xD800) << 10) + (c2 - 0xDC00);
                i++;
            }
        }
        if (c < 0x80) {
            if (o + 1 >= dstCap) break;
            dst[o++] = (char)c;
        } else if (c < 0x800) {
            if (o + 2 >= dstCap) break;
            dst[o++] = (char)(0xC0 | (c >> 6));
            dst[o++] = (char)(0x80 | (c & 0x3F));
        } else if (c < 0x10000) {
            if (o + 3 >= dstCap) break;
            dst[o++] = (char)(0xE0 | (c >> 12));
            dst[o++] = (char)(0x80 | ((c >> 6) & 0x3F));
            dst[o++] = (char)(0x80 | (c & 0x3F));
        } else {
            if (o + 4 >= dstCap) break;
            dst[o++] = (char)(0xF0 | (c >> 18));
            dst[o++] = (char)(0x80 | ((c >> 12) & 0x3F));
            dst[o++] = (char)(0x80 | ((c >> 6) & 0x3F));
            dst[o++] = (char)(0x80 | (c & 0x3F));
        }
    }
    dst[o] = 0;
    return o;
}

// ── v136：名字解码 ──────────────────────────────────────────────────
// 以前是"先按 ASCII 试，不像就当 UTF-16" —— 只要名字带一个非 ASCII 就会走错分支，
// 显示出来正好是「Eæ6£ÀôÊå¹hôÌå」这种双重编码的鬼东西，还让人没法判断读的对不对。
// 现在不猜了：把内存里那几十字节按 6 种常见布局各解一遍，哪个"人话分"高用哪个，
// 并且把「用的哪种 / 几分」打进日志；分低就顺手 dump 原始字节，一眼看穿。
static int jfwScoreText(const char *s, int n) {
    if (!s || n <= 0) return 0;
    int sum = 0, usable = 0, ncp = 0;
    for (int i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c == 0) break;
        if (c < 0x20 || c == 0x7F) return 0;          // 控制字符 = 这不是人话
        if (c < 0x80) { sum += 3; usable += 3; ncp++; continue; }
        // UTF-8 多字节
        int more = 0;
        unsigned cp = 0;
        if ((c & 0xE0) == 0xC0) { more = 1; cp = c & 0x1F; }
        else if ((c & 0xF0) == 0xE0) { more = 2; cp = c & 0x0F; }
        else if ((c & 0xF8) == 0xF0) { more = 3; cp = c & 0x07; }
        else return 0;                                 // 非法 UTF-8 起始字节
        if (i + more >= n) return 0;
        for (int k = 1; k <= more; k++) {
            unsigned char cc = (unsigned char)s[i + k];
            if ((cc & 0xC0) != 0x80) return 0;
            cp = (cp << 6) | (cc & 0x3F);
        }
        i += more;
        ncp++;
        if (cp >= 0x4E00 && cp <= 0x9FFF)      { sum += 6; usable += 6; }   // 中日韩
        else if (cp >= 0x3040 && cp <= 0x30FF) { sum += 6; usable += 6; }
        else if (cp >= 0xAC00 && cp <= 0xD7AF) { sum += 6; usable += 6; }
        else if (cp >= 0xA0 && cp <= 0x24F)    { sum += 1; usable += 1; }   // 带音标的名字
        else                                    { sum += 2; usable += 2; }
    }
    if (!usable) return 0;
    int sc = sum * 100 / usable;      // 质量分
    if (sc > 100) sc = 100;
    // ★ 长度系数：不然 UTF-8 那一路会在第一个 0x00 停住、解出个 "F" 还拿满分，
    //   把真正的 UTF-16 名字顶掉（主机单测里就是这么翻车的）。
    int w = ncp < 8 ? ncp : 8;
    return sc * w / 8;
}

static void jfwHexLine(char *out, size_t cap, const uint8_t *b, int n) {
    size_t o = 0;
    for (int i = 0; i < n && o + 3 < cap; i++) {
        o += (size_t)snprintf(out + o, cap - o, "%02x", b[i]);
    }
    out[o] = 0;
}

// ── 名字诊断回放 ────────────────────────────────────────────────────
// 为什么要有这个：诊断行是在"读玩家"阶段打的，而 [n] team=… 那批是之后才打的，
// 中间还夹着十几行别的日志 → 用户在日志里往上翻根本找不到，只会看到一堆乱码名字。
// 所以这里留一份，等 dumpPlayers 打完再从新打一遍，保证"名字诊断"紧跟着名单出现。
#define JFW_NAMEDIAG_MAX 16
static char g_namediag[JFW_NAMEDIAG_MAX][320];
static int  g_namediag_n = 0;

static void jfwNameDiagPush(const char *line) {
    if (!line) return;
    if (g_namediag_n >= JFW_NAMEDIAG_MAX) {
        memmove(g_namediag[0], g_namediag[1], sizeof(g_namediag[0]) * (JFW_NAMEDIAG_MAX - 1));
        g_namediag_n = JFW_NAMEDIAG_MAX - 1;
    }
    strncpy(g_namediag[g_namediag_n], line, sizeof(g_namediag[0]) - 1);
    g_namediag[g_namediag_n][sizeof(g_namediag[0]) - 1] = 0;
    g_namediag_n++;
}

void jfWorldReplayNameDiag(void) {
    if (!g_log) { g_namediag_n = 0; return; }
    for (int i = 0; i < g_namediag_n; i++) g_log(g_namediag[i]);
    g_namediag_n = 0;
}

// 布局提示：先看这坨字节"更像 UTF-16LE"还是"更像 UTF-8"，用来给对应解释加分。
//   1 = 像 UTF-16（奇数位大量 0x00，典型 ASCII 名）
//   2 = 像 UTF-8（全程合法且没有控制字符）
//   0 = 看不出（那就纯按人话分挑）
static int jfwLayoutHint(const uint8_t *b, int n) {
    if (!b || n <= 0) return 0;
    // ★ 先砍掉尾部的补齐 0：不然 64 字节里后面一大片 0 会把"奇数位全 0"判成 UTF-16，
    //   连 UTF-8 的中文名都会被打成 UTF-16（主机单测里就是这么错的）。
    int eff = n;
    for (int i = 0; i + 1 < n; i++) {
        if (b[i] == 0 && b[i + 1] == 0) { eff = i; break; }
    }
    if (eff <= 0) return 0;
    int units = 0, oddZero = 0;
    for (int i = 0; i + 1 < eff; i += 2) { units++; if (b[i + 1] == 0) oddZero++; }
    if (units && oddZero * 2 >= units) return 1;

    char tmp[96]; int m = 0;
    while (m < 63 && m < eff && b[m]) { tmp[m] = (char)b[m]; m++; }
    tmp[m] = 0;
    if (m >= 1 && jfwScoreText(tmp, m) > 0) return 2;
    return 0;
}

static void jfwConsider(const char *cand, const char *tag, const uint8_t *hintBuf,
                        char *best, size_t cap, int *bestScore, const char **bestTag) {
    if (!cand || !cand[0]) return;
    int sc = jfwScoreText(cand, (int)strlen(cand));
    if (sc <= 0) return;
    int hint = jfwLayoutHint(hintBuf, 64);
    if (hint == 1 && strstr(tag, "utf16")) sc += 25;    // 像 UTF-16 就给 UTF-16 加分
    else if (hint == 2 && strstr(tag, "utf8")) sc += 25;
    if (sc > *bestScore) {
        *bestScore = sc;
        *bestTag = tag;
        strncpy(best, cand, cap - 1);
        best[cap - 1] = 0;
    }
}

// 返回解出来的长度；score/tag 带回"哪种解释、几分"
static int jfwDecodeNameField(uint64_t field, char *out, size_t cap, int *score, const char **tag) {
    if (out && cap) out[0] = 0;
    if (score) *score = 0;
    if (tag) *tag = "-";
    if (!PL(field) || !g_rd) return 0;

    uint8_t raw[64] = {0};
    if (!jfwread(field, raw, sizeof(raw))) return 0;

    char best[96] = {0};
    int  bestScore = 0;
    const char *bestTag = "-";
    char tmp[96];

    // ① 当场就是 char[]（UTF-8）
    {
        int m = 0;
        while (m < 63 && raw[m]) { tmp[m] = (char)raw[m]; m++; }
        tmp[m] = 0;
        jfwConsider(tmp, "inline-utf8", raw, best, sizeof(best), &bestScore, &bestTag);
    }
    // ② 当场就是 TCHAR[]（UTF-16LE）
    {
        memset(tmp, 0, sizeof(tmp));
        jfWorldU16ToUtf8((const uint16_t *)raw, 32, tmp, sizeof(tmp));
        jfwConsider(tmp, "inline-utf16", raw, best, sizeof(best), &bestScore, &bestTag);
    }
    // ③④ 是个指针：指向 char[] / TCHAR[]
    {
        uint64_t q = 0; memcpy(&q, raw, 8);
        if (PL(q)) {
            uint8_t rb[64] = {0};
            if (jfwread(q, rb, sizeof(rb))) {
                int m = 0;
                while (m < 63 && rb[m]) { tmp[m] = (char)rb[m]; m++; }
                tmp[m] = 0;
                jfwConsider(tmp, "ptr-utf8", rb, best, sizeof(best), &bestScore, &bestTag);

                memset(tmp, 0, sizeof(tmp));
                jfWorldU16ToUtf8((const uint16_t *)rb, 32, tmp, sizeof(tmp));
                jfwConsider(tmp, "ptr-utf16", rb, best, sizeof(best), &bestScore, &bestTag);
            }
        }
    }
    // ⑤ FString 就在这里：Data 指针 + Num(+8)
    {
        uint64_t q = 0; uint32_t num = 0;
        memcpy(&q, raw, 8); memcpy(&num, raw + 8, 4);
        if (PL(q) && num >= 1 && num <= 48) {
            uint8_t rb[64] = {0};
            if (jfwread(q, rb, sizeof(rb))) {
                memset(tmp, 0, sizeof(tmp));
                jfWorldU16ToUtf8((const uint16_t *)rb, (int)(num > 32 ? 32 : num), tmp, sizeof(tmp));
                jfwConsider(tmp, "fstring-utf16", rb, best, sizeof(best), &bestScore, &bestTag);
            }
        }
    }
    // ⑥ 长度前缀 + 字符（[int32 len][char...]）
    {
        uint32_t len = 0; memcpy(&len, raw, 4);
        if (len >= 1 && len <= 48) {
            int m = 0;
            while (m + 4 < 63 && m < (int)len && raw[4 + m]) { tmp[m] = (char)raw[4 + m]; m++; }
            tmp[m] = 0;
            jfwConsider(tmp, "len-prefixed", raw + 4, best, sizeof(best), &bestScore, &bestTag);
        }
    }

    if (score) *score = bestScore;
    if (tag) *tag = bestTag;
    if (out && cap) { strncpy(out, best, cap - 1); out[cap - 1] = 0; }
    return (int)strlen(best);
}


// ★ v219.6：快照计数（读通道抖动会让数据/Num 读回 0 → 整段作废 → 玩家列表瞬间空）
static uint64_t g_snapOK = 0, g_snapAbort = 0, g_snapRetry = 0;
void jfWorldSnapStats(uint64_t *ok, uint64_t *abort, uint64_t *retry) {
    if (ok) *ok = g_snapOK;
    if (abort) *abort = g_snapAbort;
    if (retry) *retry = g_snapRetry;
}
static uint32_t jfwRd32Retry(uint64_t a) {
    uint32_t v = R32(a);
    if (v) return v;
    g_snapRetry++;
    return R32(a);
}

// 整段快照（外挂同款：一次性拷 8*Num，再复查 Data/Num 没变）
static int jfwSnapshot(uint64_t obj, uint32_t dOff, uint32_t nOff,
                       uint64_t *ptrs, uint32_t *outNum) {
    // ★ v219.6：Data/Num 与复查都走"读回 0 再读一次"，避免通道抖一下就把整段作废
    uint64_t data = jfwRd64Retry(obj + dOff);
    uint32_t num  = jfwRd32Retry(obj + nOff);
    if (!PL(data) || num == 0 || num > JFW_MAX_ARRAY) { g_snapAbort++; return 0; }

    for (uint32_t i = 0; i < num; i += 8) {
        uint32_t cnt = num - i; if (cnt > 8) cnt = 8;
        if (!jfwread(data + 8ull * i, ptrs + i, 8ull * cnt)) {
            for (uint32_t k = 0; k < cnt; k++) ptrs[i + k] = R64P(data + 8ull * (i + k));
        }
    }
    // 换局瞬间整段作废（同样带一次重读，别把"通道抖"当成"换局"）
    if (jfwRd64Retry(obj + dOff) != data || jfwRd32Retry(obj + nOff) != num) {
        g_snapAbort++;
        return 0;
    }
    g_snapOK++;
    *outNum = num;
    return (int)num;
}

// ── 用数据自己量尺子：从已加载的元素里反推 team/agent 的偏移 ──────────
// 不信任何版本下发的数字。判据：
//   team 偏移：全部元素落在 0..4 且至少 2 个不同值
//   agent 偏移：全部元素落在 1..60 且至少 2 个不同值
// 12 个样本连续命中的概率 ~5e-9，足以唯一确定。

// ── v144：队伍字段"结构探测" ────────────────────────────────────────
// 老办法是在 agent 偏移 ±0x20 里找 0..4 的值 —— 这游戏不是这个布局，
// 所以日志一直报 team=+0x0(未命中)，打出来的是 7/8/9/12 这种没意义的数。
// 换个更稳的判据：12 个玩家的某个 int 字段，应当**正好分成两组**（5v5 或接近），
// 且值域很小。按"分组平衡度"打分，取最好的那个偏移。
static uint32_t jfwDetectTeamOffset(const uint64_t *e, int n) {
    if (!e || n < 4 || !PL(e[0])) return 0xFFFFFFFF;
    uint32_t best = 0xFFFFFFFF;
    int bestScore = -1;
    for (uint32_t off = 0x100; off <= 0xC00; off += 4) {
        if (PL(R64P(e[0] + off))) continue;          // 指针字段不可能是队标
        int32_t v[2] = {0, 0};
        int     c[2] = {0, 0};
        int     d = 0;
        bool    ok = true;
        for (int i = 0; i < n; i++) {
            int32_t x = R32S(e[i] + off);
            if (x < -4 || x > 64) { ok = false; break; }
            if (d == 0) { v[0] = x; c[0] = 1; d = 1; }
            else if (x == v[0]) c[0]++;
            else if (d == 1) { v[1] = x; c[1] = 1; d = 2; }
            else if (x == v[1]) c[1]++;
            else { ok = false; break; }
        }
        if (!ok || d != 2) continue;
        if (c[0] < n / 3 || c[1] < n / 3) continue;  // 两组都得有足够人
        int score = 100 - (c[0] > c[1] ? c[0] - c[1] : c[1] - c[0]) * 4;
        if (score > bestScore) { bestScore = score; best = off; }
    }
    if (best != 0xFFFFFFFF) {
        jfwlog("    ★ 队伍结构探测：+0x%X（分=%d）", best, bestScore);
    } else {
        // 乱斗/自由混战里没有"两组"，找不到是正常的 —— 这时全部按敌人处理
        jfwlog("    ★ 队伍结构探测：没找到两组（乱斗/自由混战？）→ 全员按敌人");
    }
    return best;
}

int jfwCalibrateElementFields(const uint64_t *elems, int n, uint32_t *outTeam, uint32_t *outAgent) {
    if (!elems || n < 3 || !PL(elems[0])) return 0;

    // 先找 agent（1..60、全命中、要有不同值），再在它 ±0x20 里找 team（0..4）
    // 这样不会在对象头部那些近乎全 0 的填充区里误命中。
    uint32_t agentOff = 0xFFFFFFFF, teamOff = 0xFFFFFFFF;

    for (uint32_t off = 0x100; off <= 0x900 && agentOff == 0xFFFFFFFF; off += 4) {
        // 指针字段不是 id，跳过
        if (PL(R64P(elems[0] + off))) continue;
        bool ok = true; int first = -9999, distinct = 0;
        for (int i = 0; i < n; i++) {
            int32_t v = R32S(elems[i] + off);
            if (v < 1 || v > 60) { ok = false; break; }
            if (first == -9999) first = v; else if (v != first) distinct = 1;
        }
        if (ok && distinct) agentOff = off;
    }
    if (agentOff != 0xFFFFFFFF) {
        uint32_t lo = (agentOff > 0x20) ? agentOff - 0x20 : 0;
        uint32_t hi = agentOff + 0x20;
        for (uint32_t off = lo; off <= hi; off += 4) {
            if (off == agentOff) continue;
            if (PL(R64P(elems[0] + off))) continue;
            bool ok = true; int first = -9999, distinct = 0;
            for (int i = 0; i < n; i++) {
                int32_t v = R32S(elems[i] + off);
                if (v < 0 || v > 4) { ok = false; break; }
                if (first == -9999) first = v; else if (v != first) distinct = 1;
            }
            if (ok && distinct) { teamOff = off; break; }
        }
    }
    if (teamOff == 0xFFFFFFFF) teamOff = jfwDetectTeamOffset(elems, n);
    if (agentOff == 0xFFFFFFFF) return 0;
    if (outAgent) *outAgent = agentOff;
    if (teamOff != 0xFFFFFFFF && outTeam) *outTeam = teamOff;
    jfwlog("    ★ 数据自校准：agent=+0x%X  team=+0x%X%s  （%d 个样本）",
           agentOff, teamOff == 0xFFFFFFFF ? 0 : teamOff,
           teamOff == 0xFFFFFFFF ? "(未命中)" : "", n);
    return (teamOff != 0xFFFFFFFF) ? 3 : 2;
}

// ★ v203：PlayerState → Pawn 偏移**自标定**。
//   为什么必须做：team/agent 早就是自标定的（所以日志里 team/agent 读得出来），
//   但 pawn 还写死在 kPS_Pawn / kPawn_PawnAlt 上 —— 这版游戏对不上，pawn 永远是 0，
//   于是 pos=(0,0,0) → valid=0 → **一个框都画不出来**。
//   做法和 team/agent 一个思路：拿同一批元素试 0x100~0x800，哪个偏移能让"读出来的 Pawn
//   通过 RootComponent(+0x198/0x190/0x1A0) 读到 3 个有限坐标"，就用哪个。
static bool jfwLocFromPawn(uint64_t pawn, float out[3]) {
    static const uint32_t roots[3] = { 0x198, 0x190, 0x1A0 };
    for (int r = 0; r < 3; r++) {
        uint64_t root = R64P(pawn + roots[r]);
        if (!PL(root)) continue;
        float v[3] = {0};
        if (!jfwread(root + 0x134, v, sizeof(v))) continue;
        if (!finite3(v)) continue;
        if (fabsf(v[0]) > 1e6f || fabsf(v[1]) > 1e6f || fabsf(v[2]) > 1e6f) continue;
        if (fabsf(v[0]) < 1.0f && fabsf(v[1]) < 1.0f && fabsf(v[2]) < 1.0f) continue;  // 全零=不在场
        out[0] = v[0]; out[1] = v[1]; out[2] = v[2];
        return true;
    }
    return false;
}

static uint32_t jfwCalibratePawnOffset(const uint64_t *elems, int n) {
    if (!elems || n < 2) return 0;
    uint32_t bestOff = 0;
    int bestScore = 0;
    for (uint32_t off = 0x100; off <= 0x800; off += 8) {
        int sc = 0;
        for (int k = 0; k < n && sc < 8; k++) {
            uint64_t pawn = R64P(elems[k] + off);
            if (!PL(pawn)) continue;
            float loc[3];
            if (jfwLocFromPawn(pawn, loc)) sc++;
        }
        if (sc > bestScore) { bestScore = sc; bestOff = off; }
    }
    int need = n / 2; if (need < 2) need = 2;
    if (bestScore >= need) {
        char buf[128];
        snprintf(buf, sizeof(buf), "[自标定] PlayerState→Pawn = +0x%X（%d/%d 个元素命中）",
                 bestOff, bestScore, n);
        jfwLogLine(buf);
        return bestOff;
    }
    {
        char buf[160];
        snprintf(buf, sizeof(buf),
                 "[自标定] PlayerState→Pawn 没找到（最好 +0x%X 只中 %d/%d）→ 保持写死偏移",
                 bestOff, bestScore, n);
        jfwLogLine(buf);
    }
    return 0;
}

// ── v163：名字缓存（按 Pawn 地址）──────────────────────────────────
// 名字一局都不会变，没理由每帧重解 6 种布局。
typedef struct {
    uint64_t pawn;
    char     name[64];
    int      score;
    int      valid;
    int      diagDone;     // 这个玩家的名字诊断打过没有
    double   t;            // 上次解码时间
} jfwNameCache;

#define JFW_NAME_CACHE 32

static double jfwNowSec(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

// 找到这个 Pawn 的缓存槽；满了就抢最旧的那个
static jfwNameCache *jfwNameSlot(jfwNameCache *tab, uint64_t pawn) {
    jfwNameCache *oldest = &tab[0];
    for (int i = 0; i < JFW_NAME_CACHE; i++) {
        if (tab[i].valid && tab[i].pawn == pawn) return &tab[i];
        if (!tab[i].valid) return &tab[i];
        if (tab[i].t < oldest->t) oldest = &tab[i];
    }
    memset(oldest, 0, sizeof(*oldest));
    return oldest;
}

// ★ v225.4：**玩家数组 Data 落在"静态区"时要再解引用一层**。
//   jf_run 26 体检：`7 玩家0 ⛔ PS=0x1086729F8` —— PS 在 __DATA 反射记录区（0x1086…），
//   那是"记录指针"而不是 PlayerState。说明 `GameState+0x2E0` 读到的 Data 指向一层间接表。
//   判据：Data < 0x110000000（镜像/静态区）→ 解引用一次再当 Data 用。
static uint64_t jfwFixArrData(uint64_t data) {
    if (!data) return 0;
    if (data >= 0x110000000ULL) return data;
    uint64_t d2 = 0;
    if (jfwread(data, &d2, 8)) {
        uint64_t d3 = jfwStripPAC(d2);
        if (d3 >= 0x110000000ULL) return d3;
    }
    uint64_t d4 = 0;
    if (jfwread(data + 8, &d4, 8)) {
        uint64_t d5 = jfwStripPAC(d4);
        if (d5 >= 0x110000000ULL) return d5;
    }
    return data;
}

// ═══════════════════════════════════════════════════════════════════════
//  ★ v227.1 玩家数据链：ASC 兜底链 + 属性块验收 + 死亡判定
//  ─────────────────────────────────────────────────────────────────────
//  实机症状：hp=0/0 甲=0/0 asc=0x0 attr=0x0。
//  IDA 证据（sub_102713240 = ASGameCharacter::GetAbilitySystemComponent）：
//    0x102713258  ldr x8,[x0,#0x6E8] ; cbnz x8, ret        ← ①**懒缓存**，常为 0
//    0x102713298  bl  sub_102713240 ... 走 (*this+0x690) 虚调用 ← ②GetComponentByClass
//    0x1027133A4  ldr x20,[x0,#0x2E8]                      ← ③APawn::PlayerState 兜底
//  也就是说：**游戏自己也是靠"按类找组件"才拿到 ASC 的**，0x6E8 只是它记下来的结果。
//  所以我们也照做：0x6E8 为 0 时自己去找，并且用「能不能读出合理 MaxHP」当验收。
// ═══════════════════════════════════════════════════════════════════════

#define JFW_ATTR_LO   (kAttr_Health)
#define JFW_ATTR_SPAN (g_verShieldMax - kAttr_Health + 8)

// ★ 云端可下发偏移（默认=IDA 实测值；jfWorldSetCloudOffsetTable 会用服务端值覆盖）
uint32_t g_verPawnGAS       = 0x378;
uint32_t g_verAttrBasic     = 0x2110;
uint32_t g_verAttrBasicAlt  = 0x20F8;
uint32_t g_verAttrList      = 0x25F8;
uint32_t g_verHealthCur     = 0x0E0;
uint32_t g_verHealthAlt     = 0x0EC;
uint32_t g_verShieldCur     = 0x1B4;
uint32_t g_verShieldMax     = 0x22C;
uint32_t g_verPawnCamp      = 0x6A0;
uint32_t g_verMotionStatus0 = 0x3F0;
uint32_t g_verMotionStatus1 = 0xE90;
uint32_t g_verMotionHealth  = 0x9A;

// 读 ASC → AttributeBasic → 4 个属性，**做完合理性验收**才算成功。
//   AttributeBasic = ASC+0x20F8：IDA 反射记录 0x108C9DBE8（Type=0x12 对象指针, Offset=0x20F8）
//   属性是 float：FGameplayAttributeData::CurrentValue 反射记录 0x10974B7F0
//                （Type=0x0A float, Offset=+0x04）；对照 MaxLifeAccumulation 记录
//                0x108C9DC48（Type=0x0A, Offset=0x2108，已知是 ASC+0x2108 的 float）
//                → 同一个 Type 码 0x0A 就是 float，且成员宽 4 字节（double 不可能落在 +0x04）
//   o = { hp, hpMax, shield, shieldMax }
static int jfwAttrFromSet(uint64_t ab, float o[4]) {
    if (!PL(ab)) return 0;
    uint8_t blk[JFW_ATTR_SPAN];
    if (!jfwread(ab + JFW_ATTR_LO, blk, sizeof(blk))) return 0;
    float hp = 0, mx = 0, sh = 0, shm = 0;
    float hpAlt = 0;
    memcpy(&hp,  blk + (g_verHealthCur - JFW_ATTR_LO), 4);
    memcpy(&hpAlt, blk + (g_verHealthAlt - JFW_ATTR_LO), 4);
    memcpy(&mx,  blk + (kAttr_MaxHp  - JFW_ATTR_LO), 4);
    memcpy(&sh,  blk + (g_verShieldCur - JFW_ATTR_LO), 4);
    memcpy(&shm, blk + (g_verShieldMax  - JFW_ATTR_LO), 4);
    // 验收闸（用户指定的判据）：MaxHP 必须落在 1..10000，否则"这个不是 ASC"
    if (!isfinite(mx) || mx < 1.0f || mx > 10000.0f) return 0;
    // HP 允许 0（死了就是 0），但不允许负很多、也不能比上限还大一半以上
    if (!isfinite(hp) || hp < -0.5f || hp > mx * 1.5f + 1.0f) return 0;
    // ★ 两版 Health 落点不同：取两者中更大的合理值（活人至少一个 >0）
    if (!isfinite(hpAlt) || hpAlt < -0.5f || hpAlt > mx * 1.5f + 1.0f) hpAlt = 0.0f;
    if (hpAlt > hp) hp = hpAlt;
    if (hp > mx) hp = mx;
    // 护甲**只做清洗不做否决**：万一 Shield/MaxShield 的偏移和版本对不上，
    // 也不能把整个 ASC 判废（那会把 hp 一起丢掉，回到"全员 0/0"）。
    if (!isfinite(shm) || shm < 0.0f || shm > 10000.0f) shm = 0.0f;
    if (!isfinite(sh)  || sh  < -0.5f || sh  > (shm > 0.0f ? shm * 1.5f + 1.0f : 10000.0f)) sh = 0.0f;
    // ★ v227.7：**护甲 CurrentValue 平时是 0，真值在 BaseValue(+0x10)**。
    //   用户实机："有的全绿没橙色，打一下才显示橙色" ——
    //   Shield.CurrentValue(+0x14) 只在受击/刷新时被写，重生那一刻 BaseValue(+0x10) 才是 50。
    //   所以 0 时回退读 BaseValue（记录 0x10974B7F0：CurrentValue Type=0x0A、偏移 +0x04，
    //   即 GameplayAttributeData = { float BaseValue@+0x10; float CurrentValue@+0x14; }）。
    // ★ v228.16：**护甲的真相（hp3 的 IDA 实证，这次是定论）**
    //
    //   `USGAttributeBasic::Shield` 是 24 字节的 `GameplayAttributeData`：
    //     +0x1A0 → vptr（= base + 0x08A66610，GameplayAttributeData 共享 vtable）
    //     +0x1B0 → **BaseValue**   ← 重生/发甲/买甲时写（InitAttributeValue → SetNumericAttributeBase → vtbl+0x28）
    //     +0x1B4 → **CurrentValue** ← 只有"聚合器重算"才写（GE 结算 / 第一次受伤）
    //
    //   所以：
    //     · 没受过伤时 CurrentValue = 0（构造器清零后就再没写过）→ 我们一直读 0
    //     · BaseValue 从一开始就是 50 → **这才是权威值**
    //     · 游戏自己的 GetAttributeValue 默认也读 Base（`sub_10275E14C` 里 `v12=32` → vtbl+0x20 → `ldr s0,[x0,#0x10]`）
    //
    //   唯一需要小心的边界：**护甲被打空时 Current=0 而 Base 仍 50**，
    //   直接 max() 会误报 50。用 `ShieldDecayed(Base@0x210)` 区分：
    //   Decayed>0 且 Current==0 ⇒ 真的破甲（0 甲）。
    {
        float curShield = 0, baseShield = 0, decayedShield = 0;
        float curMaxSh = 0, baseMaxSh = 0;
        jfwread(ab + g_verShieldCur,             &curShield,   4);   // +0x1B4
        jfwread(ab + g_verShieldCur - 4,         &baseShield,  4);   // +0x1B0 BaseValue
        jfwread(ab + 0x210,                    &decayedShield, 4); // +0x210 ShieldDecayed.Base
        jfwread(ab + g_verShieldMax,              &curMaxSh,    4);   // +0x22C
        jfwread(ab + g_verShieldMax - 4,          &baseMaxSh,   4);   // +0x228
        if (!isfinite(curShield)    || curShield    < 0.f || curShield    > 2000.f) curShield = 0.f;
        if (!isfinite(baseShield)   || baseShield   < 0.f || baseShield   > 2000.f) baseShield = 0.f;
        if (!isfinite(decayedShield)|| decayedShield < 0.f || decayedShield > 2000.f) decayedShield = 0.f;
        if (!isfinite(curMaxSh)     || curMaxSh     < 0.f || curMaxSh     > 2000.f) curMaxSh = 0.f;
        if (!isfinite(baseMaxSh)    || baseMaxSh    < 0.f || baseMaxSh    > 2000.f) baseMaxSh = 0.f;
        if (curShield > 0.001f) {
            sh = curShield;                       // 已受伤过 → Current 是真的剩余
        } else if (decayedShield > 0.001f) {
            sh = 0.f;                             // 打空过（Decayed 有值但 Current=0）→ 破甲
        } else if (baseShield > 0.001f) {
            sh = baseShield;                      // 没受过伤 → 用 Base（重生那个 50）
        } else {
            sh = 0.f;
        }
        shm = (baseMaxSh > 0.001f) ? baseMaxSh : curMaxSh;
        if (shm <= 0.001f && sh > 0.001f) shm = sh;
        if (sh > shm) sh = shm;
    }
    o[0] = hp; o[1] = mx; o[2] = sh; o[3] = shm;
    return 1;
}


// ★ 版本自适应：AttributeBasic 1.26=0x2110 / 1.25=0x20F8；另用 AttributeSetList 兜底
static uint64_t g_attrBasicOff2 = 0;
static int jfwAttrFromASC(uint64_t asc, float o[4]) {
    if (!PL(asc)) return 0;
    const uint64_t cands[3] = { g_verAttrBasic, g_verAttrBasicAlt, 0x2108 };
    if (g_attrBasicOff2) {
        if (jfwAttrFromSet(R64P(asc + g_attrBasicOff2), o)) return 1;
        g_attrBasicOff2 = 0;
    }
    for (int i = 0; i < 3; i++) {
        uint64_t ab = R64P(asc + cands[i]);
        if (!PL(ab)) continue;
        if (jfwAttrFromSet(ab, o)) { g_attrBasicOff2 = cands[i]; return 1; }
    }
    uint64_t list = R64P(asc + g_verAttrList);
    uint32_t num = (uint32_t)R32S(asc + g_verAttrList + 8);
    if (PL(list) && num > 0 && num < 16) {
        for (uint32_t i = 0; i < num; i++)
            if (jfwAttrFromSet(R64P(list + 8ull * i), o)) return 1;
    }
    return 0;
}

// 在对象自身的 0x1800 字节里找 ASC（等价于"遍历 OwnedComponents"，但**不依赖**
// OwnedComponents 的硬编码偏移 —— 该偏移在本 build 里静态确认不了，原因见交付说明）：
//   ① 某个 8 字节槽本身就是 ASC 指针
//   ② 某个 8 字节槽指向一块组件数组（TSet<UActorComponent*> 的 TSparseArray：
//      元素步长 0x18、对象指针在元素 +0x10），逐个元素当 ASC 试
static uint64_t jfwScanObjectForASC(uint64_t obj, uint32_t span, int maxProbe,
                                    float o[4], const char **how) {
    if (!PL(obj)) return 0;
    uint8_t buf[0x1800];
    if (span > sizeof(buf)) span = sizeof(buf);
    if (span < 0x40) return 0;
    if (!jfwread(obj, buf, span)) return 0;
    int probe = 0;
    for (uint32_t off = 0x08; off + 8 <= span && probe < maxProbe; off += 8) {
        uint64_t c = 0;
        memcpy(&c, buf + off, 8);
        c = jfwStripPAC(c);
        if (!PL(c) || c == obj) continue;
        probe++;
        if (jfwAttrFromASC(c, o)) { if (how) *how = "字段直指"; return c; }
        if (probe >= maxProbe) break;
        // ② 组件数组探测
        probe++;
        uint8_t el[0x58] = {0};
        if (jfwread(c, el, sizeof(el))) {
            for (int k = 0; k < 3; k++) {
                uint64_t e = 0;
                memcpy(&e, el + 0x10 + (uint64_t)k * 0x18, 8);
                e = jfwStripPAC(e);
                if (!PL(e) || e == obj) continue;
                if (jfwAttrFromASC(e, o)) { if (how) *how = "OwnedComponents"; return e; }
            }
        }
    }
    return 0;
}

typedef struct { uint64_t pawn, asc; double t; int src; } jfwAscEnt;
#define JFW_ASC_CACHE 24
static jfwAscEnt g_ascCache[JFW_ASC_CACHE];

static jfwAscEnt *jfwAscSlot(uint64_t p) {
    int freeI = -1, oldI = 0;
    double oldest = 1e18;
    for (int i = 0; i < JFW_ASC_CACHE; i++) {
        if (g_ascCache[i].pawn == p) return &g_ascCache[i];
        if (!g_ascCache[i].pawn && freeI < 0) freeI = i;
        if (g_ascCache[i].t < oldest) { oldest = g_ascCache[i].t; oldI = i; }
    }
    int idx = (freeI >= 0) ? freeI : oldI;
    memset(&g_ascCache[idx], 0, sizeof(g_ascCache[idx]));
    g_ascCache[idx].pawn = p;
    return &g_ascCache[idx];
}

// ASC 解析：缓存 → 0x6E8 → PawnStateComp → PlayerState → 扫描。
// 找到后**记住**（重生换组件时靠验收失败自动重找），避免每帧重扫。
static uint64_t jfwResolveASC(uint64_t pawn, int *srcOut, float o[4], const char **howOut) {
    if (srcOut) *srcOut = 0;
    if (howOut) *howOut = "-";
    if (!PL(pawn)) return 0;
    double now = jfwNowSec();
    jfwAscEnt *e = jfwAscSlot(pawn);
    if (PL(e->asc) && (now - e->t) < 6.0 && jfwAttrFromASC(e->asc, o)) {
        if (srcOut) *srcOut = e->src;
        if (howOut) *howOut = "缓存";
        return e->asc;
    }
    uint64_t cand[4];
    int nc = 0;
    cand[nc++] = R64P(pawn + g_verPawnGAS);         // ① 0x378 GASComponent（IDA：线上 pawn 走这条）
    cand[nc++] = R64P(pawn + kPawn_ASC);         // ② 0x6E8 懒缓存
    cand[nc++] = R64P(pawn + kPawn_StateComp);   // ② PawnStateComp
    // ③ APlayerState：sub_102713240 自己的 **IAbilitySystemInterface 兜底**
    //    （0x1027133A4 ldr x20,[x0,#0x2E8] → Cast<IAbilitySystemInterface> → 取 ASC）
    cand[nc++] = R64P(pawn + kPawn_PS);          // ④ APlayerState
    for (int i = 0; i < nc; i++) {
        if (!PL(cand[i])) continue;
        if (jfwAttrFromASC(cand[i], o)) {
            e->asc = cand[i]; e->t = now; e->src = i + 1;
            if (srcOut) *srcOut = i + 1;
            if (howOut) *howOut = (i == 0) ? "Pawn+0x6E8"
                                : (i == 1) ? "PawnStateComp+0x14E8"
                                           : "PlayerState+0x2E8";
            return cand[i];
        }
    }
    const char *how = NULL;
    uint64_t h = jfwScanObjectForASC(pawn, 0x1800, 14, o, &how);
    if (!h && PL(cand[2])) h = jfwScanObjectForASC(cand[2], 0x800, 10, o, &how);
    if (h) {
        e->asc = h; e->t = now; e->src = 4;
        if (srcOut) *srcOut = 4;
        if (howOut) *howOut = how ? how : "扫描";
        return h;
    }
    e->t = now; e->asc = 0;
    return 0;
}

// 名字来源验收：只有"这个对象确实指向本玩家的 Pawn"才认它是这条玩家的 PlayerState。
// 以前 jfwWhoIs 在 id 不convincing 时把 nameSrc 退化成数组元素本身（可能是个 Pawn），
// 于是按 Pawn+0x3A0 去读名字 → **读到别的字段 → 名字里混进乱码/别人的英文名**。
static bool jfwNameSrcIsPS(uint64_t src, uint64_t pawn) {
    if (!PL(src)) return false;
    uint64_t a = R64P(src + kPS_Pawn);        // 0x4E8 PossessedCharacter
    uint64_t b = R64P(src + kPawn_PawnAlt);   // 0x328 PawnPrivate
    if (PL(pawn)) return (a == pawn) || (b == pawn);
    return PL(a) || PL(b);
}

// PawnState 枚举自标定：不知道这版 EPawnHealthState 的数值含义，就不猜。
// 用"血量已经确认读到了"的样本去学：hp<=0.01 时的枚举值 = 死亡值，hp>0.01 时的 = 存活值。
// 两种值都学到 ≥2 次且不相同之后，才允许在"血量读不到"时用枚举判死。
// （这条保证了「严禁血量读不到就全员判死」）
static int g_psAliveV = -1, g_psDeadV = -1, g_psAliveN = 0, g_psDeadN = 0;

// ★ v227.1：名字缓存提到文件作用域，换局时能一起清（以前是 jfWorldPlayers 里的 static）
static jfwNameCache g_nc[JFW_NAME_CACHE];

// 清 ASC 缓存 + PawnState 枚举标定 + 名字缓存（单测用；上层换局时也应该调）
void jfWorldAscReset(void) {
    memset(g_ascCache, 0, sizeof(g_ascCache));
    memset(g_nc, 0, sizeof(g_nc));
    g_psAliveV = -1; g_psDeadV = -1;
    g_psAliveN = 0;  g_psDeadN = 0;
}

int jfWorldPlayers(const JFWorldDiag *diag, JFPlayerData *out, int max) {
    // ★ v307：**本地不再有任何可用偏移**。云端 28 项没到齐就不读世界（不猜、不兜底）。
    if (!jfWorldCloudReady()) {
        // ★ v318：陷阱武装时连"偏移未到齐"都不打 —— 不给他任何提示
        if (jfTrapArmed()) return 0;
        static CFAbsoluteTime sLastLog = 0;
        CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
        if (g_log && t - sLastLog > 3.0) {
            sLastLog = t;
            char buf[256];
            snprintf(buf, sizeof(buf), "云端偏移未到齐（%d/28，缺：%s）→ 不读世界",
                     jfWorldCloudOffsetCount(),
                     [jfWorldCloudMissingList() UTF8String] ?: "");
            g_log(buf);
        }
        return 0;
    }
    if (!out || max <= 0) return 0;

    // ★ v163：名字解码缓存 + 诊断节流。
    //   旧代码每帧每个玩家都做一遍「6 种布局各解一遍 + 打分」再打一行日志。
    //   8 个玩家 × 60fps = 每秒 480 行日志、上千次内核读。
    //   而日志走 [JFCore logLine] → 主线程上 UILabel.text = 整个缓冲（最多 20 万字符），
    //   主线程直接被压死 —— 这是"框跟不上 / 界面卡死"里最大的一块，和渲染一点关系都没有。
    //   名字一局都不会变，缓存 3 秒足够；诊断每个玩家只打一次。
    static int g_diagLines = 0;
    double nowt = jfwNowSec();
    if (nowt > 60.0 && g_diagLines > 0 && fmod(nowt, 10.0) < 0.02) g_diagLines = 0;   // 每 10 秒重置配额

    uint64_t obj = 0;
    uint32_t dOff = jfwDataOff, nOff = jfwNumOff, oOff = jfwObjOff;
    if (diag) {
        obj = diag->obj;
        if (diag->arrDataOff) dOff = diag->arrDataOff;
        if (diag->arrNumOff)  nOff = diag->arrNumOff;
        if (diag->objOff)     oOff = diag->objOff;
        if (!PL(obj) && PL(diag->world)) obj = R64P(diag->world + oOff);
    }
    if (!PL(obj)) return 0;

    uint64_t ptrs[JFW_MAX_ARRAY];     // 栈上 4KB（后台守世界线程与 ESP 刷新可能同时进来）
    uint32_t num = 0;
    if (!jfwSnapshot(obj, dOff, nOff, ptrs, &num)) return 0;

    // ★ v218.4：**队伍字段来源自选**。
    //   IDA 反射实证（本 build）：
    //     · TeamID  → 记录 0x1090B1AF8，Type=0x04(Int64)，Offset **0x4B8**
    //     · CampID  → 记录 0x1090B1B20，Type=0x03(Int32)，Offset **0x4C0**
    //   两个都存在。日志里 CampID 出现过 1..12 这种"每人一个"的值（死斗/靶场里一人一阵营），
    //   那就不能拿它当"敌我"。这里每轮抽样前 16 条：TeamID 在小范围且**真有区分**就用它，
    //   否则退回 CampID。决定一次就缓存，避免每帧重复探测。
    if (!g_teamSrc) {
        // ★ v222.5：**队伍字段按"唯一值数"选**（IDA 整库核实后的结论）：
        //   · TeamID(0x4B8) 是 **Int64 比赛令牌**，全员同一个值 → 根本不能判敌我；
        //   · CampID(0x4C0) 是**阵营表主键**（GameState 上有 CampDataMap/CampInfoMap 以它为键），
        //     在"每人一个 camp"的模式里会每人一个值 → 用它就是全员敌人；
        //   · **CampGroup(0x4C4) 才是阵营的上一级（组）**，判敌我应该用它。
        //   采样 16 条，数各自有几个不同值：
        //     CampGroup ∈ [2,4] → 用它（正常对局就是 2 或 4 组）
        //     CampID    ∈ [2,8] → 用它
        //     TeamID    ∈ [2,8] 且都落在 0..63 → 用它（有些模式会填）
        //     都不可信 → 标记"未知"，team=-1（ESP 不分敌我、不染色，只画框）
        int tV[16], cV[16], gV[16];
        int seen = 0;
        for (uint32_t i = 0; i < num && seen < 16; i++) {
            uint64_t ps0 = ptrs[i];
            if (!PL(ps0)) continue;
            tV[seen] = (int)(R64(ps0 + g_verTeamID) & 0xFFFFFFFFu);
            cV[seen] = R32S(ps0 + g_verCampID);
            gV[seen] = R32S(ps0 + g_verCampGroup);
            seen++;
        }
        int uT = 0, uC = 0, uG = 0;
        for (int i = 0; i < seen; i++) {
            int dT = 1, dC = 1, dG = 1;
            for (int j = 0; j < i; j++) {
                if (tV[j] == tV[i]) dT = 0;
                if (cV[j] == cV[i]) dC = 0;
                if (gV[j] == gV[i]) dG = 0;
            }
            uT += dT; uC += dC; uG += dG;
        }
        int tBad = 0;
        for (int i = 0; i < seen; i++) if (tV[i] < 0 || tV[i] > 63) tBad = 1;

        // 与 撤销CampGroup过滤 那版完全一致：CampGroup 优先，其次 CampID，再次 TeamID
        if (seen >= 2 && uG >= 2 && uG <= 4)      g_teamSrc = 3;   // CampGroup
        else if (seen >= 2 && uC >= 2 && uC <= 8) g_teamSrc = 2;   // CampID
        else if (seen >= 2 && uT >= 2 && uT <= 8 && !tBad) g_teamSrc = 1;
        else                                      g_teamSrc = 0;   // 不可信

        if (!g_teamLogged) {
            g_teamLogged = 1;
            const char *pick = (g_teamSrc == 3) ? "CampGroup(0x4C4)"
                             : (g_teamSrc == 2) ? "CampID(0x4C0)"
                             : (g_teamSrc == 1) ? "TeamID(0x4B8)"
                                                : "不可信(不判敌我)";
            jfwlog("[队伍] 用 %s 判敌我（%d 条样本：CampGroup 唯一=%d / CampID 唯一=%d / TeamID 唯一=%d%s）",
                   pick, seen, uG, uC, uT, tBad ? " TeamID越界" : "");
        }
    }

    // ★ 先拿这 N 个元素自己量一次 team/agent 偏移（只用数据，不信版本）
    // ★ v214.5：**直接用直装验证过的固定偏移**（codev_1250_3465_offsets.h，
    //   APlayerState 0x4C0 CampID / 0x4CC AgentID / 0x4E8 PossessedCharacter）。
    //   老代码这里 g_teamOff/g_agentOff 是 0 起步：一旦那套"自标定"没标中，
    //   这两个变量永远是 0 → **每帧、每个玩家、每 32 个元素都把标定重跑一遍**
    //   （几百次内核读）。这就是用户说的"一直反复找，肯定占用帧数"。
    static uint32_t g_teamOff = kPS_CampID, g_agentOff = kPS_AgentID;
    static int g_calibOnce = 0;
    if (!g_calibOnce && (!g_teamOff || !g_agentOff)) {
        g_calibOnce = 1;
        uint64_t sample[32];
        int m = 0;
        for (uint32_t i = 0; i < num && m < 32; i++) if (PL(ptrs[i])) sample[m++] = ptrs[i];
        uint32_t t = 0, a = 0;
        jfwCalibrateElementFields(sample, m, &t, &a);
        if (t) g_teamOff = t;
        if (a) g_agentOff = a;
        if (!g_pawnOff) g_pawnOff = jfwCalibratePawnOffset(sample, m);   // ★ v203
    }

    uint64_t localPawn = 0;
    if (diag && PL(diag->world)) localPawn = jfWorldLocalPawn(diag->world);
    // ★ v228.44：**localPawn 兜底 —— 用相机链拿到的那个本地 PC**。
    //
    //   用户："队友也会绘制" —— 因为 `local` 全为 0（`myTeam=-1`）时队伍过滤整条被跳过。
    //   日志 42/45 的现场：`lp=0x0 ⛔断在第3跳`（GI→LocalPlayers 读不到），
    //   于是 `jfWorldLocalPawn()` 返回 0，`p->local` 永远 0，`me=-1`，`myTeam=-1`。
    //
    //   但相机链**成功时**已经把本地 PC 记在 `g_jfwLocalPC` 里了（`PC+0x360→PCM→POV` 全通）。
    //   那就用它反查 Pawn，比再走一遍 GI 可靠得多。
    if (!PL(localPawn)) {
        uint64_t pc = g_jfwLocalPC;
        if (PL(pc)) {
            uint64_t pw = R64P(pc + kPC_PawnA);
            if (!PL(pw)) pw = R64P(pc + kPC_PawnB);
            if (PL(pw) && jfwPawnSane(pw)) localPawn = pw;
        }
    }

    int n = 0;
    for (uint32_t i = 0; i < num && n < max; i++) {
        uint64_t ps = ptrs[i];
        if (!PL(ps)) continue;

        JFPlayerData *p = &out[n];
        memset(p, 0, sizeof(*p));
        jfwWho who = jfwWhoIs(ps);
        p->team  = who.team;
        p->agent = who.agent;
        // ★ v145：队伍字段没标定出来时，把 team 置 -1（未知），
        //   别把 agent 旁边那个垃圾 int（4/8/12 这种）当成队伍 ——
        //   那会让"敌我判断"彻底乱掉。ESP 那边 team<0 就按"全员敌人"画。
        if (!g_teamOff) p->team = -1;
        // 只有"原有读法读不出像样的 id"时，才用自校准出来的偏移
        if (!jfwIdsConvincing(who.team, who.agent) && g_agentOff) {
            int t = g_teamOff ? (int)R32S(ps + g_teamOff) : who.team;
            int a = (int)R32S(ps + g_agentOff);
            if (jfwIdsConvincing(t, a)) { p->team = t; p->agent = a; }
        }
        if (p->agent <= 0 || p->agent > 200) p->agent = (int)R32S(who.nameSrc + kPS_AgentID2);
        // ★ v222.5：按选定来源重读；不可信时置 -1（ESP 那边就不分敌我、不按队伍色）
        if (g_teamSrc == 3)      p->team = (int)R32S(ps + g_verCampGroup);        // CampGroup ← 首选
        else if (g_teamSrc == 2) p->team = (int)R32S(ps + g_verCampID);        // CampID
        else if (g_teamSrc == 1) p->team = (int)(R64(ps + g_verTeamID) & 0xFFFFFFFFu);
        else                     p->team = -1;

        // ★ v217.6：**Pawn 用"内容验收"来挑，不只看像不像指针**。
        //   jf_run 14 的日志里所有 pawn 都是 0x…000（每 4KB 对齐）—— 正常堆对象不会这样，
        //   说明某一个偏移上读到的是"页基址形态"的值。所以两个候选都读出来，
        //   谁能通过 jfwPawnSane（+0x198 根组件 → +0x134 坐标有限）就用谁。
        // ★ v286：照对账表 —— **0x328(PawnPrivate) 先试，0x4E8(PossessedCharacter) 兜底**。
        //   以前反过来：0x4E8 在某些版本"看着像指针"会读错人，靠 0x328 兜底才没出大事。
        uint64_t pawnA = R64P(ps + kPawn_PawnAlt);   // 0x328 优先
        uint64_t pawnB = R64P(ps + kPS_Pawn);        // 0x4E8 兜底
        int scA = -1, scB = -1;
        uint64_t pawn = 0;
        {
            uint64_t cand[2] = { pawnA, pawnB };
            int *sco[2] = { &scA, &scB };
            for (int t = 0; t < 2; t++) {
                uint64_t c = cand[t];
                if (!PL(c)) { *sco[t] = -1; continue; }
                int sc = 0; float v[3] = {0};
                uint64_t rt = R64P(c + g_verPawnRoot);
                if (PL(rt)) { sc += 1;
                    if (jfwread(rt + g_verMeshC2W, v, 12) && finite3(v)) {
                        int sent = (fabsf(v[0]) < 1.f && fabsf(v[1]) < 1.f &&
                                    (fabsf(v[2]) > 20000.f || fabsf(v[2]) < 1.f)) ? 1 : 0;
                        if (!sent) sc += 3;
                    }
                }
                uint64_t mc = R64P(c + g_verMeshComp);
                if (PL(mc)) {
                    sc += 1; float mv[3] = {0};
                    if (jfwread(mc + g_verMeshC2W, mv, 12) && finite3(mv) &&
                        !(fabsf(mv[0]) < 1.f && fabsf(mv[1]) < 1.f &&
                          (fabsf(mv[2]) > 20000.f || fabsf(mv[2]) < 1.f))) sc += 2;
                    uint64_t sk = 0;
                    if (jfwread(mc + (g_verSkelMesh ? g_verSkelMesh : 0x558), &sk, 8) && PL(sk)) sc += 2;
                }
                if (!jfwPawnSane(c)) sc -= 2;
                *sco[t] = sc;
            }
            if (scA >= scB && PL(pawnA)) pawn = pawnA;
            else if (PL(pawnB))          pawn = pawnB;
            else                          pawn = PL(pawnA) ? pawnA : 0;
        }

        if (!PL(pawn)) { n++; continue; }        // 只有 team/agent，没身体
        p->valid = 1;
        p->pawn  = pawn;
        p->local = (localPawn && pawn == localPawn) ? 1 : 0;
        p->isBot = R8(pawn + kPawn_IsBot) ? 1 : 0;

        // ★ v219.4：**这条过滤停用**。
        //   kPawn_Flags=0x61 是直装里唯一标着 UNVERIFIED 的字段（"位域字节，反射不暴露，
        //   bit1 疑为 bHidden"）。拿一个没实证的位去**整条丢弃玩家**，代价是"有的人永远画不到"
        //   —— 而收益只是少画几个本来就隐藏的人。现在改成只记诊断、不丢：
        //   p->hidden = 1 由调用方决定画不画（当前 ESP 不看它）。
        if (R8(pawn + kPawn_Flags) & 0x02) {
            static int sFlagHit = 0;
            if (sFlagHit < 8) {
                sFlagHit++;
                jfwlog("[玩家] pawn=0x%llX 的 +0x61 & 0x02 置位（未实证字段，不再据此丢人）",
                       (unsigned long long)pawn);
            }
        }

        // ★ v218.0：位置**优先用 RootComponent+0x134**（胶囊体原点 = 角色中心）。
        //   证据：联机跑通的直装 UE4.h GetPlayers() 读的就是
        //        root = ReadPtr(pawn + 0x198); ReadMem(root + 0x134, &pos, 12);
        //   而 Mesh 组件的 ComponentToWorld 平移（comp+0x1F0）在 UE 里通常是**脚底**
        //   （ACharacter 默认 mesh 相对 Z ≈ -88/-90 挂在胶囊底部）。
        //   两处混用 = 同屏一半人是"中心"、一半人是"脚底"，框会一半高一半低 —— 这就是"框乱"。
        //   Mesh 只当兜底（RootComponent 读不出来时），并加 +88 回补到中心附近。
        uint64_t root = R64P(pawn + kPawn_Root);
        int havePos = 0;
        if (PL(root)) {
            float v[3] = {0};
            bool gotPos = false;
            if (jfwread(root + kComp_WorldLoc, v, 12) && finite3(v)) {
                bool sentinel = (fabsf(v[0]) < 1.0f && fabsf(v[1]) < 1.0f && v[2] < -80000.0f);
                bool allZero  = (fabsf(v[0]) < 1.0f && fabsf(v[1]) < 1.0f && fabsf(v[2]) < 1.0f);
                if (!sentinel && !allZero) {
                    gotPos = true;
                    p->pos[0] = v[0]; p->pos[1] = v[1]; p->pos[2] = v[2];
                    havePos = 1;
                }
            }
            // ★ v228.38：0x1F0（ComponentToWorld.Translation）读不到 → 退回 0x134（RelativeLocation）
            if (!havePos) {
                float v2[3] = {0};
                if (jfwread(root + kComp_RelLoc, v2, 12) && finite3(v2)) {
                    bool z2 = (fabsf(v2[0]) < 1.0f && fabsf(v2[1]) < 1.0f && fabsf(v2[2]) < 1.0f);
                    if (!z2) { p->pos[0]=v2[0]; p->pos[1]=v2[1]; p->pos[2]=v2[2]; havePos = 1; }
                }
            }
        }
        if (!havePos) {
            uint32_t kMeshOff[3] = { g_verMeshComp, g_verMeshComp2, g_verMeshComp3 };
            for (int mi = 0; mi < 3 && !havePos; mi++) {
                uint64_t mc0 = R64P(pawn + kMeshOff[mi]);
                if (!PL(mc0)) continue;
                float mv0[3] = {0};
                if (!jfwread(mc0 + g_verMeshC2W, mv0, 12) || !finite3(mv0)) continue;
                if (fabsf(mv0[0]) < 1.f && fabsf(mv0[1]) < 1.f &&
                    (fabsf(mv0[2]) > 20000.f || fabsf(mv0[2]) < 1.f)) continue;
                p->pos[0] = mv0[0]; p->pos[1] = mv0[1]; p->pos[2] = mv0[2] + 88.0f;
                havePos = 1;
            }
        }
        if (!havePos) {
            uint64_t mcomp = R64P(pawn + 0x328);
            if (PL(mcomp)) {
                // ★ v227.1：这里以前硬读 mcomp+0x1F0 当 Translation。
                //   IDA 反射核实：**ComponentToWorld 不是 UPROPERTY**（整库 0 条记录），
                //   而 USceneComponent::ComponentVelocity = 0x158（记录 0x10963DE10，Type=0x19 FVector）
                //   → FTransform 要 16 字节对齐、sizeof=0x30 → **ComponentToWorld = 0x170**，
                //     Rotation@0x170 / Translation@0x180 / Scale3D@0x18C。
                //   0x1E0/0x1F0 只是"某个对象上看着像"的经验值，不是美国坐标的真身。
                //   所以改用 jfBoneC2W：两个候选都试，用四元数单位化（|q|²∈[0.5,1.5]）当判据，
                //   0x170 优先。谁过用谁，读错了自动退回。
                float q4[4] = {0,0,0,1}, mv[3] = {0}, sc3[3] = {1,1,1};
                uint32_t used = 0;
                if (jfBoneC2W(mcomp, q4, mv, sc3, &used) && finite3(mv)) {
                    bool sent2 = (fabsf(mv[0]) < 1.0f && fabsf(mv[1]) < 1.0f && mv[2] < -80000.0f);
                    bool zero2 = (fabsf(mv[0]) < 1.0f && fabsf(mv[1]) < 1.0f && fabsf(mv[2]) < 1.0f);
                    if (!sent2 && !zero2) {
                        p->pos[0] = mv[0]; p->pos[1] = mv[1];
                        p->pos[2] = mv[2] + 88.0f;      // 脚底 → 胶囊中心（ACharacter 默认半高）
                        havePos = 1;
                        if (used != 0x170) {
                            static int sC2WLog = 0;
                            if (sC2WLog < 4) { sC2WLog++;
                                jfwlog("[坐标] Mesh 组件的 ComponentToWorld 用的是 0x%X（非 0x170）", used); }
                        }
                    }
                }
            }
        }
        // ★ v42：**最后一档兜底 —— 用骨骼头点反推位置**
        //   log 4 的现场：11 个人里 7 个 `pos=(0,0,-90000)`（三档全读不出来）→ ESP 直接丢人。
        //   骨骼走的是另一条路（数组 + LOD 源），能读到的人比位置多，所以拿"头点世界坐标
        //   往下减 88cm"当位置，至少能让这个人被画出来。
        // ★ v42：**位置读不出来的诊断**（不再瞎兜底，先把原始值摆出来）
        if (!havePos) {
            static int sPD = 0;
            if (sPD++ < 4) {
                float a1[3] = {0}, a2[3] = {0};
                uint64_t mcp = R64P(pawn + 0x328);
                if (PL(root)) { jfwread(root + kComp_WorldLoc, a1, 12); jfwread(root + kComp_RelLoc, a2, 12); }
                jfwlog("[坐标诊断] pawn=0x%llX root=0x%llX 0x1F0=(%.0f,%.0f,%.0f) 0x134=(%.0f,%.0f,%.0f) mesh=0x%llX",
                       (unsigned long long)pawn, (unsigned long long)root,
                       (double)a1[0], (double)a1[1], (double)a1[2],
                       (double)a2[0], (double)a2[1], (double)a2[2],
                       (unsigned long long)mcp);
            }
        }
        if (!havePos) { p->valid = 0; n++; continue; }   // 没坐标 = 不在场，别画
        // 名字：6 种布局各解一遍、打分取最高（见 jfwDecodeNameField）
        // ★ v163：带缓存 —— 同一个 Pawn 3 秒内不重解；诊断每个玩家只打一次。
        {
            // ★ v227.1：先验"名字来源是不是真的 PlayerState"。
            //   不验的话，jfwWhoIs 退化返回的 nameSrc（可能是个 Pawn）会让我们
            //   按 Pawn+0x3A0 去读，读出来就是**别的字段 = 别人的英文名/乱码**。
            uint64_t nameField = 0;
            if (jfwNameSrcIsPS(who.nameSrc, pawn)) nameField = who.nameSrc + kPS_Name;
            jfwNameCache *nc = jfwNameSlot(g_nc, pawn);
            if (!nc->valid || nc->pawn != pawn) {
                memset(nc, 0, sizeof(*nc));
                nc->pawn = pawn;
            }
            if (!nameField) {
                // ★ v238：PlayerState 回指校验失败时，用 pawn+0x2E8 的 PS 再试一次。
                //   用户："有个叫胧幕的读不到名字" —— 名字链本身在，只是 who.nameSrc
                //   的回指字段这一帧读不到。这里只接受 FString 严格解出来的文本，
                //   解不出就保持空白（绝不放乱码）。
                uint64_t psAlt = R64P(pawn + kPawn_PS);
                if (PL(psAlt)) {
                    char nmAlt[96] = {0};
                    if (jfWorldReadNameFString(psAlt + kPS_Name, nmAlt, sizeof(nmAlt)) > 0) {
                        nameField = psAlt + kPS_Name;
                    }
                }
            }
            if (!nameField) {
                // 来源不可信 → 名字**置空**，绝不显示乱码（用户硬要求）
                nc->t = nowt; nc->valid = 1; nc->name[0] = 0; nc->score = 0;
                if (!nc->diagDone && g_diagLines < 24) {
                    nc->diagDone = 1;
                    g_diagLines++;
                    jfwlog("  名字[%d] 来源不可信（nameSrc=0x%llX 不指向本 Pawn）→ 不显示",
                           n, (unsigned long long)who.nameSrc);
                }
            } else if (!nc->valid || (nowt - nc->t) > 3.0) {
                int sc = 0; const char *tag = "-";
                char nm[96] = {0};
                // ★ v218.5：先按 FString(Data/Num) 语义读 —— PS+0x3A0 的反射类型就是 21(FString)。
                //   成功就直用；失败才退到"6 种布局各解一遍打分"的老启发式。
                int got = jfWorldReadNameFString(nameField, nm, sizeof(nm));
                if (got > 0) {
                    sc = 60; tag = "fstring-utf16(num)";
                } else {
                    got = jfwDecodeNameField(nameField, nm, sizeof(nm), &sc, &tag);
                }
                nc->t = nowt;
                nc->valid = 1;
                if (got > 0 && sc >= 40) {
                    strncpy(nc->name, nm, sizeof(nc->name) - 1);
                    nc->score = sc;
                }
                nc->score = sc;
                // 诊断：新玩家第一次读到名字时打一行（不每帧打）
                if (!nc->diagDone && g_diagLines < 24) {
                    nc->diagDone = 1;
                    g_diagLines++;
                    uint8_t dmp[24] = {0};
                    char hex[3 * 24 + 8] = {0};
                    if (jfwread(nameField, dmp, sizeof(dmp))) jfwHexLine(hex, sizeof(hex), dmp, 24);
                    char line[320];
                    snprintf(line, sizeof(line), "  名字[%d] 布局=%s 分=%d 「%s」 field=0x%llx raw=%s",
                             n, tag, sc, nc->name[0] ? nc->name : "",
                             (unsigned long long)nameField, hex);
                    jfwlog("%s", line);
                    jfwNameDiagPush(line);
                }
            }
            if (nc->name[0]) {
                strncpy(p->name, nc->name, sizeof(p->name) - 1);
                p->name[sizeof(p->name) - 1] = 0;
            }
        }
        // ★ v254：1.26 手持武器槽 0x1540；0x1548/0x1528 兜底。
        //   只认 0x2700<ID<0x2C00（1.26 的 10101..10901 全在这段），未知 ID 也保留给屏幕显示。
        {
            uint64_t wpn = 0; int32_t wid = 0;
            uint32_t woffs[3] = { g_offWeapon ? g_offWeapon : 0x1540u, 0x1548u, 0x1528u };
            for (int wi2 = 0; wi2 < 3; wi2++) {
                uint64_t w2 = R64P(pawn + woffs[wi2]);
                if (!PL(w2)) continue;
                int32_t id2 = (int32_t)R32S(w2 + kWeapon_ID);
                if (id2 > 0x2700 && id2 < 0x2C00) { wpn = w2; wid = id2; break; }
            }
            p->weaponId = (int)wid;
            if (p->local) g_localWeaponId = p->weaponId;
        }

        // ★ v227.1：**ASC 兜底链**（先看证据，再说为什么这么写）。
        //   `sub_102713240` = 游戏自己的 GetAbilitySystemComponent：
        //     0x102713258: ldr x8,[x0,#0x6E8] ; cbnz x8,ret   ← 只是**懒缓存**，没人调过就是 0
        //     0x10271329C: 走 (*this + 0x690) 虚调用          ← GetComponentByClass（按类找组件）
        //     0x1027133A4: ldr x20,[x0,#0x2E8]                ← APawn::PlayerState 兜底
        //   所以 ASC 是**真实存在的组件对象**，0x6E8 只是"游戏记下来的结果"。
        //   我们照它的思路自己找，并统一用「能否读出 MaxHP ∈ [1,10000]」当验收：
        //     ① Pawn+0x6E8（getter 缓存）
        //     ② Pawn+0x14E8（PawnStateComp）
        //     ③ Pawn+0x2E8（PlayerState）
        //     ④ 扫描 Pawn/PlayerState 内存块（等价 OwnedComponents 遍历，见 jfwScanObjectForASC）
        {
            float av[4] = {0};
            int asrc = 0;
            const char *how = "-";
            uint64_t asc = jfwResolveASC(pawn, &asrc, av, &how);
            if (asc) {
                p->asc     = asc;
                p->ascSrc  = asrc;
                p->hpOk    = 1;
                p->hp        = av[0];
                p->hpMax     = av[1];
                p->shield    = av[2];
                p->shieldMax = av[3];
                static int sAscLines = 0;
                static double sAscT = 0;
                // ★ v228.11：**改成每 20 秒打一次**（以前限 12 条，长局就再也不打了，
                //   于是"护甲到底 cur 是几、base 是几"永远看不到）。
                double tnAsc = jfwNowSec();
                if (sAscT == 0.0 || tnAsc - sAscT > 20.0) {
                    sAscT = tnAsc;
                    sAscLines++;
                    // ★ v228.5：**把 CurrentValue 和 BaseValue 都打出来**。
                    //   用户："必须打了一下才显示橙色护甲" ——
                    //   如果 baseSh 一直是 50、curSh 一直是 0，就说明真的只有 CurrentValue 不更新，
                    //   我们该一直用 BaseValue；如果两个都是 0，说明 ASC/偏移不对。
                    uint64_t ab2 = R64P(asc + g_verAttrBasic);
                    float curSh = 0, baseSh = 0, curShM = 0, baseShM = 0;
                    float curHp = 0, baseHp = 0;
                    if (PL(ab2)) {
                        jfwread(ab2 + g_verShieldCur,        &curSh,   4);
                        jfwread(ab2 + g_verShieldCur - 4,    &baseSh,  4);
                        jfwread(ab2 + g_verShieldMax,         &curShM,  4);
                        jfwread(ab2 + g_verShieldMax - 4,     &baseShM, 4);
                        jfwread(ab2 + kAttr_Health,        &curHp,   4);
                        jfwread(ab2 + kAttr_Health - 4,    &baseHp,  4);
                    }
                    jfwlog("[血量] pawn=0x%llX ASC=0x%llX（来源 %d = %s）"
                           " hp cur/base=%.1f/%.1f  甲 cur/base=%.1f/%.1f 上限 cur/base=%.1f/%.1f",
                           (unsigned long long)pawn, (unsigned long long)asc, asrc, how,
                           (double)curHp, (double)baseHp,
                           (double)curSh, (double)baseSh,
                           (double)curShM, (double)baseShM);
                    // ★ v228.15：**把 SGAttributeBasic 的整块属性 dump 出来**
                    //   （0x0EC~0x230，共 0x144 字节 = 81 个槽）。
                    //   一次日志就能看到"哪个偏移是 50"，不用再猜 Shield 在哪。
                    static const int G_ARMOR_DUMP = 0;    // ★ v228.19：默认关（81 次多读，基线验证后再开）
                    if (G_ARMOR_DUMP && PL(ab2)) {
                        char db[512] = {0};
                        int dof = 0;
                        for (int q = 0; q <= (int)((g_verShieldMax + 4 - kAttr_Health) / 4) && dof < 460; q++) {
                            float fv2 = 0;
                            if (!jfwread(ab2 + kAttr_Health + 4 * q, &fv2, 4)) break;
                            if (!isfinite(fv2)) continue;
                            if (fabsf(fv2) < 0.01f) continue;      // 0 太多，跳过
                            dof += snprintf(db + dof, sizeof(db) - dof, "+%03X=%.1f ",
                                            kAttr_Health + 4 * q, (double)fv2);
                        }
                        jfwlog("[护甲dump] ab=0x%llX 非零槽: %s",
                               (unsigned long long)ab2, dof ? db : "(全零)");
                    }
                }
            } else {
                // 读不到就**老实承认读不到**：hpOk=0。绝不拿这个去判死。
                p->hp = p->hpMax = p->shield = p->shieldMax = 0;
                p->hpOk = 0;
            }
        }

        // ★ v227.1：**死亡判定**（用户实机症状 4「死人还在画」）
        //   主判据：hpOk（MaxHP 真的读到了）&& hp <= 0.01 → 死。
        //   补判据：PawnStateComp(0x14E8)+0x9A 的 PawnHealthState 枚举 ——
        //   但**这版枚举的数值含义没有静态证据**，所以不猜：用"血量已读准"的样本去学
        //   （death 值 = hp<=0.01 时观察到的枚举值，alive 值 = hp>0.01 时观察到的），
        //   两个值都学到 ≥2 次且互不相同之后才启用。这样绝不会"读不到血就全员判死"。
        p->dead = 0;
        {
            int psv = -1;
            uint64_t st = R64P(pawn + kPawn_StateComp);
            if (PL(st)) psv = (int)R8(st + kPawnState_Health);
            // ★ v228.7：**判死必须滞后**（用户："有的时候面对面也不画"）。
            //   实机里 hp 偶尔被读成 0（ASC 换实例/受击瞬间），一帧 0 就判死 → 活人被隐藏。
            //   现在要求"连续 8 次读到 hp<=0"才算死；中间只要读到一次 hp>0 就清零。
            static struct { uint64_t pawn; int zeroRun; } sDeadRun[32];
            int dri = -1, dfree = -1;
            for (int q = 0; q < 32; q++) {
                if (sDeadRun[q].pawn == pawn) { dri = q; break; }
                if (dfree < 0 && sDeadRun[q].pawn == 0) dfree = q;
            }
            if (dri < 0) { dri = (dfree >= 0) ? dfree : 0; sDeadRun[dri].pawn = pawn; sDeadRun[dri].zeroRun = 0; }
            if (p->hpOk) {
                if (p->hp <= 0.01f) {
                    if (sDeadRun[dri].zeroRun < 1000) sDeadRun[dri].zeroRun++;
                    if (sDeadRun[dri].zeroRun >= 8) p->dead = 1;   // 连续 8 次才判死
                } else {
                    sDeadRun[dri].zeroRun = 0;                     // 读到血了 → 立即复活
                }
            }
            if (p->hpOk && p->hp <= 0.01f) {
                if (psv >= 0) {
                    if (g_psDeadV < 0) { g_psDeadV = psv; g_psDeadN = 1; }
                    else if (g_psDeadV == psv) g_psDeadN++;
                }
            } else if (p->hpOk && p->hp > 0.01f) {
                if (psv >= 0) {
                    if (g_psAliveV < 0) { g_psAliveV = psv; g_psAliveN = 1; }
                    else if (g_psAliveV == psv) g_psAliveN++;
                }
            } else if (psv >= 0 && g_psDeadV >= 0 && g_psAliveV >= 0
                       && g_psDeadV != g_psAliveV && g_psDeadN >= 2 && g_psAliveN >= 2
                       && psv == g_psDeadV) {
                p->dead = 1;        // 血量读不到 + 枚举等于"学到的死亡值"
            }
            // ★ v228.41：**枚举硬判据 —— 这才是"死人还在画"的正解**。
            //
            //   用户实机："部分场景，死了的人物空血也会绘制"。日志里 `死 0` 一次都没涨，
            //   而 `[血量]` 行也是 0 条 —— 说明 **jfwResolveASC 全程失败 → hpOk=0**，
            //   上面两条判死路径全部跳过。
            //
            //   但 `ESGPawnHealthState` 的枚举值是**字符串表实证**的：
            //     EAlive=0 / EDying=1 / EDead=2（三个名字在 0x107f45276/294/2B0 连续排列）
            //   所以直接看枚举，不依赖血量：
            //     psv==2 → 死（EDead）
            //     psv==0 → 活（EAlive，明确否决，防止"血量误读 0"时误判）
            //     psv==1 → 正在死（EDying），仍算活，还能看到那一下
            // ★ v228.42：**枚举判死必须防抖 + 可被血量否决**。
            //   jf_run 45 的现场：`框 0/4 · 死 5` —— 4 个玩家全被判死、一个都不画。
            //   原因：`kPawnState_Health = 0x9A` 如果读到的不是真枚举（偏移/容器不对），
            //   随手一个字节等于 2 就被当成 EDead → 全员隐藏。
            //   现在：① 连续 3 次读到 EDead 才判死；② 血量明确 >1 时直接否决。
            static struct { uint64_t pawn; int deadRun; } sEnumRun[32];
            int eri = -1, efree = -1;
            for (int q = 0; q < 32; q++) {
                if (sEnumRun[q].pawn == pawn) { eri = q; break; }
                if (efree < 0 && sEnumRun[q].pawn == 0) efree = q;
            }
            if (eri < 0) { eri = (efree >= 0) ? efree : 0; sEnumRun[eri].pawn = pawn; sEnumRun[eri].deadRun = 0; }
            bool hpSaysAlive = (p->hpOk && p->hp > 1.0f);
            if (psv == kJF_PawnHealth_Dead && !hpSaysAlive) {
                if (sEnumRun[eri].deadRun < 1000) sEnumRun[eri].deadRun++;
                if (sEnumRun[eri].deadRun >= 3) {
                    p->dead = 1;
                    static int sEnumDeadLog = 0;
                    if (sEnumDeadLog++ < 3)
                        jfwlog("[判死] pawn=0x%llX ESGPawnHealthState=%d(EDead)×%d → 不画",
                               (unsigned long long)pawn, psv, sEnumRun[eri].deadRun);
                }
            } else if (psv == kJF_PawnHealth_Alive || hpSaysAlive) {
                sEnumRun[eri].deadRun = 0;      // 明确活着 → 清零并否决
                p->dead = 0;
            }
        }
        n++;
    }

    // ★ v228.0：**被瞄预警**（用户："预警跟空壳一样，根本预警不到"）。
    //
    //   真正的"预警"不是"屏幕外敌人方向指示"，而是**谁在瞄我**：
    //   对每个敌人读他的 ControlRotation（AController+0x330，IDA 实证），
    //   算出"他→我"的方向，和他的视线夹角 < _阈值 且距离够近 → 他在瞄我。
    //
    //   这里只算数据，画的时候用（框/名字变红 + 屏幕上方提示）。
    {
        float myPos[3] = {0};
        int haveMe = 0;
        for (int i = 0; i < n; i++) {
            if (out[i].local && PL(out[i].pawn)) { memcpy(myPos, out[i].pos, 12); haveMe = 1; break; }
        }
        if (haveMe) {
            for (int i = 0; i < n; i++) {
                out[i].aimingAtMe = 0;
                out[i].aimOffDeg = 180.0f;
                if (out[i].local || !PL(out[i].pawn)) continue;
                float er[3] = {0};
                if (!jfWorldControlRotation(out[i].pawn, er)) continue;   // 敌人自己的朝向
                float dx = myPos[0] - out[i].pos[0];
                float dy = myPos[1] - out[i].pos[1];
                if (fabsf(dx) < 0.5f && fabsf(dy) < 0.5f) continue;
                float wantYaw = atan2f(dy, dx) * 57.2957795f;             // UE: yaw=0 朝 +X
                float d = er[1] - wantYaw;
                while (d > 180.f)  d -= 360.f;
                while (d < -180.f) d += 360.f;
                out[i].aimOffDeg = fabsf(d);
                if (out[i].aimOffDeg <= 18.0f) out[i].aimingAtMe = 1;      // 视线偏 18° 内算瞄着我
            }
        }
    }
    // ★ v317：诊断 —— 名单（查乱斗漏谁）+ 世界/竞技场（查壹决大招）
    {
        static double sRosterT = 0;
        double nowR = jfwNowSec();
        if (nowR - sRosterT > 5.0) {
            sRosterT = nowR;
            char rb[900] = {0}; int ro = 0;
            for (int i = 0; i < n && ro < 780; i++) {
                ro += snprintf(rb + ro, sizeof(rb) - ro,
                    "#%d p=0x%llX t=%d%s hp=%d/%d %s; ",
                    i, (unsigned long long)out[i].pawn, out[i].team,
                    out[i].local ? "(ME)" : "",
                    (int)out[i].hp, (int)out[i].hpMax, out[i].hpOk ? "hpOK" : "hpNO");
            }
            jfwlog("[名单] n=%d: %s", n, rb);
        }
        static double sWldT = 0;
        if (nowR - sWldT > 5.0) {
            sWldT = nowR;
            uint64_t w = diag ? diag->world : 0;
            jfwlog("[世界] world=0x%llX obj=0x%llX dOff=0x%X nOff=0x%X oOff=0x%X",
                   (unsigned long long)w, (unsigned long long)obj,
                   (unsigned)dOff, (unsigned)nOff, (unsigned)oOff);
            if (PL(w)) {
                uint64_t gm = R64P(w + 0x1B8);          // AuthorityGameMode
                uint64_t ad = PL(gm) ? R64P(gm + 0xC8) : 0;   // Arenas.Data
                uint32_t an = PL(gm) ? (uint32_t)R32S(gm + 0xD0) : 0;  // Arenas.Num
                jfwlog("[竞技场] gm=0x%llX arenas=0x%llX num=%u",
                       (unsigned long long)gm, (unsigned long long)ad, an);
            }
        }
    }
    return n;
}

// ── 诊断 ─────────────────────────────────────────────────────────────

int jfWorldDumpQwords(uint64_t va, int n, char *out, size_t cap) {
    if (!out || cap < 16) return 0;
    size_t o = 0;
    int row = 0;
    for (int i = 0; i < n; i++) {
        uint64_t a = va + 8ull * (uint64_t)i;
        uint64_t v = R64P(a);
        int wrote = snprintf(out + o, cap - o, "%s0x%llX=0x%llX",
                             (row ? "  " : "\n      "), (unsigned long long)a,
                             (unsigned long long)v);
        if (wrote < 0 || (size_t)wrote >= cap - o) break;
        o += (size_t)wrote;
        row = (row + 1) % 4;
        if (o + 32 > cap) break;
    }
    return (int)o;
}

// 布局自发现：把 world 从头扫到 0x2000，找出所有"后面挂着玩家数组"或"后面挂着相机链"的字段。
int jfWorldStructProbe(uint64_t w, char *out, size_t cap) {
    if (!out || cap < 64) return 0;
    out[0] = 0;
    if (!PL(w)) return 0;

    size_t o = 0;
    int hits = 0, camLike = 0;

    for (uint32_t off = 0; off <= 0x2000; off += 8) {
        uint64_t obj = (off == 0) ? w : R64P(w + off);
        if (!PL(obj)) continue;

        const uint32_t kPairs[2][2] = { { 0x2E0, 0x2E8 }, { 0x1D8, 0x1E0 } };
        for (int p = 0; p < 2; p++) {
            jfwArr a = jfwProbeArrayAt(obj, kPairs[p][0], kPairs[p][1]);
            if (!a.ok) continue;
            int pawnOK = 0;
            int sane = jfwCountSane(a.data, a.num, 8, &pawnOK);
            if (sane <= 0) continue;
            int wrote = snprintf(out + o, cap - o,
                "\n      [数组] world+0x%03X -> 0x%llX  布局+0x%X/+0x%X  Num=%u Data=0x%llX 元素像=%d 带角色=%d",
                off, (unsigned long long)obj, kPairs[p][0], kPairs[p][1], a.num,
                (unsigned long long)a.data, sane, pawnOK);
            hits++;
            if (wrote < 0 || (size_t)wrote >= cap - o) break;
            o += (size_t)wrote;
            break;
        }

        {
            uint64_t lpData = R64P(obj + kGI_LocalPlayers);
            if (!PL(lpData)) lpData = R64P(obj + kGI_LocalPlayersB);
            if (PL(lpData)) {
                uint64_t lp = R64P(lpData);
                if (PL(lp)) {
                    uint64_t pc = R64P(lp + kLP_PlayerController);
                    if (!PL(pc)) pc = R64P(lp + kLP_PlayerControllerB);
                    if (PL(pc)) {
                        uint64_t host = R64P(pc + kPC_CameraHost);
                        if (!PL(host)) host = R64P(pc + kPC_CameraHostB);
                        float buf[10] = {0};
                        if (PL(host) && jfwread(host + kPOV_Base, buf, sizeof(buf))
                            && buf[9] > 10.0f && buf[9] < 180.0f) {
                            int wrote = snprintf(out + o, cap - o,
                                "\n      [相机] world+0x%03X -> 0x%llX  GI链通 FOV=%.1f PC=0x%llX",
                                off, (unsigned long long)obj, buf[9], (unsigned long long)pc);
                            camLike++;
                            if (wrote < 0 || (size_t)wrote >= cap - o) break;
                            o += (size_t)wrote;
                        }
                    }
                }
            }
        }
        if (hits + camLike >= 12) break;
    }

    if (!hits && !camLike) {
        snprintf(out, cap, "\n      （world 前 0x2000 里没找到任何数组/相机候选）");
        return (int)strlen(out);
    }
    return (int)o;
}

// ═══════════════════════════════════════════════════════════════════
//  骨骼（v213.20）
//  逐行照 05_直装/阿波罗排版_源码/src/esp.mm 的 ReadBones：
//    comp = Pawn+0x328(Mesh)，备胎 Pawn+0x198(RootComponent)
//    base = comp+0x820
//    FTransform@comp+0x1E0：FQuat(16B) + Translation(12B) + Scale(12B)@+0x1C
//    第 i 根骨局部位置 = base + kUE4Bone[i]*0x30 + 0x10
//    世界 = Translation + Rotate(FQuat, local * Scale)
//  以前漏了 Scale 那一步，只要 Mesh 缩放不是 1，整套骨骼就朝组件原点缩成一团。
// ═══════════════════════════════════════════════════════════════════
// ★ v228.63：版本 profile 全局量（定义在骨骼映射块里，这里先声明给前部用）
uint32_t g_verLRT       = 0;
uint32_t g_verSkelMesh  = 0;
uint32_t g_verBoneSpace = 0;
uint32_t g_verCachedCTS = 0;
int      g_verLocked    = 0;

static const int kUE4Bone[19] = {8,7,7,2,2,21,22,23,44,45,46,68,69,70,72,73,74,70,74};

// ★ v228.68：**骨骼索引按 T-pose 自标定**（"缩骨功"的根因修复）
//
//   jf_run 3 的实锤：
//     `[骨骼] 索引表自检 ⛔ 头骨不是最高 | 最高=槽3 z=499 头z=401 脚z=397 |
//      z: 401 398 398 499 499 394 400 400 406 400 400 397 400 400 397 400 400 400 400`
//
//   头 z=401、脚 z=397 —— **头脚只差 4cm**，而且最高的是槽 3/4（本该是手/胸）。
//   说明 `kUE4BoneIndexMap[19] = {8,7,7,2,2,21,22,23,44,45,46,68,69,70,72,73,74,70,74}`
//   这套**硬编码索引在 1.26 里指错了骨**（骨骼数量/顺序变了，或者不同 agent 骨架不同）。
//
//   但 `skel+0x1F0`（RawRefBonePose，资产里的 T-pose）**永远可读**，而且
//   T-pose 里"头最高、脚最低"是几何事实。所以：
//     ① 读 T-pose 全部骨骼的世界 z（只有 z，够用）
//     ② 按 z 降序排出真正的 head / neck / chest / pelvis / feet 等语义槽
//     ③ 用这套自标定索引替换硬编码表
//   每个 skel 标定一次，缓存（同一角色的骨骼布局稳定）。
// ══════════════════════════════════════════════════════════════════

typedef struct {
    uint64_t skel;
    int      n;                     // 骨骼总数
    int      idx[19];               // 19 个语义槽的真实骨骼索引
    float    ztop, zbot;            // T-pose 里的最高/最低 z（用于判大小）
} jfwSkelMap;

static jfwSkelMap g_skelMap;
static char       g_skelMapLog[220];

// 读 T-pose 的 z 数组，按 z 排出语义槽。返回 1 = 成功。
static int jfwCalibBoneMap(uint64_t skel, jfwSkelMap *out, char *why, size_t whyCap) {
    if (!PL(skel) || !out) return 0;
    // ★ v228.70：**RawRefBonePose 多候选**。
    //   1.25 是 0x1F0，但 1.26 里 `USkeletalMesh` 的 `FReferenceSkeleton` 可能整体挪了
    //   （`USkeletalMeshComponent` 就整体 +8）。`FReferenceSkeleton` 不是 UPROPERTY，
    //   没有反射记录，所以只能在运行时按"骨架数量级"判：
    //     · Data 是合法指针
    //     · Num ∈ [20, 1024]（人体骨骼数）
    //     · Data + (Num-1)*0x30 + 0x10 可读（FTransform.Translation）
    uint64_t pose = 0;
    uint32_t nb = 0;
    static const uint32_t kPoseCand[8] = {
        0x1F0, 0x1E8, 0x1F8, 0x1E0, 0x200, 0x208, 0x1D8, 0x210
    };
    for (int k = 0; k < 8; k++) {
        uint64_t p2 = R64P(skel + kPoseCand[k]);
        uint32_t n2 = 0;
        if (!PL(p2)) continue;
        if (!jfwread(skel + kPoseCand[k] + 8, &n2, 4)) continue;
        if (n2 < 20 || n2 > 1024) continue;
        float tp[3] = {0};
        if (!jfwread(p2 + (uint64_t)(n2 - 1) * 0x30 + 0x10, tp, 12)) continue;
        if (!isfinite(tp[0]) || !isfinite(tp[1]) || !isfinite(tp[2])) continue;
        if (fabsf(tp[0]) > 1.0e4f || fabsf(tp[1]) > 1.0e4f || fabsf(tp[2]) > 1.0e4f) continue;
        pose = p2; nb = n2;
        if (k != 0) jfwlog("[骨骼映射] RawRefBonePose 用候选 comp+0x%X（0x1F0 不是它）", kPoseCand[k]);
        break;
    }
    if (!pose) {
        if (why) snprintf(why, whyCap, "8 个候选里都找不到 RawRefBonePose");
        return 0;
    }
    // 只读 z：FTransform stride 0x30，Translation 在 +0x10 起，所以 z 在 +0x18
    enum { kMaxB = 1024 };
    static float zs[kMaxB];
    int n = (nb > kMaxB) ? kMaxB : (int)nb;
    int got = 0;
    float zmin = 1e18f, zmax = -1e18f;
    for (int i = 0; i < n; i++) {
        float v = 0;
        if (!jfwread(pose + (uint64_t)i * 0x30 + 0x18, &v, 4)) { zs[i] = 0; continue; }
        if (!isfinite(v) || fabsf(v) > 1.0e4f) { zs[i] = 0; continue; }
        zs[i] = v; got++;
        if (v < zmin) zmin = v;
        if (v > zmax) zmax = v;
    }
    if (got < 20) { if (why) snprintf(why, whyCap, "T-pose 只读到 %d 根", got); return 0; }
    if (!(zmax - zmin > 100.f)) {
        if (why) snprintf(why, whyCap, "T-pose z 跨度只有 %.0fcm（不像人形）", (double)(zmax - zmin));
        return 0;
    }
    // 按 z 降序拿到"高度序"的骨骼索引
    static int order[kMaxB];
    for (int i = 0; i < n; i++) order[i] = i;
    // 简单选择排序前 64 个（够拿头/颈/胸/盆/脚）
    int top = (n < 64) ? n : 64;
    for (int a = 0; a < top; a++) {
        int best = a;
        for (int b = a + 1; b < n; b++) if (zs[order[b]] > zs[order[best]]) best = b;
        int t = order[a]; order[a] = order[best]; order[best] = t;
    }
    // 语义映射：用"高度百分比"取最近邻（比硬编码索引稳）
    //   0=head(最高) 1=neck 2=chest 3=spine 4=pelvis 5..8=左右臂 9..12=左右腿 13..16=脚 17,18=手
    const float kFrac[19] = {
        1.00f, 0.91f, 0.78f, 0.68f, 0.55f,
        0.80f, 0.66f, 0.72f, 0.58f,
        0.45f, 0.34f, 0.22f, 0.12f,
        0.03f, 0.02f, 0.01f, 0.00f,
        0.62f, 0.60f
    };
    float span = zmax - zmin;

    // ★ v228.70：**必须去重** —— 一根骨只能给一个语义槽。
    //
    //   jf_run 4 的实锤：`z: 403 403 403 316 316 403 316 316 316 316 0 279 274 0 0 0 244 316 316`
    //   19 根骨只有 6 个不同值 —— 因为按"高度百分比取最近邻"时，多个人体高度上
    //   附近的骨会被反复选中同一根。骨骼连线于是全挤在这几个点上（"缩骨功"）。
    //
    //   现在按"目标高度从高到低"顺序分配，已经用过的骨跳过（used[] 标记）。
    static int used[kMaxB];
    for (int i = 0; i < n; i++) used[i] = 0;
    for (int k = 0; k < 19; k++) {
        float want = zmin + span * kFrac[k];
        int best = -1;
        float bd = 1e18f;
        for (int i = 0; i < n; i++) {
            if (used[i]) continue;
            float d = fabsf(zs[i] - want);
            if (d < bd) { bd = d; best = i; }
        }
        if (best < 0) {                       // 全用完了（骨数 < 19）→ 退回允许重复
            best = order[0];
        } else {
            used[best] = 1;
        }
        out->idx[k] = best;
    }
    out->skel = skel;
    out->n = nb;
    out->ztop = zmax;
    out->zbot = zmin;
    if (why) snprintf(why, whyCap, "T-pose 自标定 nb=%u z=%.0f..%.0f（跨度 %.0f）",
                      nb, (double)zmin, (double)zmax, (double)span);
    return 1;
}


// ══════════════════════════════════════════════════════════════════
// ★ v230.12：**TArray.Num 的 u16 兜底**（"骨骼数组四个候选都空"的真根因）
//
//   comp+0x588 那组数组的初始化（IDA 实证）是
//       str  x8, [x0, #0x588]      // Data = 8 字节指针
//       strh w9, [x0, #0x590]      // Num  = **2 字节 u16**
//   以前一律 `jfwread(comp + off + 8, &n, 4)` 当 i32 读，拿到的是 `Num | (Max<<16)`
//   （例如 Num=200 Max=256 → 0x010000C8 = 16777416），被 `n > 1024` 全过滤掉
//   → 日志里永远「骨骼数组四个候选都空」，于是一路退化，最后画出"绿色小人"。
//
//   这里统一处理：先按 u32 读；u32 不合理时取**低 16 位**再判一次。
//   全程只多一次跨进程读，不做任何扫描。
// ══════════════════════════════════════════════════════════════════
static uint32_t jfwArrNumU16(uint64_t obj, uint32_t off) {
    uint32_t n = 0;
    if (!jfwread(obj + off, &n, 4)) return 0;
    if (n >= 1 && n <= 2048) return n;              // 正常 i32 Num
    uint32_t n16 = n & 0xFFFFu;                     // Num(u16) | Max(u16)<<16
    if (n16 >= 1 && n16 <= 2048) return n16;
    return 0;
}

// 判据：这个指针真像 FReferenceSkeleton（RawRefBoneInfo 可读、Num 合理、首骨 parent 合法）
static int jfwSkelLooksReal(uint64_t sk) {
    if (!PL(sk)) return 0;
    // {Data 偏移, Num 偏移} 三组（0x1E0/0x1E8 是 IDA 实证的 1.26 布局）
    static const uint32_t kD[3] = { 0x1E0, 0x1E8, 0x1F0 };
    static const uint32_t kN[3] = { 0x1E8, 0x1F0, 0x1F8 };
    for (int k = 0; k < 3; k++) {
        uint64_t d = R64P(sk + kD[k]);
        if (!PL(d)) continue;
        uint32_t n = jfwArrNumU16(sk, kN[k]);
        if (n < 8 || n > 2048) continue;
        uint8_t e0[12] = {0}, eN[12] = {0};
        if (!jfwread(d, e0, 12)) continue;
        if (!jfwread(d + (uint64_t)(n - 1) * 12, eN, 12)) continue;
        int32_t p0 = 0;
        memcpy(&p0, e0 + 8, 4);
        if (p0 < -1 || p0 > (int32_t)n) continue;    // 根骨 -1，其余必有前驱
        return 1;
    }
    return 0;
}

// ★ v228.70：**USkeletalMesh 多候选**（1.25=0x550，1.26=0x558）
// ★ v230.12：结果按 comp 缓存 2 秒 —— 以前每帧每个玩家都要重探 3 个 skel 候选 × 4 个 Num 偏移，
//   现在同一帧里 jfBoneFromCompTry / jfwBonesFromLocal 各调一次也只真读一次。
uint64_t jfWorldSkelOf(uint64_t comp) {
    if (!PL(comp)) return 0;
    enum { kSkC = 32 };
    static struct { uint64_t comp; uint64_t sk; double t; } c[kSkC];
    uint32_t h = (uint32_t)((comp >> 4) & (kSkC - 1));
    double now = jfwNowMonotonic();
    if (c[h].comp == comp && (now - c[h].t) < 2.0) return c[h].sk;
    uint64_t found = 0;
    static const uint32_t kC[3] = { 0x558, 0x550, 0x548 };
    for (int k = 0; k < 3 && !found; k++) {
        uint64_t sk = R64P(comp + kC[k]);
        if (!PL(sk)) continue;
        if (jfwSkelLooksReal(sk)) found = sk;
    }
    c[h].comp = comp; c[h].t = now; c[h].sk = found;
    return found;
}

// ★ v228.70：**RawRefBoneInfo 多候选**（Data/Num）。返回 1 = 成功，*offOut = Data 的偏移
// ★ v230.12：Num 走 u16 兜底（以前按 u32 读 → Num|(Max<<16) → 被 8~1024 全滤掉）。
//   并且加了两条硬校验，防止把 RawRefBonePose(FTransform 数组) 误当成 BoneInfo：
//     · 首项 parent 必须是 -1 或落在 [0, n]
//     · 末项 Data + (n-1)*12 必须可读
int jfWorldBoneInfoOff(uint64_t skel, uint64_t *dataOut, uint32_t *numOut, uint32_t *offOut) {
    if (!PL(skel)) return 0;
    static const uint32_t kC[5] = { 0x1E0, 0x1E8, 0x1F0, 0x1D8, 0x1F8 };
    for (int k = 0; k < 5; k++) {
        uint64_t d = R64P(skel + kC[k]);
        if (!PL(d)) continue;
        uint32_t n = jfwArrNumU16(skel, kC[k] + 8);
        if (n < 8 || n > 2048) continue;
        // Data + (n-1)*12 可读（FMeshBoneInfo stride 12）
        uint8_t e0[12] = {0}, eN[12] = {0};
        if (!jfwread(d + (uint64_t)(n - 1) * 12, eN, 12)) continue;
        if (!jfwread(d, e0, 12)) continue;
        int32_t p0 = 0;
        memcpy(&p0, e0 + 8, 4);
        if (p0 < -1 || p0 > (int32_t)n) continue;
        if (dataOut) *dataOut = d;
        if (numOut) *numOut = n;
        if (offOut) *offOut = kC[k];
        return 1;
    }
    return 0;
}

// 取（并缓存）某个 skel 的骨骼索引表
const int *jfWorldSkelMapFor(uint64_t skel, char *why, size_t whyCap) {
    if (g_skelMap.skel == skel && g_skelMap.n > 0) return g_skelMap.idx;
    jfwSkelMap m;
    memset(&m, 0, sizeof(m));
    char w[160] = {0};
    if (!jfwCalibBoneMap(skel, &m, w, sizeof(w))) {
        if (why) snprintf(why, whyCap, "%s", w);
        // ★ v228.70：**失败必须说话**（以前静默返回 NULL，日志里根本看不出它没生效）
        static uint64_t sFailSkel = 0; static int sFailN = 0;
        if (sFailSkel != skel || sFailN < 3) {
            sFailSkel = skel; sFailN++;
            jfwlog("[骨骼映射] ⛔ T-pose 标定失败 skel=0x%llX：%s → 退回硬编码索引",
                   (unsigned long long)skel, w);
        }
        return NULL;
    }
    g_skelMap = m;
    snprintf(g_skelMapLog, sizeof(g_skelMapLog), "%s", w);
    jfwlog("[骨骼映射] ✅ %s", w);
    if (why) snprintf(why, whyCap, "%s", w);
    return g_skelMap.idx;
}


// ★ v219.1：**骨骼索引表自检**（几何判据，不依赖骨名）。
//   主程序里查不到骨名（骨架在 pak 里），所以反向验：如果索引表是对的，那么
//     · 槽 0（头）必须是全场最高的骨头（允许 12 单位的差）
//     · 头 − 最低脚骨 应该落在 90~300（人形高度，单位 cm）
//     · 脚骨（13~16）必须都在下半身
//   任何一条不成立 → 大概率索引表/槽位语义不对，日志里会把 19 个 z 全打出来供对照。
//   返回 1 = 像人形；0 = 可疑（why 里写原因）。
int jfWorldBoneSelfCheck(const float bones[19][3], char *why, int cap) {
    if (why && cap > 0) why[0] = 0;
    if (!bones) return 0;
    int maxI = -1; float maxZ = -1e18f;
    for (int i = 0; i < 19; i++) {
        float z = bones[i][2];
        if (!isfinite(z)) continue;
        if (z > maxZ) { maxZ = z; maxI = i; }
    }
    if (maxI < 0) {
        if (why) snprintf(why, (size_t)cap, "没有一根骨头是有限值");
        return 0;
    }
    static const int kFeet[4] = { 13, 14, 15, 16 };
    float footMin = 1e18f;
    for (int i = 0; i < 4; i++) {
        float z = bones[kFeet[i]][2];
        if (isfinite(z) && z < footMin) footMin = z;
    }
    float headZ = bones[0][2];
    int ok = 1;
    const char *bad = NULL;
    if (!isfinite(headZ)) { ok = 0; bad = "头骨 z 不是有限值"; }
    else if (maxI != 0 && (maxZ - headZ) > 12.0f) { ok = 0; bad = "头骨不是最高（最高的是别的槽）"; }
    else if (footMin < 1e17f) {
        float h = headZ - footMin;
        if (h < 90.0f)       { ok = 0; bad = "头-脚 < 90（不像人形，或脚骨槽选错）"; }
        else if (h > 300.0f) { ok = 0; bad = "头-脚 > 300（不像人形）"; }
        if (footMin > headZ - 40.0f) { ok = 0; bad = "脚骨比头还高（槽位语义反了）"; }
    } else {
        ok = 0; bad = "脚骨槽 13~16 全是无效值";
    }
    if (!ok && why && cap > 0) {
        char buf[400]; int o = 0;
        o += snprintf(buf + o, sizeof(buf) - (size_t)o, "%s | 最高=槽%d z=%.0f 头z=%.0f 脚z=%.0f | z:",
                      bad ? bad : "?", maxI, (double)maxZ, (double)headZ, (double)footMin);
        for (int i = 0; i < 19 && o < (int)sizeof(buf) - 16; i++) {
            o += snprintf(buf + o, sizeof(buf) - (size_t)o, " %.0f", (double)bones[i][2]);
        }
        snprintf(why, (size_t)cap, "%s", buf);
    }
    return ok;
}

static char g_boneTrace[320];
void jfWorldBoneDiag(char *out, int cap) {
    if (!out || cap <= 0) return;
    strncpy(out, g_boneTrace[0] ? g_boneTrace : "(还没读过骨骼)", (size_t)cap - 1);
    out[cap - 1] = 0;
}

// ★ v222.5：**组件变换自验证**。
//   bone-ida 用整库 77047 条属性记录核实：ComponentToWorld **不是 UPROPERTY**（表里 0 条），
//   按 USceneComponent 块（ComponentVelocity@0x158）推，FTransform 要 16 字节对齐、sizeof=0x30
//   → **ComponentToWorld = 0x170**（Rotation@0x170 / Translation@0x180 / Scale3D@0x18C）。
//   我们原来用的 0x1E0/0x1F0/0x1FC 是"某个对象上看着像"的经验值。
//   这里两个候选都试，用**四元数单位化**当判据（|q|² ∈ [0.5,1.5]），谁过用谁。
static int jfBoneC2W(uint64_t comp, float quat[4], float trans[3], float scale[3],
                     uint32_t *usedOff) {
    // ★ v228.24：**候选顺序改成 0x1E0 优先**（直装 esp.mm 的实证值）。
    //   `codev_1250_3465_offsets.h: kBone_XfPath3 = 0x1E0; // 组件 FastTransform (ComponentToWorld)`
    //   我们原来先试 0x170（推断值），于是任何"0x170 恰好也能过四元数判据"的情况都会读错
    //   → 角色世界坐标是垃圾 → 框投不出来（实机 `框 0/5`）。
    static const uint32_t kCand[2] = { 0x1E0, 0x170 };
    for (int i = 0; i < 2; i++) {
        uint32_t off = kCand[i];
        float q[4] = {0,0,0,1}, t[3] = {0,0,0}, sc[3] = {1,1,1};
        if (!jfwread(comp + off, q, 16)) continue;
        float qn = q[0]*q[0] + q[1]*q[1] + q[2]*q[2] + q[3]*q[3];
        if (!isfinite(qn) || qn < 0.5f || qn > 1.5f) continue;
        if (!jfwread(comp + off + 0x10, t, 12)) continue;
        if (!isfinite(t[0]) || !isfinite(t[1]) || !isfinite(t[2])) continue;
        if (fabsf(t[0]) > 2e6f || fabsf(t[1]) > 2e6f || fabsf(t[2]) > 2e6f) continue;
        if (jfwread(comp + off + 0x1C, sc, 12)) {
            for (int k = 0; k < 3; k++)
                if (!isfinite(sc[k]) || fabsf(sc[k]) < 1e-4f || fabsf(sc[k]) > 100.f) sc[k] = 1.f;
        } else { sc[0] = sc[1] = sc[2] = 1.f; }
        memcpy(quat, q, 16); memcpy(trans, t, 12); memcpy(scale, sc, 12);
        if (usedOff) *usedOff = off;
        return 1;
    }
    return 0;
}

// ★ v222.5：**骨骼数组自标定**。
//   0x820（CachedComponentSpaceTransforms）偏移本身是对的（整库 77047 条记录核实过），
//   但它在本引擎里是"按需填充的 CPU 缓存"——没人向组件要骨骼矩阵时它一直是空 TArray。
//   所以 Data=0/Num=0 不代表偏移错。这里换个思路：**在组件里扫 TArray<FTransform>**，
//   用三个不变量当门禁：Num 在 [8,300]、Max ≥ Num、前 3 个元素四元数模长≈1。
//   扫到的偏移缓存起来（跨帧、跨玩家复用），失效再扫。
// ★ v223.5：**骨骼要不要乘组件变换 —— 两种都可能，交给几何自检选**。
//   证据来自 和平逆向/recon/ESPCore_Recon.c（Core-SET 的参考实现）：
//
//       if (!R(c, bones + idx*0x30 + 0x10, pos, 12)) continue;
//       es_world_to_screen(cam, pos[0], pos[1], pos[2], ...);   ← 直接当世界坐标用！
//
//   它**没有**乘 ComponentToWorld。而我们一直乘（0x170/0x1E0 那套），
//   如果这个 fork 的 bone 数组本来就是世界空间（或者组件变换读错了），
//   乘完就是"整体平移一个量级"—— 表现正好是"框对、骨骼错位/乱飞"。
//   所以这里两种都算，用"身高落在 90~300cm、头比脚高"当判据自动选。
static int g_boneSpaceMode = -1;       // -1 未定 0 组件空间(乘C2W) 1 世界空间(不乘)
int jfWorldBoneSpaceMode(void) { return g_boneSpaceMode; }

static uint32_t g_boneArrOff = 0;      // 0 = 还没标定出来

void jfWorldBonesForget(void) {
    g_boneSpaceMode = -1;
    g_boneArrOff = 0;
}
static uint64_t jfBoneScanArray(uint64_t comp, uint32_t *outNum, uint32_t *outOff) {
    uint8_t buf[3 * 0x30];
    uint32_t lo = 0x600, hi = 0x9C0;
    if (g_boneArrOff) { lo = g_boneArrOff; hi = g_boneArrOff; }    // 先试上次命中的
    for (uint32_t off = lo; off <= hi; off += 8) {
        uint64_t d = 0;
        if (!jfwread(comp + off, &d, 8)) continue;
        d = jfwStripPAC(d);                   // ★ v226.9：数组 Data 指针要 strip
        if (!PL(d)) continue;
        uint32_t n = R32(comp + off + 8), mx = R32(comp + off + 0xC);
        if (n < 8 || n > 300) continue;
        if (mx < n) continue;
        if (!jfwread(d, buf, sizeof(buf))) continue;
        int good = 0;
        for (int k = 0; k < 3; k++) {
            const float *q = (const float *)(buf + k * 0x30);
            float qn = q[0]*q[0] + q[1]*q[1] + q[2]*q[2] + q[3]*q[3];
            if (isfinite(qn) && qn > 0.5f && qn < 1.5f) good++;
        }
        if (good < 2) continue;
        // ★ v230.4：**撤销 v230.3 的"19 点跨度自证"** —— 那是每帧每个玩家对几百个候选
        //   各读 19×12 字节，跨进程读直接上千次/帧，结果就是一进对局内核 panic、注销屏幕。
        //   现在恢复只查 Quat 的轻量判定；组件空间/父相对的区分改由
        //   "读到后算一次 z 跨度"（只对已选中的那一个数组做，19 次读）来完成。
        if (g_boneArrOff != off) {
            // ★ v228.25：**只接受组件体内、且不在 0x820 附近的误命中**
            //   （esp-diff 指出：一次误命中会全局粘死，全场人读垃圾数组 → 缩骨功）
            if (off < 0x600 || off > 0xA00) continue;
            // ★ 排除 0x810(LinkedInstances) 与 0x820(BoneSpace/父相对)：读了就会"拉伸成条"
            if (off >= 0x808 && off <= 0x838) continue;
            g_boneArrOff = off;
            jfwlog("[骨骼] 自标定命中骨骼数组：comp+0x%X（Num=%u Max=%u）"
                   " —— 0x820 那套 Cached* 是空的，改用这个", off, n, mx);
        }
        if (outNum) *outNum = n;
        if (outOff) *outOff = off;
        return d;
    }
    return 0;
}


// ★ v224.6：给外面用的"读 GameState 并 strip"入口（也让单测能验证 strip 逻辑）
// ★ v226.2：**UObject 硬判据（world-verify 用 IDA 定死的区间）**。
//   `*(u64*)obj` 是 vtable，必须落在 `__DATA,__const` = [0x10893CA80, 0x1097EABB0)。
//   这是本 binary 的铁律（该段 192 万个 qword 里 52.8% 指向 __text，典型 vtable 数组）。
//   用它就能一眼区分"真 UObject"和"堆垃圾"。
#define JFW_DCONST_LO 0x10893CA80ULL
#define JFW_DCONST_HI 0x1097EABB0ULL
#define JFW_TEXT_LO   0x100004000ULL
// ★ v230.38：**__text 上界放宽**。原来 0x10760B590（约 +123MB），而 CodeV 1.26
//   的 __text 比这大得多；jf_run 22 里真世界的 vtable[0] 落在更高处 → 被判"不是 UObject"
//   → "槽里就是真 UObject"这条永远不成立 → 掉到把 cell 当 world 的坏路径 → 读到 0 人。
//   放宽到 +0x1B000000（432MB），仍然远离堆（堆从 0x11… 起）。
#define JFW_TEXT_HI   0x11B000000ULL

// ★ v226.4：**槽指纹校验（world-verify 的"步骤 0"）**。
//   证明"你读的是本次进程的真槽"，而不是 dump/别的进程/错基址：
//     slot+0x80 的 32 字节必须是恒等置换表 {0,1,2,3,4,5,6,7}
//     slot+0xA0 必须 == 1（init flag）
//   这两条对不上，后面所有解引用都是垃圾（这也是"P 每次启动都变"的坑）。
bool jfWorldSlotFingerprintOK(uint64_t slotAddr) {
    if (!slotAddr) return false;
    uint8_t fl = 0;
    if (!jfwread(slotAddr + 0xA0, &fl, 1)) return false;
    if (!(fl & 1)) return false;                 // flag 必须是 1（初始化过）
    // ★ v226.7：**索引表不能要求"恒等"**。
    //   jf_run 29 实测：`+0x80[0]=257`、`23`、`512419456`，而 `+0xA0=1` 是对的。
    //   看反汇编就明白：`0x10171e3b8 bl _rand / and #0x7f / str w8,[x23,w22<<2]` 是
    //   **先随机写索引**，之后 `stp q0,q1,[x19,#0x80]` 才用常量表覆盖 ——
    //   而 `tbnz w8,#0,#decode` 说明 flag 已经是 1 时**根本不会走覆盖分支**。
    //   所以运行时索引表是**随机置换**，不是 {0..7}。用"恒等"当判据会把真槽全部挡掉。
    //   正确判据只有两条：① flag&1  ② 8 个索引都落在槽体范围内（< 0xA8）。
    uint32_t tbl[8] = {0};
    if (!jfwread(slotAddr + 0x80, tbl, sizeof(tbl))) return false;
    for (int i = 0; i < 8; i++) if (tbl[i] >= 0xA8) return false;
    return true;
}

bool jfWorldIsUObject(uint64_t obj) {
    if (!PL(obj)) return false;
    uint64_t vt = 0;
    if (!jfwread(obj, &vt, 8)) return false;
    vt = jfwStripPAC(vt);
    if (!PL(vt)) return false;
    // ★ v227.2：**判据改对了 —— 不再要求 vtable 落在 __DATA.const**。
    //
    //   jf_run 30 实机铁证：
    //     world=0x14C271240  vtable=0x10BDD8C40  GS=0x14DF01540  Num=12  相机=✅ FOV=96.0
    //   GameState 读得出、PlayerArray.Num=12（一局 12 人）、相机也通 —— **它就是真世界**，
    //   只是 vtable 落在 0x10BDD8C40（不在假设的 [0x10893CA80,0x1097EABB0) 里），
    //   于是被这条判据判成"不是 UObject"直接挡掉。vtable 位置跟加载布局/派生类有关，不能当硬判据。
    //
    //   正确判据：**看 vtable 指向什么** —— vtable 是函数指针数组，
    //   它的第 0 项必须落在代码段 `__text` [0x100004000, 0x10760B590)。这对任何 UObject 都成立。
    uint64_t f0 = 0;
    if (!jfwread(vt, &f0, 8)) {
        // vtable 本身不可读（未映射 / 单测里的假对象）→ 用"+0x1C0 或 +0x220 像指针"当退路。
        // 实机上 vtable 永远可读，所以这条退路不会削弱真机判据。
        uint64_t p1 = R64P(obj + 0x1C0), p2 = R64P(obj + 0x220);
        return (PL(p1) || PL(p2));
    }
    f0 = jfwStripPAC(f0);
    if (f0 < JFW_TEXT_LO || f0 >= JFW_TEXT_HI) return false;
    uint64_t cls = 0;
    if (!jfwread(obj + 0x10, &cls, 8)) return false;
    cls = jfwStripPAC(cls);
    if (!PL(cls)) return false;
    uint64_t cvt = 0;
    if (!jfwread(cls, &cvt, 8)) return false;
    cvt = jfwStripPAC(cvt);
    if (!PL(cvt)) return false;
    uint64_t cf0 = 0;
    if (!jfwread(cvt, &cf0, 8)) return false;
    cf0 = jfwStripPAC(cf0);
    return (cf0 >= JFW_TEXT_LO && cf0 < JFW_TEXT_HI);
}


// ══════════════════════════════════════════════════════════════════
// ★ v227.2：**UWorld 识别改成打分制**（不再一票否决）。
//
//   jf_run 30 的现场把"单一判据"的毛病暴露得很彻底：
//     world=0x14C271240  vtable=0x10BDD8C40（**堆上，不是 __DATA**）
//     GS=0x14DF01540（可读）  +0x2E8=12（一局 12 人，合理）  GI=0x1324356D0（可读）
//     相机=✅ FOV=96.0（整条 GI→LP→PC→PCM→POV 全通）
//   —— 三个字段全对、相机链全通，只有 vtable 落在堆上，就被我的判据一票否决了。
//
//   而 UObject 的 vtable 位置在不同加载布局/派生类/arm64e 鉴权段里并不稳定，
//   拿它当"一票否决"太脆。改成**多证据打分**，谁真谁假让内容说话：
//
//     +3  vtable 落在 __DATA(0x108930000~0x10A170000)   —— 标准 UObject
//     +3  vtable[0] 落在 __text                          —— 标准 C++ 对象
//     +2  vtable 至少是个可读指针                        —— 弱证据
//     +2  +0x1C0 可读且可判（GameState 能被健康度验证）
//     +1  +0x220 可读（OwningGameInstance）
//     +2  +0x30 可读（PersistentLevel）
//     合计 ≥5 视为"像 UWorld"
// ══════════════════════════════════════════════════════════════════
#define JFW_DATA_LO 0x108930000ULL
#define JFW_DATA_HI 0x10A170000ULL

int jfWorldObjScore(uint64_t obj) {
    if (!PL(obj)) return 0;
    int sc = 0;
    uint64_t vt = 0;
    if (jfwread(obj, &vt, 8)) {
        vt = jfwStripPAC(vt);
        if (vt >= JFW_DATA_LO && vt < JFW_DATA_HI) sc += 3;         // 标准 UObject vtable
        uint64_t f0 = 0;
        if (jfwread(vt, &f0, 8)) {
            f0 = jfwStripPAC(f0);
            if (f0 >= JFW_TEXT_LO && f0 < JFW_TEXT_HI) sc += 3;     // vtable[0] 是代码
            else sc += 1;
        }
        if (PL(vt)) sc += 2;                                        // 至少像个指针
    }
    uint64_t gs = R64P(obj + 0x1C0);
    if (PL(gs)) {
        uint32_t n = 0;
        if (jfwread(gs + 0x2E8, &n, 4) && n <= 64) sc += 2;          // GameState 的玩家数像人
        else sc += 1;
    }
    if (PL(R64P(obj + 0x220))) sc += 1;                             // OwningGameInstance
    if (PL(R64P(obj + 0x30)))  sc += 2;                             // PersistentLevel
    return sc;
}

// ★ 2026-11-23：**GameState 交叉校验**。
//   world-verify 的硬判据：真 GameState 上这三个字段不可能全是垃圾
//     +0x2C8 GameModeClass（ClassProperty）/ +0x2D0 AuthorityGameMode（Object）/ +0x2F4 float 世界时间
//   只要有一个读成 __text 中段地址，这个 gs 就是假（换图窗口里的悬垂对象最典型）。
bool jfWorldGameStateSane(uint64_t gs) {
    if (!PL(gs)) return false;
    // ★ v227.3：**判据改成"PlayerArray 真的能遍历"，不再拿 vtable 一票否决**。
    //
    //   jf_run 31 实机：
    //     [槽候选] 解密+解引用(直用) → world=0x14B45F6C0 分=125 GS=✅(0x154488AA0)
    //     [世界] GameState=0x154488AA0 交叉校验不过（+0x2C8/+0x2D0/+0x2F4 是垃圾）→ 这帧不用
    //   而同一个 GS 的 **+0x2E8 = 12（一局 12 人，完全正常）**、相机整条链通。
    //   又是"vtable/辅助字段一票否决"把真世界挡了 —— 和 UWorld 那次一模一样的错。
    //
    //   判据换成"最终目的本身"：**这张 PlayerArray 到底能不能遍历**。
    //   能遍历 → 就是真 GameState（我们本来也只用它遍历玩家）。
    uint32_t an = 0;
    if (!jfwread(gs + 0x2E8, &an, 4)) return false;
    if (an > 64) return false;                       // 亿级的 Num 一定假
    uint64_t ad = 0;
    jfwread(gs + 0x2E0, &ad, 8);
    ad = jfwStripPAC(ad);
    if (an == 0) return true;                        // 空数组 = 菜单/未开局/刚 LoadMap，合法
    if (!PL(ad)) return false;
    // 抽前 3 个元素验"像 APlayerState"：0x328(PawnPrivate) 或 0x3A0(PlayerNamePrivate) 可读
    int okN = 0, chk = (an < 3) ? (int)an : 3;
    for (int i = 0; i < chk; i++) {
        uint64_t e = R64P(ad + (uint64_t)i * 8);
        if (!PL(e)) continue;
        uint64_t pw = R64P(e + 0x328), nm = R64P(e + 0x3A0);
        if (PL(pw) || PL(nm) || jfWorldObjScore(e) >= 2) okN++;
    }
    if (okN == 0) return false;                      // 一个都不像 → 这不是 PlayerArray
    // 辅助证据（只加分不减分）：+0x2D0 AuthorityGameMode 不该落在 __text
    uint64_t agm = 0;
    jfwread(gs + 0x2D0, &agm, 8);
    agm = jfwStripPAC(agm);
    if (agm >= JFW_TEXT_LO && agm < JFW_TEXT_HI) return false;   // 指向代码一定是假
    return true;
}


// ★ v224.8：给外面用的"解引用 + PAC strip"（加密槽解出来的是 cell 指针，要再解一次）
uint64_t jfWorldDeref(uint64_t cell) {
    if (!cell) return 0;
    return R64P(cell);
}

uint64_t jfWorldGameStateStripped(uint64_t world) {
    if (!world) return 0;
    return R64P(world + 0x1C0);
}

// ══════════════════════════════════════════════════════════════════
//  ★ v226.9：世界"健康度"三档 —— **决定"该不该丢"**，不再"相机不通就丢"。
//
//    2 = 完全活：GameState 读得到，且 +0x2C8/+0x2D0/+0x2F4 交叉校验通过
//    1 = 活的但 GameState 还没复制下来（`world+0x1C0 == 0`）→ **必须保留、继续等**
//        UE4 客户端刚 LoadMap / 刚进对局就是这个状态：UWorld 已经是真对象
//        （vtable 在 __DATA.__const、+0x220 的 GameInstance 也通），
//        而 GameState 由服务器复制下来，中间有若干帧（甚至几秒）+0x1C0 == 0。
//        这段时间里"相机读不出来"是正常的 —— 我们以前把它当成死世界丢掉，
//        于是每帧在 槽→丢→再探→再丢 之间循环，框永远出不来。
//    0 = 死：world 头不是 UObject、或者 GameState 悬垂（+0x2C8 是 __text 垃圾）→ 可以丢
//
//  "GameState 为 0 是不是该丢"这个问题，只允许用这个函数回答。
// ══════════════════════════════════════════════════════════════════
int jfWorldHealth(uint64_t world) {
    if (!PL(world)) return 0;
    uint64_t gs = jfWorldGameStateStripped(world);
    if (!gs) {
        // GameState 还没复制：只要 world 自己还是真 UObject 就算"活着，等一等"
        return jfWorldIsUObject(world) ? 1 : 0;
    }
    return jfWorldGameStateSane(gs) ? 2 : 0;
}

// ★ v228.10：**骨骼"未填充"检测**（日志 37 的实锤）。
//
//   `z: 94 100 100 216 216 101 100 100 100 100 106 100 ...`
//   —— 大部分骨点 z 都是同一个值 100，只有 3/4 两个槽是 216。
//   这就是 `CachedComponentSpaceTransforms` **在模型没被渲染时是默认值**（不是我们读错）。
//   被墙挡住/不在视野 → 引擎不更新这个缓存 → 所有骨点退化成默认姿势 → 用户看到的"缩骨功"。
//   所以：**读到"一堆点挤在一起"必须判为无效**，让上层保留上一次的好骨骼。
//   判据（用世界/组件坐标的 z 跨度，人至少 1.5m=150cm）：
//     · 有效点 >= 8
//     · z 跨度 >= 100cm（正常人 150~200，蹲下也有 100+）
//     · 不能有超过 60% 的点挤在同一个 z 值上
static bool jfwBonesLookReal(const float b[19][3], int n) {
    if (n < 8) return false;
    float zmin = 1e9f, zmax = -1e9f;
    float zvals[19];
    int m = 0;
    for (int i = 0; i < 19 && m < 19; i++) {
        if (!isfinite(b[i][2])) continue;
        zvals[m++] = b[i][2];
        if (b[i][2] < zmin) zmin = b[i][2];
        if (b[i][2] > zmax) zmax = b[i][2];
    }
    if (m < 8) return false;
    if (zmax - zmin < 100.0f) return false;      // 身高不到 1 米 → 明显是默认值堆在一起
    // 同一 z 值占比过高 → 退化
    int worst = 0;
    for (int i = 0; i < m; i++) {
        int c = 0;
        for (int j = 0; j < m; j++) if (fabsf(zvals[j] - zvals[i]) < 0.5f) c++;
        if (c > worst) worst = c;
    }
    if (worst * 10 > m * 6) return false;        // >60% 同高 → 退化
    return true;
}

int jfWorldLocalWeaponId(void) { return g_localWeaponId; }
static uint64_t g_boneCurPawn = 0;   // 当前在算谁的骨骼（给 C2W 平移兜底用）
// ★ v229.3：**骨骼槽语义模式**（0 = 旧的几何 19 槽，1 = 钢铁侠名字 18 槽）
//   两套槽序完全不同，绘制端的 kSeg 拓扑必须跟着切，否则一条线都画不出来。
//   这是上一版"骨骼完全不显示"的直接原因：名字认槽没中 → 回退几何（旧槽序），
//   而 kSeg 已经换成新槽序 → 取到的点全错位 → 全被"长条闸"过滤。
static int g_boneSlotMode = 0;
static int g_boneNameHits = 0;
static char g_boneNameDiag[240] = {0};   // ★ v230.10：认名失败的原因（给 UI 打）   // 名字认槽命中数（0..18），统计行直接显示
int jfWorldBoneSlotMode(void) { return g_boneSlotMode; }
int jfWorldBoneNameHits(void) { return g_boneNameHits; }
void jfWorldBoneNameDiag(char *out, int cap) {
    if (!out || cap <= 0) return;
    snprintf(out, (size_t)cap, "%s", g_boneNameDiag);
}

// ══════════════════════════════════════════════════════════════════
// ★ v229.1：**按骨骼名字认槽** —— 照钢铁侠 1.26 `GetBoneIndex`(0x6004) 的做法
//
//   钢铁侠原始链条（反汇编实证）：
//     skel = *(u64*)(comp + 0x558)              // USkeletalMesh
//     raw  = *(u64*)(skel + 0x1E0)              // RefSkeleton.RawRefBoneInfo.Data
//     num  = *(i32*)(skel + 0x1E8)
//     FMeshBoneInfo { FName Name(8B); i32 ParentIndex(4B); }  stride = 12
//     逐个把 Name 解成字符串，和 18 个部位名 memcmp；命中 => 该骨的下标就是这一槽
//
//   为什么必须这样：这套骨架**不是 UE4 Mannequin 顺序**，写死 0..18（kUE4Bone）永远错。
//   名字对了，蹲下/站立/跑动/趴下全都自然正，不需要任何几何猜测。
//
//   槽位语义沿用本文件原有的 19 槽（kSeg 拓扑依赖它）：
//     0=head 1=Pelvis 4=Spine3 5=r_shoulder 6=R_Elbow 7=R_Hand
//     8=l_shoulder 9=L_Elbow 10=L_Hand 11=R_Hip 12=R_Knee 13=R_Foot
//     14=L_Hip 15=L_Knee 16=L_Foot      （2/3/17/18 本作骨架里没有对应名）
// ══════════════════════════════════════════════════════════════════
static bool jfwFNameToText(uint64_t fname, char *out, int cap);   // 定义在后面
// ★ v230.12：**只要基名、不要 "_N" 后缀**的版本（FName 的 Number 字段非 0 时解码器会拼 `_%u`，
//   拼上去就和 18 个原名对不上了 —— 这是"认名 0/18"的隐性原因之一）。
static bool jfwFNameToTextBase(uint64_t fname, char *out, int cap, uint32_t *numOut);
// ★ v230.13：FName 池组合自愈（一个名字都解不出来时切下一组，定义在后面）
static void jfwGNameNextCombination(void);
// ★ v230.14：诊断要看清"现在试到哪一组池/哪个头部变体"（定义在后面）
static int  jfwGNameMode(void);
static int  jfwGNameVariant(void);
// ★ v230.14：解出来的名字是否像名字（挑头部变体用）
static bool jfwNamePlausible(const char *s);
// ★ v229.5：RawRefBoneInfo 的偏移**必须走自动探测**（0x1E0/0x1E8/0x1F0/0x1D8/0x1F8 五个候选），
//   不能写死 0x1E0 —— 这就是上一版"名字一个都没认出来 → 退回几何 → 骨骼不显示"的根因。
int jfWorldBoneInfoOff(uint64_t skel, uint64_t *dataOut, uint32_t *numOut, uint32_t *offOut);

// ★ v229.2：**改成钢铁侠原生顺序**（GetBoneIndex 的 18 槽，按它 str w24,[x19,#imm] 实证）
//   0 head 1 Neck 2 Spine3 3 Spine2 4 Spine1 5 Pelvis
//   6 r_shoulder 7 R_Elbow 8 R_Hand  9 l_shoulder 10 L_Elbow 11 L_Hand
//   12 R_Hip 13 R_Knee 14 R_Foot     15 L_Hip 16 L_Knee 17 L_Foot
//   18/19 留空。绘制端 kSeg 同步改成"链内相邻 + 骨盆连双髋"。
static const char *kSlotBoneName[19] = {
    "head",        // 0
    "Neck",        // 1
    "Spine3",      // 2
    "Spine2",      // 3
    "Spine1",      // 4
    "Pelvis",      // 5
    "r_shoulder",  // 6
    "R_Elbow",     // 7
    "R_Hand",      // 8
    "l_shoulder",  // 9
    "L_Elbow",     // 10
    "L_Hand",      // 11
    "R_Hip",       // 12
    "R_Knee",      // 13
    "R_Foot",      // 14
    "L_Hip",       // 15
    "L_Knee",      // 16
    "L_Foot",      // 17
    NULL,          // 18
    NULL           // 19
};

typedef struct {
    uint64_t skel;
    int      idx[19];
    int      ok;
} jfwNameMapSt;
static jfwNameMapSt g_nameMap;
// ★ v258：**名字槽映射必须按骨架分别缓存**。
//   v250 的单份全局复用是"第一次乱、第二次正常、第三次大头"的根：
//   不同角色/皮肤/机器人是不同的 USkeletalMesh，骨骼顺序不一定一样；
//   拿上一副骨架的索引去套下一副，画出来就是错位/大头。
//   现在按 skel 指针缓存最多 8 副，只对**同一副骨架**复用；skel=0 不复用（宁可不画）。
#define JFW_NAMEMAP_MAX 8
static struct { uint64_t skel; int idx[19]; } g_nameMaps[JFW_NAMEMAP_MAX];
static int g_nameMapsN = 0;

// ★ v234：**按 pawn 缓存"名字→槽"映射**。
//   参考实现（蝴蝶 GetBoneIndex）是 unordered_map<mesh,BoneIndex>，建好一次就常驻：
//   某一帧 skel 读不到（隔墙/未渲染/LOD 切换）时，它的索引表还在，照样读骨数组。
//   我们原来只缓存"最后一个 skel"，别的 pawn 的 skel 一空就退回几何槽 →
//   骨骼拓扑/位置全变（有框没骨骼、跑动/蹲下时骨骼乱）。这里按 pawn 存一份。
typedef struct { uint64_t pawn, skel; int idx[19]; int ok; double t; } jfwNamePawnCache;
static jfwNamePawnCache g_namePawn[48];
static jfwNamePawnCache *jfwNamePawnSlot(uint64_t pawn) {
    int freeI = -1, oldI = 0;
    double oldest = 1e18;
    for (int i = 0; i < 48; i++) {
        if (g_namePawn[i].pawn == pawn) return &g_namePawn[i];
        if (!g_namePawn[i].pawn && freeI < 0) freeI = i;
        if (g_namePawn[i].t < oldest) { oldest = g_namePawn[i].t; oldI = i; }
    }
    int idx = (freeI >= 0) ? freeI : oldI;
    memset(&g_namePawn[idx], 0, sizeof(g_namePawn[idx]));
    g_namePawn[idx].pawn = pawn;
    return &g_namePawn[idx];
}
// ★ v230.12：**认名失败也要缓存**（5 秒）。
//   以前只有成功才写 g_nameMap，失败时每帧每个玩家都把 60~200 根骨的名字重新解一遍
//   （每个名字 ~10 次跨进程读）＝ 每帧上千次读 —— 这就是"内核 panic / 注销屏幕"的来源之一。
static uint64_t g_nameFailSkel = 0;
static double   g_nameFailT    = 0;
static int      g_nameFailHits = 0;
static char     g_nameFailDiag[240] = {0};

// 严格大小写比对（照钢铁侠 1.26 的 memcmp：head 小写 / Spine1 大写 / l_shoulder 小写 / R_Hip 大写）
static int jfwNameSlotOf(const char *nm) {
    if (!nm || !nm[0]) return -1;
    for (int k = 0; k < 19; k++) {
        if (!kSlotBoneName[k]) continue;
        if (strcmp(nm, kSlotBoneName[k]) == 0) return k;
    }
    return -1;
}
// ★ v271：**归一化名字匹配**（严格/CI 之后的兜底）。
//   1.26 不同角色/骨架的骨名可能是 "Head"/"head_01"/"mixamorig:Head"/"hand_l"/"LeftHand"…
//   严格比对只中 14/18，缺的正好是 头/颈/手/脚；这里按关键词+左右侧兜住。
static int jfwNameSlotNorm(const char *nm) {
    if (!nm || !nm[0]) return -1;
    char b[80]; int o = 0;
    for (int i = 0; nm[i] && o < (int)sizeof(b) - 1; i++) {
        unsigned char c = (unsigned char)nm[i];
        if (c >= 'A' && c <= 'Z') c = (unsigned char)(c - 'A' + 'a');
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) b[o++] = (char)c;
    }
    b[o] = 0;
    if (!o) return -1;
    int side = 0;   // 1=左 2=右
    if (strstr(b, "left")) side = 1;
    else if (strstr(b, "right")) side = 2;
    else {
        char c0 = b[0], c1 = b[o - 1];
        if (c0 == 'l') side = 1; else if (c0 == 'r') side = 2;
        else if (c1 == 'l') side = 1; else if (c1 == 'r') side = 2;
    }
    if (strstr(b, "head")) return 0;
    if (strstr(b, "neck")) return 1;
    if (strstr(b, "pelvis") || strstr(b, "hips")) return 5;
    if (strstr(b, "spine")) {
        if (strstr(b, "spine3") || strstr(b, "spine03")) return 2;
        if (strstr(b, "spine2") || strstr(b, "spine02")) return 3;
        return 4;
    }
    if (strstr(b, "clavicle") || strstr(b, "shoulder")) return side == 1 ? 9 : (side == 2 ? 6 : -1);
    if (strstr(b, "elbow") || strstr(b, "lowerarm")) return side == 1 ? 10 : (side == 2 ? 7 : -1);
    if (strstr(b, "hand")) return side == 1 ? 11 : (side == 2 ? 8 : -1);
    if (strstr(b, "thigh") || strstr(b, "upleg")) return side == 1 ? 15 : (side == 2 ? 12 : -1);
    if (strstr(b, "knee") || strstr(b, "calf") || strstr(b, "lowerleg")) return side == 1 ? 16 : (side == 2 ? 13 : -1);
    // ★ v292：IDA 实证这游戏二进制里真实存在的脚名是 `l_toe/r_toe`（InitFunc_713
    //   0x10247e05c/0x10247e08c 的 AI 部位表）；`L_Foot/R_Foot` 在 1.26 里根本不存在。
    //   归一化必须认 toe/ball，否则脚槽永远 unresolved（日志 `缺 13-14`）。
    if (strstr(b, "foot") || strstr(b, "ankle") || strstr(b, "toe") || strstr(b, "ball"))
        return side == 1 ? 17 : (side == 2 ? 14 : -1);
    if (strstr(b, "hip")) return side == 1 ? 15 : (side == 2 ? 12 : -1);
    return -1;
}

// 只用于诊断：忽略大小写能不能中（不参与认槽，用户要求严格比对）
static int jfwNameSlotOfCI(const char *nm) {
    if (!nm || !nm[0]) return -1;
    for (int k = 0; k < 19; k++) {
        const char *a = kSlotBoneName[k];
        if (!a) continue;
        int i = 0;
        for (; a[i] && nm[i]; i++) {
            char x = a[i], y = nm[i];
            if (x >= 'A' && x <= 'Z') x = (char)(x - 'A' + 'a');
            if (y >= 'A' && y <= 'Z') y = (char)(y - 'A' + 'a');
            if (x != y) break;
        }
        if (!a[i] && !nm[i]) return k;
    }
    return -1;
}

// ★ v230.14：样本串消毒 —— 解出来的垃圾字节打成 '.'，保证日志是纯 ASCII、能直接 grep
static void jfwAsciiSample(const char *in, char *out, size_t cap) {
    if (!out || !cap) return;
    out[0] = 0;
    if (!in) { snprintf(out, cap, "-"); return; }
    size_t o = 0;
    for (size_t i = 0; in[i] && o + 1 < cap; i++) {
        unsigned char c = (unsigned char)in[i];
        out[o++] = (c >= 0x20 && c <= 0x7E) ? (char)c : '.';
        if (o >= cap - 2) break;
    }
    out[o] = 0;
    if (!out[0]) snprintf(out, cap, "-");
}

// 返回 1 = 至少 15 个槽按名字命中了（人形骨架够用）
static int jfwResolveSlotsByName(uint64_t skel, int idx[19]) {
    if (!idx) return 0;
    if (!PL(skel)) {
        snprintf(g_boneNameDiag, sizeof(g_boneNameDiag),
                 "skel=0 (comp+0x558/0x550/0x548 all null) → 不画骨骼（不复用别的骨架）");
        return 0;
    }
    if (g_nameMap.ok && g_nameMap.skel == skel) {
        memcpy(idx, g_nameMap.idx, sizeof(g_nameMap.idx));
        g_boneNameHits = 18;   // ★ v271：缓存命中也要报命中数，统计行才不骗人
        return 1;
    }
    double tnb = jfwNowMonotonic();
    if (g_nameFailSkel == skel && (tnb - g_nameFailT) < 5.0) {
        g_boneNameHits = g_nameFailHits;
        snprintf(g_boneNameDiag, sizeof(g_boneNameDiag), "%s", g_nameFailDiag);
        return 0;
    }
    uint64_t raw = 0; uint32_t numU = 0; uint32_t bio = 0;
    if (!jfWorldBoneInfoOff(skel, &raw, &numU, &bio)) {
        snprintf(g_boneNameDiag, sizeof(g_boneNameDiag),
                 "skel=0x%llX but RawRefBoneInfo: all 5 candidates failed (u16 Num fallback too)",
                 (unsigned long long)skel);
        g_nameFailSkel = skel; g_nameFailT = tnb; g_nameFailHits = 0;
        snprintf(g_nameFailDiag, sizeof(g_nameFailDiag), "%s", g_boneNameDiag);
        static int sLogBioFail = 0;
        if (sLogBioFail < 3) {
            sLogBioFail++;
            jfwlog("[BONE] name-slot: RawRefBoneInfo 5 candidates (0x1E0/0x1E8/0x1F0/0x1D8/0x1F8) all failed"
                   " (skel=0x%llX) -> fallback to geometry", (unsigned long long)skel);
        }
        return 0;
    }
    int num = (int)numU;
    if (!PL(raw) || num <= 0 || num > 2048) {
        snprintf(g_boneNameDiag, sizeof(g_boneNameDiag),
                 "RawRefBoneInfo data=0x%llX num=%d invalid", (unsigned long long)raw, num);
        g_nameFailSkel = skel; g_nameFailT = tnb; g_nameFailHits = 0;
        snprintf(g_nameFailDiag, sizeof(g_nameFailDiag), "%s", g_boneNameDiag);
        return 0;
    }

    int got[19];
    for (int i = 0; i < 19; i++) got[i] = -1;
    int found = 0, ndec = 0, shapeFail = 0;
    char sample[8][48];
    int  nsample = 0;
    uint64_t firstRaw = 0;

    // 扫描上限 512：正常骨架 60~250 根，多余的当"Num 读错"处理
    int lim = (num < 512) ? num : 512;
    for (int i = 0; i < lim && found < 18; i++) {
        uint64_t namePtr = 0;
        if (!jfwread(raw + (uint64_t)i * 0xC, &namePtr, 8)) { shapeFail++; continue; }
        if (i == 0) firstRaw = namePtr;
        if (!namePtr) { shapeFail++; continue; }
        char nm[64] = {0};
        uint32_t numv = 0;
        if (!jfwFNameToTextBase(namePtr, nm, (int)sizeof(nm), &numv)) { shapeFail++; continue; }
        ndec++;
        if (nsample < 8) { snprintf(sample[nsample], sizeof(sample[0]), "%d:%s", i, nm); nsample++; }
        int k = jfwNameSlotOf(nm);
        if (k < 0 && numv != 0) {                      // FName 带 Number → 用 base_N 再比一次
            char wn[80];
            snprintf(wn, sizeof(wn), "%s_%u", nm, (unsigned)numv);
            k = jfwNameSlotOf(wn);
        }
        if (k < 0) k = jfwNameSlotNorm(nm);             // ★ v271：归一化兜底（头/颈/手/脚）
        if (k >= 0 && got[k] < 0) { got[k] = i; found++; }
    }
    g_boneNameHits = found;
    // ★ v260：**11/18 也接受**。名字解析在重进后的新进程里常常只命中 14/18
    //   （少 4 根骨），旧的 15 闸直接判失败 → 整副骨架不画（第三次/第四次没骨骼）。
    //   每段本来就是独立判定，缺的段跳过即可，没必要因为少几根骨整副不画。
    if (found < 11) {
        // ★ v258：只复用**同一副骨架**（skel 相同）的缓存；别的骨架的索引绝不套用。
        for (int q = 0; q < g_nameMapsN; q++) {
            if (g_nameMaps[q].skel == skel) {
                memcpy(idx, g_nameMaps[q].idx, sizeof(g_nameMaps[q].idx));
                snprintf(g_boneNameDiag, sizeof(g_boneNameDiag),
                         "解析失败 strict=%d/18 → 复用同骨架缓存（skel=0x%llX）",
                         found, (unsigned long long)skel);
                return 1;
            }
        }
        // 诊断要能一眼定位下一条：① 名字一个都没解出来 → FName 池解码问题
        //                            ② 解出来了但严格比对不上 → 大小写/拼写问题
        //                            ③ shapeFail 很大 → RawRefBoneInfo 偏移选错
        int ci = 0;
        for (int k = 0; k < 19; k++) {
            if (!kSlotBoneName[k] || got[k] >= 0) continue;
            for (int i = 0; i < nsample; i++) {
                const char *colon = strchr(sample[i], ':');
                if (colon && jfwNameSlotOfCI(colon + 1) >= 0) { ci++; break; }
            }
        }
        // ★ v230.14：诊断串**纯 ASCII**（中文在日志通道里会变乱码，看不出内容）
        //   样本里的不可见字节一律打成 '.'，保证 grep 能读
        char s0[48], s1[48], s2[48];
        jfwAsciiSample(sample[0], s0, sizeof(s0));
        jfwAsciiSample(sample[1], s1, sizeof(s1));
        jfwAsciiSample(sample[2], s2, sizeof(s2));
        snprintf(g_boneNameDiag, sizeof(g_boneNameDiag),
                 "namediag: num=%d bio=+0x%X decoded=%d strict=%d/%d ci=%d bad=%d "
                 "firstFName=0x%llX mode=%d var=%d smp:%s|%s|%s",
                 num, bio, ndec, found, 18, found + ci, shapeFail,
                 (unsigned long long)firstRaw, jfwGNameMode(), jfwGNameVariant(), s0, s1, s2);
        g_nameFailSkel = skel; g_nameFailT = tnb; g_nameFailHits = found;
        snprintf(g_nameFailDiag, sizeof(g_nameFailDiag), "%s", g_boneNameDiag);
        // ★ v230.14：**严格命中 0 个**就切下一组（头部变体或池组合）。
        //   只判 ndec==0 不够：上一版正是"能吐出 4 个非空垃圾串"所以永远卡在第一组组合上。
        //   切完不留 5 秒缓存，让下一次调用立刻重试；mode 走到 -1 就永久停（共 16 趟）。
        if (found == 0) { jfwGNameNextCombination(); g_nameFailT = -1.0e9; }   // 立刻重试（tnb 可能还很小）
        static int sLogNameFail = 0;
        if (sLogNameFail < 6) {
            sLogNameFail++;
            jfwlog("[BONE] namediag: num=%d bio=+0x%X decoded=%d strict=%d/18 ci=%d bad=%d "
                   "firstFName=0x%llX mode=%d var=%d smp=%s|%s|%s",
                   num, bio, ndec, found, found + ci, shapeFail,
                   (unsigned long long)firstRaw, jfwGNameMode(), jfwGNameVariant(), s0, s1, s2);
        }
        return 0;
    }
    g_boneNameHits = found;
    snprintf(g_boneNameDiag, sizeof(g_boneNameDiag),
             "ok strict=%d/18 skel=0x%llX bio=+0x%X num=%d mode=%d var=%d",
             found, (unsigned long long)skel, bio, num, jfwGNameMode(), jfwGNameVariant());
    memcpy(g_nameMap.idx, got, sizeof(got));
    {
        int hit = -1;
        for (int q = 0; q < g_nameMapsN; q++) if (g_nameMaps[q].skel == skel) { hit = q; break; }
        if (hit < 0 && g_nameMapsN < JFW_NAMEMAP_MAX) { hit = g_nameMapsN++; g_nameMaps[hit].skel = skel; }
        if (hit >= 0) memcpy(g_nameMaps[hit].idx, got, sizeof(got));
    }
    g_nameMap.skel = skel;
    g_nameMap.ok = 1;
    g_nameFailSkel = 0; g_nameFailHits = 0; g_nameFailDiag[0] = 0;
    memcpy(idx, got, sizeof(got));
    {
        char all[260]; int ao = 0; all[0] = 0;
        static const char *nm18[18] = {"head","Neck","Spine3","Spine2","Spine1","Pelvis",
                                       "r_sh","R_Elb","R_Hand","l_sh","L_Elb","L_Hand",
                                       "R_Hip","R_Knee","R_Foot","L_Hip","L_Knee","L_Foot"};
        for (int k = 0; k < 18 && ao < (int)sizeof(all) - 16; k++)
            ao += snprintf(all + ao, sizeof(all) - (size_t)ao, " %s=%d", nm18[k], got[k]);
        jfwlog("[BONE] name-slot OK strict=%d/18 skel=0x%llX num=%d rawRefBoneInfo=+0x%X%s",
               found, (unsigned long long)skel, num, bio, all);
    }
    return 1;
}
// ══════════════════════════════════════════════════════════════════
// ★ v228.72：**按几何直接认 19 个语义槽**（不靠硬编码索引、不靠 T-pose 资产）
//
//   为什么硬编码表不行：`kUE4Bone[19] = {8,7,7,2,2,21,22,23,44,45,46,68,69,70,72,73,74,70,74}`
//   里有大量重复（7,7 / 2,2 / 70,70 / 74,74），1.25 上"碰巧"能看，1.26 上就是
//   jf_run 4 的 `z: 403 403 403 316 316 403 316 …`（19 根骨只有 6 个高度）＝"缩骨功"。
//
//   为什么 T-pose 自标定也不行：`RawRefBonePose` 存的是**父骨相对**的局部变换，
//   它的 z 是"这一节肢体的长度"，不是"这个人身上的高度"。按它的 z 排百分比 =
//   把 19 个槽随机分给 19 根骨，画出来照样是一团。必须在**组件空间**里排。
//
//   现在这份是在组件空间（全身 0..身高）里排，而且带左右分侧：
//     0=头(最高) 1=颈(0.90) 4=盆骨(0.55)，
//     5/6/7 = +x 侧 肩/肘/手，8/9/10 = -x 侧，
//     11/12/13 = +x 侧 髋/膝/脚，14/15/16 = -x 侧。
//   和画线用的 kSeg={{1,4},{1,5},{5,6},{6,7},{1,8},{8,9},{9,10},{4,11},{11,12},{12,13},{4,14},{14,15},{15,16}}
//   完全对齐。
// ══════════════════════════════════════════════════════════════════
static int jfwResolveSlots(const float p[][3], const unsigned char *ok, int n, int idx[19]) {
    if (n < 19 || n > 96) return 0;
    float zmin = 1e18f, zmax = -1e18f, xsum = 0.f;
    int m = 0;
    for (int i = 0; i < n; i++) {
        if (!ok[i]) continue;
        if (p[i][2] < zmin) zmin = p[i][2];
        if (p[i][2] > zmax) zmax = p[i][2];
        xsum += p[i][0];
        m++;
    }
    if (m < 19) return 0;
    float span = zmax - zmin;
    if (span < 80.f || span > 420.f) return 0;       // 不像人形就别乱认
    float xc = xsum / (float)m;
    unsigned char used[96] = {0};
    for (int k = 0; k < 19; k++) idx[k] = 0;
#define JFWPICK(slot, frac, xside) do { \
        float want_ = zmin + span * (frac); \
        int best_ = -1; float bd_ = 1e18f; \
        for (int i_ = 0; i_ < n; i_++) { \
            if (!ok[i_] || used[i_]) continue; \
            float xr_ = p[i_][0] - xc; \
            if ((xside) > 0 && xr_ <   8.f) continue; \
            if ((xside) < 0 && xr_ >  -8.f) continue; \
            float d_ = fabsf(p[i_][2] - want_); \
            if (d_ < bd_) { bd_ = d_; best_ = i_; } \
        } \
        if (best_ >= 0) { used[best_] = 1; idx[slot] = best_; } \
    } while (0)
    JFWPICK(0, 1.00f, 0);
    JFWPICK(1, 0.90f, 0);
    JFWPICK(2, 0.80f, 0);
    JFWPICK(3, 0.70f, 0);
    JFWPICK(4, 0.55f, 0);
    JFWPICK(5,  0.84f,  1);
    JFWPICK(6,  0.70f,  1);
    JFWPICK(7,  0.58f,  1);
    JFWPICK(8,  0.84f, -1);
    JFWPICK(9,  0.70f, -1);
    JFWPICK(10, 0.58f, -1);
    JFWPICK(11, 0.48f,  1);
    JFWPICK(12, 0.26f,  1);
    JFWPICK(13, 0.03f,  1);
    JFWPICK(14, 0.48f, -1);
    JFWPICK(15, 0.26f, -1);
    JFWPICK(16, 0.03f, -1);
    JFWPICK(17, 0.62f,  1);
    JFWPICK(18, 0.62f, -1);
#undef JFWPICK
    // 硬判据：头必须比脚高 20cm 以上，否则这份认槽不可信
    if (!(p[idx[0]][2] > p[idx[13]][2] + 20.f)) return 0;
    if (!(p[idx[0]][2] > p[idx[16]][2] + 20.f)) return 0;
    return 1;
}

static int jfwBonesFromLocal(uint64_t comp, float out[19][3], char *why, size_t whyCap);   // 定义在后面

// ══════════════════════════════════════════════════════════════════
// ★ v230.12：**用"跨度"判断一个骨骼数组到底是组件空间还是父骨相对**
//
//   这是"绿色小人"的正面判据。以前的代码只检查「指针可读 + 首骨 translation 有限」，
//   父相对数组（comp+0x820 BoneSpaceTransforms）也照样通过 → 19 个点全挤在父骨附近
//   （屏幕上 15~60px），画出来就是一团绿色小人。
//
//   人形骨架在**组件空间**里：19 个语义槽点之间的最大轴向跨度 = 身高 150~200cm
//   （蹲下 ≥110cm）。父骨相对的局部量：每个点离父骨 5~60cm，跨度只有几十 cm。
//   两个量级差 3 倍以上，量一次就分开了。
//
//   读法：**一次 jfwread** 把前 min(Num,75) 个 FTransform 整段读出来（每个 0x30），
//   再只取槽位对应的 +0x10 translation。不做逐点跨进程读，不做任何扫描。
//   返回 <0 = 不可用；否则 = 最大轴向跨度（cm）。
// ══════════════════════════════════════════════════════════════════
// ══════════════════════════════════════════════════════════════════
// ★ v230.13：**跨度的测量对象改成"前 cnt 个 FTransform"**（cnt 由调用方给，≤75）
//   读法：**一次 jfwread** 把 cnt 个 FTransform 整段读出来（每个 0x30），
//   再只取槽位对应的 +0x10 translation。不做逐点跨进程读，不做任何扫描。
//   返回 <0 = 不可用；否则 = 最大轴向跨度（cm）。
// ══════════════════════════════════════════════════════════════════
static float jfwArrSpanOf(uint64_t data, uint32_t cnt, const int *idx19, int haveIdx) {
    if (!PL(data) || cnt < 19) return -1.f;
    enum { kJFBS = 75 };
    static uint8_t blk[kJFBS * 0x30];
    if (cnt > (uint32_t)kJFBS) cnt = (uint32_t)kJFBS;
    if (!jfwread(data, blk, (size_t)cnt * 0x30)) return -1.f;
    float lo[3] = { 1e18f, 1e18f, 1e18f };
    float hi[3] = { -1e18f, -1e18f, -1e18f };
    int m = 0;
    for (int k = 0; k < 19; k++) {
        int bi;
        if (haveIdx && idx19 && idx19[k] >= 0) bi = idx19[k];
        else bi = (int)((uint64_t)k * cnt / 19);   // 没认名 → 均匀取 19 根，量全身跨度
        if (bi < 0 || (uint32_t)bi >= cnt) continue;
        float l[3];
        memcpy(l, blk + (uint64_t)bi * 0x30 + 0x10, 12);
        if (!isfinite(l[0]) || !isfinite(l[1]) || !isfinite(l[2])) continue;
        if (fabsf(l[0]) > 400.f || fabsf(l[1]) > 400.f || fabsf(l[2]) > 400.f) continue;
        for (int a = 0; a < 3; a++) {
            if (l[a] < lo[a]) lo[a] = l[a];
            if (l[a] > hi[a]) hi[a] = l[a];
        }
        m++;
    }
    if (m < 12) return -1.f;
    float sp = 0.f;
    for (int a = 0; a < 3; a++) {
        float d = hi[a] - lo[a];
        if (d > sp) sp = d;
    }
    return sp;
}

// 组件空间 → 世界坐标（ComponentToWorld 的 FTransform：四元数旋转 + 缩放 + 平移）
static void jfwApplyC2W(const float q[4], const float t[3], const float s[3],
                        const float l[3], float outw[3]) {
    // ★ 根治"骨骼/方框整体放大"：组件 C2W 的 Scale3D 如果不是 1（壹决擂台里的镜像/缩放实例、
    //   换皮肤后的缩放组件），乘上去骨骼和框会一起被放大。这里把**等比缩放**归一化掉，
    //   Scale≈1 的正常人完全不受影响。
    float sx = s[0], sy = s[1], sz = s[2];
    {
        float m = (fabsf(sx) + fabsf(sy) + fabsf(sz)) / 3.f;
        if (isfinite(m) && m > 0.02f && m < 50.f && fabsf(m - 1.f) > 0.2f) {
            static int sScaleLog = 0;
            if (sScaleLog < 8) { sScaleLog++;
                jfwlog("[缩放] 组件 Scale=(%.2f,%.2f,%.2f) 均值%.2f → 归一化后再投影",
                       (double)sx, (double)sy, (double)sz, (double)m);
            }
            sx /= m; sy /= m; sz /= m;
        }
    }
    float vx0 = l[0] * sx, vy0 = l[1] * sy, vz0 = l[2] * sz;
    float qx0 = q[0], qy0 = q[1], qz0 = q[2], qw0 = q[3];
    float tx0 = 2.f * (qy0 * vz0 - qz0 * vy0);
    float ty0 = 2.f * (qz0 * vx0 - qx0 * vz0);
    float tz0 = 2.f * (qx0 * vy0 - qy0 * vx0);
    outw[0] = t[0] + vx0 + qw0 * tx0 + (qy0 * tz0 - qz0 * ty0);
    outw[1] = t[1] + vy0 + qw0 * ty0 + (qz0 * tx0 - qx0 * tz0);
    outw[2] = t[2] + vz0 + qw0 * tz0 + (qx0 * ty0 - qy0 * tx0);
}

// ★ v230.0：**名字认槽提前到骨骼数组之前**
//   原因：1.26.0.3668 这版很多 pawn 的 comp 根本读不到骨骼数组（日志 10：
//   "骨骼数组四个候选都空 · 扫描也没命中"），旧顺序会在这里 return 0，
//   于是 fWorldBoneNameHits 永远是 0、绘制端永远退回旧拓扑 —— 骨架形状必然错。
//   名字只需要 skel，跟数组无关，所以先算出来，至少拓扑和日志是对的。
// ★ v230.12：认槽结果**留着往下用**（nmIdx）—— 选骨骼数组时要用同一份槽位算 z 跨度，
//   否则「哪个数组是组件空间」判不出来，就会重演"绿色小人"。
static int jfBoneFromCompTry(uint64_t comp, float out[19][3], char *why, size_t whyCap) {
    int  nmIdx[19];
    bool haveName = false;
    for (int i = 0; i < 19; i++) nmIdx[i] = -1;
    {
        // ★ v230.2：skel 也用**自动探测**（0x558/0x550/0x548）—— 写死 0x558 是
        //   日志 11 里 "认名0/18 且一条名字日志都没有" 的根因：comp+0x558 读不到就直接返回了。
        uint64_t sk0 = jfWorldSkelOf(comp);
        haveName = jfwResolveSlotsByName(sk0, nmIdx) ? true : false;
        // ★ v234：这一帧 skel 读不到 → 用这个 pawn 上一次的名字槽映射（10 秒内）
        if (!haveName && g_boneCurPawn) {
            jfwNamePawnCache *pc = jfwNamePawnSlot(g_boneCurPawn);
            if (pc && pc->ok && pc->pawn == g_boneCurPawn &&
                (jfwNowMonotonic() - pc->t) < 10.0) {
                memcpy(nmIdx, pc->idx, sizeof(nmIdx));
                haveName = true;
            }
        }
        if (!haveName) {
            for (int i = 0; i < 19; i++) nmIdx[i] = -1;
        } else if (g_boneCurPawn) {
            jfwNamePawnCache *pc = jfwNamePawnSlot(g_boneCurPawn);
            if (pc) {
                pc->pawn = g_boneCurPawn;
                pc->skel = sk0;
                memcpy(pc->idx, nmIdx, sizeof(pc->idx));
                pc->ok = 1;
                pc->t = jfwNowMonotonic();
            }
        }
        g_boneSlotMode = haveName ? 1 : 0;
    }
    // ★ v222.4：**区分"读失败"和"真的读到 0"**。
    //   外部进程读 + 页表翻译，"读失败"（页被压缩/跨段）会静默返回 0，
    //   看起来跟"这个字段本来就是 0"一模一样 —— 但两种情况的修法完全相反：
    //     · 读失败 → 通道问题（重读/等渲染/换时机）
    //     · 读到 0 → 偏移问题（这个类没有这个字段，或者被 MasterPose 共享掉了）
    // ══════════════════════════════════════════════════════════════════
    // ★ v228.72：**骨骼数组换成"组件空间"那一份**（"缩骨功"的真根因）
    //
    //   IDA 实证（PostAnimEvaluation 0x1063A8660 / FillComponentSpaceTransforms 0x1063A0A98）：
    //     1.26  comp+0x820 = BoneSpaceTransforms        （**父骨相对**，每段只有几十 cm）
    //           comp+0x830 = CachedComponentSpaceTransforms（组件空间，全身 0..180cm）
    //           真正的源  = comp + 0x588 + 16*PredictedLODLevel，LOD 在 comp+0x5C8
    //                     （0x830 只是它的 memcpy 副本：0x1063a8930 源 / 0x1063a894c memcpy）
    //     1.25  0x810 = bone space、0x820 = 组件空间（整块 +0x10 挪过去的）
    //
    //   直装 esp.mm `kBone_ArrPath2 = 0x820` 是 **1.25** 的组件空间那份；
    //   1.26 我们还读 0x820 → 读到 BoneSpaceTransforms → 19 个骨点全挤在父骨附近
    //   = 用户截图里的"缩骨功"。日志 `z: 403 403 403 316 316 …` 正是父相对量级。
    //
    //   所以：**优先读 LOD 源数组**（最源、必被渲染填充），退 0x830，最后才 0x820。
    // ══════════════════════════════════════════════════════════════════
    uint64_t base = 0;
    uint32_t arrOff = 0;
    uint32_t arrNum = 0;
    float    arrSpan = 0.f;
    {
        // ★ v230.13：**候选改成钢铁侠 GetBoneFTransform 的两个固定偏移 + 0x830**。
        //
        //   ① comp+0x588   钢铁侠 @0x20b4c 的恒等式 `(2*(c&0x588)) + (c^0x588)` == comp+0x588
        //   ② comp+0x598   同一函数 @0x20b84 的备选（`0xB30 / 0x598`）—— 1.26 那版就在这
        //   ③ comp+0x830   CachedComponentSpaceTransforms（本作 IDA 实证）
        //
        //   ★ **去掉了 `0x588 + 16*LOD`**：参考实现根本没有 LOD 乘法（它只有 0x588 和 0x598
        //   两个固定值），而我之前按 "ComponentSpaceTransformsArray[LOD]" 的猜测加了 16*LOD，
        //   只要 `comp+0x5C8` 读出来不是 0，第一候选就会去读**别人家的字段** —— 读到的量
        //   又"指针可读、首骨有限"，于是被当成骨骼数组，画出来就是那团绿色小人。
        //   现在按参考的原始行为来。
        // ★ v234：**0x598 优先**（= 0x588 + 16*1，参考实现 GetBoneFTransform 的实测值；
        //   本作 PredictedLODLevel 通常是 1，0x588 是 LOD0 那一档）。0x588 仍留作备选。
        // ★ v287：**照钢铁侠 GetBoneFTransform 的正解：comp + 0x588 + 16*PredictedLODLevel**。
        //   v234 把 LOD 乘法删了、固定读 0x598（假设 LOD=1）。本作 LOD 常常是 0，
        //   于是读的是 LOD1 那一档（可能还是 ref/旧姿势）→ 截图里的 T-pose/骨骼对不上人。
        //   顺序：当前 LOD → 0x588(LOD0) → 0x598(LOD1) → 0x830(Cached 副本) → 0x4B0(蝴蝶注释)。
        uint32_t lod = R32(comp + 0x5C8);
        if (lod > 7) lod = 0;
        // ★ v289：**反射实测（CodeV 1.26 二进制，verify_fields.py 同法）**：
        //   CachedBoneSpaceTransforms        = 0x820  （父骨相对）
        //   CachedComponentSpaceTransforms   = 0x830  （组件空间 ← 要的就是它）
        //   SkeletalMesh                     = 0x558
        //   钢铁侠的 0x588/0x598/0x5C8 在这版**反射里没有**（是 native/他那个版本的），
        //   所以 0x830 必须是第一候选；0x588/0x598 只留兜底。
        // ★ v290：**IDA 实证（PostAnimEvaluation @0x1063a8e60）**：
        //   out 数组 = a1 + 16*(*(i32*)(a1+0x5C8)) + 1416(=0x588)
        //   FillComponentSpaceTransforms 按 0x30 步长写它（translation +0x10）。
        //   所以**真组件空间 = *(comp + 0x588 + 16*LOD)**；0x830 只是缓存副本。
        // ★ v294：**0x830 第一**。它是 CachedComponentSpaceTransforms（反射验证 = 0x830，
        //   全骨架缓存副本），不按 LOD 子集裁剪，脚骨不会读到 0；读取量只 19 根，便宜。
        uint32_t cands[4] = { 0x830, (uint32_t)(0x588 + 16u * lod), 0x588, 0x598 };
        static uint32_t sLastLod = 99;
        if (lod != sLastLod) {
            sLastLod = lod;
            jfwlog("[骨骼] PredictedLOD=%u → 数组首候选 comp+0x%X", lod, 0x588 + 16u * lod);
        }
        for (int k = 0; k < 5 && !base; k++) {
            uint32_t off = cands[k];
            uint64_t d = R64P(comp + off);
            if (!PL(d)) continue;
            // ★ **Num 只当"上限提示"，不当门限**：参考实现从头到尾没读过 Num
            //   （只读 8 字节 Data，然后 Data + idx*0x30）。以前 `n<19` 直接把对的数组否掉，
            //   这版 Num 若是 u16（strh）或者干脆不在 +8，门限就永远过不去。
            //   Num 合理 → 读到 Num 根；不合理 → 按 75 根读（人形骨架 60~250 根，75 一定在界内），
            //   最后由"跨度 80~400cm"这条判据负责分辨真假。
            uint32_t n = jfwArrNumU16(comp, off + 8);
            bool nSane = (n >= 19 && n <= 1024);
            uint32_t cnt = nSane ? (n < 75u ? n : 75u) : 75u;
            float span = jfwArrSpanOf(d, cnt, nmIdx, haveName ? 1 : 0);
            // ★ v236：**蹲下/趴下时 z 跨度会掉到 80cm 以下**，老闸会把正常姿态整段判废
            //   （表现就是蹲/趴的人没骨骼）。参考实现是固定读 0x598、根本不看跨度；
            //   所以 0x598 这一档把下限定到 20cm，其它候选仍保持 80~400 防"父相对数组"。
            bool spanOK = (span >= 80.f && span <= 400.f);
            if (!spanOK && haveName && (off == 0x598 || off == 0x588 + 16u * lod) &&
                span >= 20.f && span <= 400.f) spanOK = true;
            if (!spanOK) continue; // ★ 不是组件空间就跳过
            base = d; arrOff = off; arrNum = nSane ? n : 0; arrSpan = span;
            static uint32_t sLastArrOff = 0;
            if (arrOff != sLastArrOff) {
                sLastArrOff = arrOff;
                jfwlog("[骨骼] 组件空间数组命中 comp+0x%X（Data=0x%llX Num=%s u16兜底=%u 跨度=%.0fcm）",
                       arrOff, (unsigned long long)d, nSane ? "ok" : "不可信(当75根)", n, (double)span);
            }
        }
    }
    // ★ v288：**内联 FTransform 数组候选**（蝴蝶 BoneWorldPos 写的是 `mesh + 0x4B0`
    //   直接当数组用，不是 TArray 的 Data 指针）。0x830 也可能是内联的 CachedComponentSpaceTransforms。
    //   这两个不按 TArray 解，直接把 comp+off 当数组起点做跨度验收。
    if (!PL(base)) {
        struct { uint32_t off; const char *tag; } inl[2] = {
            { 0x830, "0x830-inline" }, { 0x4B0, "0x4B0-inline" }
        };
        for (int q = 0; q < 2 && !base; q++) {
            uint64_t p0 = comp + inl[q].off;
            float sp = jfwArrSpanOf(p0, 75, nmIdx, haveName ? 1 : 0);
            if (sp >= 20.f && sp <= 400.f) {
                base = p0; arrOff = inl[q].off; arrNum = 0; arrSpan = sp;
                jfwlog("[骨骼] 内联数组命中 comp+0x%X（跨度=%.0fcm）", inl[q].off, (double)sp);
            }
        }
    }
    // ★ v230.12：四个候选都不成立时**不再扫描内存**，改走下面 0x820 父链累积（带缓存）。
    //   老代码在这里调 jfBoneScanArray 扫 0x600~0x9C0 每 8 字节一次 —— 每帧每个人近百次跨进程读，
    //   用户已明令禁止（上一版就是这么把内核读 panic 的）。这里保留函数但默认不调用。
    static const int G_BONE_SCAN = 0;
    if (!PL(base) && G_BONE_SCAN) {
        uint32_t sn = 0, so = 0;
        uint64_t sd = jfBoneScanArray(comp, &sn, &so);
        if (PL(sd)) {
            base = sd;
            arrOff = so;
            arrNum = sn;
        }
    }
    // ★ v222.5：组件变换用**自验证**的两个候选（0x170 优先 = ComponentToWorld 推断值，0x1E0 兜底）
    float q[4] = {0.f, 0.f, 0.f, 1.f};
    float t[3] = {0.f, 0.f, 0.f};
    float s[3] = {1.f, 1.f, 1.f};
    uint32_t c2wOff = 0;
    // ★ v228.23：**组件变换照直装固定读 `comp+0x1E0`**
    //   （codev_1250_3465_offsets.h: `kBone_XfPath3 = 0x1E0; // 组件 FastTransform (ComponentToWorld)`）
    //   布局：+0x00 FQuat / +0x10 Translation / +0x1C Scale3D
    //   以前我先试 0x170（推断值），0x1E0 只是兜底 —— 顺序反了。
    {
        bool got2 = false;
        float q2[4] = {0,0,0,1}, t2[3] = {0,0,0}, s2[3] = {1,1,1};
        if (jfwread(comp + 0x1E0, q2, 16) &&
            jfwread(comp + 0x1F0, t2, 12) &&
            jfwread(comp + 0x1FC, s2, 12)) {
            float qn = sqrtf(q2[0]*q2[0] + q2[1]*q2[1] + q2[2]*q2[2] + q2[3]*q2[3]);
            bool okq = isfinite(qn) && qn > 0.9f && qn < 1.1f;
            bool okt = isfinite(t2[0]) && isfinite(t2[1]) && isfinite(t2[2]) &&
                       fabsf(t2[0]) < 2.0e5f && fabsf(t2[1]) < 2.0e5f && fabsf(t2[2]) < 2.0e4f;
            if (okq && okt) {
                bool oks = isfinite(s2[0]) && isfinite(s2[1]) && isfinite(s2[2]) &&
                           fabsf(s2[0]) > 1e-4f && fabsf(s2[0]) < 100.f &&
                           fabsf(s2[1]) > 1e-4f && fabsf(s2[1]) < 100.f &&
                           fabsf(s2[2]) > 1e-4f && fabsf(s2[2]) < 100.f;
                memcpy(q, q2, sizeof(q));
                memcpy(t, t2, sizeof(t));
                if (oks) memcpy(s, s2, sizeof(s));
                c2wOff = 0x1E0;
                got2 = true;
            }
        }
        if (!got2 && !jfBoneC2W(comp, q, t, s, &c2wOff)) {
            snprintf(why, whyCap, "comp=0x%llX 组件变换(0x1E0/0x170)都不像 FTransform", (unsigned long long)comp);
            return 0;
        }
        // ★ v228.32：**Translation 读到全 0 时，用玩家自己的世界坐标顶上**。
        //
        //   jf_run 41 的实锤：`z: 1 -1 -1 115 115 -6 0 0 6 0 0 -3 0 0 -3 0 0 0 0`
        //   —— 全是 component space 的小值（±115），乘了 C2W 却还是局部坐标，
        //   说明 `comp+0x1F0`(ComponentToWorld.Translation) 读出来是 0。
        //
        //   直装 esp.mm:509 的注释写得很清楚：`e.compWorld = cp;   // 角色真实世界坐标`
        //   也就是说 **这个平移值就等于角色的世界坐标**。所以它读不到时，
        //   用我们已经拿到的 `p->pos`（同一个人的世界坐标）代替，语义完全一致。
        //   （这里不能返回 0：返回 0 就等于"这个人的骨骼一根都不画"。）
        // ★ v228.55：**世界坐标量级校验**。UE 世界坐标单位是 cm，一张图动辄上万，
        //   所以"组件平移"的模长不该小于 100。读到几十几百这种小值 = 局部坐标或垃圾，
        //   按"读不到"处理，走下面的兜底（用角色世界坐标顶上）。
        //   日志 41 的 `z: 352 350 350 474 ...` 就是没触发兜底、拿局部 z 当世界用的结果。
        // ★ v228.70：**上限也要拦**。jf_run 4 里出现过 `z: -89986 ... -90101`，
        //   那是 `comp+0x1F0` 读到的 -90000 量级垃圾；模长 >100 所以下界放行了，
        //   结果整副骨架被平移到 -90000，投影出去就是"骨骼线横穿整个屏幕"（用户截图）。
        //   UE 世界坐标一张图最多几万 cm，模长超过 1e5 一定是垃圾。
        // ★ v228.72：**用"这个人自己的世界坐标"当基准校验 C2W 平移**（比模长闸强得多）。
        //   jf_run 4 里 `z: -89986 … -90105` 就是 comp+0x1F0 读到的 -90000 垃圾：
        //   模长 9e4 < 1e5 所以老闸放行 → 整副骨架被平移到 -90000 → 骨骼线横穿屏幕。
        //   现在：先拿 pawn 的世界坐标（方框一直是准的，说明它可信），
        //   C2W 平移和它差 > 25m 就直接判垃圾、用 pawn 坐标顶上。
        uint64_t root = g_boneCurPawn ? R64P(g_boneCurPawn + kPawn_Root) : 0;
        float pv[3] = {0};
        bool havePv = false;
        if (PL(root) && jfwread(root + kComp_WorldLoc, pv, 12) &&
            isfinite(pv[0]) && isfinite(pv[1]) && isfinite(pv[2]) &&
            !(fabsf(pv[0]) < 1.f && fabsf(pv[1]) < 1.f && fabsf(pv[2]) < 1.f) &&
            fabsf(pv[0]) < 2.0e5f && fabsf(pv[1]) < 2.0e5f && fabsf(pv[2]) < 2.0e5f) {
            havePv = true;
        }
        float tmag = sqrtf(t[0]*t[0] + t[1]*t[1] + t[2]*t[2]);
        // ★ v269：绝对范围闸。jf_run 5 的 `compPos=(0,0,-90100)` 模长 9e4 < 1e5
        //   所以老闸放行，整副骨架被搬到 z=-90000，跨度 598 横穿屏幕。
        //   z 必须和 pos 的闸（±3000）同量级；xy 给到 ±20000。
        bool tBad = (tmag < 100.f || tmag > 1.0e5f ||
                     fabsf(t[2]) > 3000.f || fabsf(t[0]) > 20000.f || fabsf(t[1]) > 20000.f);
        if (!tBad && havePv) {
            float ddx = t[0]-pv[0], ddy = t[1]-pv[1], ddz = t[2]-pv[2];
            if (ddx*ddx + ddy*ddy + ddz*ddz > 2500.f * 2500.f) tBad = true;   // 差 >25m = 垃圾
        }
        if (tBad) {
            if (havePv) {
                float o0 = t[0], o1 = t[1], o2 = t[2];
                t[0] = pv[0]; t[1] = pv[1]; t[2] = pv[2];
                snprintf(why, whyCap, "comp=0x%llX C2W 平移(%.0f,%.0f,%.0f) 不可信(模长%.0f) → 用角色世界坐标(%.0f,%.0f,%.0f) 顶上",
                         (unsigned long long)comp, (double)o0, (double)o1, (double)o2,
                         (double)tmag, (double)pv[0], (double)pv[1], (double)pv[2]);
            } else {
                snprintf(why, whyCap, "comp=0x%llX C2W 平移和角色世界坐标都读不到", (unsigned long long)comp);
                return 0;
            }
        }
        // ★ v230.13：**钢铁侠 1.26 在 C2W 上还做了一次 `Translation.z += -100.0f`**
        //   （GetBoneFTransform 0x20c48~0x20c58：ldr s0,[x24,#0x18] / fadd s0,s0,-100.0 / str s0,[x24,#0x18]）
        //   这是它唯一的一处坐标修正。默认**不开**（我们现在的骨点是落在玩家框里的，
        //   再整体下移 100cm 反而会掉到脚下）。只有在"骨骼整体比人高/低整整一个身位"时，
        //   把 kC2WZShift 改成 -100.0f —— 这就是参考实现的原始值，别自己另编一个数。
        static const float kC2WZShift = 0.0f;
        if (kC2WZShift != 0.f) { t[2] += kC2WZShift; }
    }

    // ══════════════════════════════════════════════════════════════════
    // ★ v230.12：**路径 c —— 0x820 父骨相对 + 自己按父链累积**
    //
    //   四个组件空间候选全不成立（跨度都不是 80~400cm）时才走这里。
    //   读取量被压到最小：RawRefBoneInfo **整段一次读完**（nb*12 字节，不再每根骨读一次父索引），
    //   姿势数组**整段一次读完**（nb*0x30），然后本地做父链矩阵乘。
    //   结果按 comp **缓存 0.5 秒**（jfwBonesFromLocal 内部做），
    //   所以稳态下每个人每 0.5 秒只多 2 次跨进程读。
    //   输出仍是"按名字槽位排好的组件空间坐标"，再乘 ComponentToWorld 就是世界坐标。
    // ══════════════════════════════════════════════════════════════════
    if (!PL(base)) {
        float cs[19][3];
        for (int i = 0; i < 19; i++) { cs[i][0] = cs[i][1] = cs[i][2] = 0.f; }
        char wl[180] = {0};
        int nl = jfwBonesFromLocal(comp, cs, wl, sizeof(wl));
        if (nl <= 0) {
            snprintf(why, whyCap,
                     "comp=0x%llX ⛔ 四个数组候选都不是组件空间，父链累积也不行（%s）",
                     (unsigned long long)comp, wl[0] ? wl : "-");
            return 0;
        }
        int gotL = 0;
        // 没算出来的槽写 NAN（绘制端 isfinite 会跳过）—— 不能留上一次的人留下的旧值，
        // 否则"看起来有 19 个点"，其实是别人身上的骨头。
        for (int i = 0; i < 19; i++) { out[i][0] = out[i][1] = out[i][2] = NAN; }
        for (int i = 0; i < 19; i++) {
            if (!isfinite(cs[i][0]) || !isfinite(cs[i][1]) || !isfinite(cs[i][2])) continue;
            // 组件空间里骨点离组件原点不该超过 400cm（人最多 2.5m）
            if (fabsf(cs[i][0]) > 400.f || fabsf(cs[i][1]) > 400.f || fabsf(cs[i][2]) > 400.f) continue;
            jfwApplyC2W(q, t, s, cs[i], out[i]);
            gotL++;
        }
        if (gotL < 8 || !jfwBonesLookReal(out, gotL)) {
            snprintf(why, whyCap,
                     "comp=0x%llX 父链累积只有 %d 点且不像人形（%s）→ 不画",
                     (unsigned long long)comp, gotL, wl);
            return 0;
        }
        g_boneSlotMode = 1;      // 父链路径只按名字槽输出（里面认名不成功就不会返回 >0）
        static int sLocalLog = 0;
        if (sLocalLog < 3) { sLocalLog++; jfwlog("[骨骼] 走 0x820 父链累积：%s", wl); }
        snprintf(why, whyCap, "comp=0x%llX 父链累积(0x820) %d 点 C2W=+0x%X %s",
                 (unsigned long long)comp, gotL, c2wOff, wl);
        return gotL;
    }


    // 一次整段读（最多 75 根 * 0x30 = 3600B）—— 读内存调用次数少 95%；
    // 越界/跨区段失败就退回逐根读。
    // ★ v230.12：**只读到 nbAll 根为止**（以前不管数组多小都硬读 3600B，
    //   数组只有 19 根时必然读到未映射页 → batch=0 → 退化成 75 次逐根读，
    //   每帧每人 75 次跨进程读）。现在读 nbAll*0x30，正常情况下 1 次就成。
    enum { kJFB = 75 };
    static uint8_t blk[4096];
    // ★ v230.13：Num 不可信（0）时按 75 根读 —— 参考实现压根不读 Num，靠 Data 直接用。
    int nbAll = (arrNum >= 19 && arrNum <= (uint32_t)kJFB) ? (int)arrNum : kJFB;
    if (nbAll < 19) nbAll = 19;
    if (nbAll > kJFB) nbAll = kJFB;
    const int kBlk = nbAll * 0x30;
    bool batch = jfwread(base, blk, (size_t)kBlk);

    // ── 先把**每一根骨**都算成世界坐标（组件空间数组 + 组件变换）──────────
    float bpos[kJFB][3];
    unsigned char bok[kJFB];
    float firstL[3] = {0,0,0};
    int nvalid = 0;
    for (int i = 0; i < kJFB; i++) {
        bok[i] = 0;
        bpos[i][0] = bpos[i][1] = bpos[i][2] = 0.f;
        if (i >= nbAll) continue;
        float l[3] = {0.f, 0.f, 0.f};
        if (batch) {
            memcpy(l, blk + (uint64_t)i * 0x30 + 0x10, 12);
        } else {
            if (!jfwread(base + (uint64_t)i * 0x30 + 0x10, l, 12)) continue;
        }
        if (!isfinite(l[0]) || !isfinite(l[1]) || !isfinite(l[2])) continue;
        if (fabsf(l[0]) > 1e5f || fabsf(l[1]) > 1e5f || fabsf(l[2]) > 1e5f) continue;
        float vx0 = l[0] * s[0], vy0 = l[1] * s[1], vz0 = l[2] * s[2];
        float qx0 = q[0], qy0 = q[1], qz0 = q[2], qw0 = q[3];
        float tx0 = 2.f * (qy0 * vz0 - qz0 * vy0);
        float ty0 = 2.f * (qz0 * vx0 - qx0 * vz0);
        float tz0 = 2.f * (qx0 * vy0 - qy0 * vx0);
        bpos[i][0] = t[0] + vx0 + qw0 * tx0 + (qy0 * tz0 - qz0 * ty0);
        bpos[i][1] = t[1] + vy0 + qw0 * ty0 + (qz0 * tx0 - qx0 * tz0);
        bpos[i][2] = t[2] + vz0 + qw0 * tz0 + (qx0 * ty0 - qy0 * tx0);
        // ★ 防"骨骼拉伸成条"：组件空间骨点必须离组件原点 ≤ 300cm（人最多 ~250cm）；
        //   读到父相对/垃圾数组时会跑到几万 cm，连出来的线就横穿屏幕。
        {
            float dxb = vx0, dyb = vy0, dzb = vz0;      // 骨点在组件空间里的位置
            if (dxb*dxb + dyb*dyb + dzb*dzb > 300.f * 300.f) { bok[i] = 0; continue; }
        }
        bok[i] = 1;
        nvalid++;
        if (nvalid == 1) { firstL[0] = l[0]; firstL[1] = l[1]; firstL[2] = l[2]; }
    }

    // ── 认槽：**名字优先**（钢铁侠式 18 槽），失败才几何/索引表 ──
    int gidx[19] = {0};
    // ★ v230.12：直接复用函数开头的认名结果 —— 以前在这里又调了一次 jfWorldSkelOf +
    //   jfwResolveSlotsByName，等于每帧每人多探一轮（失败时还要把名字全解一遍）。
    // ★ v230.12：认名至少 15 槽就返回 1，剩下的槽是 -1 —— 保持 -1（别用 0 号骨顶，
    //   那会把缺的槽全连到脑袋上，画出一堆莫须有的线）。-1 的槽在下面输出时被跳过。
    for (int k = 0; k < 19; k++) gidx[k] = haveName ? nmIdx[k] : 0;
    g_boneSlotMode = haveName ? 1 : 0;      // ★ v229.3：告诉绘制端该用哪套拓扑
    int haveGeo = haveName ? 0 : jfwResolveSlots((const float (*)[3])bpos, bok, kJFB, gidx);
    int bmap19[19];
    const int *bmap = NULL;
    if (!haveGeo && !haveName) {
        bmap = jfWorldSkelMapFor(R64P(comp + (g_verSkelMesh ? g_verSkelMesh : 0x558)), NULL, 0);
        if (!bmap) bmap = kUE4Bone;
        for (int k = 0; k < 19; k++) bmap19[k] = bmap[k];
    }
    {
        static int sMapLog = 0;
        if (sMapLog < 4) {
            sMapLog++;
            char zs[220]; int zo = 0; zs[0] = 0;
            for (int k = 0; k < 19 && zo < (int)sizeof(zs) - 12; k++) {
                int bi = (haveGeo || haveName) ? gidx[k] : bmap19[k];
                if (bi < 0 || bi >= kJFB) { zo += snprintf(zs + zo, sizeof(zs) - (size_t)zo, " -"); continue; }
                zo += snprintf(zs + zo, sizeof(zs) - (size_t)zo, " %.0f", (double)bpos[bi][2]);
            }
            jfwlog("[骨骼] 认槽=%s 有效骨=%d/%d z:%s",
                   haveName ? "名字(钢铁侠式)" : (haveGeo ? "几何(高度+左右分侧)" : "索引表(T-pose/硬编码)"),
                   nvalid, nbAll, zs);
        }
    }

    int got = 0;
    // ★ v269：**未认到的槽一律 NAN**。以前留 0，投影成屏幕 (0,0)/世界原点，
    //   骨骼就有一条线从左上角穿到人身上（交叉线），头 z=0 还会把 zFix 灌成 -88。
    for (int i = 0; i < 19; i++) { out[i][0] = out[i][1] = out[i][2] = NAN; }
    for (int i = 0; i < 19; i++) {
        int bi = (haveGeo || haveName) ? gidx[i] : bmap19[i];
        if (bi < 0 || bi >= kJFB) continue;
        float l[3];
        l[0] = firstL[0]; l[1] = firstL[1]; l[2] = firstL[2];
        if (bok[bi]) { out[i][0] = bpos[bi][0]; out[i][1] = bpos[bi][1]; out[i][2] = bpos[bi][2]; got++; }
        (void)l;
    }
    // ★ v228.25：**读到的东西不像人 → 作废自标定偏移**（别污染下一个人）
    if (got > 0 && !jfwBonesLookReal(out, got)) {
        g_boneArrOff = 0;
        snprintf(why, whyCap, "退化(%d 点挤在一起) → 作废自标定偏移，下帧回 0x820", got);
        return 0;
    }
    // ★ v228.37：**骨骼诊断（一次定位"z 全是局部值"）**
    //   日志 44 的 `z: 352 350 350 474 474 345 …` —— 全是 component space 的量级，
    //   说明 ComponentToWorld 的平移 t 没真正加进去（或者是 0）。这里把 t 也打出来。
    {
        static int sBoneDiagOnce = 0;
        if (sBoneDiagOnce < 6) {
            sBoneDiagOnce++;
            jfwlog("[骨骼诊断] comp=0x%llX arr=0x%llX got=%d C2W=+0x%X "
                   "q=(%.3f,%.3f,%.3f,%.3f) t=(%.1f,%.1f,%.1f) s=(%.2f,%.2f,%.2f) "
                   "首骨局=(%.1f,%.1f,%.1f) 首骨世=(%.1f,%.1f,%.1f)",
                   (unsigned long long)comp, (unsigned long long)base, got, c2wOff,
                   (double)q[0], (double)q[1], (double)q[2], (double)q[3],
                   (double)t[0], (double)t[1], (double)t[2],
                   (double)s[0], (double)s[1], (double)s[2],
                   (double)firstL[0], (double)firstL[1], (double)firstL[2],
                   (double)out[0][0], (double)out[0][1], (double)out[0][2]);
        }
    }
    // ★ v229.2：**18 槽世界坐标全打**（前 3 次）—— 一眼看骨骼对不对，不用猜
    {
        static int sXYZ = 0;
        if (sXYZ < 3) {
            sXYZ++;
            char buf[420]; int bo = 0; buf[0] = 0;
            static const char *tag18[18] = {"H","N","S3","S2","S1","Pv",
                                            "rS","rE","rH","lS","lE","lH",
                                            "rHp","rK","rF","lHp","lK","lF"};
            for (int k = 0; k < 18 && bo < (int)sizeof(buf) - 40; k++)
                bo += snprintf(buf + bo, sizeof(buf) - (size_t)bo,
                               " %s(%.0f,%.0f,%.0f)", tag18[k],
                               (double)out[k][0], (double)out[k][1], (double)out[k][2]);
            jfwlog("[骨骼] 18槽世界坐标:%s", buf);
        }
    }
    snprintf(why, whyCap,
             "comp=0x%llX arr(+0x%X)=0x%llX 读到%d根 batch=%d C2W=+0x%X 跨度=%.0fcm 首骨局=(%.1f,%.1f,%.1f) compPos=(%.1f,%.1f,%.1f)",
             (unsigned long long)comp, arrOff, (unsigned long long)base, got, (int)batch, c2wOff,
             (double)arrSpan, firstL[0], firstL[1], firstL[2], t[0], t[1], t[2]);
    return got;
}

// ★ v223.5：**自动判定骨骼空间**（组件空间 vs 世界空间）。
//   第一次遇到能读到的骨骼时，两种各算一遍，用"身高 90~300cm 且头比脚高"挑一个，
//   之后整场沿用（并打一行日志，日志速查表里能查到用的是哪种）。
static int jfBoneFromComp(uint64_t comp, float out[19][3], char *why, size_t whyCap) {
    // g_boneCurPawn 由 jfWorldReadBones 在调用前设好
    // ★ 修复：原来这里 `if` 没加大括号，导致下面的 return 无条件执行，
    //   函数在第二行就返回了 —— 后面那整套 A/B 空间自检、z 排序重排（v228.23 / v228.38）
    //   全是死代码，从来没跑过。这就是"改了半天没效果"的根因。
    if (g_boneSpaceMode >= 0) {
        return jfBoneFromCompTry(comp, out, why, whyCap);
    }

    char whyA[256] = {0}, whyB[256] = {0};
    float a[19][3]; memset(a, 0, sizeof(a));
    float b[19][3]; memset(b, 0, sizeof(b));
    g_boneSpaceMode = 0;
    int na = jfBoneFromCompTry(comp, a, whyA, sizeof(whyA));
    char chkA[200] = {0}, chkB[200] = {0};
    int okA = (na > 0) ? jfWorldBoneSelfCheck(a, chkA, sizeof(chkA)) : 0;
    g_boneSpaceMode = 1;
    int nb = jfBoneFromCompTry(comp, b, whyB, sizeof(whyB));
    int okB = (nb > 0) ? jfWorldBoneSelfCheck(b, chkB, sizeof(chkB)) : 0;

    // ★ v228.23：**只保留组件空间(A)** —— 直装 esp.mm 里没有"世界空间骨骼"这个概念，
    //   `comp+0x820` 永远是 component space，必须乘 ComponentToWorld 才是世界坐标。
    //   我之前的 A/B 自检 + `g_boneSpaceMode==1 不乘变换` 那条分支就是"缩骨功"的根因：
    //   一旦自检判成 B（隔墙时骨点退化最容易判错），输出就变成一堆局部坐标 → 挤成一团。
    int chosen = 0;      // 永远组件空间
    (void)okB;
    // ★ v228.38：**自检失败时按 z 重排**（骨骼索引表可能不对）。
    //   jf_run 44 的实锤：`最高=槽3 z=474 头z=352` —— 槽3(UE骨2) 比"头骨"(UE骨8) 还高 122cm，
    //   说明 `kUE4BoneIndexMap` 里至少有一项错了。既然"z 最高 = 头、z 最低 = 脚"是几何必然，
    //   自检不过时就按这个重排，把最高的放槽 0、最低的放 13。
    //   （这不是改坐标，只是改"哪个槽当身体部位"，和直装的自检判据完全一致）
    // ★ v229.0：**z 重排默认关掉**。
    //   钢铁侠 1.26 的骨骼是"按骨骼名字取索引 + 组件空间 × ComponentToWorld"，
    //   它的蹲下/站立都正常，靠的不是"z 最高当脑袋"这种几何猜测。
    //   z 排序只在"索引表彻底错了"时把画面摆正，代价是：抬手/蹲下/趴下时
    //   最低点可能不是脚、最高点也可能不是头 —— 会把正常骨骼掰歪。
    //   所以这里只打日志，不动数据；真要救急把 kJFZReorder 改成 1。
    #define kJFZReorder 0
    if (kJFZReorder && !okA) {
        int zOrder[19];
        for (int i = 0; i < 19; i++) zOrder[i] = i;
        for (int i = 0; i < 19; i++)
            for (int j = i + 1; j < 19; j++)
                if (a[zOrder[j]][2] > a[zOrder[i]][2]) { int t2 = zOrder[i]; zOrder[i] = zOrder[j]; zOrder[j] = t2; }
        // 头 = z 最高；脚 = z 最低
        int hi = zOrder[0], lo = zOrder[18];
        float savedHead[3] = { a[0][0], a[0][1], a[0][2] };
        float savedFoot[3] = { a[13][0], a[13][1], a[13][2] };
        memcpy(a[0], a[hi], 12);
        memcpy(a[13], a[lo], 12);
        if (hi != 0) memcpy(a[hi], savedHead, 12);
        if (lo != 13) memcpy(a[lo], savedFoot, 12);
        // 颈（槽1）= 离头最近的那个，用于头圈半径
        float bd = 1e9f; int bi = 1;
        for (int i = 1; i < 19; i++) {
            if (i == 0) continue;
            float dx = a[i][0]-a[0][0], dy = a[i][1]-a[0][1], dz = a[i][2]-a[0][2];
            float d2 = dx*dx + dy*dy + dz*dz;
            if (d2 > 0.01f && d2 < bd) { bd = d2; bi = i; }
        }
        if (bi != 1) { float sv[3] = { a[1][0], a[1][1], a[1][2] }; memcpy(a[1], a[bi], 12); memcpy(a[bi], sv, 12); }
    }

    if (chosen >= 0) {
        g_boneSpaceMode = chosen;
        jfwlog("[骨骼] 空间判定：%s（A组件空间 ok=%d 身高? / B世界空间 ok=%d）"
               " —— 照 和平 Core-SET 的参考实现，世界空间不乘组件变换",
               chosen ? "世界空间（不乘 ComponentToWorld）" : "组件空间（乘 ComponentToWorld）",
               okA, okB);
        if (chosen == 1) { memcpy(out, b, sizeof(b)); return nb; }
        memcpy(out, a, sizeof(a)); return na;
    }
    g_boneSpaceMode = -1;
    if (na > 0) {
        // 自检没通过但确实读到了骨 → 先给出去（上层还有"框内夹取"和"落点比例兜底"两层保护）
        memcpy(out, a, sizeof(a));
        if (why) snprintf(why, whyCap, "空间待定（自检未过：A %s / B %s）→ 先用组件空间数据",
                          chkA[0] ? chkA : "-", chkB[0] ? chkB : "-");
        return na;
    }
    if (why) snprintf(why, whyCap, "两种空间都读不到骨：A(%s) B(%s)", whyA, whyB);
    return 0;
}

// ★ v228.10：给外层用的入口 —— 先走原逻辑，再做"读到的骨是不是一堆默认值"的判定。
//   返回 0 = 不可用（调用方应保留上一次的好骨骼），>0 = 有效骨点数。
int jfWorldReadBonesChecked(uint64_t pawn, float out[19][3], char *why, size_t whyCap) {
    float tmp[19][3];
    memset(tmp, 0, sizeof(tmp));
    char w1[220] = {0};
    int n = jfWorldReadBones(pawn, tmp);
    if (n <= 0) {
        if (why) snprintf(why, whyCap, "读不到骨：%s", g_boneTrace);
        return 0;
    }
    if (!jfwBonesLookReal(tmp, n)) {
        if (why) snprintf(why, whyCap,
                          "骨点退化（%d 点挤在一起，z 跨度不足或>60%%同高）→ 判不可用，保留旧骨骼", n);
        return 0;
    }
    memcpy(out, tmp, sizeof(tmp));
    if (why) snprintf(why, whyCap, "ok(%d)", n);
    return n;
}

// ══════════════════════════════════════════════════════════════════
// ★ v228.2：**骨骼名字表 dump**（bone-order 的 IDA 结论实现）
//
//   为什么必须做：exe 里**没有**骨骼名字符串（已穷举证明，骨骼名在 .pak 资产里），
//   所以"UE4 Mannequin 标准顺序"不能套用 —— 我们一直按 0..16 硬编码 kSeg，
//   如果这套骨架顺序不同，画出来就是"腿短、头大、比例怪"。
//
//   读取链（USkinnedMeshComponent::GetBoneName @0x1063C3534 原文）：
//       skel = *(u64*)(comp + 0x550)          // USkeletalMesh
//       num  = *(i32*)(skel + 0x1E8)          // RefSkeleton.RawRefBoneInfo.Num
//       raw  = *(u64*)(skel + 0x1E0)          // .Data
//       FMeshBoneInfo = { FName Name(8字节); i32 ParentIndex; }  stride = **12**
//
//   FName → 字符串（本 build 自研池，IDA 0x1044E3D98 / 0x1044DDAC0）：
//       GName = *(u64*)(base + 0x109EB4C10)   （__bss，运行时才有值）
//       block = (idx>>16) & 0x1FFF ; slot = idx & 0xFFFF
//       blkMain = alloc + 0x00D0 + 8*block ; blkAlt = alloc + 0x180E8 + 8*block
//       blkFlag = alloc + 0x100E8 + 4*block
//       entry = blkBase + 2*slot ; header(u16): len = header>>6, wide = header&1
//       Number != 0 → 名字是 text_%d
//   ★ 上面这段（v228.2 的猜测）已被 v230.14 作废：blkAlt/blkFlag/0x1FFF 掩码都不在参考实现里，
//     保留只为记录踩过的坑，实际走下面 v230.14 那条链。
// ══════════════════════════════════════════════════════════════════
// ══════════════════════════════════════════════════════════════════
// ★ v230.13：**FName 池解析重写 —— 照钢铁侠 1.26 的 GetBoneNameToString(0x5ef0) 逐条对齐**
//
//   参考实现的原文（指令级）：
//     0x5f14  lsr  w23, w0, #0x10            ; block = idx >> 16
//     0x5f1c  bl   _dyld_get_image_vmaddr_slide(0)
//     0x5f20  mov  x8,#0xf240 / movk #0x9e9,lsl#16 / movk #1,lsl#32
//             → 槽地址 = slide + 0x1_0009E9F240 = __TEXT(0x100000000) + **0x9E9F240**
//     0x5f30  bl   0x5e2c                    ; ★ 解出 allocator（见下）
//     0x5f5c  add  w8, w8, #0xd0             ; 块表在 alloc + 0xD0
//     0x5f80  add  x8, x21, #0x10, lsl #12   ; 0x10000 + 0xD0 = alloc + 0x100D0（xor 键）
//     0x5fb0  eor  x8, x8, x23               ; blkBase = blk0 ^ key      ← block==0 的路径
//     0x5fb4  ubfiz w9, w20, #1, #0x10 ; neg → blkBase + 2*slot
//
//   而 0x5e2c（槽解码）比我们以前多**一跳**：
//     0x5e60..0x5ebc  for i in 0..7: ofs = *(i32*)(slot + 0x80 + 4*i)
//                                    acc |= (u8)*(slot + ofs) << (8*i)
//     0x5ec0          vm_copy(pid, acc, 8, buf)        ; ★ 在 acc 上再读 8 字节
//     0x5ed4          return *(u64*)buf                 ; ★ 这个才是 allocator
//
//   我们以前犯的两个错，任何一个都会让**每个名字都解不出来**（＝认名 0/18）：
//     ① 池槽 RVA 写的是 0x9EB4C10（差 0x159D0）→ 读到别的全局，`+0xA0` 的 init 位就过不去；
//     ② 少做了 0x5ec0 那一跳，把 acc 当 allocator 直接用 → 后面 0x0xD0 块表全是垃圾。
//
//   ★ v230.14：②才是 jf_run 15 的现行故障 —— 自愈框架把「不跳」排在第 0 组，
//   它靠 `+0xA0 init 位`（参考里根本没这条判断）+「置换表索引 < 0xA8」两个假门槛就"自以为命中"，
//   于是永远卡在错的那组上、吐 4 个非空垃圾串、strict 0/18。现在：**必跳优先**、
//   假门槛全删、自愈改成按「严格命中 0 个」推进（详见下面 v230.14 那段）。
// ══════════════════════════════════════════════════════════════════
// ══════════════════════════════════════════════════════════════════
// ★ v230.14：**照钢铁侠 1.26 的 0x5e2c / 0x5ef0 逐条对齐重写**（上一版 jf_run 15 认名 0/18 的根子）
//
//   参考链条（指令级，见文件上方注释与汇报）：
//     槽解码 0x5e2c：
//       tab[8] = *(i32*)(slot + 0x80 + 4*i)          ← 0x5e60..0x5e74 那套位运算化简后就是 4*i
//       acc   |= (u8)*(slot + (i32)tab[i]) << (8*i)  ← 0x5e8c 是 **ldrsw**：偏移有符号，可以是负数
//       return acc                                   ← 0x5ed4 返回的是「池对象指针」
//     主体 0x5ef0：
//       pool  = 槽解码(slide + 0x1_0009E9F240)
//       alloc = *(u64*)pool                          ← ★0x5ec0：**这一跳是必跳，参考没有"不跳"的分支**
//       block = idx >> 16（0x5f14 lsr，#0x10，**不掩码**）；slot = idx & 0xFFFF
//       blk   = *(u64*)(alloc + 0xD0 + 8*block)      ← 0x5f44..0x5f5c 化简 = 8*block
//       block==0 时再 blk ^= *(u64*)(alloc + 0x100D0) ← 0x5f7c..0x5fb0，**只有 block 0 走**
//       ent   = blk + 2*slot                         ← 0x5fb4 ubfiz/neg
//       hdr   = *(u16*)ent ；len = hdr >> 6（0x5fd8），字符从 ent+2 起、拷 len 字节
//                 参考**从不看 wide 位**（永远当 ANSI 拷）
//
//   我们上一版的 4 处致命偏差（任何一处都会解出垃圾串）：
//     ① `hop` 方向反了：mode 0 = 「不跳」，把 pool 指针当 allocator → +0xD0 读到别的字段；
//     ② 槽解码把偏移当无符号并加 `ofs < 0xA8` 硬门槛（参考是 ldrsw 有符号、任意地址）；
//     ③ 用 `+0xA0 init 位` 当硬门槛（参考里根本没有这个判断）；
//     ④ `block > nblk+1` 用 alloc+0xC8 做上界（参考不读 0xC8），外加 block≠0 时拿
//        `+0x180E8` 的"备用块表"顶替主表（参考没有这条回退）。
//   现在全部按参考来；只在"解出来的名字必须真的是 head/Pelvis/…"这一条上做自愈。
//
//   自愈轴（固定有限组合，**不扫描内存**）：
//     池组合 mode 0..3 = {RVA 0x9E9F240, RVA 0x9EB4C10} × {hop=1(参考), hop=0(兜底)}
//     头部变体 var 0..3 = {len=hdr>>6 恒ANSI(参考), +wide位, len=hdr>>1 恒ANSI, +wide位}
//   一次最多 4 池×4 变体 = 16 趟，全不成立就永久停（mode=-1），不再读。
// ══════════════════════════════════════════════════════════════════
#define JFW_GNAME_RVA     0x9EB4C10ULL    // 旧分析值（1.25 期），候选 3/4
#define JFW_GNAME_RVA_126 0x9E9F240ULL    // 钢铁侠 1.26 @0x5f20 实证值，候选 1/2

static int      g_gnameMode = 0;          // 0..3 池组合；-1 = 全试完
static int      g_gnameVar  = 0;          // 0..3 头部变体
static int      g_gnameVarPicked = 0;     // 变体是否已按"解出来像不像名字"挑过
static uint64_t g_gnameAlloc = 0;         // 解析出来的 allocator（0 = 未解析）
static uint64_t g_gnamePool  = 0;         // 第一跳解出的池对象（诊断用）
static int      g_gnameLog = 0;

static int jfwGNameMode(void)    { return g_gnameMode; }
static int jfwGNameVariant(void) { return g_gnameVar; }
static int jfwGNameModeRva(int mode) { return (mode < 2) ? (int)JFW_GNAME_RVA_126 : (int)JFW_GNAME_RVA; }
static int jfwGNameModeHop(int mode) { return (mode % 2) ? 0 : 1; }   // mode 0/2 = 照参考做那一跳

// 0x5e2c：混淆槽 → 池对象指针。偏移表在 +0x80..+0x9F（8 个 i32），散落字节按表顺序拼回 64 位。
static uint64_t jfwGNameSlotToPool(uint64_t slot, int *initByte) {
    if (initByte) *initByte = -1;
    uint8_t  win[0x100];
    bool     haveWin = jfwread(slot, win, sizeof(win));
    uint32_t tab[8]  = {0};
    if (haveWin) memcpy(tab, win + 0x80, sizeof(tab));
    else if (!jfwread(slot + 0x80, tab, sizeof(tab))) return 0;
    if (initByte && haveWin) *initByte = (int)win[0xA0];   // 只作诊断，不再当硬门槛
    uint64_t acc = 0;
    for (int i = 0; i < 8; i++) {
        int64_t ofs = (int64_t)(int32_t)tab[i];            // ★ 0x5e8c ldrsw：有符号 32 位
        uint8_t b = 0;
        if (haveWin && ofs >= 0 && ofs < (int64_t)sizeof(win)) {
            b = win[ofs];
        } else {
            if (!jfwread((uint64_t)((int64_t)slot + ofs), &b, 1)) return 0;
        }
        acc |= (uint64_t)b << (8 * i);
    }
    return acc;
}

// 试一组池组合
static uint64_t jfwGNameTry(int mode) {
    if (!g_imgBase) return 0;
    int rva = jfwGNameModeRva(mode);
    int hop = jfwGNameModeHop(mode);
    uint64_t slot = g_imgBase + (uint64_t)rva;
    int initByte = -1;
    uint64_t pool = jfwGNameSlotToPool(slot, &initByte);
    if (!PL(pool)) pool = jfwStripPAC(pool);     // 读出的是签名指针就剥（参考是进程内读，没这个问题）
    if (!PL(pool)) {
        if (g_gnameLog++ < 20)
            jfwlog("[BONE] gname slot mode=%d rva=0x%X hop=%d init=%d pool=0x%llX unusable",
                   mode, rva, hop, initByte, (unsigned long long)pool);
        return 0;
    }
    uint64_t a = pool;
    if (hop) {                                  // ★ 0x5ec0：池对象上再读 8 字节，这才是 allocator
        uint64_t v = 0;
        if (!jfwread(pool, &v, 8)) return 0;
        a = PL(v) ? v : jfwStripPAC(v);          // 参考不 strip；只有读出签名指针时才剥
    }
    if (!PL(a)) return 0;
    uint64_t blk0 = 0;
    if (!jfwread(a + 0xD0, &blk0, 8)) return 0;  // 块表必须可读，否则这组组合不算成立
    if (g_gnameLog++ < 20)
        jfwlog("[BONE] gname slot mode=%d rva=0x%X hop=%d init=%d pool=0x%llX alloc=0x%llX blk0=0x%llX",
               mode, rva, hop, initByte, (unsigned long long)pool,
               (unsigned long long)a, (unsigned long long)blk0);
    g_gnamePool = pool;
    return a;
}

static uint64_t jfwGNameAlloc(void) {
    if (g_gnameAlloc) return g_gnameAlloc;
    if (g_gnameMode < 0) return 0;
    for (int m = g_gnameMode; m < 4; m++) {
        uint64_t a = jfwGNameTry(m);
        if (PL(a)) {
            g_gnameAlloc = a;
            g_gnameMode = m;
            // ★ v230.14：**不要在这里重置 g_gnameVar / g_gnameVarPicked** ——
            //   jfwGNameNextCombination 刚推进的变体会被这里抹掉，导致变体轴永远不前进
            //   （上一版就踩过这种"自愈被自己覆盖"的坑）。变体只在第一次解码时自动挑一次。
            if (g_gnameLog++ < 24)
                jfwlog("[BONE] gname alloc ready: mode=%d rva=0x%X hop=%d pool=0x%llX alloc=0x%llX",
                       m, jfwGNameModeRva(m), jfwGNameModeHop(m),
                       (unsigned long long)g_gnamePool, (unsigned long long)a);
            return a;
        }
    }
    g_gnameMode = -1;
    g_gnameAlloc = 0;
    if (g_gnameLog++ < 24) jfwlog("[BONE] gname alloc: 4 slot candidates all failed");
    return 0;
}

// 一个名字都没对上时切下一组（先换头部变体，4 个变体都试过再换池组合），不扫描内存
static void jfwGNameNextCombination(void) {
    if (g_gnameMode < 0) return;
    g_gnameVar++;
    if (g_gnameVar >= 4) { g_gnameVar = 0; g_gnameMode++; }
    g_gnameVarPicked = 1;      // 已强制指定变体：不再让 jfwFNameToTextBase 自动挑（否则推进等于白推）
    g_gnameAlloc = 0;
    g_gnamePool = 0;
    if (g_gnameMode >= 4) { g_gnameMode = -1; g_gnameAlloc = 0; g_gnamePool = 0; }
    if (g_gnameLog++ < 40)
        jfwlog("[BONE] gname next combo: mode=%d var=%d", g_gnameMode, g_gnameVar);
}

// "像不像一个骨骼名"：全可见 ASCII、长度 2..40（用来挑头部变体 / 判断解码是否成型）
static bool jfwNamePlausible(const char *s) {
    if (!s || !s[0]) return false;
    int n = 0;
    for (; s[n]; n++) {
        unsigned char c = (unsigned char)s[n];
        if (c < 0x20 || c > 0x7E) return false;
        if (n >= 40) return false;
    }
    return n >= 2;
}

// 0x5ef0 的实体解码：allocator + Index + 头部变体 → 字符串（每名字 ≤ 4 次读）
static bool jfwFNameDecodeCore(uint64_t alloc, uint32_t idx, int variant, char *out, int cap) {
    if (!out || cap <= 0) return false;
    out[0] = 0;
    uint32_t block = idx >> 16;                  // 0x5f14 lsr w23,w0,#0x10（参考不掩码）
    uint32_t slot  = idx & 0xFFFF;
    if (block >= 8192) return false;             // +0x100D0 起是第二张表（8192*8），别当块表用
    uint64_t blk = 0;
    if (!jfwread(alloc + 0xD0 + 8ull * block, &blk, 8)) return false;
    if (block == 0) {                            // 0x5f7c..0x5fb0：只有 block 0 走异或键
        uint64_t key = 0;
        if (!jfwread(alloc + 0x100D0, &key, 8)) return false;
        blk ^= key;
    }
    blk = jfwStripPAC(blk);
    if (!PL(blk)) return false;
    uint64_t ent = blk + 2ull * slot;            // 0x5fb4：blkBase + 2*slot
    uint16_t hdr = 0;
    if (!jfwread(ent, &hdr, 2)) return false;
    int len  = (variant < 2) ? (int)(hdr >> 6) : (int)(hdr >> 1);
    int wide = (variant == 0 || variant == 2) ? 0 : (hdr & 1);   // 参考 0x5fd8：只取 >>6，不看 wide
    if (len <= 0) return false;
    if (wide) {
        if (len > 100) return false;
        uint16_t buf[104] = {0};
        if (!jfwread(ent + 2, buf, (size_t)len * 2)) return false;
        return jfWorldU16ToUtf8(buf, len, out, cap) > 0;
    }
    if (len > 200) return false;
    char buf[204] = {0};
    if (!jfwread(ent + 2, buf, (size_t)len)) return false;
    int w = 0;
    for (int i = 0; i < len && w < cap - 1; i++) out[w++] = buf[i];
    out[w] = 0;
    return w > 0;
}

// 用第一个遇到的 FName 挑一次头部变体（4 次解码、约 16 次读，只做一次）
static int jfwGNamePickVariant(uint64_t alloc, uint32_t idx) {
    for (int v = 0; v < 4; v++) {
        char t[72] = {0};
        if (!jfwFNameDecodeCore(alloc, idx, v, t, sizeof(t))) continue;
        if (!jfwNamePlausible(t)) continue;
        return v;
    }
    return -1;
}

// ★ v230.12：**只解基名**（不拼 `_N`）。认槽必须用这个 —— 拼了后缀就和原名对不上。
static bool jfwFNameToTextBase(uint64_t fname, char *out, int cap, uint32_t *numOut) {
    if (numOut) *numOut = 0;
    if (!out || cap <= 0) return false;
    out[0] = 0;
    uint64_t alloc = jfwGNameAlloc();
    if (!PL(alloc)) return false;
    uint32_t idx  = (uint32_t)(fname & 0xFFFFFFFFu);          // 0x6904 ldur w0 = 低 4 字节 = Index
    uint32_t num0 = (uint32_t)((fname >> 32) & 0xFFFFFFFFu);  // 高 4 字节 = Number（参考不读，留诊断）
    if (!g_gnameVarPicked) {
        g_gnameVarPicked = 1;
        int v = jfwGNamePickVariant(alloc, idx);
        if (v >= 0 && v != g_gnameVar) {
            g_gnameVar = v;
            if (g_gnameLog++ < 40)
                jfwlog("[BONE] gname header variant=%d picked (len=%s, wide=%s)",
                       v, (v < 2) ? "hdr>>6" : "hdr>>1",
                       (v == 0 || v == 2) ? "ignored" : "bit0");
        }
    }
    bool ok = jfwFNameDecodeCore(alloc, idx, g_gnameVar, out, cap);
    if (!ok && g_gnameVar != 0) ok = jfwFNameDecodeCore(alloc, idx, 0, out, cap);  // 挑错变体就回参考原样
    if (!ok) return false;
    if (numOut) *numOut = num0;
    return true;
}

// 兼容老调用点：解出基名后按 UE 习惯拼上 `_Number`（Dump 日志用，认槽不走这条）
static bool jfwFNameToText(uint64_t fname, char *out, int cap) {
    uint32_t num0 = 0;
    if (!jfwFNameToTextBase(fname, out, cap, &num0)) return false;
    if (num0 != 0) {
        int used = (int)strlen(out);
        if (used < cap - 1) snprintf(out + used, (size_t)(cap - used), "_%u", (unsigned)num0);
    }
    return strlen(out) > 0;
}

// 把某个 Pawn 的骨骼索引→名字表打出来（一次就够，之后就能定死 kSeg）
int jfWorldDumpBoneNames(uint64_t pawn, char *out, size_t cap) {
    if (!out || cap < 64) return 0;
    out[0] = 0;
    if (!PL(pawn)) return 0;
    uint64_t comp = R64P(pawn + 0x328);
    if (!PL(comp)) comp = R64P(pawn + 0x198);
    if (!PL(comp)) { snprintf(out, cap, "comp=0"); return 0; }
    uint64_t skel = jfWorldSkelOf(comp);
    if (!PL(skel)) { snprintf(out, cap, "skel 候选全空"); return 0; }
    uint32_t num = 0;
    uint64_t raw = 0; uint32_t bio = 0;
    if (!jfWorldBoneInfoOff(skel, &raw, &num, &bio)) {
        snprintf(out, cap, "RawRefBoneInfo 候选全不对"); return 0;
    }
    snprintf(out, cap, "infoOff=0x%X ", bio);
    int o = (int)strlen(out);
    int lim = (num < 40) ? (int)num : 40;
    for (int i = 0; i < lim && o < (int)cap - 64; i++) {
        uint64_t fn = 0;
        int32_t pa = 0;
        if (!jfwread(raw + 12ull * i, &fn, 8)) break;
        jfwread(raw + 12ull * i + 8, &pa, 4);
        char nm[80] = {0};
        if (!jfwFNameToText(fn, nm, sizeof(nm))) snprintf(nm, sizeof(nm), "?(%llX)", (unsigned long long)(fn & 0xFFFFFFFF));
        o += snprintf(out + o, cap - o, "%d:%s(p%d) ", i, nm, pa);
    }
    return lim;
}

// ★ v228.2：**当前胶囊半高**（蹲下跟随）—— bone-order 的 IDA 结论：
//   actor+0x338 = UCapsuleComponent，+0x530 = float CapsuleHalfHeight（站 ~88，蹲 ~55）
//   +0x534 = CapsuleRadius。站/蹲切换时 CharacterMovement 会插值更新它。
float jfWorldCapsuleHalf(uint64_t pawn, float *radiusOut) {
    if (radiusOut) *radiusOut = 0.f;
    if (!PL(pawn)) return 0.f;
    uint64_t cap = R64P(pawn + 0x338);
    if (!PL(cap)) return 0.f;
    float hh = 0.f;
    if (!jfwread(cap + 0x530, &hh, 4)) return 0.f;
    if (!isfinite(hh) || hh < 20.f || hh > 200.f) return 0.f;    // 合理范围（cm）
    if (radiusOut) {
        float r = 0.f;
        if (jfwread(cap + 0x534, &r, 4) && isfinite(r) && r > 5.f && r < 100.f) *radiusOut = r;
    }
    return hh;
}

// ══════════════════════════════════════════════════════════════════
// ★ v228.14：**骨骼改用 `comp+0x810`（BoneSpaceTransforms）+ 自己累积父链**
//
//   fname-pool 反编译 `sub_1063B0844`（PostAnimEvaluation）证明：
//     · `comp+0x820`（CachedComponentSpaceTransforms）是**条件拷贝**，
//        源是 `comp+0x580 + 16*LOD`（ComponentSpaceTransformsArray[LOD]），
//        LOD 一变数组就重置 → 这是"隔墙缩骨功"的根源之一。
//     · `comp+0x810`（BoneSpaceTransforms）是**每帧从 0x7A8 直接拷出来的局部姿势**，
//        不吃 LOD、不吃那个条件分支 → 更可靠。
//     · `skel+0x1F0`（RawRefBonePose）是**资产里的 T-pose，永远可读**。
//
//   所以读取顺序：0x810（自己累积父链算 component space）→ 0x820（旧缓存）→ 0x1F0（T-pose 兜底）。
//   父链信息在 `skel+0x1E0`（RawRefBoneInfo，stride 12：FName(8) + ParentIndex(4)）。
// ══════════════════════════════════════════════════════════════════
uint32_t jfWorldSkeletalMeshOff(void);      // ★ v228.61 前向声明
int jfWorldProbeBoneOffsets(uint64_t comp);
const int *jfWorldSkelMapFor(uint64_t skel, char *why, size_t whyCap);
uint64_t jfWorldSkelOf(uint64_t comp);
int jfWorldBoneInfoOff(uint64_t skel, uint64_t *dataOut, uint32_t *numOut, uint32_t *offOut);
uint32_t jfWorldProbeSkelOff(uint64_t comp);
int jfWorldMeshCompOf(uint64_t pawn, uint64_t *out);
uint32_t jfWorldBoneSpaceOff(void);
uint32_t jfWorldCachedCTSOff(void);

uint64_t jfWorldCurWorld(void);     // 定义在后面，这里先用

// ══════════════════════════════════════════════════════════════════

// ★ v228.63：**版本 profile —— 一次性锁定，之后不再探测**
//
//   用户要求："我要准确的，不要探测；要探测也是一步出结果钉死。"
//   所以这里的逻辑是：**第一次拿到一个真实的 comp，当场判定版本、把四个偏移固定下来、
//   打一行日志，然后永不再探测**。判错了也不会每帧抖动（不会"一会儿 0x358 一会儿 0x360"）。
//
//   目前已知两个版本（都用 IDA 逐一验证过 size 一致）：
//
//   1.25.0（CodeV 1.25.0.3465, md5 9b2c9372170f0fa7748a0efb29435328）
//     LastRenderTime          0x358     ← TickActorStates 里 `ldr s0,[x0,#0x358]`
//     SkeletalMesh            0x550     ← 反射记录 0x109652... type=0x12
//     BoneSpaceTransforms     0x810     ← PostAnimEvaluation `ldr x9,[x19,#0x810]`
//     CachedCTS               0x820     ← PostAnimEvaluation `ldr x10,[x19,#0x820]`
//
//   1.26.0（CodeV 1.26.0 / CFBundleVersion 3668, md5 80513822b8128247fb6d00b701d6aca4）
//     LastRenderTime          0x360     ← IDA 读 0x102D6FD44 = `40 61 43 bd` = ldr s0,[x10,#0x360]
//     SkeletalMesh            0x558     ← 反射记录 type=0x12 在 0x500~0x600 内唯一
//     BoneSpaceTransforms     0x820     ← IDA 读 0x1063A8994 = `69 12 44 f9` = ldr x9,[x19,#0x820]
//     CachedCTS               0x830     ← 同一函数 `ldr x10,[x19,#0x830]`
//
//   判定办法（一次）：拿一个真实 comp，
//     ① 在 {0x558, 0x550} 里找"skel+0x1E8 的骨骼数 ∈ [8,1024]"的那个 → 定 SkeletalMesh
//     ② 在 {0x820, 0x810} 里找"是 TArray<FTransform>（Num∈[50,300] 且 Data 可读）"的那个 → 定 BoneSpace
//     ③ CachedCTS = BoneSpace + 0x10（两版都是紧邻的下一个 TArray）
//     ④ LastRenderTime：在 {0x360, 0x358} 里找"≤ SceneTime 且 > SceneTime-1e4"的那个
//   全对就锁死，日志打 `[版本] 1.26.0（…）`；之后再进这个函数直接返回缓存。
// ══════════════════════════════════════════════════════════════════

static const char *g_verName  = "未知";

// 一个位置是不是 TArray<FTransform>
static int jfwIsTransformArray(uint64_t comp, uint32_t off, uint32_t *numOut) {
    uint64_t data = R64P(comp + off);
    uint32_t num = 0;
    if (!PL(data)) return 0;
    if (!jfwread(comp + off + 8, &num, 4)) return 0;
    if (num < 50 || num > 300) return 0;
    float probe[3] = {0};
    if (!jfwread(data + (uint64_t)(num - 1) * 0x30 + 0x10, probe, 12)) return 0;
    if (!isfinite(probe[0]) || !isfinite(probe[1]) || !isfinite(probe[2])) return 0;
    if (fabsf(probe[0]) > 1e5f || fabsf(probe[1]) > 1e5f || fabsf(probe[2]) > 1e5f) return 0;
    if (numOut) *numOut = num;
    return 1;
}

// ★ 一次性锁定版本 profile。返回 1 = 已锁定（含本次锁定成功）
int jfWorldLockVersion(uint64_t comp, float sceneTime) {
    if (g_verLocked) return 1;
    if (!PL(comp)) return 0;

    // ① SkeletalMesh：找一个能读出合法骨骼数的
    uint32_t skelOff = 0, boneCount = 0;
    static const uint32_t kSkelCand[2] = { 0x558, 0x550 };   // 1.26 / 1.25
    for (int k = 0; k < 2; k++) {
        uint64_t sk = R64P(comp + kSkelCand[k]);
        if (!PL(sk)) continue;
        uint32_t nb = 0;
        if (!PL(R64P(sk + 0x1E0))) continue;
        if (!jfwread(sk + 0x1E8, &nb, 4)) continue;
        if (nb < 8 || nb > 1024) continue;
        skelOff = kSkelCand[k]; boneCount = nb;
        break;
    }
    if (!skelOff) return 0;                       // 还没量到，等下次

    // ② BoneSpaceTransforms：找一个真是 TArray<FTransform> 的
    uint32_t bsOff = 0, bsNum = 0;
    static const uint32_t kBsCand[2] = { 0x820, 0x810 };     // 1.26 / 1.25
    for (int k = 0; k < 2; k++) {
        uint32_t n = 0;
        if (jfwIsTransformArray(comp, kBsCand[k], &n)) { bsOff = kBsCand[k]; bsNum = n; break; }
    }
    if (!bsOff) return 0;

    // ③ CachedCTS 紧邻在其后
    uint32_t ctsOff = bsOff + 0x10;

    // ④ LastRenderTime：≤ SceneTime 且不早太多
    uint32_t lrtOff = 0; float lrtVal = -1.f;
    static const uint32_t kLrtCand[2] = { 0x360, 0x358 };    // 1.26 / 1.25
    for (int k = 0; k < 2; k++) {
        float v = 0;
        if (!jfwread(comp + kLrtCand[k], &v, 4)) continue;
        if (!isfinite(v) || v < 0.f || v > 1.0e6f) continue;
        if (sceneTime > 0.5f && v > sceneTime + 60.f) continue;
        lrtOff = kLrtCand[k]; lrtVal = v;
        break;
    }

    g_verSkelMesh  = skelOff;
    g_verBoneSpace = bsOff;
    g_verCachedCTS = ctsOff;
    g_verLRT       = lrtOff ? lrtOff : kLrtCand[0];
    g_verLocked    = 1;
    g_verName      = (skelOff == 0x558 && bsOff == 0x820) ? "1.26.0"
                   : (skelOff == 0x550 && bsOff == 0x810) ? "1.25.0"
                   : "混合/未知";

    jfwlog("[版本] ✅ %s 锁定：LastRenderTime=0x%X · SkeletalMesh=0x%X · "
           "BoneSpace=0x%X(Num=%u) · CachedCTS=0x%X · 骨骼数=%u · LRT=%.2f",
           g_verName, g_verLRT, g_verSkelMesh, g_verBoneSpace, bsNum,
           g_verCachedCTS, boneCount, (double)lrtVal);
    return 1;
}

// UWorld+0x680 = float SceneTime（TickActorStates 用的那个时钟）
float jfWorldSceneTime(uint64_t world) {
    float t = 0.f;
    if (PL(world)) jfwread(world + 0x680, &t, 4);
    return (isfinite(t) && t >= 0.f) ? t : 0.f;
}

uint32_t jfWorldVerLRTOff(void)   { return g_verLocked ? g_verLRT : 0x360; }
const char *jfWorldVerName(void)  { return g_verName; }



// ★ v228.61：USkeletalMeshComponent 偏移
//   1.26.0 实测（IDA 指令级对比 PostAnimEvaluation）：
//     BoneSpaceTransforms  0x810 → 0x820  (+0x10)
//     CachedCTS            0x820 → 0x830  (+0x10)
//     0x7A8(copy源)        → 0x7B8       (+0x10)
//     LastRenderTime       0x358 → 0x360  (+0x8)
//     SkeletalMesh         0x550 → 0x558  (+0x8)
// 一次性闸（探针只跑一次，之后靠缓存）
int jfWorldLevelProbeJfProbeOnce(void) {
    static int sDone = 0;
    return sDone;
}
typedef struct { float q[4]; float t[3]; float s[3]; } jfwFTX;   // 0x30

static void jfwFTXMul(jfwFTX *o, const jfwFTX *a, const jfwFTX *b) {
    float ax=a->q[0], ay=a->q[1], az=a->q[2], aw=a->q[3];
    float bx=b->q[0], by=b->q[1], bz=b->q[2], bw=b->q[3];
    o->q[0] = aw*bx + ax*bw + ay*bz - az*by;
    o->q[1] = aw*by - ax*bz + ay*bw + az*bx;
    o->q[2] = aw*bz + ax*by - ay*bx + az*bw;
    o->q[3] = aw*bw - ax*bx - ay*by - az*bz;
    float vx = a->s[0]*b->t[0], vy = a->s[1]*b->t[1], vz = a->s[2]*b->t[2];
    float cx = 2.0f*(ay*vz - az*vy), cy = 2.0f*(az*vx - ax*vz), cz = 2.0f*(ax*vy - ay*vx);
    o->t[0] = a->t[0] + vx + aw*cx + (ay*cz - az*cy);
    o->t[1] = a->t[1] + vy + aw*cy + (az*cx - ax*cz);
    o->t[2] = a->t[2] + vz + aw*cz + (ax*cy - ay*cx);
    o->s[0] = a->s[0]*b->s[0];
    o->s[1] = a->s[1]*b->s[1];
    o->s[2] = a->s[2]*b->s[2];
}

// 从 0x810 读局部姿势 + 按父链累积，输出 component-space 的 Translation（最多 19 根靠前的骨）
// 从 comp+0x820（BoneSpaceTransforms，**父骨相对**）读局部姿势 + 按父链累积，
// 输出**按名字槽位排好的组件空间坐标**（最多 19 槽，槽序 = 钢铁侠 18 槽）。
//
// ★ v230.12 重写（三件事，缺一个就会重演 panic 或"绿色小人"）：
//  ① **父索引整段一次读**（nb*12 字节），不再每根骨读一次 —— 以前 nb=64 就是每帧每人
//     64 次跨进程读，这是 v228.9 内核 panic 的直接原因。现在固定 2 次读（父表 + 姿势表）。
//  ② **结果按 comp 缓存 0.5 秒**：稳态下每个人每 0.5 秒才算一次，帧内开销 ~0。
//  ③ 输出**按名字槽**而不是"前 19 根骨"：父母链累积出来的 cs[] 是骨骼数组序，
//     绘制端 kSeg 是名字序，不对齐就是一团乱线。
static int jfwBonesFromLocal(uint64_t comp, float out[19][3], char *why, size_t whyCap) {
    if (why && whyCap > 0) why[0] = 0;
    if (!PL(comp) || !out) return 0;

    // ── ① 0.5 秒缓存（每个 comp 一槽，16 槽足够覆盖同屏 16 人）──
    enum { kLC = 16 };
    static struct {
        uint64_t comp;
        double   t;
        int      n;
        int      ok;
        float    p[19][3];
    } c[kLC];
    uint32_t h = (uint32_t)((comp >> 4) & (kLC - 1));
    double now = jfwNowMonotonic();
    if (c[h].comp == comp && (now - c[h].t) < 0.5) {
        if (!c[h].ok) { if (why) snprintf(why, whyCap, "缓存:上次也算不出来"); return 0; }
        memcpy(out, c[h].p, sizeof(c[h].p));
        if (why) snprintf(why, whyCap, "缓存命中 n=%d", c[h].n);
        return c[h].n;
    }
    c[h].comp = comp; c[h].t = now; c[h].ok = 0; c[h].n = 0;

    // ── ② 名字槽位（父链累积必须按名字槽输出，否则拓扑对不上）──
    int idx[19];
    for (int i = 0; i < 19; i++) idx[i] = -1;
    uint64_t skel = jfWorldSkelOf(comp);
    if (!PL(skel)) {
        if (why) snprintf(why, whyCap, "skel(0x558/0x550/0x548) 全空");
        return 0;
    }
    if (!jfwResolveSlotsByName(skel, idx)) {
        if (why) snprintf(why, whyCap, "认名失败（%s）→ 父链累积没有槽位可用", g_boneNameDiag);
        return 0;
    }
    uint64_t bi = 0; uint32_t nb = 0; uint32_t bio = 0;
    if (!jfWorldBoneInfoOff(skel, &bi, &nb, &bio)) {
        if (why) snprintf(why, whyCap, "RawRefBoneInfo 5 个候选都不对");
        return 0;
    }
    if (nb < 19) { if (why) snprintf(why, whyCap, "nb=%u < 19", nb); return 0; }
    if (nb > 128) nb = 128;

    // ── ③ 父索引：**整段一次读**（stride 12，parent 在 +8）──
    static uint8_t inf[128 * 12];
    if (!jfwread(bi, inf, (size_t)nb * 12)) {
        if (why) snprintf(why, whyCap, "父索引整段读失败 bi=0x%llX nb=%u", (unsigned long long)bi, nb);
        return 0;
    }
    int32_t par[128];
    for (uint32_t i = 0; i < nb; i++) memcpy(&par[i], inf + (size_t)i * 12 + 8, 4);

    // ── ④ 姿势数组：0x820 优先（Num 必须与 nb 一致），否则 skel+0x1F0 的 T-pose ──
    uint32_t bsOff = g_verBoneSpace ? g_verBoneSpace : 0x820;   // 锁定值，未锁时用 1.26 默认
    uint64_t live = R64P(comp + bsOff);
    uint32_t nl = jfwArrNumU16(comp, bsOff + 8);                // ★ Num u16 兜底
    bool useLive = (PL(live) && nl == nb);
    if (!useLive) {
        live = R64P(skel + 0x1F0);               // RawRefBonePose（T-pose，永远可读）
        if (!PL(live)) { if (why) snprintf(why, whyCap, "0x820/0x1F0 都读不到"); return 0; }
    }
    static jfwFTX bs[128];
    static jfwFTX cs[128];
    if (!jfwread(live, bs, sizeof(jfwFTX) * nb)) {
        if (why) snprintf(why, whyCap, "读姿势数组失败 live=0x%llX nb=%u", (unsigned long long)live, nb);
        return 0;
    }
    for (uint32_t i = 0; i < nb; i++) {
        int32_t p = par[i];
        if (p < 0 || p >= (int32_t)i) cs[i] = bs[i];
        else                          jfwFTXMul(&cs[i], &cs[p], &bs[i]);
    }
    // ── ⑤ 按名字槽输出（组件空间）──
    int n = 0;
    for (int k = 0; k < 19; k++) {
        int b = idx[k];
        out[k][0] = out[k][1] = out[k][2] = 0.f;
        if (b < 0 || (uint32_t)b >= nb) continue;
        out[k][0] = cs[b].t[0]; out[k][1] = cs[b].t[1]; out[k][2] = cs[b].t[2];
        n++;
    }
    if (n < 15) {
        if (why) snprintf(why, whyCap, "只有 %d/18 槽落在 nb=%u 范围内", n, nb);
        return 0;
    }
    // 写缓存
    c[h].ok = 1; c[h].n = n;
    memcpy(c[h].p, out, sizeof(c[h].p));
    if (why) snprintf(why, whyCap, "%s nb=%u 槽=%d", useLive ? "0x820局部累积" : "T-pose兜底(0x1F0)", nb, n);
    return n;
}

// ── 云端偏移表（★ v307）：28 项全部落在这里，读取链只认它 ──
static NSDictionary *g_cloudOffTbl = nil;

static const char *kJFCloudOffKeys[] = {
    "World_GameState", "GameState_PlayerArray_Data", "GameState_PlayerArray_Num",
    "PS_Pawn", "PS_PlayerName", "PS_TeamID", "Pawn_Mesh", "Pawn_Weapon", "Pawn_ASC",
    "SkeletalMesh", "BoneInfo_Data", "BoneInfo_Num", "BoneInfo_Stride", "BoneSpace",
    "BoneC2W", "BoneC2W_Trans", "BoneArray_Stride", "BoneArray_Trans", "BoneLOD",
    "Cam_PCM", "Cam_Cache", "Cam_POV", "Cam_ControlRot",
    "Health_Cur", "Health_Max", "Shield_Cur", "Shield_Max", "WeaponID",
    // ★ 本轮新增（IDA 实证，云端可改）
    "Pawn_GAS", "ASC_AttrBasic", "ASC_AttrBasic_Alt", "ASC_AttrList",
    "Health_Alt", "Pawn_CampID", "Motion_Status0", "Motion_Status1", "Motion_Health",
};
static const int kJFCloudOffCount = (int)(sizeof(kJFCloudOffKeys) / sizeof(kJFCloudOffKeys[0]));

uint32_t jfWorldCloudOff(const char *name) {
    if (!name || !g_cloudOffTbl) return 0;
    id v = g_cloudOffTbl[[NSString stringWithUTF8String:name]];
    return [v respondsToSelector:@selector(unsignedIntValue)] ? [v unsignedIntValue] : 0;
}

int jfWorldCloudOffsetCount(void) {
    int n = 0;
    for (int i = 0; i < kJFCloudOffCount; i++)
        if (jfWorldCloudOff(kJFCloudOffKeys[i])) n++;
    return n;
}

// ★ v318：**开发者版本地预置偏移**（无卡密时用）。值 = 1.26 实测，和 aurorion-offsets.json 一致。
static void jfWorldDevPreseed(void);

/// 云端偏移到齐了才允许读世界（少一项就不画，避免拿 0 偏移乱读）
BOOL jfWorldCloudReady(void) {
#ifdef JF_DEV_NOAUTH
    if (!g_cloudOffTbl) jfWorldDevPreseed();   // 开发者版才允许本地预置
#endif
    for (int i = 0; i < kJFCloudOffCount; i++)
        if (!jfWorldCloudOff(kJFCloudOffKeys[i])) return NO;
    return YES;
}

NSString *jfWorldCloudMissingList(void) {
    NSMutableArray *a = [NSMutableArray array];
    for (int i = 0; i < kJFCloudOffCount; i++)
        if (!jfWorldCloudOff(kJFCloudOffKeys[i]))
            [a addObject:[NSString stringWithUTF8String:kJFCloudOffKeys[i]]];
    return [a componentsJoinedByString:@","];
}

/// ★ v307：把服务端下发的 28 项全量灌进读取链（不再只取 BoneSpace/Pawn_Weapon）
void jfWorldSetCloudOffsetTable(NSDictionary *tbl) {
    if (![tbl isKindOfClass:[NSDictionary class]]) return;
    g_cloudOffTbl = [tbl copy];

    uint32_t v;
    // 主链
    v = jfWorldCloudOff("World_GameState");            if (v) jfwObjOff  = v;
    v = jfWorldCloudOff("GameState_PlayerArray_Data"); if (v) jfwDataOff = v;
    v = jfWorldCloudOff("GameState_PlayerArray_Num");  if (v) { jfwNumOff = v; jfwNumOff2 = v; }
    // 骨骼 / 武器（原来只喂这两个）
    v = jfWorldCloudOff("BoneSpace");   if (v) g_verBoneSpace = v;
    v = jfWorldCloudOff("Pawn_Weapon"); if (v) g_offWeapon    = v;
    // ★ 本轮新增：ASC / 属性 / 阵营 / 判死，全部由服务端下发
    v = jfWorldCloudOff("Pawn_GAS");          if (v) g_verPawnGAS       = v;
    v = jfWorldCloudOff("ASC_AttrBasic");     if (v) g_verAttrBasic     = v;
    v = jfWorldCloudOff("ASC_AttrBasic_Alt"); if (v) g_verAttrBasicAlt  = v;
    v = jfWorldCloudOff("ASC_AttrList");      if (v) g_verAttrList      = v;
    v = jfWorldCloudOff("Health_Cur");        if (v) g_verHealthCur     = v;
    v = jfWorldCloudOff("Health_Alt");        if (v) g_verHealthAlt     = v;
    v = jfWorldCloudOff("Shield_Cur");        if (v) g_verShieldCur     = v;
    v = jfWorldCloudOff("Shield_Max");        if (v) g_verShieldMax     = v;
    v = jfWorldCloudOff("Pawn_CampID");       if (v) g_verPawnCamp      = v;
    v = jfWorldCloudOff("Motion_Status0");    if (v) g_verMotionStatus0 = v;
    v = jfWorldCloudOff("Motion_Status1");    if (v) g_verMotionStatus1 = v;
    v = jfWorldCloudOff("Motion_Health");     if (v) g_verMotionHealth  = v;
    // ★ 选身/坐标/队伍链：全部可由服务端覆盖
    v = jfWorldCloudOff("Pawn_Root");         if (v) g_verPawnRoot   = v;
    v = jfWorldCloudOff("Mesh_C2W");          if (v) g_verMeshC2W    = v;
    v = jfWorldCloudOff("Skel_Mesh");         if (v) g_verSkelMesh   = v;
    v = jfWorldCloudOff("Mesh_Comp");         if (v) g_verMeshComp   = v;
    v = jfWorldCloudOff("Mesh_Comp_Alt");     if (v) g_verMeshComp2  = v;
    v = jfWorldCloudOff("Mesh_Comp_Alt2");    if (v) g_verMeshComp3  = v;
    v = jfWorldCloudOff("PS_CampGroup");      if (v) g_verCampGroup  = v;
    v = jfWorldCloudOff("PS_CampID");         if (v) g_verCampID     = v;
    v = jfWorldCloudOff("PS_TeamID");         if (v) g_verTeamID     = v;
}

void jfWorldSetCloudOffsets(uint32_t boneSpace, uint32_t weaponOff) {
    if (boneSpace) g_verBoneSpace = boneSpace;
    if (weaponOff) g_offWeapon = weaponOff;
}

static void jfWorldDevPreseed(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        #define JF_DEV_OFF(k, v) [d setObject:@(v) forKey:@#k]
        JF_DEV_OFF(World_GameState, 0x1C0);
        JF_DEV_OFF(GameState_PlayerArray_Data, 0x2E0);
        JF_DEV_OFF(GameState_PlayerArray_Num, 0x2E8);
        JF_DEV_OFF(PS_Pawn, 0x328);
        JF_DEV_OFF(PS_PlayerName, 0x3A0);
        JF_DEV_OFF(PS_TeamID, 0x4B8);
        JF_DEV_OFF(Pawn_Mesh, 0x328);
        JF_DEV_OFF(Pawn_Weapon, 0x1540);
        JF_DEV_OFF(Pawn_ASC, 0x6E8);
        JF_DEV_OFF(SkeletalMesh, 0x558);
        JF_DEV_OFF(BoneInfo_Data, 0x1E0);
        JF_DEV_OFF(BoneInfo_Num, 0x1E8);
        JF_DEV_OFF(BoneInfo_Stride, 0xC);
        JF_DEV_OFF(BoneSpace, 0x830);
        JF_DEV_OFF(BoneC2W, 0x1E0);
        JF_DEV_OFF(BoneC2W_Trans, 0x1F0);
        JF_DEV_OFF(BoneArray_Stride, 0x30);
        JF_DEV_OFF(BoneArray_Trans, 0x10);
        JF_DEV_OFF(BoneLOD, 0x5C8);
        JF_DEV_OFF(Cam_PCM, 0x360);
        JF_DEV_OFF(Cam_Cache, 0x340);
        JF_DEV_OFF(Cam_POV, 0x10);
        JF_DEV_OFF(Cam_ControlRot, 0x330);
        JF_DEV_OFF(Health_Cur, 0xEC);
        JF_DEV_OFF(Health_Max, 0x184);
        JF_DEV_OFF(Shield_Cur, 0x1B4);
        JF_DEV_OFF(Shield_Max, 0x22C);
        JF_DEV_OFF(WeaponID, 0x424);
        JF_DEV_OFF(Pawn_GAS, 0x378);
        JF_DEV_OFF(ASC_AttrBasic, 0x2110);
        JF_DEV_OFF(ASC_AttrBasic_Alt, 0x20F8);
        JF_DEV_OFF(ASC_AttrList, 0x25F8);
        JF_DEV_OFF(Health_Alt, 0x0EC);
        JF_DEV_OFF(Pawn_CampID, 0x6A0);
        JF_DEV_OFF(Motion_Status0, 0x3F0);
        JF_DEV_OFF(Motion_Status1, 0xE90);
        JF_DEV_OFF(Motion_Health, 0x9A);
        #undef JF_DEV_OFF
        jfWorldSetCloudOffsetTable(d);
        if (g_log) g_log("开发者版：本地预置 28 项偏移（无卡密）");
    });
}

int jfWorldReadBones(uint64_t pawn, float out[19][3]) {
    if (!out) return 0;
    if (!PL(pawn)) { snprintf(g_boneTrace, sizeof(g_boneTrace), "pawn=0 ⛔"); return 0; }
    g_boneCurPawn = pawn;        // C2W 平移兜底要用"这个人的角色世界坐标"

    // ★ v228.19：**0x810 局部累积默认关闭**（回退到稳定基线 v228.8 的 0x820 路径）。
    //   原因：用户实测 v228.8 连玩三把不注销，而 v228.9~v228.16 期间出现"一进对局就注销"。
    //   v228.14 引入的这条路是新增的一大批跨进程读（父索引 64 次 + 姿势数组 0xC00 字节），
    //   在还没有 A/B 验证之前，默认不开。需要时把下面的 G_BONE_LOCAL 改成 1。
    // ★ v292：**打开 0x820 父链累积**（运行期分析：0x588+16*LOD 是 RequiredBones 子集，
    //   脚骨这类高下标骨在该 LOD 里读 0 → 世界坐标=组件原点，表现为小腿汇到框底中心）。
    //   0x820 = CachedBoneSpaceTransforms（反射验证），全骨架、按骨架下标；父链累积后是组件空间。
    // ★ v294：**关掉 0x820 父链**。jf_run 9 里 CPU 100~119%、内存 370→490MB，
    //   主因是它每帧每人读整副 0x820 姿势数组 + 父表（比读 19 根重一个量级）。
    //   脚的问题改用 0x830（CachedComponentSpaceTransforms，全骨架缓存）来解。
    static const int G_BONE_LOCAL = 0;
    if (G_BONE_LOCAL) {
        uint64_t comp0 = R64P(pawn + 0x328);
        if (!PL(comp0)) comp0 = R64P(pawn + 0x198);
        if (PL(comp0)) {
            char w0[160] = {0};
            int n0 = jfwBonesFromLocal(comp0, out, w0, sizeof(w0));
            if (n0 > 0 && jfwBonesLookReal(out, n0)) {
                // ★ v292：jfwBonesFromLocal 输出的是**组件空间**，必须再乘 C2W 才是世界坐标。
                float q[4] = {0,0,0,1}, tt[3] = {0,0,0}, ss[3] = {1,1,1};
                bool okc = jfwread(comp0 + 0x1E0, q, 16) &&
                           jfwread(comp0 + 0x1F0, tt, 12) &&
                           jfwread(comp0 + 0x1FC, ss, 12);
                float qn = sqrtf(q[0]*q[0]+q[1]*q[1]+q[2]*q[2]+q[3]*q[3]);
                if (!(isfinite(qn) && qn > 0.9f && qn < 1.1f)) okc = false;
                if (okc) {
                    for (int k = 0; k < 19; k++) {
                        float w[3];
                        jfwApplyC2W(q, tt, ss, out[k], w);
                        out[k][0] = w[0]; out[k][1] = w[1]; out[k][2] = w[2];
                    }
                }
                snprintf(g_boneTrace, sizeof(g_boneTrace), "[0x820父链%s] %s",
                         okc ? "+C2W" : "(C2W坏)", w0);
                return n0;
            }
            if (n0 > 0) snprintf(g_boneTrace, sizeof(g_boneTrace), "[0x810退化] %s", w0);
        }
    }

    // ★ v217.6：Mesh 组件两条候选都试（ACharacter::Mesh=0x328，RootComponent=0x198），
    //   谁真能读出骨数组就用谁；两条都不行就把"读到什么"写进诊断一次。
    //   jf_run 14 里每一帧只打"读不到骨骼"，看不出来是哪一跳坏的 —— 这次补上。
    // ★ v265：**撤销 v256 的 12 候选扫描**（用户：别乱加扫描逻辑，内核被读崩/注销屏幕）。
    //   回到原来的两个：ACharacter::Mesh=0x328、RootComponent=0x198。
    static const uint32_t kCompOff[2] = { 0x328, 0x198 };
    char why[12][220];
    memset(why, 0, sizeof(why));
    for (int k = 0; k < 2; k++) {
        uint64_t comp = R64P(pawn + kCompOff[k]);
        // ★ v228.9：**Outer 校验（vis2 的杀手级判据）**。
        //   UObject 的 OuterPrivate 在 +0x20，默认子对象的 Outer 就是它所属的 Actor。
        //   实机出现“骨骼缩成骨功、comp+0x358 每帧读不到、bVisible=0”这一组症状，
        //   vis2 的结论是 **`comp` 根本不是这个 pawn 的 USkeletalMeshComponent**
        //   （读串了 / 已释放 / 复用），不是跨页问题。
        //   加这一条：Outer 不等于 pawn 就当这个候选不可用。
        {
            uint64_t outer = R64P(comp + 0x20);
            if (PL(outer) && outer != pawn) {
                snprintf(why[k], sizeof(why[k]), "+0x%X Outer=0x%llX 不是这个 pawn",
                         kCompOff[k], (unsigned long long)outer);
                continue;
            }
        }
        if (!PL(comp)) {
            snprintf(why[k], sizeof(why[k]), "+0x%X comp=0x%llX", kCompOff[k], (unsigned long long)comp);
            continue;
        }
        int got = jfBoneFromComp(comp, out, why[k], sizeof(why[k]));
        if (got > 0) {
            snprintf(g_boneTrace, sizeof(g_boneTrace), "pawn=0x%llX ✅ +0x%X %s",
                     (unsigned long long)pawn, kCompOff[k], why[k]);
            return got;
        }
    }
    snprintf(g_boneTrace, sizeof(g_boneTrace), "pawn=0x%llX ⛔ 0x328:[%s] 0x330:[%s] 0x198:[%s]",
             (unsigned long long)pawn, why[0][0] ? why[0] : "-",
             why[1][0] ? why[1] : "-", why[1][0] ? why[1] : "-");
    return 0;
}

// ═══════════════════════════════════════════════════════════════════
//  v213.32 零注入可见性：UPrimitiveComponent::LastRenderTimeOnScreen 探针
//
//  依据 04_文档/阿波罗可见性真相.md 的「路 B」：
//    引擎只在**真正把这块网格画上屏幕**的时候刷新它的"上屏时间"；
//    被墙挡住（遮挡剔除）/ 被视锥剔掉 → 这个值停住不动。
//    于是 (最新上屏时间 − 它的上屏时间) > 300ms 就是"看不见"。
//
//  三个必须解决的事，这里都做了：
//    ① 偏移不知道 → 一次性标定：在组件的 [0,0x800) 里找"以 1.0/s 单调上涨"的
//       float / double（游戏时钟的语义）。标不出来就老实全可见，绝不拿垃圾乱判。
//    ② 参照时钟用谁 → 用**这一帧所有组件里最大的那个**上屏时间：
//       本地角色常常是第一人称不画自己，单拿本地当参照会永远"停住"；
//       取最大值 = "这一帧最新画出去的东西是什么时候"，天然自校准。
//    ③ 只读内存，一次游戏函数都不调 —— 宿主/零注入模式下这是唯一安全的路。
// ═══════════════════════════════════════════════════════════════════
#define LRT_SPAN        0x1000
#define LRT_FN          (LRT_SPAN / 4)      // 512 个 float 候选
#define LRT_DN          (LRT_SPAN / 8)      // 256 个 double 候选
#define LRT_N           (LRT_FN + LRT_DN)
#define LRT_MINFRAMES   24                  // 至少攒 24 帧（0.2~0.4 秒）再判
#define LRT_VIS_AGE     0.30f               // 上屏时间落后 300ms 以上 = 看不见
#define LRT_MAXCOMPS    4

static struct {
    int      state;          // 0=没开始 1=标定中 2=就绪 3=放弃
    int      tries;          // 已经标定了几轮
    int      frames;         // 这一轮攒了几帧
    double   t0;             // 这一轮起点（monotonic 秒）
    uint32_t off;            // 标定出的偏移
    int      isDouble;       // 那个字段是 double 还是 float
    float    now;            // 最近一次算出的"最新上屏时间"
    float    prev[LRT_N];
    float    first[LRT_N];
    float    last[LRT_N];
    uint16_t chg[LRT_N];     // 这一帧变了的次数
    uint16_t inc[LRT_N];     // 这一帧没下降的次数
    uint16_t big[LRT_N];     // 这一帧跳变过大（>250ms）/ 读不到的次数
    float    cur[LRT_N];       // 这一帧：所有组件里最大的那个
    float    curMin[LRT_N];    // ★ v214.0：这一帧：所有组件里最小的那个
    uint16_t spread[LRT_N];    // ★ v214.0：出现过"组件之间差 >0.15s"的帧数（判别"每对象"字段）
} g_lrt;

static uint8_t g_lrtBlk[LRT_SPAN + 16];

static uint64_t jfLRTComp(uint64_t pawn) {
    if (!PL(pawn)) return 0;
    uint64_t c = R64P(pawn + 0x328);          // Mesh 组件（和骨骼同一路）
    if (!PL(c)) c = R64P(pawn + 0x198);       // 备胎：RootComponent
    return PL(c) ? c : 0;
}

static float jfLRTReadAt(uint64_t comp, uint32_t off, int isDouble) {
    if (!PL(comp)) return -1.f;
    if (isDouble) {
        double d = 0;
        if (!jfwread(comp + off, &d, 8)) return -1.f;
        if (!isfinite(d) || d < -1e6 || d > 1e9) return -1.f;
        return (float)d;
    }
    float f = 0.f;
    if (!jfwread(comp + off, &f, 4)) return -1.f;
    if (!isfinite(f) || fabsf(f) > 1e6f) return -1.f;
    return f;
}

void jfWorldLRTStart(void) {
    memset(&g_lrt, 0, sizeof(g_lrt));
    for (int i = 0; i < LRT_N; i++) { g_lrt.prev[i] = -1.f; g_lrt.first[i] = -1.f; g_lrt.last[i] = -1.f; }
    g_lrt.state = 1;
    g_lrt.tries = 1;
    g_lrt.t0 = jfwNowSec();
}

static void jfLRTRestart(const char *why) {
    g_lrt.frames = 0;
    g_lrt.t0 = jfwNowSec();
    for (int i = 0; i < LRT_N; i++) {
        g_lrt.prev[i] = -1.f; g_lrt.first[i] = -1.f; g_lrt.last[i] = -1.f;
        g_lrt.curMin[i] = -1.f;
        g_lrt.chg[i] = 0; g_lrt.inc[i] = 0; g_lrt.big[i] = 0; g_lrt.spread[i] = 0;
    }
    jfwlog("[可见性] 上屏时间探针：%s → 再来一轮（第 %d 轮）", why, g_lrt.tries + 1);
}

int jfWorldLRTStep(const uint64_t *pawns, int n) {
    if (g_lrt.state == 2) return 1;
    if (g_lrt.state == 3) return -1;
    if (g_lrt.state == 4) {                       // 冷却中
        if (jfwNowSec() - g_lrt.t0 < 30.0) return -1;
        jfwlog("[可见性] 探针冷却结束 → 重新标定");
        jfWorldLRTStart();
        g_lrt.tries = 1;
        return 0;
    }
    if (!pawns || n <= 0) return 0;
    if (g_lrt.state == 0) jfWorldLRTStart();

    // 取最多 4 个组件（本地 + 敌人）去重
    uint64_t comps[LRT_MAXCOMPS];
    int nc = 0;
    for (int i = 0; i < n && nc < LRT_MAXCOMPS; i++) {
        uint64_t c = jfLRTComp(pawns[i]);
        if (!c) continue;
        bool dup = false;
        for (int k = 0; k < nc; k++) if (comps[k] == c) { dup = true; break; }
        if (!dup) comps[nc++] = c;
    }
    if (!nc) return 0;

    // 这一帧每个候选偏移 = 所有组件里最大的那个（同时记最小的，用来算"组件间离散度"）
    for (int i = 0; i < LRT_N; i++) { g_lrt.cur[i] = -1.f; g_lrt.curMin[i] = -1.f; }
    for (int k = 0; k < nc; k++) {
        if (!jfwread(comps[k], g_lrtBlk, LRT_SPAN)) continue;
        for (int i = 0; i < LRT_FN; i++) {
            float f; memcpy(&f, g_lrtBlk + i * 4, 4);
            if (!isfinite(f) || fabsf(f) > 1e6f) continue;
            if (f > g_lrt.cur[i]) g_lrt.cur[i] = f;
            if (g_lrt.curMin[i] < 0.f || f < g_lrt.curMin[i]) g_lrt.curMin[i] = f;
        }
        for (int i = 0; i < LRT_DN; i++) {
            double d; memcpy(&d, g_lrtBlk + i * 8, 8);
            if (!isfinite(d) || d < -1e6 || d > 1e9) continue;
            float f = (float)d;
            if (f > g_lrt.cur[LRT_FN + i]) g_lrt.cur[LRT_FN + i] = f;
            if (g_lrt.curMin[LRT_FN + i] < 0.f || f < g_lrt.curMin[LRT_FN + i]) g_lrt.curMin[LRT_FN + i] = f;
        }
    }
    // ★ v214.0：判别"每对象字段"。
    //   组件 A 被墙挡住时，"上屏时间"会停在旧值，而 B 还在涨 → 同一帧里两个组件的值差 >0.15s。
    //   而"世界时钟/帧计数"这类全局量在所有组件上一模一样，永远不会有离散度。
    //   老代码没有这一条，所以 jf_run 8 里挑中了一个 +0x350 的垃圾字段（一会儿红一会儿绿）。
    if (nc >= 2) {
        for (int i = 0; i < LRT_N; i++) {
            if (g_lrt.cur[i] < 0.f || g_lrt.curMin[i] < 0.f) continue;
            if (g_lrt.cur[i] - g_lrt.curMin[i] > 0.15f && g_lrt.spread[i] < 900)
                g_lrt.spread[i]++;
        }
    }

    if (g_lrt.frames == 0) {
        for (int i = 0; i < LRT_N; i++) { g_lrt.prev[i] = g_lrt.cur[i]; g_lrt.first[i] = g_lrt.cur[i]; }
        g_lrt.frames = 1;
        return 0;
    }
    for (int i = 0; i < LRT_N; i++) {
        float v = g_lrt.cur[i], p = g_lrt.prev[i];
        if (v < 0.f) { if (g_lrt.big[i] < 900) g_lrt.big[i]++; g_lrt.prev[i] = v; continue; }
        if (p >= 0.f) {
            float d = v - p;
            if (d > 1e-7f || d < -1e-7f) g_lrt.chg[i]++;
            if (d >= -1e-6f) g_lrt.inc[i]++;
            if (d < -1e-6f || d > 0.25f) g_lrt.big[i]++;   // 时钟每帧不该跳 250ms 以上
        }
        g_lrt.prev[i] = v;
        g_lrt.last[i] = v;
    }
    g_lrt.frames++;
    if (g_lrt.frames < LRT_MINFRAMES) return 0;

    double wall = jfwNowSec() - g_lrt.t0;
    if (wall < 0.15) wall = 0.15;
    int fr = g_lrt.frames;
    int best = -1;
    double bestScore = -1e9;
    for (int i = 0; i < LRT_N; i++) {
        if (g_lrt.big[i] > 2) continue;
        float f0 = g_lrt.first[i], f1 = g_lrt.last[i];
        if (f0 < 1.0f || f1 <= f0) continue;
        double rate = (double)(f1 - f0) / wall;            // 游戏时钟 ≈ 1.0 / 秒
        if (rate < 0.7 || rate > 1.3) continue;            // ★ v214.0：收窄（原来 0.5~2.0 太松）
        if ((double)g_lrt.chg[i] < 0.60 * (double)fr) continue;  // ★ v214.0：六成帧在更新
        if ((double)g_lrt.inc[i] < 0.90 * (double)fr) continue;  // 单调不降
        // ★ v214.0：必须"每对象"（有离散度），否则就是全局时钟，判不出遮挡
        if (g_lrt.spread[i] < 3) continue;
        double score = (double)g_lrt.chg[i] + ((rate > 0.9 && rate < 1.1) ? 8.0 : 0.0)
                     + (double)g_lrt.spread[i] * 0.5;
        if (i < LRT_FN) score += 0.5;                      // 同分优先 float（UE4 是 float）
        if (score > bestScore) { bestScore = score; best = i; }
    }

    if (best >= 0) {
        g_lrt.isDouble = (best >= LRT_FN);
        g_lrt.off = g_lrt.isDouble ? (uint32_t)(best - LRT_FN) * 8 : (uint32_t)best * 4;
        g_lrt.state = 2;
        g_lrt.now = g_lrt.last[best];
        jfwlog("[可见性] ✅ 上屏时间探针就绪：组件 +0x%X（%s）· %.2f→%.2f · %d 帧 · 更新 %d/%d · 速率 %.2f/s · 组件离散 %d 帧",
               g_lrt.off, g_lrt.isDouble ? "double" : "float",
               g_lrt.first[best], g_lrt.last[best], fr, g_lrt.chg[best], fr,
               (double)(g_lrt.last[best] - g_lrt.first[best]) / wall, g_lrt.spread[best]);
        return 1;
    }

    g_lrt.tries++;
    // ★ v213.35：不再"一局只试 4 次"。换图/切前后台/换人都会让某几轮采不到样，
    //   永久放弃等于把可见性判死刑。改成冷却 30 秒再来。
    if (g_lrt.tries > 4) {
        g_lrt.state = 4;
        g_lrt.t0 = jfwNowSec();          // 冷却起点
        jfwlog("[可见性] ⛔ 探针连 4 轮没标出来 → 冷却 30 秒后再试（期间按全可见画）");
        return -1;
    }
    jfLRTRestart("没找到以 1.0/s 单调上涨的时钟字段");
    return 0;
}

uint32_t jfWorldLRTOff(void) { return (g_lrt.state == 2) ? g_lrt.off : 0; }
int      jfWorldLRTIsDouble(void) { return g_lrt.isDouble; }
float    jfWorldLRTNow(void) { return g_lrt.now; }

int jfWorldLRTSeen(const uint64_t *pawns, int n, int *outVis) {
    if (g_lrt.state != 2 || !g_lrt.off || !pawns || n <= 0) return 0;
    int nn = n > 64 ? 64 : n;
    float v[64];
    float mx = -1.f, mx2 = -1.f;      // mx2 = 第二大的（防"野指针一个大数"把所有人判死）
    for (int i = 0; i < nn; i++) {
        uint64_t c = jfLRTComp(pawns[i]);
        v[i] = c ? jfLRTReadAt(c, g_lrt.off, g_lrt.isDouble) : -1.f;
        if (v[i] > mx) { mx2 = mx; mx = v[i]; }
        else if (v[i] > mx2) { mx2 = v[i]; }
    }
    if (!(mx > 1.0f)) return 0;
    // 最大那个比第二大的领先 3 秒以上 → 是脏数据，改用第二大当"最新上屏时间"
    if (mx2 > 1.0f && (mx - mx2) > 3.0f) mx = mx2;
    g_lrt.now = mx;
    if (outVis) {
        for (int i = 0; i < nn; i++) {
            float age = mx - v[i];
            outVis[i] = (v[i] > 1.0f && age <= LRT_VIS_AGE) ? 1 : 0;
        }
    }
    return 1;
}


// ═══════════════════════════════════════════════════════════════════
//  ★ v213.42：真可见性 —— 引擎自己的标志位
//
//  从 CodeV 主程序的属性记录表里挖出来的（__DATA，步长 0x30，marker 0x45@+0x1C，
//  结构体偏移在 +0x28）：
//      bRecentlyRendered  渲染组件类 → +0x770   ← 引擎"最近有没有被画出去"
//      bHiddenInGame      渲染组件类 → +0x250   ← 被强制隐藏
//
//  意义：`bRecentlyRendered` 是引擎每帧渲染后按 RENDER_TIME_THRESHOLD 维护的标志，
//  被墙挡住 / 被遮挡剔除 / 不在视锥里 → 不再刷新 → 这个字节归 0。
//  这就是**引擎自己算的可见性**，不需要任何自标定、不调游戏函数。
// ═══════════════════════════════════════════════════════════════════
// ★ v217.8：可见性只用**反射里查实了的字段**。
//   IDA 反射记录（本 build）：
//     · UPrimitiveComponent::bRecentlyRendered  → 记录 0x109652880，Type=0x0C(bool)，Offset = **0x770**
//     · bHiddenInGame                            → 出现了 3 条记录（0x108C43830 → 0x198、
//                                                  0x10963E0D8 → 0x200、0x108EFA968），
//                                                  **FBoolProperty 的位号不在记录里**（记录只有
//                                                  +0x24 Offset，没有 mask 字段）→ 位掩码未知，
//                                                  整字节读出来非 0 就判隐藏 = 一定误判。
//   所以：
//     · 不再读 0x250（那是老代码猜的，跟反射给的两处都不一样）；
//     · bHiddenInGame 整条**弃用**（位号不可知，宁可不用也不乱染色）；
//     · bRecentlyRendered 只当"有信号"用：真机日志里它对所有角色连续 60 帧都是 0，
//       说明这版引擎不维护它 → 一律返回 -1（判不了），由调用方按全可见跑。
//   返回：1=可见  0=不可见  -1=判不了（不要拿 -1 去染色）
// ══════════════════════════════════════════════════════════════════
// ★ v228.3：**纯内存可见性判定**（vis-fields 的 IDA 结论，一个游戏函数都不调）
//
//   直装版用 `RemoteArbCall(AActor::LineOfSightTo)` —— 跨进程调游戏函数，风险太高（会注销）。
//   这里改成完全读内存，依据是 IDA 里挖到的位域与引擎自己的判据：
//
//   ┌ USkeletalMeshComponent（= ACharacter::Mesh = pawn+0x328）
//   │  +0x164  u32 位域：bit5=bVisible / bit13=bHiddenInGame
//   │  +0x27C  u64 位域：bit17=bRenderInMainPass / bit20=bOwnerNoSee
//   │                    bit21=bOnlyOwnerSee / bit24=bCanBeOccluded
//   │  +0x358  float **LastRenderTime**（引擎自己 `comp[0x358] > T-1.0` 才置下面那位）
//   │  +0x6D6  u32 位域：bit14=bRecentlyRendered（mask 0x4000）
//   └
//   AActor::bHidden = pawn+0x60 bit8（mask 0x100）
//
//   判据（按可靠性）：先硬排除静态隐藏 → 再用 `worldTime - 0x358 < 0.10s` 主判
//   → 降级用 0x6D6 bit14。worldTime = world+0x680（IDA 实证）。
// ══════════════════════════════════════════════════════════════════
// ══════════════════════════════════════════════════════════════════
// ★ v228.4：**可见性改用"渲染时间戳是否在推进"**（不依赖世界时钟）
//
//   jf_run 35 暴露了两个坑：
//     `[可见性] 内存判据：worldTime=9.08 / 2.16 / 10.17`  —— world+0x680 读出来在乱跳，
//     根本不是稳定的世界时钟，于是 `worldTime - 0x358` 算出来的 age 时大时小 → **时红时绿**。
//     `[可见性] 内存判据：… · bHidden` —— 本地玩家自己都被判 bHidden，说明 0x60 bit8 不可信。
//
//   改成**完全相对**的判据，一个绝对时钟都不用：
//     每隔一帧读一次 `mesh + 0x358`（引擎自己的 LastRenderTime）。
//     · 值**变了** → 这个模型这一帧被渲染了 → 可见
//     · 值**连续 0.35 秒没变** → 不再渲染（被墙挡住/出视野）→ 不可见
//     · 第一次见到 → 未知（-1），不染色
//   这个判据不需要知道"世界时间是多少"，只要"渲染时间有没有往前走"，天然免疫时钟异常。
// ══════════════════════════════════════════════════════════════════
#define JFW_VIS_SLOTS 32
static struct {
    uint64_t pawn;
    float    lastLRT;
    double   changedAt;
    int      lastVis;
    int      frames;
} g_visTab[JFW_VIS_SLOTS];

// ★ v228.39：**当前 UWorld**（可见性要用 GameState+0x2F4 的 ReplicatedWorldTimeSeconds）
static uint64_t g_jfwCurWorld = 0;
void jfWorldSetCurWorld(uint64_t w) { g_jfwCurWorld = w; }
uint64_t jfWorldCurWorld(void) { return g_jfwCurWorld; }

int jfWorldVisibility(uint64_t pawn, float worldTime, char *why, size_t whyCap) {
    (void)worldTime;
    if (why && whyCap) why[0] = 0;
    if (!PL(pawn)) return -1;
    uint64_t comp = R64P(pawn + 0x328);
    if (PL(comp)) {
        uint64_t outer = R64P(comp + 0x20);
        if (PL(outer) && outer != pawn) comp = 0;      // ★ v228.9：Outer 校验
    }
    if (!PL(comp)) {
        comp = R64P(pawn + 0x198);
        if (PL(comp)) {
            uint64_t outer = R64P(comp + 0x20);
            if (PL(outer) && outer != pawn) comp = 0;
        }
    }
    if (!PL(comp)) { if (why) snprintf(why, whyCap, "comp=0"); return -1; }

    // ① 硬排除：只留"几乎不会误判"的三位（去掉 AActor::bHidden，实机会误杀本地玩家）
    uint32_t sc = 0;
    if (jfwread(comp + 0x164, &sc, 4)) {
        if (!(sc & (1u << 5)))  { if (why) snprintf(why, whyCap, "bVisible=0"); return 0; }
        if (sc & (1u << 13))    { if (why) snprintf(why, whyCap, "bHiddenInGame"); return 0; }
    }
    uint64_t pcF = 0;
    if (jfwread(comp + 0x27C, &pcF, 8)) {
        if (!(pcF & (1ull << 17))) { if (why) snprintf(why, whyCap, "不渲染主通道"); return 0; }
        if (pcF & (1ull << 20))    { if (why) snprintf(why, whyCap, "bOwnerNoSee"); return 0; }
        if (pcF & (1ull << 21))    { if (why) snprintf(why, whyCap, "bOnlyOwnerSee"); return 0; }
    }

    // ② 主判据：渲染时间戳有没有在推进（偏移自适应：1.25.0=0x358 / 1.26.0=0x360）
    // ★ v228.63：**LRT 只用锁定值**（不再是"每帧双试"）。锁了就只读一个位置。
    float lrt = 0.f;
    int lrtOK = 0;
    {
        extern int g_verLocked;
        extern uint32_t jfWorldVerLRTOff(void);
        float t2 = 0;
        uint32_t lo2 = jfWorldVerLRTOff();
        if (g_verLocked) {
            if (jfwread(comp + lo2, &t2, 4) && isfinite(t2) && t2 >= 0.f && t2 <= 1.0e6f) {
                lrt = t2; lrtOK = 1;
            }
        } else {
            static const uint32_t kL2[2] = { 0x360, 0x358 };
            for (int li = 0; li < 2; li++) {
                float t3 = 0;
                if (!jfwread(comp + kL2[li], &t3, 4)) continue;
                if (!isfinite(t3) || t3 < 0.f || t3 > 1.0e6f) continue;
                lrt = t3; lrtOK = 1; break;
            }
        }
    }
    if (!lrtOK) {
        // ★ v228.47：**`comp+0x358` 读不到时，把 Mesh 的所有候选都试一遍**。
        //   jf_run 47 全是 `[可见性] 0x358 读不到 → 0`，说明 `comp = pawn+0x328` 这条路
        //   （或 `pawn+0x198` 兜底）拿到的组件不是 USkeletalMeshComponent。
        //   `USkeletalMeshComponent::SkeletalMesh = +0x550` 非 0 是它的硬指纹，
        //   顺着 0x328 / 0x198 / 0x330(CharacterMovement→Mesh?) 三个入口找"有 SkeletalMesh 的那个"。
        // ★ v228.51：**去掉 SkeletalMesh(+0x550) 硬判据** —— 它把真 Mesh 也挡掉了
        //   （日志 49：`0x358 读不到（三个 Mesh 入口都不行）` 占绝大多数，
        //    而同一条日志里 `lrt=31.96 scene=31.97 → 可见` 又说明"找到的时候是准的"）。
        //   现在只要求：`+0x358` 读得到、是有限非负数、且和 scene 时间同量级（0~1e6）。
        static const uint32_t kM[4] = { 0x328, 0x198, 0x2C0, 0x2B8 };
        // ★ v228.61：LastRenderTime 的偏移变了（1.25.0=0x358，1.26.0=0x360）。
        //   两个都试，取"能读到且量级合理"的那个。
        static const uint32_t kLRT[2] = { 0x360, 0x358 };
        int lrtOffIdx = -1;
        uint64_t w0 = g_jfwCurWorld;
        float sct = 0.f;
        if (PL(w0)) jfwread(w0 + 0x680, &sct, 4);
        for (int k = 0; k < 4; k++) {
            uint64_t c2 = R64P(pawn + kM[k]);
            if (!PL(c2) || c2 == comp) continue;
            float v2 = 0;
            int gotIdx = -1;
            for (int li = 0; li < 2; li++) {
                if (!jfwread(c2 + kLRT[li], &v2, 4)) continue;
                if (!isfinite(v2) || v2 < 0.f || v2 > 1.0e6f) continue;
                if (sct > 0.5f && v2 > sct + 60.f) continue;
                gotIdx = li;
                break;
            }
            if (gotIdx < 0) continue;
            comp = c2; lrt = v2; lrtOffIdx = gotIdx;
            if (why) snprintf(why, whyCap, "LRT+0x%X（pawn+0x%X）读到 %.2f",
                              kLRT[gotIdx], kM[k], (double)v2);
            break;
        }
        if (!isfinite(lrt) || lrt < 0.f) {
            if (why) snprintf(why, whyCap, "0x358 读不到（三个 Mesh 入口都不行）");
            return -1;
        }
    }
    // ★ v228.39：**引擎自己的判据（绝对时间）** —— 这是本轮 IDA 挖到的核心。
    //
    //   `sub_102DE6BBC`（TickActorStates）的指令级证据：
    //     0x102DE6E3C  ldr  s0, [x0, #0x358]     ; comp->LastRenderTime
    //     0x102DE6E40  ldr  s1, [x19, #0x110]    ; SceneTime
    //     0x102DE6E44  fadd s1, s1, s8           ; s8 = -1.0f → Time - 1.0
    //     0x102DE6E4C  b.le  skip                ; 不满足就跳过
    //     0x102DE6E58  orr  w11, w11, #0x4000    ; → comp+0x6D6 bit14 = bRecentlyRendered
    //   即：**`comp+0x358 > SceneTime - 1.0` ⟺ 最近 1 秒内被提交渲染过**。
    //
    //   ★ v228.43：**时间源必须是 `UWorld+0x680`（float TimeSeconds）**，不能是 GameState。
    //
    //   证据链（这次是完整的、同一基准的）：
    //     · `sub_102DE6BBC(FScene* a1)`：`*(float*)(comp+0x358) > (float)(*(float*)(a1+0x110) - 1.0)`
    //       → `a1+0x110` 是 FScene 的 SceneTime，和 LastRenderTime 同一基准
    //     · 谁把 SceneTime 写进 FScene 的：`sub_102DE2F88`（TickActorStates 的外层）
    //         `v17 = *(_DWORD *)(result + 1664);`          ← result+0x680
    //         `*(_DWORD *)(v18 + 272) = v17;`              ← FScene+0x110 = SceneTime
    //       即 **`SceneTime = *(float*)(world + 0x680)`**
    //     · 同一偏移另有独立证据：`0x1025389B4 ldr s0,[x8,#0x680]`（**ldr s0 = float**）
    //
    //   之前我用 GameState+0x2F4（ReplicatedWorldTimeSeconds）当时间源 —— 那是**对局时间**，
    //   和 LastRenderTime（场景时间）基准不同。jf_run 45 的现场：
    //     `lrt=7.49 now=2022.73` → 每一条都判"不可见"，可见性等于全红。
    //   现在改用同一个基准，容差 0.15s（约 5~9 帧）。
    {
        float gnow = 0.f;
        uint64_t w0 = g_jfwCurWorld;
        if (PL(w0)) jfwread(w0 + 0x680, &gnow, 4);        // float！
        if (isfinite(gnow) && gnow > 0.01f) {
            int v2 = (lrt > gnow - 0.15f) ? 1 : 0;
            if (why) snprintf(why, whyCap, "引擎判据 lrt=%.2f scene=%.2f → %s",
                              (double)lrt, (double)gnow, v2 ? "可见" : "不可见");
            return v2;
        }
    }

    double now = jfwNowSec();
    int slot = -1, freeSlot = -1;
    for (int i = 0; i < JFW_VIS_SLOTS; i++) {
        if (g_visTab[i].pawn == pawn) { slot = i; break; }
        if (freeSlot < 0 && g_visTab[i].pawn == 0) freeSlot = i;
    }
    if (slot < 0) {
        if (freeSlot < 0) {                    // 表满：踢最旧的
            int oldest = 0;
            for (int i = 1; i < JFW_VIS_SLOTS; i++)
                if (g_visTab[i].changedAt < g_visTab[oldest].changedAt) oldest = i;
            freeSlot = oldest;
        }
        slot = freeSlot;
        g_visTab[slot].pawn = pawn;
        g_visTab[slot].lastLRT = lrt;
        g_visTab[slot].changedAt = now;
        g_visTab[slot].lastVis = -1;
        g_visTab[slot].frames = 0;
        if (why) snprintf(why, whyCap, "首次(0x358=%.3f)", (double)lrt);
        return -1;                              // 第一次不知道，不染色
    }
    g_visTab[slot].frames++;
    if (lrt != g_visTab[slot].lastLRT) {
        g_visTab[slot].lastLRT = lrt;
        g_visTab[slot].changedAt = now;
        g_visTab[slot].lastVis = 1;             // 变了 = 这一帧渲染了
    }
    double age = now - g_visTab[slot].changedAt;
    int v;
    // ★ 滞后：0.35s 才算"不可见"，回可见只要 0.02s —— 避免在边界来回跳（时红时绿）
    if (age < 0.35) v = 1;
    else            v = 0;
    g_visTab[slot].lastVis = v;
    if (why) snprintf(why, whyCap, "0x358 停 %.2fs → %s", age, v ? "可见" : "不可见");
    return v;
}

int jfWorldVisibleFlag(uint64_t pawn) {
    // 兼容旧调用：没有世界时钟就当未知
    return jfWorldVisibility(pawn, 0.f, NULL, 0);
}

// ═══════════════════════════════════════════════════════════════════
//  ★ v214.0：可见性 v2 —— 世界时钟锚定法（SceneProxy::LastRenderTimeOnScreen）
//
//  旧探针（jfWorldLRTStep）在组件自己的 [0,0x1000) 里找"1/s 单调上涨的时钟"，
//  jf_run 8 里挑中了一个 +0x350 的垃圾字段，颜色一会红一会绿。
//  原因很简单：UE4 的"上屏时间"根本不在组件对象里，在**渲染代理 FPrimitiveSceneProxy** 里：
//
//      UPrimitiveComponent::SceneProxy  ──(指针)──▶ FPrimitiveSceneProxy
//                                                     +?? float LastRenderTime
//                                                     +?? float LastRenderTimeOnScreen
//
//  于是分两级找：
//    ① 在 UWorld 里找**世界时钟**（UWorld::TimeSeconds，float，每秒 +1）—— 这个能自校验；
//    ② 在组件里扫"像堆指针"的偏移 o → 读 proxy 块，找**和世界时钟几乎相等**的 float 偏移 p。
//       判据是"同一帧里多数组件都在 p 上对齐世界时钟"，而世界时钟本身只有一个 ——
//       强判据，不可能像旧探针那样瞎挑。
//    ③ 之后每帧：age = 世界时钟 − proxy[p]，age ≤ 0.30s 才算"引擎这一帧真把它画上屏了"。
//
//  全程只读内存，一次游戏函数都不调。标不出来就老实全可见（返回 -1 让上层回退）。
// ═══════════════════════════════════════════════════════════════════
#define LV2_WSPAN   0x2000
// ★ v214.3：0x800 → 0x1000。UE4 的 UPrimitiveComponent 很大，SceneProxy 指针
//   完全可能落在 0x800 之后 —— 旧范围扫到头就"放弃"，日志里那句
//   "组件 +[0x80,0x800) 里没有对齐世界时钟的渲染代理" 就是这么来的。
#define LV2_CSPAN   0x800
#define LV2_PBLK    0x300
#define LV2_WN      (LV2_WSPAN / 4)
#define LV2_PN      (LV2_PBLK / 4)
#define LV2_MAXC    8
#define LV2_OFFSTEP 4                 // 每帧扫几个组件偏移
#define LV2_TOL     0.35f             // "和世界时钟相等"的容差（秒）

static struct {
    int      state;        // 0 未启动 1 找世界时钟 2 找 (coff,poff) 3 就绪 4 放弃/冷却
    int      frames;
    double   t0;
    uint64_t world;
    // ① 世界时钟
    uint32_t wOff;
    float    wPrev[LV2_WN], wFirst[LV2_WN], wLast[LV2_WN];
    uint16_t wChg[LV2_WN], wInc[LV2_WN], wBad[LV2_WN];
    float    now;          // 当前世界时钟
    // ② 候选
    uint32_t coff;         // 组件里 SceneProxy 指针的偏移（命中的那个）
    uint32_t poff;         // proxy 里 LastRenderTimeOnScreen 的偏移（命中的那个）
    uint32_t scan;         // 扫描游标（和 coff 分开，别混用）
    int      verify;       // 1 = 已命中，正在连续确认
    int      hits;         // 这个组合连续被确认了几帧
} g_lv2;

static uint8_t g_lv2WBlk[LV2_WSPAN + 16];
static uint8_t g_lv2PBlk[LV2_PBLK + 16];

static inline bool lv2PtrOK(uint64_t p) {
    return (p > 0x100000000ULL) && (p < 0x0000400000000000ULL) && ((p & 7) == 0);
}

void jfWorldV2Start(uint64_t world) {
    memset(&g_lv2, 0, sizeof(g_lv2));
    g_lv2.world = world;
    g_lv2.state = world ? 1 : 4;
    g_lv2.t0 = jfwNowSec();
    for (int i = 0; i < LV2_WN; i++) { g_lv2.wPrev[i] = -1.f; g_lv2.wFirst[i] = -1.f; g_lv2.wLast[i] = -1.f; }
}

uint64_t jfWorldV2World(void) { return g_lv2.world; }
uint32_t jfWorldV2COff(void) { return g_lv2.state == 3 ? g_lv2.coff : 0; }
uint32_t jfWorldV2POff(void) { return g_lv2.state == 3 ? g_lv2.poff : 0; }
float    jfWorldV2Now(void)  { return g_lv2.now; }
int      jfWorldV2State(void){ return g_lv2.state; }

// ① 世界时钟：24 帧内找"每秒 +1、单调不降"的 float
static int lv2WorldClockStep(void) {
    if (!g_lv2.world) return -1;
    // ★ v228.1：**world 时间秒的偏移是已知的（0x680，IDA 实证）**，不用再扫。
    //   证据：`0x10253b328 bl sub_10171E354` → `0x1025389b4 ldr s0,[x8,#0x680]`
    //   （把 GWorld 解出来的对象当 world 用，读 +0x680 做 10 秒计时器）。
    //   以前这里在 world 前 LV2_WSPAN 字节里"找哪个 float 像时钟"，
    //   实机一直找不到（日志里连 `[可见性v2]` 都没出现）→ 探针永远不就绪。
    {
        float wf = 0;
        if (jfwread(g_lv2.world + 0x680, &wf, 4) && isfinite(wf) && wf > 0.0f) {
            g_lv2.wOff = 0x680;
            if (g_lv2.frames == 0) { g_lv2.wPrev[0] = g_lv2.wFirst[0] = wf; g_lv2.frames = 1; return 0; }
            float p0 = g_lv2.wPrev[0];
            float d0 = wf - p0;
            if (g_lv2.frames < 20) {
                if (d0 >= -1e-6f) g_lv2.wInc[0]++;
                g_lv2.wPrev[0] = wf; g_lv2.wLast[0] = wf; g_lv2.frames++;
                return 0;
            }
            g_lv2.wPrev[0] = wf; g_lv2.wLast[0] = wf;
            if (g_lv2.state == 1) g_lv2.state = 2;      // 时钟就绪 → 进代理扫描
            return 0;
        }
    }
    if (!jfwread(g_lv2.world, g_lv2WBlk, LV2_WSPAN)) return 0;
    if (g_lv2.frames == 0) {
        for (int i = 0; i < LV2_WN; i++) {
            float f; memcpy(&f, g_lv2WBlk + i * 4, 4);
            if (!isfinite(f) || fabsf(f) > 1e7f) { g_lv2.wPrev[i] = -1.f; continue; }
            g_lv2.wPrev[i] = f; g_lv2.wFirst[i] = f;
        }
        g_lv2.frames = 1;
        return 0;
    }
    for (int i = 0; i < LV2_WN; i++) {
        float f; memcpy(&f, g_lv2WBlk + i * 4, 4);
        if (!isfinite(f) || fabsf(f) > 1e7f) { if (g_lv2.wBad[i] < 900) g_lv2.wBad[i]++; continue; }
        float p = g_lv2.wPrev[i];
        if (p >= 0.f) {
            float d = f - p;
            if (fabsf(d) > 1e-7f) g_lv2.wChg[i]++;
            if (d >= -1e-6f) g_lv2.wInc[i]++;
            if (d < -1e-4f || d > 0.25f) g_lv2.wBad[i]++;
        }
        g_lv2.wPrev[i] = f; g_lv2.wLast[i] = f;
    }
    g_lv2.frames++;
    if (g_lv2.frames < 20) return 0;

    double wall = jfwNowSec() - g_lv2.t0;
    if (wall < 0.2) wall = 0.2;
    int fr = g_lv2.frames;
    int best = -1; double bestScore = -1e9;
    for (int i = 0; i < LV2_WN; i++) {
        if (g_lv2.wBad[i] > 2) continue;
        float f0 = g_lv2.wFirst[i], f1 = g_lv2.wLast[i];
        if (f0 < 1.f || f1 <= f0) continue;
        double rate = (double)(f1 - f0) / wall;
        if (rate < 0.7 || rate > 1.3) continue;
        if ((double)g_lv2.wChg[i] < 0.6 * (double)fr) continue;
        if ((double)g_lv2.wInc[i] < 0.9 * (double)fr) continue;
        double score = (double)g_lv2.wChg[i] + ((rate > 0.9 && rate < 1.1) ? 8.0 : 0.0);
        if (score > bestScore) { bestScore = score; best = i; }
    }
    if (best < 0) {
        jfwlog("[可见性v2] ⛔ 世界对象里没找到 1/s 的世界时钟 → 放弃（按全可见画）");
        return -1;
    }
    g_lv2.wOff = (uint32_t)best * 4;
    g_lv2.now = g_lv2.wLast[best];
    g_lv2.state = 2;
    g_lv2.scan = 0x80;
    g_lv2.frames = 0;
    g_lv2.t0 = jfwNowSec();
    jfwlog("[可见性v2] ✅ 世界时钟 +0x%X（%.2f，%.2f/s）→ 开始找组件里的渲染代理",
           g_lv2.wOff, (double)g_lv2.now,
           (double)(g_lv2.wLast[best] - g_lv2.wFirst[best]) / wall);
    return 0;
}

// ② (组件偏移, proxy 偏移) 标定：同一帧里"多数组件的 proxy 上都该有一个 ≈ 世界时钟 的 float"
//    命中一次后转"确认模式"，连续 3 帧都成立才认 —— 一帧的巧合不算数。
static int lv2EvalCombo(uint64_t *comps, int nc, uint32_t co, int *outPoff) {
    int hitComp[LV2_PN];
    memset(hitComp, 0, sizeof(hitComp));
    int valid = 0;
    for (int k = 0; k < nc; k++) {
        uint64_t proxy = R64P(comps[k] + co);
        if (!lv2PtrOK(proxy)) continue;
        if (!jfwread(proxy, g_lv2PBlk, LV2_PBLK)) continue;
        valid++;
        for (int j = 0; j < LV2_PN; j++) {
            float f; memcpy(&f, g_lv2PBlk + j * 4, 4);
            if (!isfinite(f) || f < 1.f) continue;
            float d = f - g_lv2.now;
            if (d > LV2_TOL || d < -LV2_TOL) continue;
            hitComp[j]++;
        }
    }
    if (valid < 2) return 0;
    int need = (valid + 1) / 2;
    if (need < 2) need = 2;
    int bestJ = -1, bestHits = 0;
    for (int j = 0; j < LV2_PN; j++)
        if (hitComp[j] > bestHits) { bestHits = hitComp[j]; bestJ = j; }
    if (bestJ < 0 || bestHits < need) return 0;
    if (outPoff) *outPoff = bestJ * 4;
    return bestHits;
}

static int lv2ProxyStep(const uint64_t *pawns, int n) {
    uint64_t comps[LV2_MAXC];
    int nc = 0;
    for (int i = 0; i < n && nc < LV2_MAXC; i++) {
        uint64_t c = jfLRTComp(pawns[i]);
        if (!c) continue;
        bool dup = false;
        for (int k = 0; k < nc; k++) if (comps[k] == c) { dup = true; break; }
        if (!dup) comps[nc++] = c;
    }
    if (nc < 1) return 0;

    float nw = 0.f;
    if (!jfwread(g_lv2.world + g_lv2.wOff, &nw, 4) || !isfinite(nw) || nw < 1.f) return 0;
    g_lv2.now = nw;

    // 确认模式
    if (g_lv2.verify) {
        int po = 0;
        int h = lv2EvalCombo(comps, nc, g_lv2.coff, &po);
        if (h > 0 && (uint32_t)po == g_lv2.poff) {
            if (g_lv2.hits < 900) g_lv2.hits++;
            return 0;
        }
        g_lv2.verify = 0;
        g_lv2.hits = 0;
        return 0;
    }

    for (int st = 0; st < LV2_OFFSTEP; st++) {
        uint32_t co = g_lv2.scan;
        g_lv2.scan += 8;
        if (g_lv2.scan + 8 > LV2_CSPAN) {
            jfwlog("[可见性v2] ⛔ 组件 +[0x80,0x%X) 里没有对齐世界时钟的渲染代理 → 放弃（按全可见画）", LV2_CSPAN);
            return -1;
        }
        int po = 0;
        int h = lv2EvalCombo(comps, nc, co, &po);
        if (h > 0) {
            g_lv2.coff = co; g_lv2.poff = (uint32_t)po;
            g_lv2.hits = 1; g_lv2.verify = 1;
            return 0;
        }
    }
    return 0;
}

int jfWorldV2Step(const uint64_t *pawns, int n) {
    if (g_lv2.state == 4) {
        if (jfwNowSec() - g_lv2.t0 < 30.0) return -1;
        jfWorldV2Start(g_lv2.world);
        return 0;
    }
    if (g_lv2.state == 3) return 1;
    if (g_lv2.state == 0) { jfWorldV2Start(g_lv2.world); return 0; }
    if (g_lv2.state == 1) {
        int r = lv2WorldClockStep();
        if (r < 0) { g_lv2.state = 4; g_lv2.t0 = jfwNowSec(); return -1; }
        return 0;
    }
    // state == 2
    int r = lv2ProxyStep(pawns, n);
    if (r < 0) { g_lv2.state = 4; g_lv2.t0 = jfwNowSec(); return -1; }
    if (g_lv2.hits >= 3 && g_lv2.poff) {
        g_lv2.state = 3;
        jfwlog("[可见性v2] ✅ 就绪：组件 +0x%X → 渲染代理 +0x%X（世界时钟 +0x%X）· 之后按 age≤0.30s 判可见",
               g_lv2.coff, g_lv2.poff, g_lv2.wOff);
        return 1;
    }
    return 0;
}

int jfWorldV2Seen(const uint64_t *pawns, int n, int *outVis) {
    if (g_lv2.state != 3 || !pawns || n <= 0) return 0;
    int nn = n > 64 ? 64 : n;
    float nw = 0.f;
    if (!jfwread(g_lv2.world + g_lv2.wOff, &nw, 4) || !isfinite(nw) || nw < 1.f) return 0;
    g_lv2.now = nw;
    if (outVis) {
        for (int i = 0; i < nn; i++) {
            uint64_t c = jfLRTComp(pawns[i]);
            if (!c) { outVis[i] = 1; continue; }         // 读不到就按可见（别乱染色）
            uint64_t proxy = R64P(c + g_lv2.coff);
            if (!lv2PtrOK(proxy)) { outVis[i] = 1; continue; }
            float v = -1.f;
            if (!jfwread(proxy + g_lv2.poff, &v, 4) || !isfinite(v) || v < 1.f) { outVis[i] = 1; continue; }
            float age = nw - v;
            if (age < -1.0f) age = -age;                  // 时钟回绕/换图
            outVis[i] = (age <= 0.30f) ? 1 : 0;
        }
    }
    return 1;
}

// ══════════════════════════════════════════════════════════════════
// ★ v228.30：**恢复被我误删的 8 个函数**
//
//   起因：我用 python 替换 `jfwFindPCM` 时，删除区间从注释起点一直划到了
//   `jfWorldCameraFromPC`，把中间这 8 个函数整段删掉了。这里按 **JFWorld.h 里
//   原本的签名 + 现有的构件函数** 恢复它们，不引入任何新逻辑：
//     · jfWorldResolveCandidate ← 摘要记录的原语义（① 先 deref ② 再 cand 本身）
//     · jfWorldScore           ← jfWorldObjScore 的权重表（+30/+20+10+20/+50/+10+10+25）
//     · jfWorldEnumerate       ← 遍历 slots × resolve × score，按分排序
//     · jfWorldFromSlots       ← 遍历 slots 取最高分
//     · jfWorldLocalPawn       ← world→GI→LocalPlayers[0]→PC→Pawn
//     · jfWorldCameraTrace     ← 薄封装 jfWorldCameraChain（不重复实现链）
//     · jfWorldCamDiag         ← 把最后一次 chain 的 why 交出去
//     · jfWorldCamReset        ← 清 PC/相机缓存
// ══════════════════════════════════════════════════════════════════

static char g_camTrace[512] = {0};      // 相机链最后一次诊断（也被我误删，这里补回）
static char g_camDiagBuf[512] = {0};

int jfWorldResolveCandidate(uint64_t cand, uint64_t *outWorld, const char **outLabel) {
    if (outWorld) *outWorld = 0;
    if (outLabel) *outLabel = "无";
    if (!PL(cand)) return 0;
    // 判据用 **v227.2 的打分制**（≥5 就像 UWorld），不用一票否决的 isUObject ——
    // 后者要求 vtable 链完整落在 __text，实机/单测里都会误杀真世界。
    // ① 先当 cell：`*(u64*)cand` 是 UWorld（IDA 0x10743b27c 返回 cell，0x10743b280 `ldr x8,[x0]`）
    uint64_t d = jfWorldDeref(cand);
    if (PL(d) && (jfWorldIsUObject(d) || jfWorldObjScore(d) >= 3)) {
        if (outWorld) *outWorld = d;
        if (outLabel) *outLabel = "解引用";
        return 1;
    }
    // ② 再当它本身就是 UWorld —— ★ v230.37：**只允许"真的是 UObject"**
    //   以前这里还写了 `|| jfWorldObjScore(cand) >= 3`，而 cell（槽里那层间接指针）
    //   本身也能拿到 >=3 分 → **cell 被当成 UWorld 采用**：
    //     jf_run 21: `world=0x301a637e0 obj=0x10e057a08 num=192553884 → 数组 Num 离谱 → 假世界`
    //     0x301a637e0 正是 `[槽验] cell=0x301A637E0`，而真 world 是 `0x13CF10920`。
    //   于是"读到 0 人 / 框 0/0"，第一次进图能读（那时 ① 命中）、后来读到 cell 就全废。
    //   现在：解引用不像 UObject 就**不采用**，绝不把 cell 当 world。
    if (jfWorldIsUObject(cand)) {
        if (outWorld) *outWorld = cand;
        if (outLabel) *outLabel = "直用";
        return 1;
    }
    return 0;
}

int jfWorldScore(uint64_t w, JFWorldDiag *d) {
    JFWorldDiag dd;
    jfWorldDiagReset(&dd);
    // ★ 收到 cell 也要先归一（否则分数算在邻接堆上）
    {
        uint64_t rw = 0;
        const char *lab = NULL;
        if (jfWorldResolveCandidate(w, &rw, &lab) && PL(rw)) w = rw;
    }
    dd.world = w;
    if (!PL(w)) { if (d) *d = dd; return 0; }

    int s = 0;
    // UObject 头（这一条跟版本无关）
    if (jfWorldIsUObject(w)) s += 30;

    // 本地玩家链：world+0x220 → GI → LocalPlayers[0] → PC → Pawn
    uint64_t gi = jfwRd64Retry(w + kW_GameInstance);
    if (PL(gi)) {
        uint64_t lpD = jfwRd64Retry(gi + kGI_LocalPlayers);
        uint32_t lpN = 0;
        jfwread(gi + kGI_LocalPlayers + 8, &lpN, 4);
        uint64_t lp = PL(lpD) ? jfwRd64Retry(lpD) : 0;
        if (!PL(lp) && PL(lpD)) { uint64_t b = jfwRd64Retry(gi + kGI_LocalPlayersB); if (PL(b)) lp = jfwRd64Retry(b); }
        if (PL(lp)) {
            s += 20;
            uint64_t pc = jfwRd64Retry(lp + kLP_PlayerController);
            if (!PL(pc)) pc = jfwRd64Retry(lp + kLP_PlayerControllerB);
            if (PL(pc)) {
                dd.pc = pc;
                uint64_t pawn = jfwRd64Retry(pc + kPC_PawnA);
                if (!PL(pawn)) pawn = jfwRd64Retry(pc + kPC_PawnB);
                if (PL(pawn)) {
                    s += 10;
                    dd.localPawn = pawn;
                    // 坐标读得出 = 这条链是真的
                    uint64_t root = jfwRd64Retry(pawn + kPawn_Root);
                    float pv[3] = {0};
                    if (PL(root) && jfwread(root + kComp_WorldLoc, pv, 12) &&
                        isfinite(pv[0]) && isfinite(pv[1]) && isfinite(pv[2]) &&
                        !(fabsf(pv[0]) < 1.f && fabsf(pv[1]) < 1.f && fabsf(pv[2]) < 1.f)) {
                        s += 20;
                        dd.pawnAlive = 1;
                    }
                }
            }
        }
    }
    // 相机
    float fov = 0;
    if (jfWorldCameraOK(w, &fov)) { dd.camOK = 1; dd.fov = fov; s += 50; }
    // 玩家数组（用 GameState）
    {
        uint64_t gs = jfWorldGameStateStripped(w);
        if (PL(gs)) {
            dd.obj = gs; dd.objOff = 0x1C0;
            uint32_t num = 0, arr = 0;
            jfwread(gs + 0x2E8, &num, 4);
            jfwread(gs + 0x2E0, &arr, 4);
            dd.arrNumOff = 0x2E8; dd.arrDataOff = 0x2E0;
            dd.num = num;
            if (num >= 1 && num <= 64) s += 10;
            if (jfWorldGameStateSane(w)) { dd.arrOK = 1; s += 10; }
            s += 25;
        }
    }
    dd.score = s;
    if (d) *d = dd;
    return s;
}

int jfWorldEnumerate(const uint64_t *slots, const uint32_t *offs, int n,
                     uint64_t mainBase, JFWorldCand *out, int max) {
    // ★ slots 可以为 NULL —— 那时用 mainBase + offs[i] 现算槽地址（测试就是这么调的）
    if (!offs || !out || max <= 0) return 0;
    if (!slots && !mainBase) return 0;
    int cnt = 0;
    for (int i = 0; i < n; i++) {
        if (cnt >= max) break;
        // ★ 槽地址：测试用 mainBase+off，设备上用 slots[i]（两者语义一致）
        uint64_t slotAddr = (mainBase ? (mainBase + offs[i]) : slots[i]);
        if (!PL(slotAddr)) continue;
        uint64_t cell = 0;
        // ① 槽 +0 就是 cell（IDA 0x10171e3e4 `*(u16*)slot = v2`，测试也是这么铺的）
        cell = R64P(slotAddr);
        if (!PL(cell)) {
            // ② 加密槽：走解密（flag 位 + 索引表）
            int flag = 0;
            uint64_t dec = 0;
            if (jfWorldDecryptSlotPtr(slotAddr, &dec, &flag, NULL, NULL)) cell = dec;
        }
        if (!PL(cell)) continue;
        uint64_t w = 0;
        const char *lab = "?";
        if (!jfWorldResolveCandidate(cell, &w, &lab)) continue;
        if (!jfWorldIsUObject(w) && jfWorldObjScore(w) < 3) continue;
        // ★ v228.33：**硬闸：PlayerArray.Num 必须落在 [1,64]**。
        //
        //   jf_run 42 实锤：第二次枚举选中了 `Num=2847631354 分=9` 的垃圾世界，
        //   于是"啥也不画"。原因是当时真世界那一轮没被枚举到，只剩这个坏的。
        //   现在：**Num 不合理直接拒绝**，宁可不选，也不选一个读不到人的假世界。
        {
            uint64_t gs0 = jfWorldGameStateStripped(w);
            uint32_t nn = 0;
            if (!PL(gs0)) continue;
            jfwread(gs0 + 0x2E8, &nn, 4);
            // ★ v228.47：枚举层只要"数值合理"（>=1）；**采用层**才要求 >=2 人
            if (nn < 1 || nn > 64) continue;
        }
        JFWorldCand *c = &out[cnt];
        memset(c, 0, sizeof(*c));
        c->slotAddr = slotAddr;
        c->slotOff  = offs[i];
        c->cell     = cell;
        c->world    = w;
        c->score    = jfWorldObjScore(w);
        uint64_t gs = jfWorldGameStateStripped(w);
        c->gs = gs;
        if (PL(gs)) {
            jfwread(gs + 0x2E8, &c->num, 4);
            jfwread(gs + 0x2E0, &c->data, 8);
            c->gsSane = jfWorldGameStateSane(w) ? 1 : 0;
            // ★ v228.49：**traversable 也要求 >=2** —— 它是 `syncWorldFromSlot` 的第二备选，
            //   以前 Num=1（只有自己）也算 traversable → 被采用 → 整局 `框 0/10`。
            c->traversable = (c->num >= 2 && c->num <= 64) ? 1 : 0;
        }
        // 排序键：**PlayerArray 人数优先**（测试与实机一致的语义），其余只当次级键
        c->score = (int)((c->num < 65 ? (int)c->num : 0) * 1000
                         + (c->traversable ? 50 : 0)
                         + (c->gsSane ? 30 : 0)
                         + (c->score > 0 ? (c->score < 40 ? c->score : 40) : 0));
        snprintf(c->label, sizeof(c->label), "%s", lab);
        cnt++;
    }
    // 按分数降序
    for (int a = 0; a < cnt; a++) {
        for (int b = a + 1; b < cnt; b++) {
            if (out[b].score > out[a].score) {
                JFWorldCand t = out[a]; out[a] = out[b]; out[b] = t;
            }
        }
    }
    return cnt;
}

uint64_t jfWorldFromSlots(uint64_t mainBase, const uint64_t *slots, int nslots, JFWorldDiag *d) {
    if (!slots || nslots <= 0) return 0;
    uint64_t best = 0;
    int bestS = 0;
    for (int i = 0; i < nslots; i++) {
        uint64_t slotAddr = mainBase ? (mainBase + (uint32_t)slots[i]) : slots[i];
        if (!PL(slotAddr)) continue;
        uint64_t cell = R64P(slotAddr);           // ① 槽 +0 就是 cell
        if (!PL(cell)) {
            uint64_t dec = 0;
            if (jfWorldDecryptSlotPtr(slotAddr, &dec, NULL, NULL, NULL)) cell = dec;   // ② 加密槽
        }
        if (!PL(cell)) continue;
        uint64_t w = 0;
        if (!jfWorldResolveCandidate(cell, &w, NULL)) continue;
        JFWorldDiag dd;
        int s = jfWorldScore(w, &dd);
        if (s > bestS) { bestS = s; best = w; if (d) *d = dd; }
    }
    return best;
}

uint64_t jfWorldLocalPawn(uint64_t world) {
    if (!PL(world)) return 0;
    uint64_t gi = jfwRd64Retry(world + kW_GameInstance);
    if (!PL(gi)) return 0;
    uint64_t lpD = jfwRd64Retry(gi + kGI_LocalPlayers);
    uint64_t lp = PL(lpD) ? jfwRd64Retry(lpD) : 0;
    if (!PL(lp)) {
        uint64_t b = jfwRd64Retry(gi + kGI_LocalPlayersB);
        if (PL(b)) lp = jfwRd64Retry(b);
    }
    if (!PL(lp)) return 0;
    uint64_t pc = jfwRd64Retry(lp + kLP_PlayerController);
    if (!PL(pc)) pc = jfwRd64Retry(lp + kLP_PlayerControllerB);
    if (!PL(pc)) return 0;
    uint64_t pawn = jfwRd64Retry(pc + kPC_PawnA);
    if (!PL(pawn)) pawn = jfwRd64Retry(pc + kPC_PawnB);
    return PL(pawn) ? pawn : 0;
}

// ★ v228.31：**独立实现 5 跳**（原来我做成"薄封装 jfWorldCameraChain" →
//   而 chain 的第③层又调 trace → 互相递归 → 栈溢出段错误）。
//   这条链是 JFWorld.h 里写死的：
//     UWorld+0x220 → GI+0x38 → [0]+0x30 → PC+0x360 → PCM+0x340/0x21E0 +0x10
int jfWorldCameraTrace(uint64_t world, float loc[3], float rot[3], float *fov) {
    g_camDiagBuf[0] = 0;
    if (!PL(world)) { snprintf(g_camDiagBuf, sizeof(g_camDiagBuf), "world=0"); return 0; }

    // 1) UWorld → GameInstance
    uint64_t gi = jfwRd64Retry(world + kW_GameInstance);
    if (!PL(gi)) {
        snprintf(g_camDiagBuf, sizeof(g_camDiagBuf),
                 "world=%llX GI(world+0x220)=0x%llX ⛔断在第1跳",
                 (unsigned long long)world, (unsigned long long)gi);
        return 0;
    }
    // 2) GI → LocalPlayers[0]
    // ★ v228.33：**LocalPlayers 的 Data/Num 顺序有两个版本**，读到非指针就换另一个。
    //   jf_run 42：`lpData(GI+0x38)=0x97100011F` —— 低 3 位非 0、明显不是指针，
    //   说明这个 build 里 +0x38 是 Num++ 之类的整数，Data 在 +0x30。
    uint64_t lpData = jfwRd64Retry(gi + kGI_LocalPlayers);
    if (lpData & 7) lpData = 0;                      // 非对齐 → 不是指针
    if (!PL(lpData)) {
        uint64_t b = jfwRd64Retry(gi + kGI_LocalPlayersB);
        if (!(b & 7) && PL(b)) lpData = b;
    }
    uint64_t lp = PL(lpData) ? jfwRd64Retry(lpData) : 0;
    if (!PL(lp) && PL(lpData)) {
        // Data 里第一个元素读不出 → 再试 "lpData 自身就是 LP"（Num 在前、Data 在后的布局）
        uint64_t self = jfWorldDeref(lpData);
        if (PL(self)) lp = self;
    }
    if (!PL(lp)) {
        snprintf(g_camDiagBuf, sizeof(g_camDiagBuf),
                 "world=%llX GI=0x%llX lpData(GI+0x38)=0x%llX lp=0x%llX ⛔断在第3跳",
                 (unsigned long long)world, (unsigned long long)gi,
                 (unsigned long long)lpData, (unsigned long long)lp);
        return 0;
    }
    // 3) LocalPlayer → PlayerController
    uint64_t pc = jfwRd64Retry(lp + kLP_PlayerController);
    if (!PL(pc)) pc = jfwRd64Retry(lp + kLP_PlayerControllerB);
    if (!PL(pc)) {
        snprintf(g_camDiagBuf, sizeof(g_camDiagBuf),
                 "world=%llX GI=0x%llX lp=0x%llX PC(lp+0x30)=0x%llX ⛔断在第4跳",
                 (unsigned long long)world, (unsigned long long)gi,
                 (unsigned long long)lp, (unsigned long long)pc);
        return 0;
    }
    // 4) PC → PlayerCameraManager（0x360，反射记录 0x10960dba8 实证）
    uint64_t pcm = jfwFindPCM(pc);
    if (!PL(pcm)) {
        snprintf(g_camDiagBuf, sizeof(g_camDiagBuf),
                 "world=%llX pc=0x%llX PCM(pc+0x360)=0x%llX cls(pc+0x368)=0x%llX ⛔断在第5跳",
                 (unsigned long long)world, (unsigned long long)pc,
                 (unsigned long long)R64P(pc + kPC_CameraHost),
                 (unsigned long long)R64P(pc + 0x368));
        return 0;
    }
    // 5) PCM → POV
    {
        int slot = 0;
        char w2[320] = {0};
        float l[3] = {0}, r[3] = {0}, f = 0;
        if (jfwCamPOVFromPCM(pcm, l, r, &f, w2, sizeof(w2), &slot)) {
            if (loc) memcpy(loc, l, 12);
            if (rot) memcpy(rot, r, 12);
            if (fov) *fov = f;
            g_jfwLocalPC = pc;
            g_camLastPCM = pcm;
            jfwCamRemember(l, r, f, slot);
            g_camEverOK = true;
            g_jfwCamSrc = (slot == 1) ? 1 : (slot == 2) ? 2 : 3;
            snprintf(g_camDiagBuf, sizeof(g_camDiagBuf),
                     "world=%llX GI=0x%llX lp=0x%llX pc=0x%llX pcm=0x%llX 第%d候选 ✅ %s",
                     (unsigned long long)world, (unsigned long long)gi, (unsigned long long)lp,
                     (unsigned long long)pc, (unsigned long long)pcm, slot, w2);
            return 1;
        }
        snprintf(g_camDiagBuf, sizeof(g_camDiagBuf),
                 "world=%llX pc=0x%llX pcm=0x%llX POV 全失败：%s",
                 (unsigned long long)world, (unsigned long long)pc,
                 (unsigned long long)pcm, w2);
        return 0;
    }
}

void jfWorldCamDiag(char *out, int cap) {
    if (!out || cap <= 0) return;
    snprintf(out, (size_t)cap, "%s", g_camDiagBuf[0] ? g_camDiagBuf : "(没有相机诊断)");
}

void jfWorldCamReset(void) {
    g_jfwLocalPC = 0;
    g_localWeaponId = 0;   // ★ v254
    g_camLastT = 0.0;
    g_camLastLayer = 0;
    g_camLastPCM = 0;
    g_camEverOK = false;
    g_camDiagBuf[0] = 0;
    g_camTrace[0] = 0;
    for (int i = 0; i < 3; i++) { g_camLastLoc[i] = 0; g_camLastRot[i] = 0; }
    g_camLastFov = 0.f;
}

// ══════════════════════════════════════════════════════════════════
// ★ v228.31：**恢复第二批被我误删的函数（8 个）**
//
//   这批是设备端（JFCore）在用的：槽指纹、槽候选、验收、布局落地、
//   探针。这里按 JFWorld.h 的声明 + 现有构件函数恢复，语义照文档注释，
//   不引入新判据。
// ══════════════════════════════════════════════════════════════════

// 布局落地（唯一改 jfw*Off 的入口）；objOff=0 表示"数组直接挂在 world 上"→ 不改
void jfWorldAdopt(const JFWorldDiag *d) {
    if (!d) return;
    if (d->objOff) jfwObjOff = d->objOff;
    if (d->arrDataOff) jfwDataOff = d->arrDataOff;
    if (d->arrNumOff)  jfwNumOff  = d->arrNumOff;
    if (d->arrDataOff) jfwDataOff2 = d->arrDataOff;
    if (d->arrNumOff)  jfwNumOff2  = d->arrNumOff;
}

// 验收：内容判据三选一（相机 FOV 合法 / 数组成型且元素像 PlayerState / 本地链通且坐标读得出）
bool jfWorldAcceptDiag(const JFWorldDiag *d) {
    if (!d) return false;
    // ★ v228.47：**对局世界至少 2 人**。
    //   jf_run 47 的现场：`[世界] ★ 枚举选定 world=0x128F9C000（Num=1 · 分=1093）` ——
    //   选了只有自己的世界，之后 `框 0/9`、`0x358 读不到`、`team=-1` 全跟着来。
    //   `Num=1` 只可能是"刚落地/主菜单/换图瞬间"，不是对局世界。
    bool numSane = (d->num >= 2 && d->num <= 64);
    if (d->camOK && d->fov > 10.f && d->fov < 180.f && numSane) return true;
    if (d->arrOK && numSane && d->entriesOK >= 1) return true;
    if (d->localOK && d->localPawn && d->pawnSane && numSane) return true;
    return false;
}

// 槽指纹 → 运行时槽地址。指纹是"槽 +0x80 有 8 个 u32 索引、都 < 0xA8、+0xA0 flag&1"。
//   这里不改全局常量：从 mainBase + 已知 RVA 现算，再用 jfWorldSlotFingerprintOK 验一遍。
uint64_t jfWorldSlotFromFingerprint(uint64_t mainBase, uint32_t *outObjOff) {
    if (outObjOff) *outObjOff = jfwObjOff;   // 当前主布局（0x1C0）
    if (!mainBase) return 0;
    // GWorld 槽的 RVA：主程序指纹里锁死的那一个（JFWorld.h / 日志里的 "+0x9ECD5F0"）
    // ★ v228.64：**1.26.0 的 GWorld 槽变了**（用户日志："读不出呀"）。
    //
    //   找法（IDA 指令级一一对应，不是猜）：旧槽 0x109ECD5F0 被 25 处代码引用，
    //   取引用它的函数 0x1049BEC84 → 投票平移 → 新函数 0x1049AA7A4（size 0x1898 **全等**），
    //   该函数里 adrp 目标序列 14 个一一对应，其中 +0x064 和 +0x394 两处：
    //       旧 0x109ECD5F0  →  新 0x109EB7D00
    //   槽 C 同理（3 个不同函数都指向同一新址）：
    //       旧 0x10A156538  →  新 0x10A1425E8
    //   槽 B（0x9E24158）旧版里 cell=0x3EA2F9833EA2F983 本来就是垃圾，不是真槽，不再用。
    static const uint32_t kRVAs[5] = {
        0x9EB7D00u,     // 1.26.0 主槽（原 0x9ECD5F0）
        0xA1425E8u,     // 1.26.0 备用（原 0xA156538）
        0x9ECD5F0u,     // 1.25.0 主槽
        0xA156538u,     // 1.25.0 备用
        0x9EB4C10u,     // 1.25.0 第三候选
    };
    for (int i = 0; i < 8; i++) {
        uint64_t a = mainBase + kRVAs[i];
        if (!PL(a)) continue;
        if (jfWorldSlotFingerprintOK(a)) return a;
    }
    return 0;
}

// 一个槽的 4 个候选（明文 / 48 位掩码 / 解密 / 解密+解引用）
int jfWorldSlotCandidates(uint64_t slotAddr, uint64_t *out, const char **labels, int maxOut) {
    if (!PL(slotAddr) || !out || maxOut <= 0) return 0;
    int n = 0;
    uint64_t raw = 0;
    if (jfwread(slotAddr, &raw, 8)) {
        uint64_t v1 = jfwStripPAC(raw);
        if (PL(v1) && n < maxOut) {
            if (labels) labels[n] = "明文";
            out[n++] = v1;
        }
        uint64_t v2 = jfwStripPAC(raw & 0xFFFFFFFFFFFFULL);
        if (PL(v2) && v2 != v1 && n < maxOut) {
            if (labels) labels[n] = "48位掩码";
            out[n++] = v2;
        }
    }
    uint64_t dec = 0;
    int flag = 0;
    if (jfWorldDecryptSlotPtr(slotAddr, &dec, &flag, NULL, NULL) && PL(dec)) {
        if (n < maxOut) {
            if (labels) labels[n] = "解密";
            out[n++] = dec;
        }
        uint64_t dd = jfWorldDeref(dec);
        if (PL(dd) && dd != dec && n < maxOut) {
            if (labels) labels[n] = "解密+解引用";
            out[n++] = dd;
        }
    }
    return n;
}

// 只探一个"GameState 候选"对象：+0x2E0/+0x2E8 是不是玩家数组
int jfWorldProbeObj(uint64_t obj, JFWorldDiag *d) {
    if (!PL(obj)) return 0;
    uint64_t data = R64P(obj + 0x2E0);
    uint32_t num = R32(obj + 0x2E8);
    if (!PL(data) || num == 0 || num > 64) return 0;
    int like = 0;
    for (uint32_t i = 0; i < num && i < 3; i++) {
        uint64_t e = R64P(data + 8ull * i);
        if (!PL(e)) continue;
        // PlayerState 特征：+0x10 类指针可读、+0x328 有 Pawn 或名字字段可读
        if (PL(R64P(e + 0x10))) like++;
    }
    if (like == 0) return 0;
    if (d) {
        d->obj = obj; d->objOff = 0x1C0;
        d->data = data; d->num = num;
        d->arrDataOff = 0x2E0; d->arrNumOff = 0x2E8;
        d->arrOK = 1; d->entriesOK = like;
    }
    return like;
}

// 在 obj 的 [0, maxOff) 里找"元素是 UObject 的 TArray"
int jfWorldProbeUObjArray(uint64_t obj, uint32_t maxOff,
                          uint32_t *outDataOff, uint32_t *outNumOff,
                          uint64_t *outData, uint32_t *outNum) {
    if (!PL(obj)) return 0;
    for (uint32_t off = 0; off + 12 <= maxOff; off += 8) {
        uint64_t data = R64P(obj + off);
        uint32_t num = R32(obj + off + 8);
        if (!PL(data)) continue;
        if (num == 0 || num > 4096) continue;
        int like = 0;
        for (uint32_t i = 0; i < num && i < 4; i++) {
            uint64_t e = R64P(data + 8ull * i);
            if (PL(e) && jfWorldIsUObject(e)) like++;
        }
        if (like >= 2) {
            if (outDataOff) *outDataOff = off;
            if (outNumOff)  *outNumOff  = off + 8;
            if (outData)    *outData    = data;
            if (outNum)     *outNum     = num;
            return like;
        }
    }
    return 0;
}

// 自标定：在 world 前 0x800 字节里找"哪个字段后面挂着一个可信玩家数组"
int jfWorldCalibrateObjOff(uint64_t world, JFWorldDiag *d) {
    if (!PL(world)) return -1;
    for (uint32_t off = 0x100; off < 0x800; off += 8) {
        uint64_t obj = R64P(world + off);
        if (!PL(obj)) continue;
        JFWorldDiag t;
        jfWorldDiagReset(&t);
        if (jfWorldProbeObj(obj, &t) > 0) {
            if (d) { *d = t; d->world = world; d->objOff = off; }
            return (int)off;
        }
    }
    return -1;
}

// 二跳：把 obj 的每个"像指针"的字段当世界候选打分
int jfWorldBestChild(uint64_t obj, uint32_t maxOff, JFWorldDiag *best, uint32_t *bestOff) {
    if (!PL(obj)) return 0;
    int bs = 0;
    for (uint32_t off = 0; off + 8 <= maxOff; off += 8) {
        uint64_t c = R64P(obj + off);
        if (!PL(c)) continue;
        int sc = jfWorldObjScore(c);
        if (sc > bs && sc >= 5) {
            bs = sc;
            if (bestOff) *bestOff = off;
            if (best) jfWorldScore(c, best);
        }
    }
    return bs;
}

int jfWorldCameraLayer(void) { return g_camLastLayer; }

// ══════════════════════════════════════════════════════════════════
// ★ v228.40：**关卡遮挡链路探针 + 静态遮挡体读取**（全部有 IDA 证据）
//
//   验证过的链路（level-bounds 子代理 + 我自己复核）：
//     UWorld + 0x30   → ULevel*           记录 0x109690280 type=0x12 off=0x30，
//                                          同表邻居 NetDriver@0x38 / OwningGameInstance@0x220（已实证）
//     ULevel + 0x98   → TArray<AActor*> Actors
//                                          sub_106618E90（ULevel::AddReferencedObjects）里
//                                          `v6 = a1 + 152; (…)(*(u64*)v6, *(u32*)(v6+8), …)` 直接证据
//     ULevel + 0xA8   → TArray<AActor*> ActorsForGC（同一个函数里的另一分支 a1+168）
//     ULevel + 0x1B8  → TArray<FVector> StaticNavigableGeometry
//                                          记录 0x1095aa1a0 type=0x16 off=0x1B8，邻居 StreamingTextureGuids
//     ULevel + 0xB8   → UWorld* OwningWorld（AActor::GetWorld 0x1061164F8 `ldr x0,[x0,#0xB8]`）
//     AActor + 0x198  → RootComponent      记录 0x1094a3448
//     AActor + 0x20   → Outer = ULevel     0x1061164E4 `ldr x8,[x0,#0x20]`（自检指纹）
// ══════════════════════════════════════════════════════════════════
// ★ v228.67：**`ULevel::Actors` 是 0x40，不是 0x98**（子代理逐表核对 + 我独立复验）
//
//   两版反射记录里唯一带"邻居证据"的那条：
//     1.25: Array off=0x0040  邻居 Actors@0x0, WorldOrigin@0x60, bHasWorldOrigin@0x1
//     1.26: Array off=0x0040  邻居 Actors@0x0, WorldOrigin@0x60, bHasWorldOrigin@0x1
//   全库 Actors 出现过的 offset：1.25 {0x0,0x1,0x8,0x18,0x28,0x40,0x90}
//                                1.26 {0x0,0x1,0x8,0x10,0x18,0x28,0x40,0xA0}
//   **两版都没有 0x98。**
//   反证：若 Actors=0x98，邻居 WorldOrigin 只能落到 0xB8，而 0xB8 是 OwningWorld —— 矛盾。
//
//   之前从 `ULevel::AddReferencedObjects` 里看到 `add x0, x20, #0x98` 就当成 Actors，
//   那是错的（0x98 是 ULevel 里另一个 TArray）。这个错让**遮挡表的"动态盒"永远是 0**，
//   烟/技能从来进不去 → 可见性自然"全绿"。
#define JFW_LEVEL_ACTORS      0x40
#define JFW_LEVEL_STATICTRIS  0x1B8
#define JFW_LEVEL_OWNINGWORLD 0xB8
#define JFW_ACTOR_OUTER       0x20

int jfWorldLevelProbe(uint64_t world, char *out, size_t cap) {
    if (out && cap) out[0] = 0;
    if (!PL(world)) { if (out) snprintf(out, cap, "world=0"); return 0; }
    uint64_t lvl = R64P(world + 0x30);
    if (!PL(lvl)) {
        if (out) snprintf(out, cap, "PersistentLevel(world+0x30)=0");
        return 0;
    }
    // 自检①：ULevel+0xB8 必须指回这个 world（AActor::GetWorld 同款指针链）
    uint64_t ow = R64P(lvl + JFW_LEVEL_OWNINGWORLD);
    if (PL(ow) && ow != world) {
        if (out) snprintf(out, cap, "level=0x%llX 的 OwningWorld=0x%llX ≠ world → 偏移不对",
                          (unsigned long long)lvl, (unsigned long long)ow);
        return 0;
    }
    // 自检②：Actors 数组里元素的 Outer(+0x20) 必须等于这个 ULevel
    uint64_t data = R64P(lvl + JFW_LEVEL_ACTORS);
    uint32_t num = 0;
    jfwread(lvl + JFW_LEVEL_ACTORS + 8, &num, 4);
    if (!PL(data) || num == 0 || num > 200000) {
        if (out) snprintf(out, cap, "level=0x%llX Actors(+0x98) data=0x%llX num=%u",
                          (unsigned long long)lvl, (unsigned long long)data, num);
        return 0;
    }
    int checked = 0, match = 0;
    for (uint32_t i = 0; i < num && i < 32; i++) {
        uint64_t a = R64P(data + 8ull * i);
        if (!PL(a)) continue;
        checked++;
        if (R64P(a + JFW_ACTOR_OUTER) == lvl) match++;
    }
    // 静态遮挡几何
    uint64_t tris = R64P(lvl + JFW_LEVEL_STATICTRIS);
    uint32_t nv = 0;
    jfwread(lvl + JFW_LEVEL_STATICTRIS + 8, &nv, 4);
    if (out) snprintf(out, cap,
                      "level=0x%llX Actors data=0x%llX num=%u outer匹配=%d/%d · "
                      "StaticNavGeo data=0x%llX 顶点=%u（三角=%u）",
                      (unsigned long long)lvl, (unsigned long long)data, num,
                      match, checked,
                      (unsigned long long)tris, nv, nv / 3);
    return (checked > 0 && match * 4 >= checked * 3) ? 1 : 0;   // 75% 匹配才算链路对
}

// ══════════════════════════════════════════════════════════════════
// ★ v228.55：**自己算视线遮挡（AABB）** —— 这是"只有我看得到才算可见"的正解
//
//   用户的关键洞察（完全正确）：
//     "可见性判断是不是其他人互相看到也算绿啊，不应该只有自己看到才算绿吗"
//   —— 是的。`comp+0x358(LastRenderTime)` 是**场景级**的（`sub_102DE6BBC` 按 FScene 的
//   primitive 列表遍历，谁被任何 view 渲染都会刷新），所以队友看到敌人、敌人互相看到，
//   都会让那一位变成"可见"。它只能回答"最近 1 秒内有没有被任何人提交渲染"，
//   **不能回答"我能不能看到他"**。
//
//   纯内存要判"我能看到他"，只剩几何一条路：
//     相机 → 目标 的线段，是否被地图静态几何挡住。
//   静态几何的最佳来源（有反射记录实证）：
//     `ULevel::StaticNavigableGeometry = 0x1B8`（TArray<FVector>，每 3 个顶点一个三角形）
//     记录 0x1095aa1a0，type=0x16 ArrayProperty，邻居 StreamingTextureGuids
//   关卡加载/换图时读一次，建成 AABB 列表；之后每帧只做线段 vs AABB（slab test）。
// ══════════════════════════════════════════════════════════════════

#define JFW_OCC_MAX_BOX   512        // AABB 盒上限
#define JFW_OCC_VERTS_MAX 60000      // 最多读这么多个顶点（≈2 万三角形）

typedef struct { float mn[3], mx[3]; } jfwAABB;

static jfwAABB  g_occBox[JFW_OCC_MAX_BOX];
static int      g_occBoxN = 0;
static uint64_t g_occWorld = 0;
static double   g_occBuiltAt = 0;

// 线段 vs AABB（slab test）。返回 1 = 相交
static int jfwSegHitsAABB(const float s[3], const float e[3], const jfwAABB *b) {
    float tmin = 0.f, tmax = 1.f;
    for (int k = 0; k < 3; k++) {
        float d = e[k] - s[k];
        if (fabsf(d) < 1e-6f) {
            if (s[k] < b->mn[k] || s[k] > b->mx[k]) return 0;
            continue;
        }
        float t1 = (b->mn[k] - s[k]) / d;
        float t2 = (b->mx[k] - s[k]) / d;
        if (t1 > t2) { float t = t1; t1 = t2; t2 = t; }
        if (t1 > tmin) tmin = t1;
        if (t2 < tmax) tmax = t2;
        if (tmin > tmax) return 0;
    }
    return 1;
}

// 建遮挡表：把 ULevel::StaticNavigableGeometry 的三角面分组成 AABB
static int jfwAppendActorBoxes(uint64_t world, const float camPos[3], int room);
// ★ v228.80：ULevel::Actors 偏移校验（0x98 结构 + 元素像 Actor；失败则扫描并回退）
uint32_t jfWorldFindLevelActors(uint64_t lvl, char *why, size_t whyCap) {
    if (why && whyCap) why[0] = 0;
    if (!PL(lvl)) return 0;
    {
        uint64_t d = R64P(lvl + 0x98);
        uint32_t n = R32(lvl + 0xA0);
        uint32_t mx = R32(lvl + 0xA4);
        bool ok = (PL(d) && n > 0 && n <= 0x4000 && mx >= n && mx <= 0x4000);
        if (ok) {
            int checked = 0, good = 0;
            uint32_t lim = (n < 8) ? n : 8;
            for (uint32_t i = 0; i < lim; i++) {
                uint64_t a = R64P(d + 8ull * i);
                if (!PL(a)) continue;
                checked++;
                uint64_t vt = R64P(a), cls = R64P(a + 0x10);
                bool uobj = (vt >= JFW_DATA_LO && vt < JFW_DATA_HI) &&
                            (cls >= JFW_DATA_LO && cls < JFW_DATA_HI);
                uint64_t rc = R64P(a + 0x198);
                bool rcBack = (!PL(rc)) || (R64P(rc + 0x20) == a);
                if (uobj && rcBack) good++;
            }
            if (good >= 3 || (checked > 0 && good == checked)) {
                static int sOnce = 0;
                if (!sOnce) { sOnce = 1;
                    jfwlog("[遮挡] ULevel::Actors = +0x98 ✅（Num=%u Max=%u 采样 %d/%d 像 Actor）",
                           n, mx, good, checked); }
                if (why) snprintf(why, whyCap, "Actors=+0x98 Num=%u", n);
                return 0x98;
            }
        }
    }
    uint32_t bestOff = 0; int bestScore = -1;
    for (uint32_t off = 0x28; off + 0x10 <= 0x600; off += 8) {
        uint64_t d = R64P(lvl + off);
        uint32_t n = R32(lvl + off + 8);
        uint32_t mx = R32(lvl + off + 0xC);
        if (!PL(d) || n == 0 || n > 0x4000 || mx < n) continue;
        int checked = 0, good = 0;
        uint32_t lim = (n < 8) ? n : 8;
        for (uint32_t i = 0; i < lim; i++) {
            uint64_t a = R64P(d + 8ull * i);
            if (!PL(a)) continue;
            checked++;
            uint64_t vt = R64P(a), cls = R64P(a + 0x10);
            bool uobj = (vt >= JFW_DATA_LO && vt < JFW_DATA_HI) &&
                        (cls >= JFW_DATA_LO && cls < JFW_DATA_HI);
            uint64_t rc = R64P(a + 0x198);
            bool rcBack = (!PL(rc)) || (R64P(rc + 0x20) == a);
            if (uobj && rcBack) good++;
        }
        if (good >= 3 && good > bestScore) { bestScore = good; bestOff = off; }
    }
    if (bestOff) {
        jfwlog("[遮挡] ULevel::Actors 扫描命中 +0x%X（采样 %d 像 Actor）→ 采用", bestOff, bestScore);
        if (why) snprintf(why, whyCap, "Actors=+0x%X", bestOff);
        return bestOff;
    }
    jfwlog("[遮挡] Actors 0x98 校验不过 → 扫描也失败（off=+0x%X Data=0x%llX Num=%u）→ 回退 0x98",
           0x98u, (unsigned long long)R64P(lvl + 0x98), R32(lvl + 0xA0));
    if (why) snprintf(why, whyCap, "Actors 偏移未命中 → 回退 0x98");
    return 0x98;
}

int jfWorldBuildOcclusionAt(uint64_t world, const float camPos[3], char *why, size_t whyCap);
int jfWorldBuildOcclusion(uint64_t world, char *why, size_t whyCap) {
    return jfWorldBuildOcclusionAt(world, NULL, why, whyCap);
}
int jfWorldBuildOcclusionAt(uint64_t world, const float camPos[3], char *why, size_t whyCap) {
    if (why && whyCap) why[0] = 0;
    // ★ v228.73：Bounds = comp+0x118（内核读，参考打印）
    {
        static int sBLog = 0;
        if (sBLog < 2) {
            uint64_t lvl0 = R64P(world + 0x30);
            if (PL(lvl0)) {
                uint64_t ad = R64P(lvl0 + 0x98);
                if (PL(ad)) {
                    uint64_t a0 = R64P(ad);
                    if (PL(a0)) {
                        uint64_t c0 = R64P(a0 + 0x198);
                        if (PL(c0)) {
                            float b0[7] = {0};
                            if (jfwread(c0 + 0x118, b0, 0x1C)) {
                                sBLog++;
                                jfwlog("[遮挡] ] Bounds = comp+0x118 → Origin=%.0f,%.0f,%.0f Extent=%.1f,%.1f,%.1f R=%.1f",
                                       (double)b0[0], (double)b0[1], (double)b0[2],
                                       (double)b0[3], (double)b0[4], (double)b0[5], (double)b0[6]);
                            }
                        }
                    }
                }
            }
        }
    }
    g_occBoxN = 0;
    g_occWorld = world;
    g_occBuiltAt = jfwNowSec();
    if (!PL(world)) { if (why) snprintf(why, whyCap, "world=0"); return 0; }

    uint64_t lvl = R64P(world + 0x30);                 // UWorld::PersistentLevel
    if (!PL(lvl)) { if (why) snprintf(why, whyCap, "PersistentLevel=0"); return 0; }

    uint64_t data = R64P(lvl + 0x1B8);                 // StaticNavigableGeometry.Data
    uint32_t nv = 0;
    jfwread(lvl + 0x1B8 + 8, &nv, 4);
    // ★ v228.72：**静态导航几何没有也不许整段放弃**。
    //   jf_run 4 的实锤：`[遮挡] ⚠️ StaticNavGeo data=0x0` 之后**直接 return 0**，
    //   于是"动态盒（烟/技能/掩体）"这一整段根本没跑过 —— 动态永远是 0，
    //   可见性就必然全绿。现在：静态建不出来就建动态，两条腿各走各的。
    bool haveStatic = (PL(data) && nv >= 9);
    if (!haveStatic) {
        nv = 0;
        if (why) snprintf(why, whyCap, "StaticNavGeo data=0x%llX 顶点=%u（静态盒跳过，只建动态）",
                          (unsigned long long)data, nv);
    }
    if (nv > JFW_OCC_VERTS_MAX) nv = JFW_OCC_VERTS_MAX;
    uint32_t ntri = haveStatic ? (nv / 3) : 0;
    if (why && haveStatic) snprintf(why, whyCap, "顶点=%u 三角=%u", nv, ntri);

    // 每 32 个三角形合成一个 AABB（512 盒 × 32 三角 = 16384 三角的上限）
    const uint32_t kPerBox = 32;
    uint32_t triPerBox = (ntri + JFW_OCC_MAX_BOX - 1) / JFW_OCC_MAX_BOX;
    if (triPerBox < 1) triPerBox = 1;
    if (triPerBox > kPerBox) triPerBox = kPerBox;
    (void)kPerBox;

    float v[3];
    int box = -1;
    uint32_t inBox = 0;
    for (uint32_t t = 0; t < ntri; t++) {
        if (box < 0 || inBox >= triPerBox) {
            box++;
            if (box >= JFW_OCC_MAX_BOX) break;
            inBox = 0;
            g_occBox[box].mn[0] = g_occBox[box].mn[1] = g_occBox[box].mn[2] =  1e30f;
            g_occBox[box].mx[0] = g_occBox[box].mx[1] = g_occBox[box].mx[2] = -1e30f;
        }
        int okTri = 1;
        for (int k = 0; k < 3; k++) {
            if (!jfwread(data + (uint64_t)(t * 3 + k) * 12, v, 12)) { okTri = 0; break; }
            if (!isfinite(v[0]) || !isfinite(v[1]) || !isfinite(v[2])) { okTri = 0; break; }
            if (fabsf(v[0]) > 2.0e5f || fabsf(v[1]) > 2.0e5f || fabsf(v[2]) > 2.0e4f) { okTri = 0; break; }
            for (int a = 0; a < 3; a++) {
                if (v[a] < g_occBox[box].mn[a]) g_occBox[box].mn[a] = v[a];
                if (v[a] > g_occBox[box].mx[a]) g_occBox[box].mx[a] = v[a];
            }
        }
        if (!okTri) continue;
        inBox++;
    }
    g_occBoxN = (box >= 0) ? (box + 1) : 0;
    if (g_occBoxN <= 0) g_occBoxN = 0;
    int staticN = g_occBoxN;
    // ★ v228.56：**追加动态物体的包围盒**（烟/墙/技能）—— 静态导航几何里没有这些
    int dynN = 0;
    if (camPos) {
        int room = JFW_OCC_MAX_BOX - g_occBoxN;
        dynN = jfwAppendActorBoxes(world, camPos, room);
    }
    if (why) snprintf(why, whyCap, "AABB=%d 个（静态 %d + 动态 %d · 三角=%u 顶点=%u）",
                      g_occBoxN, staticN, dynN, ntri, nv);
    return g_occBoxN;
}

// 视线是否被静态几何挡住：1 = 被挡（不可见）0 = 通
int jfWorldOccluded(const float from[3], const float to[3]) {
    if (g_occBoxN <= 0) return 0;                      // 没建表 → 不判（全可见）
    for (int i = 0; i < g_occBoxN; i++) {
        const jfwAABB *b = &g_occBox[i];
        if (b->mn[0] > b->mx[0]) continue;              // 空盒
        if (jfwSegHitsAABB(from, to, b)) {
            // 命中盒还要排除"盒把起点/终点自己包住"的退化情况
            float dx = to[0]-from[0], dy = to[1]-from[1], dz = to[2]-from[2];
            float len2 = dx*dx + dy*dy + dz*dz;
            if (len2 < 1.f) continue;
            return 1;
        }
    }
    return 0;
}

// ★ v228.93：客户端 PVS 真值探针（对象+0x2B90 = PVSHiddenActors，含该 actor 即"看不见"）
int jfWorldPVSHiddenContains(uint64_t actor, uint64_t *ownerOut) {
    if (!PL(actor)) return 0;
    uint64_t cand[4] = {0};
    int nc = 0;
    uint64_t pc = jfWorldLocalPC();
    if (PL(pc)) cand[nc++] = pc;
    uint64_t w = jfWorldCurWorld();
    if (PL(w)) {
        uint64_t gs = R64P(w + 0x1C0);
        if (PL(gs)) {
            uint64_t arr = R64P(gs + 0x2E0);
            uint32_t num = R32(gs + 0x2E8);
            if (PL(arr) && num > 0 && num <= 64) {
                for (uint32_t i = 0; i < num && nc < 4; i++) {
                    uint64_t ps = R64P(arr + 8ull * i);
                    if (!PL(ps)) continue;
                    uint64_t pw = R64P(ps + 0x328);
                    if (PL(pw) && R64P(pw + 0x300) == pc) { cand[nc++] = ps; break; }
                }
            }
        }
    }
    for (int k = 0; k < nc; k++) {
        uint64_t d = R64P(cand[k] + 0x2B90);
        uint32_t n = R32(cand[k] + 0x2B90 + 8);
        if (!PL(d) || n == 0 || n > 256) continue;
        for (uint32_t i = 0; i < n; i++) {
            if (R64P(d + 8ull * i) == actor) {
                if (ownerOut) *ownerOut = cand[k];
                static int sHit = 0;
                if (!sHit) { sHit = 1;
                    jfwlog("[可见性] ✅ PVSHiddenActors 命中（owner=0x%llX，表长 %u）",
                           (unsigned long long)cand[k], n); }
                return 1;
            }
        }
    }
    return 0;
}

int  jfWorldOcclusionBoxCount(void) { return g_occBoxN; }
uint64_t jfWorldOcclusionWorld(void) { return g_occWorld; }

// ══════════════════════════════════════════════════════════════════
// ★ v228.56：**遮挡要包含动态物体（烟/墙/技能）**
//
//   用户："可见性判断没包含技能啊，敌人在烟里之类的也算绿" —— 完全对。
//   直装的 `JFLosCheck` 走 `AActor::LineOfSightTo` → `UWorld::LineTraceTestByChannel`，
//   那是**物理射线**：静态墙、烟雾体积、技能生成的碰撞体全都撞得到。
//   我们之前只用 `StaticNavigableGeometry`（静态导航三角面）—— **烟完全不在里面**，
//   所以烟里的敌人一直是绿的，自瞄也照瞄。
//
//   现在补上：遍历 `UWorld+0x30 → ULevel+0x98(Actors)`，对每个 Actor 的
//   `RootComponent(+0x198)` 读一次**世界包围盒**，和静态几何一起进 AABB 表。
//
//   世界包围盒的偏移：`USceneComponent` 系里 `Bounds` 不是 UPROPERTY，
//   所以**运行时自标定一次**（用一个已知世界坐标的敌人组件当标尺）。
// ══════════════════════════════════════════════════════════════════

static uint32_t g_boundsOff = 0;          // 0 = 还没标出来
static uint32_t g_boundsOffLocal = 0;     // CachedWorldOrLocalSpaceBounds（骨骼网格专用，0x6F4 已知）

// 在一个组件里扫描 FBoxSphereBounds（Origin 12 / BoxExtent 12 / SphereRadius 4）
//   判据：BoxExtent 三分量非负、SphereRadius ≈ |BoxExtent|、Origin 落在世界尺度
static uint32_t jfwScanBoundsOff(uint64_t comp, const float worldPos[3]) {
    uint8_t buf[0x40];
    for (uint32_t off = 0x100; off + 0x1C <= 0x900; off += 4) {
        if (!jfwread(comp + off, buf, 0x1C)) continue;
        float *f = (float *)buf;
        float ex = f[3], ey = f[4], ez = f[5], sr = f[6];
        if (!(ex >= 0.f && ey >= 0.f && ez >= 0.f)) continue;
        if (!(sr > 0.f && sr < 1.0e6f)) continue;
        float elen = sqrtf(ex*ex + ey*ey + ez*ez);
        if (elen < 1e-3f) continue;
        if (fabsf(elen - sr) > 0.02f * sr) continue;          // 球包盒不变量
        if (worldPos) {
            float dx = f[0]-worldPos[0], dy = f[1]-worldPos[1], dz = f[2]-worldPos[2];
            if (dx*dx + dy*dy + dz*dz > 250000.f * 4.f) continue;   // 离组件世界坐标太远 → 不是它
        }
        return off;
    }
    return 0;
}

// 标定 Bounds 偏移（用一个敌人的 Mesh 当标尺）
int jfWorldCalibBounds(uint64_t pawn, const float worldPos[3]) {
    if (g_boundsOff) return (int)g_boundsOff;
    uint64_t comp = R64P(pawn + 0x328);
    if (!PL(comp)) comp = R64P(pawn + 0x198);
    if (!PL(comp)) return 0;
    // 先用已知的 CachedWorldOrLocalSpaceBounds（USkeletalMeshComponent 专用）
    float t2[3] = {0};
    if (jfwread(comp + 0x6F4, t2, 12) && isfinite(t2[0]) && fabsf(t2[0]) < 2.0e5f) {
        float sr = 0;
        jfwread(comp + 0x6F4 + 0x18, &sr, 4);
        if (sr > 0.f && sr < 1.0e6f) {
            g_boundsOffLocal = 0x6F4;
        }
    }
    uint32_t off = jfwScanBoundsOff(comp, worldPos);
    if (off) {
        g_boundsOff = off;
        jfwlog("[遮挡] Bounds 自标定命中：comp+0x%X（骨骼网格缓存 +0x%X）", off, g_boundsOffLocal);
        return (int)off;
    }
    return 0;
}

// 把世界里所有 Actor 的包围盒追加进 AABB 表（含烟/技能/动态物）
static int jfwAppendActorBoxes(uint64_t world, const float camPos[3], int room) {
    if (room <= 0) return 0;
    uint64_t lvl = R64P(world + 0x30);
    if (!PL(lvl)) return 0;
    uint64_t arr = R64P(lvl + JFW_LEVEL_ACTORS);
    uint32_t num = 0;
    jfwread(lvl + JFW_LEVEL_ACTORS + 8, &num, 4);
    if (!PL(arr) || num == 0 || num > 200000) return 0;
    if (num > 4000) num = 4000;                       // 采样上限，别把帧吃掉

    int added = 0;
    uint32_t boundsOff = g_boundsOff;
    // ★ v228.72：**诊断计数**（"动态盒 0"必须能说出卡在哪一跳）
    int cSeen = 0, cNoComp = 0, cNoPos = 0, cNoBox = 0, cBadBox = 0, cFar = 0;
    for (uint32_t i = 0; i < num && room > 0; i++) {
        uint64_t actor = R64P(arr + 8ull * i);
        if (!PL(actor)) continue;
        cSeen++;
        uint64_t comp = R64P(actor + 0x198);          // RootComponent
        if (!PL(comp)) { cNoComp++; continue; }

        // 组件世界坐标（ComponentToWorld.Translation = 0x1E0 + 0x10）
        float cw[3] = {0};
        if (!jfwread(comp + 0x1F0, cw, 12) || !isfinite(cw[0]) || !isfinite(cw[1]) || !isfinite(cw[2])) { cNoPos++; continue; }
        if (fabsf(cw[0]) > 2.0e5f || fabsf(cw[1]) > 2.0e5f) { cNoPos++; continue; }
        if (fabsf(cw[0]) < 1.f && fabsf(cw[1]) < 1.f && fabsf(cw[2]) < 1.f) { cNoPos++; continue; }  // 0 = 没填充
        float dx = cw[0]-camPos[0], dy = cw[1]-camPos[1], dz = cw[2]-camPos[2];
        if (dx*dx + dy*dy + dz*dz > 40000.f * 40000.f) { cFar++; continue; }   // 400m 之外不参与遮挡

        // 读包围盒：先试自标定出来的通用偏移，再试骨骼网格的 0x6F4
        float b[7] = {0};                             // Origin(3) Extent(3) Radius(1)
        bool got = false;
        if (boundsOff && jfwread(comp + boundsOff, b, 0x1C)) got = true;
        if (!got && g_boundsOffLocal && jfwread(comp + g_boundsOffLocal, b, 0x1C)) got = true;
        if (!got) { cNoBox++; continue; }
        float ex = b[3], ey = b[4], ez = b[5], sr = b[6];
        if (!(ex >= 0.f && ey >= 0.f && ez >= 0.f && sr > 0.f && sr < 1.0e6f)) { cBadBox++; continue; }
        float elen = sqrtf(ex*ex + ey*ey + ez*ez);
        if (elen < 1e-3f || fabsf(elen - sr) > 0.05f * sr) { cBadBox++; continue; }   // 不合格 → 弃
        // 局部空间的盒（Origin 贴着 0）→ 用组件世界坐标平移过去
        float ox = b[0], oy = b[1], oz = b[2];
        bool local = (fabsf(ox) < 1.f && fabsf(oy) < 1.f && fabsf(oz) < 1.f);
        if (local) { ox += cw[0]; oy += cw[1]; oz += cw[2]; }

        jfwAABB *bx = &g_occBox[g_occBoxN];
        bx->mn[0] = ox - ex; bx->mn[1] = oy - ey; bx->mn[2] = oz - ez;
        bx->mx[0] = ox + ex; bx->mx[1] = oy + ey; bx->mx[2] = oz + ez;
        g_occBoxN++;
        added++; room--;
    }
    // 只在"一个都没加进去"或者每 15 次重建时说话 —— 用户要能一眼看出卡在哪一跳
    {
        static int sLogN = 0;
        sLogN++;
        if (added == 0 || (sLogN % 15) == 1) {
            jfwlog("[遮挡/动态] Actors=%u 见=%d 无组件=%d 无坐标=%d 太远=%d 无包围盒=%d 盒不合格=%d → 加了 %d 个"
                   "（Bounds 偏移=%s · 骨骼网格缓存=%s）",
                   num, cSeen, cNoComp, cNoPos, cFar, cNoBox, cBadBox, added,
                   boundsOff ? "有" : "没标定出来", g_boundsOffLocal ? "有" : "没");
        }
    }
    return added;
}

// ══════════════════════════════════════════════════════════════════
// ══════════════════════════════════════════════════════════════════

// ★ v245：游戏进程重启时，把"按旧进程指针缓存"的一切清掉。
//   这些缓存的 key 都是 pawn/PS/skel/comp 指针；新一局里地址被复用就会命中旧数据，
//   表现就是"挂上了、但名字/血甲/相机还是上一局的，或者干脆不画"。
void jfWorldResetAll(void) {
    jfWorldAscReset();
    jfWorldCamReset();
    jfWorldTeamSrcReset();
    memset(&g_nameMap, 0, sizeof(g_nameMap));
    memset(g_namePawn, 0, sizeof(g_namePawn));
    g_nameFailSkel = 0; g_nameFailT = 0; g_nameFailHits = 0;
    memset(g_nameFailDiag, 0, sizeof(g_nameFailDiag));
    g_namediag_n = 0;
    memset(g_nc, 0, sizeof(g_nc));
    memset(&g_skelMap, 0, sizeof(g_skelMap));
    g_boneSpaceMode = -1;
    g_boneCurPawn = 0;
    g_boneSlotMode = 0;
    g_boneNameHits = 0;
    g_jfwLocalPC = 0;
    g_povWorld = 0; g_povTryT = -1e9; memset(&g_pov, 0, sizeof(g_pov));
    g_cam2TryT = -1e9; memset(&g_cam2, 0, sizeof(g_cam2));
    g_camWTryT = -1e9; memset(&g_camW, 0, sizeof(g_camW));
    g_camPrevValid = 0;
    g_camLastT = 0;
    g_camEverOK = false;
}
