#import <Foundation/Foundation.h>
//
//  JFWorld.h  （v132 —— 世界/玩家链：照抄 tgpa_wrapper 的取址与校验）
//
//  为什么有这一层：
//    v131 之前是「读 GWorld 全局槽 → 读 +0x1C0 当 GameState → 读 +0x2E0/+0x2E8」，
//    只要 +0x1C0 是 0 就整条断掉，而且日志只说"无效"，没法判断是槽错了、
//    偏移错了、还是场景不对（大厅/后台）。
//
//  这一层做的事：
//    1. 从**游戏自己的指令**里现算 GWorld 槽（ADRP+LDR 解码），槽和字段偏移都不是硬编码
//    2. 每个候选世界都用「两套指纹」打分：相机链（6 跳 + FOV 值域）和玩家数组（Num + 元素形态）
//    3. 偏移对不上就**自标定**：在 world 前 0x800 字节里找"哪个字段后面挂着一个玩家数组"
//    4. 读玩家按外挂的规矩来：整段快照 + 复查，再逐元素取字段
//    5. 一线诊断：`jfWorldStructProbe` 把"世界长什么样"整段 dump 出来，
//       一次上机就能拿够数据，不用反复装包
//
//  本文件是**纯 C**：主机端单测（tools/world_test.c）和设备端共用同一份逻辑，
//  区别只在读函数（jfWorldSetReader）。
//

#ifndef JFWorld_h
#define JFWorld_h

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define JFW_MAX_PLAYERS   32
#define JFW_MAX_ARRAY     512      // 外挂自己的上限：Actors.Num <= 512

// ── 玩家（和 JFInternal.h 里 JFESP 用的结构完全一致，所以放在这里当唯一定义） ──
typedef struct {
    int   valid;
    int   team;       // CampID
    int   agent;      // AgentID
    int   weaponId;
    int   isBot;
    int   local;      // 是不是自己
    float hp, hpMax, shield, shieldMax;
    float pos[3];
    char  name[64];
    uint64_t pawn;    // 这个玩家 Pawn 的地址（骨骼探测要用，v153）
    // ★ v227.1：玩家数据链专用（只读内存、不调游戏函数）
    uint64_t asc;     // 解析到的 AbilitySystemComponent（0 = 没找到）
    int   ascSrc;     // 来源：1=Pawn+0x6E8 / 2=PawnStateComp+0x14E8 / 3=PlayerState+0x2E8 / 4=OwnedComponents 扫描
    int   hpOk;       // 1 = 血量**真的**读到了（MaxHP ∈ [1,10000]），0 = 读不到（严禁据此判死）
    int   dead;       // 1 = 判死（hpOk && hp<=0.01，或 PawnState 枚举「学到过」的死亡值）
    // ★ v228.0：**被瞄预警** —— 这个敌人的朝向是不是正对着我
    int   aimingAtMe; // 1 = 他的视线（ControlRotation）指向我
    float aimOffDeg;  // 他的视线与"他→我"方向的夹角（度，0 = 正对着我）
} JFPlayerData;

// ── 读函数注入 ───────────────────────────────────────────────────────
// 设备端：JFCore 注册一个「jfMemRead 的包装」（会自己切目标 vm_map）
// 主机端：world_test.c 注册一个「假地址空间」的读函数
typedef bool (*JFWorldReadFn)(uint64_t va, void *buf, size_t len);
typedef void (*JFWorldLogFn)(const char *msg);

/// 最近一次相机链读到的本地 PlayerController（视线检测要用）
uint64_t jfWorldLocalPC(void);
/// ★ v224.7：从 PlayerController 直接读相机（不需要 GameState / PlayerArray）
int  jfWorldCameraFromPC(uint64_t pc, float loc[3], float rot[3], float *fov);

// ── 骨骼（v213.20：照直装版 esp.mm ReadBones 的实证链路原样搬） ──────────
//   Pawn+0x328(Mesh) → comp+0x820 = 骨骼数组基址
//   第 i 根骨 = base + kUE4Bone[i]*0x30 + 0x10  （局部位置）
//   世界坐标 = comp+0x1F0(Translation) + Rotate(comp+0x1E0(FQuat), local*Scale)
//   返回读到的根数（0 = 这一帧读不到）
int jfWorldReadBones(uint64_t pawn, float out[19][3]);
void jfWorldSetCloudOffsets(uint32_t boneSpace, uint32_t weaponOff);

// ★ v307：全量云端偏移（28 项）。本地不再自带任何可用偏移，全部由服务端下发。
void      jfWorldSetCloudOffsetTable(NSDictionary *tbl);
uint32_t  jfWorldCloudOff(const char *name);
int       jfWorldCloudOffsetCount(void);       // 已到几项
BOOL      jfWorldCloudReady(void);             // 28 项全到才 YES
NSString *jfWorldCloudMissingList(void);       // 缺哪几项
int jfWorldBoneSlotMode(void);
/// ★ v229.5：名字认槽命中数（0..18）—— 直接显示在宿主统计行
int jfWorldBoneNameHits(void);
/// ★ v230.10：认名失败原因（给 UI 打一次）
void jfWorldBoneNameDiag(char *out, int cap);
/// ★ v230.30：本地玩家链（相机）断点诊断
void jfWorldLocalDiag(char *out, int cap);
/// ★ v228.2：把某个 Pawn 的骨骼 索引→名字→parent 打出来（一次就够，用来定死 kSeg）
int jfWorldDumpBoneNames(uint64_t pawn, char *out, size_t cap);
/// ★ v228.2：当前胶囊半高（cm，蹲下会变小）+ 半径
float jfWorldCapsuleHalf(uint64_t pawn, float *radiusOut);
/// ★ v228.10：骨骼读取 + "是否退化成一堆默认值"判定（0 = 不可用，请保留旧骨骼）
int jfWorldReadBonesChecked(uint64_t pawn, float out[19][3], char *why, size_t whyCap);
/// ★ v217.6 骨骼诊断：上一次读骨骼每一跳读到了什么（comp / 骨数组 / 首骨 / 组件位置）
void jfWorldBoneDiag(char *out, int cap);
/// ★ v219.1 骨骼索引表几何自检：1=像人形（头最高、身高 90~300）；0=可疑，why 里给 19 个 z
int  jfWorldBoneSelfCheck(const float bones[19][3], char *why, int cap);

// ── 零注入可见性：LastRenderTimeOnScreen 探针（v213.32）──────────────────
//  依据 04_文档/阿波罗可见性真相.md 的「路 B」：
//    被墙挡住 / 被剔除的网格，引擎不再刷新它的"上屏时间"，
//    于是 (最新上屏时间 − 它的上屏时间) 会随帧数变大 → 这就是"看不见"。
//  为什么不用 0x71A1AE0（AActor::LineOfSightTo）：那是**游戏进程里的函数**，
//    宿主/零注入模式没有 RemoteCall，建通道会把游戏打死（jf_run 3.log 实锤）。
//    这条路全程只读内存，一次函数都不调。
//  代价：偏移要一次性标定（组件里哪个 float 是上屏时间）。标定失败就老实全可见。
//
//  jfWorldLRTStart      : 开始（或重启）标定   → 返回 1 已就绪（用上次的）/ 0 标定中
//  jfWorldLRTStep       : 每帧喂一次候选 Pawn  → 1=就绪 0=还在标定 -1=放弃（已放弃过）
//  jfWorldLRTOff        : 标定出来的偏移（0 = 没标定出来）
//  jfWorldLRTNow        : 当前"最新上屏时间"（诊断用）
//  jfWorldLRTSeen       : 给一组 Pawn 判可见 → 1=判定完成 0=判不了；outVis[i]=1/0
/// ★ v213.42：真可见性 —— 引擎自己的 bRecentlyRendered（组件+0x770）+ bHiddenInGame（+0x250）
///   返回 1=可见 0=不可见 -1=读不出来
int jfWorldVisibleFlag(uint64_t pawn);
/// ★ v228.20：相机"曾经读到过"（判主菜单/空世界用）
bool jfCamEverOK(void);
void jfCamEverReset(void);
/// ★ v228.3：纯内存可见性（1 可见 / 0 不可见 / -1 未知）。worldTime = world+0x680
int jfWorldVisibility(uint64_t pawn, float worldTime, char *why, size_t whyCap);
/// ★ v228.39：当前世界（可见性要用 GameState+0x2F4 的 ReplicatedWorldTimeSeconds）
void     jfWorldSetCurWorld(uint64_t w);
/// ★ v228.40：关卡遮挡链路探针（UWorld+0x30→ULevel · +0x98 Actors · +0x1B8 静态导航几何）
///   返回 1 = 自检通过（Actors 元素的 Outer 指回 ULevel）
int jfWorldLevelProbe(uint64_t world, char *out, size_t cap);
/// ★ v228.55：**自己算视线遮挡**（只有我看得到才算可见）。
///   数据源：`ULevel::StaticNavigableGeometry(+0x1B8)` 的静态三角面 → AABB 列表。
///   ⚠️ `comp+0x358(LastRenderTime)` 是**场景级**的（谁看到都会刷新），
///   只能答"有没有被任何人渲染"，不能答"我能不能看到他"。
int  jfWorldBuildOcclusion(uint64_t world, char *why, size_t whyCap);
/// ★ v228.56：带相机位置的版本 —— 会**追加动态物体（烟/技能）的包围盒**
int  jfWorldBuildOcclusionAt(uint64_t world, const float camPos[3], char *why, size_t whyCap);
/// ★ v228.56：标定组件的世界包围盒偏移（用一个敌人的 Mesh 当标尺，一次就够）
int  jfWorldCalibBounds(uint64_t pawn, const float worldPos[3]);
/// 相机→目标 的线段是否被静态几何挡住：1 = 被挡
int  jfWorldOccluded(const float from[3], const float to[3]);
int  jfWorldOcclusionBoxCount(void);
uint64_t jfWorldFindLocalPCByPCM(uint64_t world, uint64_t *pawnOut);
uint32_t jfWorldFindLevelActors(uint64_t lvl, char *why, size_t whyCap);
int  jfWorldPVSHiddenContains(uint64_t actor, uint64_t *ownerOut);
uint64_t jfWorldOcclusionWorld(void);
uint64_t jfWorldCurWorld(void);

void    jfWorldLRTStart(void);
int     jfWorldLRTStep(const uint64_t *pawns, int n);

// ★ v214.0：可见性 v2（世界时钟锚定 SceneProxy::LastRenderTimeOnScreen）
//   jfWorldV2Step : 每帧喂一次候选 Pawn → 1=就绪 0=标定中 -1=放弃（30 秒后自动重试）
int  jfWorldV2Step(const uint64_t *pawns, int n);
int  jfWorldV2Seen(const uint64_t *pawns, int n, int *outVis);
void jfWorldV2Start(uint64_t world);
uint64_t jfWorldV2World(void);
uint32_t jfWorldV2COff(void);
uint32_t jfWorldV2POff(void);
float    jfWorldV2Now(void);
int      jfWorldV2State(void);
uint32_t jfWorldLRTOff(void);
int     jfWorldLRTIsDouble(void);
float   jfWorldLRTNow(void);
int     jfWorldLRTSeen(const uint64_t *pawns, int n, int *outVis);

/// ★ v218.5：按 FString{Data@0,Num@8} 语义读名字（UTF-16），返回 UTF-8 字节数，0=失败/空
int jfWorldReadNameFString(uint64_t field, char *out, int cap);

/// ★ v218.4：重新判定"队伍用哪个字段"（TeamID 0x4B8 / CampID 0x4C0）。换世界/换模式时调一次。
void jfWorldTeamSrcReset(void);

/// ★ v254：自己手持武器 ID（0 = 没读到/没武器）
int jfWorldLocalWeaponId(void);

/// ★ v245：游戏进程重启（同一次提权）时清掉所有"按旧进程指针缓存"的东西：
/// ASC 缓存、名字槽、骨骼映射、相机缓存、本地 PC/pawn、队伍字段。不清就会
/// "挂上了但读到的还是上一局的人/相机"，也就是第二次进游戏不绘制。
void jfWorldResetAll(void);
/// ★ v221.4：当前选中的队伍字段来源（0=未定 1=TeamID 0x4B8 2=CampID 0x4C0）
int  jfWorldTeamSrc(void);
/// ★ v222.9：GWorld 槽可能是加密指针 —— 按 tgpa 的 Queen_DecryptSecurePointer 复刻解密。
/// 入参是**槽的地址**（mainBase+off）。返回 YES 表示解出非 0；flagOut = 槽 +0xA0 的 bit0。
/// ★ v223.0：**不经过 UWorld 的相机链**（PlayerState+0x328 → Pawn+0x300 → Ctrl+0x360 → +0x340）
int  jfWorldCameraFromPawn(uint64_t pawn, float loc[3], float rot[3], float *fov, char *why, size_t whyCap);
/// 只要角度：AController::ControlRotation(+0x330)，大厅/观战也有值
int  jfWorldControlRotation(uint64_t pawn, float rot[3]);
/// ★ v224.6：读 UWorld->GameState，并对指针做 PAC strip（带签名指针必须剥掉高位签名）
uint64_t jfWorldGameStateStripped(uint64_t world);
/// ★ v224.8：解引用 + PAC strip（GWorld 加密单元解出的是 cell 指针，`*(u64*)cell` 才是 UWorld）
uint64_t jfWorldDeref(uint64_t cell);

// ★ v227.5：**全槽全候选枚举**（一次把所有可能的世界都算出来，交给调用方按玩家数排序选）。
//   为什么必须这样：实机每局的堆布局都在变，任何"单一判据"都会在某一局误杀真世界。
//   枚举 + 按"玩家数组人数 + 可遍历性"排序，是唯一不依赖运气的选择方式。
typedef struct {
    uint64_t slotAddr;      // 槽绝对地址
    uint32_t slotOff;       // 相对 base
    uint64_t cell;          // slot+0（或 gather 结果）
    uint64_t world;         // 解引用后的 UWorld
    uint64_t gs;            // world+0x1C0
    uint32_t num;           // GameState+0x2E8（PlayerArray.Num）
    uint64_t data;          // GameState+0x2E0
    int      score;         // jfWorldObjScore(world)
    int      traversable;    // 1 = 数组真的能遍历
    int      gsSane;        // 1 = jfWorldGameStateSane 通过
    char     label[24];     // 候选来源
} JFWorldCand;

int jfWorldEnumerate(const uint64_t *slots, const uint32_t *offs, int n,
                     uint64_t mainBase, JFWorldCand *out, int max);
/// ★ v226.9：**槽候选 → UWorld 的唯一归一化入口**。
///   IDA 0x10743b27c `bl sub_10171E354` 返回 cell，0x10743b280 `ldr x8,[x0]` 才取到 UWorld。
///   候选本身是 UObject 就直用；候选 +0 是 UObject（cell）就解引用一次。
///   返回 1 = *outWorld 是 UWorld（*outLabel 说明怎么来的："直用" / "解引用"）。
int jfWorldResolveCandidate(uint64_t cand, uint64_t *outWorld, const char **outLabel);
/// ★ v226.9：世界健康度 —— 2=活（GameState 校验通过）/ 1=活但 GameState 还没复制（+0x1C0==0，**必须保留**）/ 0=死
int jfWorldHealth(uint64_t world);
/// ★ v226.2：UObject 硬判据（vtable 必须在 __DATA,__const）
bool jfWorldIsUObject(uint64_t obj);
/// ★ v227.2：UWorld 识别打分制（≥5 视为像 UWorld；不再一票否决）
int  jfWorldObjScore(uint64_t obj);

/// ★ v226.2：GameState 交叉校验（+0x2C8/+0x2D0/+0x2F4 不能是垃圾）
bool jfWorldGameStateSane(uint64_t gs);
/// ★ v226.4：槽指纹（+0x80 必须是恒等置换表、+0xA0 bit0==1）—— 证明读的是本次进程的真槽
bool jfWorldSlotFingerprintOK(uint64_t slotAddr);

bool jfWorldDecryptSlotPtr(uint64_t slotAddr, uint64_t *out, int *flagOut, int *tblOkOut,
                           uint64_t *maskedOut);

void jfWorldSetReader(JFWorldReadFn fn);
void jfWorldSetLogger(JFWorldLogFn fn);

/// 告诉 JFWorld 主镜像的运行时范围（用来在日志里标"这个指针在镜像里还是堆里"）
void jfWorldSetImageRange(uint64_t base, uint64_t size);

/// vtables 所在的段（CodeV 是 __DATA.__const）。UObject 头校验要靠它：
/// 一个真 UObject 的 vt（+0x00）和 ClassPrivate（+0x10）都必须落在这个区间里。
void jfWorldSetVtableRange(uint64_t base, uint64_t size);

// ── 偏移（运行时可变：自标定会改写） ─────────────────────────────────
extern uint32_t jfwObjOff;    // world -> GameState/Level       默认 0x1C0
extern uint32_t jfwDataOff;   // obj   -> PlayerArray.Data      默认 0x2E0
extern uint32_t jfwNumOff;    // obj   -> PlayerArray.Num       默认 0x2E8
// 备胎布局：外挂 WinkRefreshClassNameCache 里那条 actor 数组（Data +0x1D8 / Num +0x1E0，Num<=512）
extern uint32_t jfwDataOff2;  // world -> 备胎数组.Data         默认 0x1D8
extern uint32_t jfwNumOff2;   // world -> 备胎数组.Num          默认 0x1E0

// ── 诊断块：一次探测的全部证据，JFCore 直接拿去打日志 ────────────────
typedef struct {
    uint64_t slotAddr;    // 全局槽地址（从指令现算出来的）
    uint64_t slotValue;   // 槽里读到的原始值（没做任何修正）
    uint64_t world;       // 判定为 UWorld 的地址
    int      score;       // 0..100
    int      camOK;       // 相机链通过
    float    fov;         // 相机链读到的 FOV（10..180 才认）
    int      objOK;       // world+objOff 是有效指针
    uint64_t obj;         // world+objOff 的值（GameState / Level）
    uint32_t objOff;      // 实际命中的 world 字段偏移（0 = 数组直接挂在 world 上）
    int      uobjOK;      // UObject 头成立（vt/class 落在 vtable 段、FName 小、Outer 非 0）
    uint64_t uobjClass;   // +0x10 ClassPrivate
    uint32_t uobjName;    // +0x18 FNamePrivate 低 32 位
    int      localOK;     // 本地玩家链通（world+0x220 → GI → LocalPlayers → LP → PC）
    int      pawnAlive;   // PC 上挂着 Pawn
    int      pawnSane;    // 而且这个 Pawn 的坐标链读得出有限值（pawn+0x198 → +0x134）
    uint64_t pc;
    uint64_t localPawn;
    uint32_t giDataOff;   // 实际命中的 GI->LocalPlayers.Data 偏移（0x38 或 0x30）
    uint32_t pcOff;       // 实际命中的 LP->PlayerController 偏移（0x30 或 0x28）
    int      arrOK;       // obj+dataOff/numOff 像 TArray
    uint64_t data;
    uint32_t num;
    uint32_t arrDataOff;  // 实际命中的 Data 偏移（0x2E0 或备胎 0x1D8）
    uint32_t arrNumOff;   // 实际命中的 Num 偏移（0x2E8 或备胎 0x1E0）
    int      entriesOK;   // 数组元素里有几个像 PlayerState
    int      pawnOK;      // 这些元素里有几个挂着有效 Pawn
} JFWorldDiag;

void jfWorldDiagReset(JFWorldDiag *d);
/// ★ v227.6：v213 的多指纹投票判据（hits>=2 且必须有硬证据）
bool jfWorldAcceptDiag(const JFWorldDiag *d);

// ── 主入口 ───────────────────────────────────────────────────────────

/// 从游戏自己的指令序列（默认 @+0x49C4850）现算 GWorld 全局槽地址和 world 字段偏移。
/// 返回槽的**运行时地址**；0 = 指纹不匹配（跑的不是这份 build）或读不到。
/// 解出来的 world 字段偏移会写进 *outObjOff（可为 NULL）。
uint64_t jfWorldSlotFromFingerprint(uint64_t mainBase, uint32_t *outObjOff);
/// ★ v225.1：一个槽的 4 个候选（明文 / 48位掩码 / 解密 / 解密+解引用）——
/// v213 就是靠"不赌哪一种、四个都去打分"抓到世界的。返回候选个数。
int jfWorldSlotCandidates(uint64_t slotAddr, uint64_t *out, const char **labels, int maxOut);

/// 便宜版判据（~7 次内核读）：相机链通且 FOV 严格 ∈ (10,180) 才算"这个世界是活的"。
/// 扫描兜底的预筛用它 —— 不要再拿 jfWorldScore 当预筛（那个要跑 4 套数组组合）。
bool jfWorldCameraOK(uint64_t world, float *fov);

/// 给一个候选 world 打分（0 = 不像）。d 可为 NULL。
int jfWorldScore(uint64_t world, JFWorldDiag *d);

/// 按顺序试若干个全局槽；返回得分最高且达标的 world（0 = 全灭）。
/// 达标线（三选一，都是内容判据，不看分数）：
///   相机链 FOV 合法 / 玩家数组成型且至少一个元素像 PlayerState / 本地玩家链通且 Pawn 坐标读得出
uint64_t jfWorldFromSlots(uint64_t mainBase, const uint64_t *slots, int nslots, JFWorldDiag *d);

/// 自标定：在 world 前 0x800 字节里找"哪个字段后面挂着一个可信玩家数组"。
/// **不改全局偏移**，只把结果填进 d（objOff / arrDataOff / arrNumOff）。
/// 返回找到的偏移；-1 = 没找到。
int jfWorldCalibrateObjOff(uint64_t world, JFWorldDiag *d);

/// 验收通过后把布局落地（唯一改 jfw*Off 的入口）。
/// 注意：objOff=0 的意思是"数组直接挂在 world 上"，那种情况**不改** jfwObjOff ——
/// 否则一次误用就会让 0x1C0 主布局永久失效。
void jfWorldAdopt(const JFWorldDiag *d);

/// 只探一个"GameState 候选"对象（绕过 world）：看它 +0x2E0/+0x2E8 是不是玩家数组。
/// 返回元素可信个数（>=1 才算命中）；命中时填 d->obj/data/num。
int jfWorldProbeObj(uint64_t obj, JFWorldDiag *d);

/// 二跳：在 obj+0x00 .. obj+maxOff 里把每个"像指针"的字段当成世界候选打分，返回最高分。
/// 用来找"世界只差一跳"的情况（世界挂在某个容器的成员上）。best/bestOff 回填最高分那个。
int jfWorldBestChild(uint64_t obj, uint32_t maxOff, JFWorldDiag *best, uint32_t *bestOff);

/// 在 obj 的 [0, maxOff) 里找"元素是 UObject（头校验通过）的 TArray"。
/// 这是找 UE4 的 `PersistentLevel->Actors` 的通用办法，不依赖任何 PC 版偏移。
/// 返回命中的 UObject 元素个数；命中时回填 layout。0 = 没找到。
int jfWorldProbeUObjArray(uint64_t obj, uint32_t maxOff,
                          uint32_t *outDataOff, uint32_t *outNumOff,
                          uint64_t *outData, uint32_t *outNum);

/// 用已加载的元素自己反推 team/agent 偏移（0 返回值=没命中）。返回位掩码：1=team 命中，2=agent 命中。
int jfwCalibrateElementFields(const uint64_t *elems, int n, uint32_t *outTeam, uint32_t *outAgent);

/// 读玩家。d 里要有 obj（或 world）。整段快照 + 复查，失败会降级逐元素读。
/// 返回写进 out 的条数（含只读到 team/agent 的）。
int jfWorldPlayers(const JFWorldDiag *d, JFPlayerData *out, int max);
/// ★ v227.1：清 ASC 解析缓存 + PawnState 枚举标定（换局/单测用）
void jfWorldAscReset(void);

/// 本地玩家 Pawn（GI->LocalPlayers[0]->PlayerController->+0x2F8 / +0x348）。
uint64_t jfWorldLocalPawn(uint64_t world);

/// 相机 POV：Location(0,12B) / Rotation(0x18,12B) / FOV(0x24,4B)。
bool jfWorldCamera(uint64_t world, float loc[3], float rot[3], float *fov);

/// ★ v217.6 精确相机链（直装 GetCamera 的 5 跳，偏移写死、不猜）：
///   UWorld+0x220 → GI+0x38 → [0]+0x30 → PC+0x360 → PCM+0x340/0x21E0 +0x10
///   返回 1 = 成功；0 = 失败，并把"断在第几跳、每一跳读到什么"写进 jfWorldCamDiag。
int  jfWorldCameraTrace(uint64_t world, float loc[3], float rot[3], float *fov);
void jfWorldCamDiag(char *out, int cap);
/// ★ v227.0 **相机验收闸（唯一判据）**：loc 非全 0 / |loc|≤2e6 / pitch±89 / yaw±360 /
///   |roll|≤20 / FOV∈[30,150]。设备端链、主机端单测、ESP 绘制三处共用同一份。
bool jfWorldCamAccept(const float loc[3], const float rot[3], float fov);
/// AspectRatio 单独判：0 = 未初始化（放行），非 0 必须 ∈[0.4,4]
bool jfWorldCamAcceptAR(float ar);
/// ★ v227.0 **取相机优先级链**：①PC+0x360→PCM+0x350 ②PCM+0x21F0 ③world链
///   ④pawn链 ⑤ControlRotation。返回 1..5 = 命中层，0 = 全失败（why 写每层原因）。
int  jfWorldCameraChain(uint64_t world, float loc[3], float rot[3], float *fov,
                        char *why, size_t whyCap);
/// 上次命中的层（1..5）
int  jfWorldCameraLayer(void);
/// ★ v227.0 换世界/换局时清相机缓存（PC 缓存 + 上一帧真相机 + diag）
void jfWorldCamReset(void);
/// 上次"被接受过"的真相机（3 秒内有效）——⑤ 的 loc 只能用它，绝不用 (0,0,0)
bool jfWorldCamLastGood(float loc[3], float rot[3], float *fov);
/// ★ v219.5 相机链"同址重读"统计：hit=重读救回来的次数，tried=重读次数
void jfWorldCamRetryStats(uint64_t *hit, uint64_t *tried);
/// ★ v219.6 玩家数组快照统计：ok=成功次数，abort=作废次数（换局/通道抖），retry=重读次数
void jfWorldSnapStats(uint64_t *ok, uint64_t *abort, uint64_t *retry);
/// 相机老启发式（自标定/扫形状）开关，默认 0=关（关掉才不会拿假相机画乱框）
void jfWorldCamFallback(int on);
/// ★ v220.1 能力清单（一行）：说明哪些子系统实际在跑、哪些已停用
void jfWorldCapabilities(char *out, int cap);

/// 上一次 jfWorldCamera 命中的是哪个候选：1 = 当前帧(0x350)、2 = 上一帧(0x21F0)、
/// 3 = 备胎(0x21E8)、0 = 没读到。日志里带上它，就知道相机新不新。
int  jfWorldCameraSrc(void);

// ── 诊断 ─────────────────────────────────────────────────────────────

/// 把 va 起 n 个 qword 打成一行行 "va: v0 v1 ..."（每行 4 个）。
/// 返回写进 out 的字符串长度（截断也会返回实际长度）。
int jfWorldDumpQwords(uint64_t va, int n, char *out, size_t cap);

/// ★ 布局自发现：把 world 从头扫到 0x2000，凡是"后面挂着一个可信数组"或
/// "后面挂着一条能走到相机的链"的字段全部列出来。
/// 这是"一次上机拿够数据"的核心：就算所有常量都错，这一份 dump 也能让人离线定下来。
int jfWorldStructProbe(uint64_t world, char *out, size_t cap);

/// UTF-16LE（UE FString，最多 32 个 wchar）→ UTF-8。返回写入字节数（不含结尾 0）。
int jfWorldU16ToUtf8(const uint16_t *src, int maxChars, char *dst, int dstCap);

/// 把"读玩家"阶段攒下的名字诊断重新打印一遍（dumpPlayers 之后调用，保证用户看得见）
void jfWorldReplayNameDiag(void);

#ifdef __cplusplus
}
#endif

// ── ★ v218.6：槽值 → 是否采用世界的**纯判定** ────────────────────────
//   规则（和 JFCore 里那颗"真世界闸门"完全一致，但不再依赖任何 ObjC 状态，可以单测）：
//     · 数组 Num 离谱(>256)            → 拒绝（假世界，日志里 874299392 那种）
//     · 相机链通                       → 采用（硬指纹，直装 GetCamera 的标准）
//     · 数组 Num ∈ [1,64] 且有能读条目 → 采用
//     · 额外校验(validateUWorld)通过    → 采用
//     · 有 UObject 头但上面都不通       → **再看一帧**（换图那一瞬间世界还没成型，
//                                       不能立刻拉黑 5 秒，否则就是"换图后几秒没框"）
//     · 其余                           → 拒绝
typedef enum {
    JFW_PICK_REJECT = 0,
    JFW_PICK_ACCEPT = 1,
    JFW_PICK_WAIT   = 2,
} jfwPick;

static inline jfwPick jfWorldPickFromDiag(const JFWorldDiag *d, int validateOK) {
    if (!d) return JFW_PICK_REJECT;
    if (d->arrOK && d->num > 256) return JFW_PICK_REJECT;
    if (d->camOK) return JFW_PICK_ACCEPT;
    if (d->arrOK && d->num >= 1 && d->num <= 64 && d->entriesOK > 0) return JFW_PICK_ACCEPT;
    if (validateOK) return JFW_PICK_ACCEPT;
    if (d->uobjOK) return JFW_PICK_WAIT;
    return JFW_PICK_REJECT;
}



// ── ★ v220.9：验收自检的**判定规则**（纯函数，可主机端单测）─────────────
//   JFCore 只负责"采集数据"，判定全部在这里，这样自检本身不会误判也能被测到。
typedef struct {
    int      ready;          // 起爆就绪
    int      attached;       // 挂上游戏进程
    int      mainBaseOK;     // 主镜像基址已定位
    int      memReady;       // 读通道就绪
    uint64_t world;          // UWorld
    int      camOK;          // 精确相机链通
    float    fov;            // 读到的 FOV
    int      players;        // 读到几条
    int      withPawn;       // 其中有 Pawn 的条数
    int      withHp;         // 其中 hpMax>1 的条数
    int      withName;       // 其中有名字的条数
    int      hpBad;          // hp > hpMax*1.5 的条数（只统计 withHp）
    int      boneCount;      // 骨骼读到几根
    int      boneGeomOK;     // 骨索引几何自检 1=通过
    int      hostRegistered; // 悬浮球/宿主已注册
    int      hostReady;      // 宿主画布就绪
} JFAcceptInput;

enum {
    JF_ACC_READY = 0,
    JF_ACC_ATTACHED,
    JF_ACC_MEM,
    JF_ACC_WORLD,
    JF_ACC_CAMERA,
    JF_ACC_PLAYERS,
    JF_ACC_PAWN,
    JF_ACC_HP,
    JF_ACC_HP_SANE,
    JF_ACC_NAME,
    JF_ACC_BONES,
    JF_ACC_BONE_GEOM,
    JF_ACC_HOST_REG,
    JF_ACC_HOST_READY,
    JF_ACC_ITEMS
};

/// 把输入按规则算成 pass[0..JF_ACC_ITEMS-1]（1=通过 0=失败）。
static inline void jfAcceptEvaluate(const JFAcceptInput *in, int pass[JF_ACC_ITEMS]) {
    for (int i = 0; i < JF_ACC_ITEMS; i++) pass[i] = 0;
    if (!in) return;
    pass[JF_ACC_READY]      = in->ready ? 1 : 0;
    pass[JF_ACC_ATTACHED]   = (in->attached && in->mainBaseOK) ? 1 : 0;
    pass[JF_ACC_MEM]        = in->memReady ? 1 : 0;
    pass[JF_ACC_WORLD]      = in->world ? 1 : 0;
    pass[JF_ACC_CAMERA]     = (in->camOK && in->fov > 10.0f && in->fov < 180.0f) ? 1 : 0;
    pass[JF_ACC_PLAYERS]    = (in->players > 0) ? 1 : 0;
    pass[JF_ACC_PAWN]       = (in->withPawn > 0) ? 1 : 0;
    pass[JF_ACC_HP]         = (in->withHp > 0) ? 1 : 0;
    // 没有一个人的 hp 可读时，这一项不算失败（大厅/刚进场本来就没有）
    pass[JF_ACC_HP_SANE]    = (in->withHp <= 0) ? 1 : (in->hpBad == 0 ? 1 : 0);
    pass[JF_ACC_NAME]       = (in->withName > 0) ? 1 : 0;
    pass[JF_ACC_BONES]      = (in->boneCount > 6) ? 1 : 0;
    pass[JF_ACC_BONE_GEOM]  = (in->boneCount > 6 && in->boneGeomOK == 1) ? 1 : 0;
    pass[JF_ACC_HOST_REG]   = in->hostRegistered ? 1 : 0;
    pass[JF_ACC_HOST_READY] = in->hostReady ? 1 : 0;
}

#endif /* JFWorld_h */
void jfWorldBonesForget(void);
