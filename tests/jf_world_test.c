//
//  tests/jf_world_test.c  —— 主机端（macOS）单测：用假地址空间喂 JFWorld.m
//
//  目的：不连手机、不进游戏，也能验证「相机 5 跳 / 玩家数组 / 骨骼三条链」
//        是不是按 IDA 反射表里那些偏移在走。改完偏移先跑这个，过了再上机。
//
//  编译运行：
//      clang -std=gnu11 -O1 -I.. jf_world_test.c ../JFWorld.m -o /tmp/jfwt -lm && /tmp/jfwt
//
//  假内存布局（全部落在 [0x10000000, 0x10100000) 这一块 1MB 里）：
//      world 0x10000000   +0x1C0 → GameState 0x10000100
//                         +0x220 → GameInstance 0x10000200
//      GI    +0x38  → LocalPlayers.Data 0x10000300（第 0 项 = LP 0x10000400）
//      LP    +0x30  → PlayerController 0x10000500
//      PC    +0x360 → PlayerCameraManager 0x10000600
//      PCM   +0x340 +0x10 → POV（loc/rot/fov 在 +0x00/+0x18/+0x24）
//      GameState +0x2E0/ +0x2E8 → PlayerArray（2 条）
//      PlayerState +0x4C0 team / +0x4CC agent / +0x3A0 FString 名字 / +0x4E8 Pawn
//      Pawn +0x198 RootComponent → +0x134 坐标；+0x328 Mesh → +0x820 骨数组
//
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdbool.h>
#include <math.h>

#include "JFWorld.h"
#include "JFProj.h"

// ── 假地址空间 ───────────────────────────────────────────────────────
// 注意：JFWorld 的指针判据是「0x100000000 <= p < 0x8000000000 且不在 [0x1000000000,0x7000000000)」
//（外挂 WinkMemoryAddressLooksValid 原样），所以假地址空间必须落在这个窗口里。
#define FAKE_BASE 0x800000000ULL
#define FAKE_SIZE 0x28000ULL   // ★ v227.0：扩容到 0x28000，给相机链用例的 CTRL(0x20000)/PCM2(0x21000) 留位置
static uint8_t *s_mem;

// ★ 模拟"读通道抖一下"：对指定地址的前 N 次读直接失败
static uint64_t s_failOnceAddr = 0;
static int      s_failOnceLeft = 0;

static bool fake_rd(uint64_t va, void *buf, size_t len) {
    if (!s_mem || va < FAKE_BASE || len == 0) return false;
    if (s_failOnceLeft > 0 && va == s_failOnceAddr) {
        s_failOnceLeft--;
        return false;                       // 这一次读失败，重读会成功
    }
    uint64_t off = va - FAKE_BASE;
    if (off + len > FAKE_SIZE) return false;
    memcpy(buf, s_mem + off, len);
    return true;
}

static void put64(uint64_t va, uint64_t v) { memcpy(s_mem + (va - FAKE_BASE), &v, 8); }
static void put32(uint64_t va, uint32_t v) { memcpy(s_mem + (va - FAKE_BASE), &v, 4); }
static void putf(uint64_t va, float v)     { memcpy(s_mem + (va - FAKE_BASE), &v, 4); }
static void putf3(uint64_t va, float a, float b, float c) { putf(va, a); putf(va + 4, b); putf(va + 8, c); }

#define OFF(p, o) ((p) + (uint64_t)(o))

static int g_fail = 0;
#define CHECK(cond, fmt, ...) do { \
    if (cond) { printf("  ✅ " fmt "\n", ##__VA_ARGS__); } \
    else { printf("  ❌ " fmt "  (%s:%d)\n", ##__VA_ARGS__, __FILE__, __LINE__); g_fail++; } \
} while (0)

// 固定地址（都相对 FAKE_BASE，各自留足 0x2000~0x3000 的空间，避免对象互相压）
#define B(n) (FAKE_BASE + (uint64_t)(n))
#define W       B(0x00000)
#define GS      B(0x01000)
#define GI      B(0x02000)
#define LPDATA  B(0x03000)
#define LP      B(0x04000)
#define PC      B(0x05000)
#define PCM     B(0x06000)          // PCM 要用到 +0x2200
#define POV     (PCM + 0x340 + 0x10)
#define PS0     B(0x09000)
#define PS1     B(0x0B000)
#define ARRDATA B(0x0D000)
#define PAWN0   B(0x0E000)
#define PAWN1   B(0x10000)
#define ROOT0   B(0x12000)
#define MESH0   B(0x14000)          // 用到 +0x828
#define BONES0  B(0x16000)          // 75 * 0x30 = 0xE10
#define NAME0   B(0x17000)
#define ASC0    B(0x18000)          // AbilitySystemComponent
#define ATTR0   B(0x1A000)          // AttributeBasic（0x20F8 之后的对象）
#define WPN0    B(0x1C000)          // CachedCurWeapon
#define NMBUF   B(0x1D000)          // 名字字符串缓冲
#define FSTR0   B(0x1E000)          // FString 字段（测试用）
#define COMPARR0 B(0x22000)         // ★ v227.1：模拟 OwnedComponents 的组件数组（元素 0x18、指针 +0x10）
#define STATE0  B(0x23000)          // ★ v227.1：PawnStateComp（+0x9A = PawnHealthState）

static void build_fake_world(void) {
    s_mem = calloc(1, FAKE_SIZE);
    if (!s_mem) { printf("calloc 失败\n"); exit(2); }

    // ★ v227.2：**给每个假对象配一份可读的 vtable**。
    //   UObject 判据已改成"vtable[0] 必须落在 __text"，所以假 vtable 得能读、内容是代码地址。
    {
        uint64_t VT = B(0x1FF00);
        put64(VT, 0x100004000ULL);          // vtable[0] → __text
        put64(VT + 8, 0x100004000ULL);
        uint64_t CLSQ = B(0x1FF80);
        put64(CLSQ, VT);                    // UClass 自己的 vtable
        uint64_t objs[] = { W, GS, PS0, PS1, PAWN0, PAWN1, ROOT0, MESH0, ASC0, ATTR0, WPN0 };
        for (unsigned i = 0; i < sizeof(objs)/sizeof(objs[0]); i++) {
            put64(objs[i], VT);
            put64(objs[i] + 0x10, CLSQ);    // ClassPrivate
        }
    }

    // UWorld
    put64(OFF(W, 0x1C0), GS);       // GameState
    put64(OFF(W, 0x220), GI);       // OwningGameInstance
    put64(OFF(W, 0x00),  0x20000000ULL);   // vtable 随便一个值

    // GameState → PlayerArray
    put64(OFF(GS, 0x2E0), ARRDATA);
    put32(OFF(GS, 0x2E8), 2);

    // GameInstance → LocalPlayers（TArray.Data → [0] = LP）
    put64(OFF(GI, 0x38), LPDATA);
    put64(OFF(LPDATA, 0), LP);

    // ULocalPlayer → PlayerController
    put64(OFF(LP, 0x30), PC);

    // PlayerController：Pawn（+0x2F8，本地玩家链要用）/ PlayerCameraManager（+0x360）
    put64(OFF(PC, 0x2F8), PAWN0);
    put64(OFF(PC, 0x348), PAWN0);
    put64(OFF(PC, 0x360), PCM);

    // POV：Location(0x00) / Rotation(0x18) / FOV(0x24)  ← IDA 反射实证
    putf3(OFF(POV, 0x00), 100.0f, 200.0f, 300.0f);
    putf3(OFF(POV, 0x18), 10.0f, 20.0f, 0.0f);   // roll≈0（真相机就是这样，|roll|≤20 才过验收闸）
    putf(OFF(POV, 0x24), 90.0f);

    // PlayerArray 两条
    put64(OFF(ARRDATA, 0), PS0);
    put64(OFF(ARRDATA, 8), PS1);

    // PS0：自己
    put32(OFF(PS0, 0x4C0), 1);          // CampID
    put32(OFF(PS0, 0x4CC), 3001001);    // AgentID
    put32(OFF(PS0, 0x4D0), 3001001);    // AvatarID
    put64(OFF(PS0, 0x4E8), PAWN0);      // PossessedCharacter
    put64(OFF(PS0, 0x328), PAWN0);      // PawnPrivate（同一个）
    // 名字：FString { Data@0x00, Num@0x08 }，UTF-16LE "测试123"
    put64(OFF(PS0, 0x3A0), NAME0);
    put32(OFF(PS0, 0x3A8), 5);

    // PS1：敌人
    put32(OFF(PS1, 0x4C0), 2);
    put32(OFF(PS1, 0x4CC), 3002001);
    put64(OFF(PS1, 0x4E8), PAWN1);

    // Pawn0：RootComponent / Mesh / 武器 / ASC
    put64(OFF(PAWN0, 0x198), ROOT0);
    put64(OFF(PAWN0, 0x328), MESH0);
    putf3(OFF(ROOT0, 0x134), 1000.0f, 2000.0f, 200.0f);

    // Mesh 组件：FTransform（Quat@0x1E0 / Trans@0x1F0 / Scale@0x1FC）+ 骨数组@0x820
    putf(OFF(MESH0, 0x1E0), 0.0f); putf(OFF(MESH0, 0x1E4), 0.0f);
    putf(OFF(MESH0, 0x1E8), 0.0f); putf(OFF(MESH0, 0x1EC), 1.0f);
    putf3(OFF(MESH0, 0x1F0), 1000.0f, 2000.0f, 200.0f);
    putf3(OFF(MESH0, 0x1FC), 1.0f, 1.0f, 1.0f);
    // ★ v228.72：1.26 的**组件空间**骨骼数组在 comp+0x830，LOD 源在 comp+0x588+16*LOD
    //   （IDA：PostAnimEvaluation 0x1063A8660 里 0x830 是 FillComponentSpaceTransforms 的输出副本）
    //   0x820 是 BoneSpaceTransforms（**父骨相对**，全读它就是"缩骨功"）——
    //   这里故意让 0x820 空着，测"我们读的是 LOD 源/0x830，不是 0x820"。
    put64(OFF(MESH0, 0x830), BONES0);
    put32(OFF(MESH0, 0x838), 75);
    put32(OFF(MESH0, 0x5C8), 0);                 // PredictedLODLevel
    put64(OFF(MESH0, 0x588), BONES0);            // LOD 源数组（首选）
    put32(OFF(MESH0, 0x590), 75);
    // 不维护 bRecentlyRendered（真机也是这样全 0）
    put32(OFF(MESH0, 0x770), 0);

    // 血量/护甲链：Pawn+0x6E8(ASC) → ASC+0x2110(AttributeBasic，1.26) → 条目 +0x14 是当前值
    // 条目偏移（IDA 反射记录实证）：Health 0xD8 / MaxHealth 0x170 / Shield 0x1A0 / MaxShield 0x218
    put64(OFF(PAWN0, 0x6E8), ASC0);
    put64(OFF(ASC0, 0x2110), ATTR0);
    putf(OFF(ATTR0, 0x0D8 + 0x14), 88.5f);      // Health    → 0xEC
    putf(OFF(ATTR0, 0x170 + 0x14), 100.0f);     // MaxHealth → 0x184
    putf(OFF(ATTR0, 0x1A0 + 0x14), 37.5f);      // Shield    → 0x1B4
    putf(OFF(ATTR0, 0x218 + 0x14), 50.0f);      // MaxShield → 0x22C

    // 武器：Pawn+0x1528 → +0x424 = WeaponID
    put64(OFF(PAWN0, 0x1528), WPN0);
    put32(OFF(WPN0, 0x424), 10403);

    // 骨数组：每根 0x30，第 i 根的局部位移放在 +0x10。
    // ★ v228.72：造一副**人形**骨架（组件空间：脚 0 → 头 180，左右分 x），
    //   因为认槽改成"按几何高度 + 左右分侧"，而不是按硬编码索引表。
    for (int i = 0; i < 75; i++) {
        float x = 0.0f, z = 0.0f;
        if (i < 10)        { x = 0.f;   z = 180.f - (float)i * 10.f; }   // 脊柱链：头 180 → 90
        else if (i < 15)   { x = 35.f;  z = 160.f - (float)(i - 10) * 10.f; } // 右臂
        else if (i < 20)   { x = -35.f; z = 160.f - (float)(i - 15) * 10.f; } // 左臂
        else if (i < 30)   { x = 20.f;  z =  80.f - (float)(i - 20) *  8.f; } // 右腿
        else if (i < 40)   { x = -20.f; z =  80.f - (float)(i - 30) *  8.f; } // 左腿
        else               { x = 60.f;  z =   5.f; }                          // 其余（手/脚细节）
        putf3(OFF(BONES0, (uint64_t)i * 0x30 + 0x10), x, 0.0f, z);
    }

    // 名字（UTF-16LE）：测 试 1 2 3
    {
        const uint16_t nm[6] = { 0x6D4B, 0x8BD5, 0x31, 0x32, 0x33, 0 };
        memcpy(s_mem + (NAME0 - FAKE_BASE), nm, sizeof(nm));
    }
}

static void test_camera(void) {
    printf("[1] 精确相机链 jfWorldCameraTrace / jfWorldCameraOK\n");
    float loc[3] = {0}, rot[3] = {0}, fov = 0;
    int ok = jfWorldCameraTrace(W, loc, rot, &fov);
    char diag[512] = {0};
    jfWorldCamDiag(diag, sizeof(diag));
    CHECK(ok == 1, "trace 通 (ok=%d)", ok);
    CHECK(fabsf(fov - 90.0f) < 0.01f, "fov=%.2f", (double)fov);
    CHECK(fabsf(loc[0] - 100.f) < 0.01f && fabsf(loc[2] - 300.f) < 0.01f,
          "loc=(%.1f,%.1f,%.1f)", (double)loc[0], (double)loc[1], (double)loc[2]);
    CHECK(fabsf(rot[1] - 20.f) < 0.01f, "rot=(%.1f,%.1f,%.1f)",
          (double)rot[0], (double)rot[1], (double)rot[2]);
    printf("     diag: %s\n", diag);

    float f2 = 0;
    CHECK(jfWorldCameraOK(W, &f2) == true, "jfWorldCameraOK 也通 fov=%.1f", (double)f2);

    float l3[3] = {0}, r3[3] = {0}, f3 = 0;
    (void)jfWorldCamFallback;
    CHECK(jfWorldCamera(W, l3, r3, &f3) == true, "jfWorldCamera（严格模式）通 fov=%.1f", (double)f3);

    // ── 读通道抖动：某一跳第一次读失败 → 同址重读必须救回来 ──
    {
        uint64_t h0 = 0, t0 = 0, h1 = 0, t1 = 0;
        jfWorldCamRetryStats(&h0, &t0);
        s_failOnceAddr = OFF(PC, 0x360);     // 第 5 跳（PCM 指针）第一次读失败
        s_failOnceLeft = 1;
        float f9 = 0;
        int ok9 = jfWorldCameraTrace(W, NULL, NULL, &f9);
        jfWorldCamRetryStats(&h1, &t1);
        s_failOnceLeft = 0; s_failOnceAddr = 0;
        CHECK(ok9 == 1, "第5跳抖一次 → 重读救回，trace 仍成功 fov=%.1f", (double)f9);
        CHECK(t1 > t0 && h1 > h0, "重读统计：尝试 +%llu · 命中 +%llu",
              (unsigned long long)(t1 - t0), (unsigned long long)(h1 - h0));
        jfWorldCamDiag(diag, sizeof(diag));
        CHECK(strstr(diag, "✅") != NULL, "诊断仍报 ✅");
    }

    // 值域硬校验：pitch 超出 ±89.6 必须判废（读错结构时的典型特征）
    {
        float savedRot[3] = {10.f, 20.f, 0.f};
        putf3(OFF(POV, 0x18), 200.0f, 20.0f, 0.0f);       // pitch = 200
        float l2[3] = {0}, r2[3] = {0}, f2 = 0;
        CHECK(jfWorldCameraTrace(W, l2, r2, &f2) == 0, "pitch=200 被判废");
        // ★ v227.0：roll 也进验收闸了（真相机 roll≈0；|roll|>20 就是读错结构）
        putf3(OFF(POV, 0x18), 10.0f, 20.0f, 30.0f);
        CHECK(jfWorldCameraTrace(W, l2, r2, &f2) == 0, "roll=30（不接近 0）被判废");
        putf3(OFF(POV, 0x18), 10.0f, 20.0f, 400.0f);
        CHECK(jfWorldCameraTrace(W, l2, r2, &f2) == 0, "roll=400 被判废");
        // FOV 兜底 90 之外：FOV=20 越界（[30,150]）也要判废
        putf3(OFF(POV, 0x18), savedRot[0], savedRot[1], savedRot[2]);
        putf(OFF(POV, 0x24), 20.0f);
        CHECK(jfWorldCameraTrace(W, l2, r2, &f2) == 0, "FOV=20 被判废（验收闸 [30,150]）");
        // 假相机：loc=(0,0,0) 一律否决（这就是"框跟着视角动"的来源）
        putf(OFF(POV, 0x24), 90.0f);
        putf3(OFF(POV, 0x00), 0.0f, 0.0f, 0.0f);
        CHECK(jfWorldCameraTrace(W, l2, r2, &f2) == 0, "loc=(0,0,0) 假相机被判废");
        putf3(OFF(POV, 0x00), 100.0f, 200.0f, 300.0f);
        CHECK(jfWorldCameraTrace(W, l2, r2, &f2) == 1, "恢复合法值后又能读");
    }

    // 故意把 GameInstance 打断，验证"断在第2跳"能被诊断出来
    put64(OFF(W, 0x220), 0);
    CHECK(jfWorldCameraTrace(W, loc, rot, &fov) == 0, "GI 断掉后 trace 返回 0");
    jfWorldCamDiag(diag, sizeof(diag));
    CHECK(strstr(diag, "断在第1跳") != NULL, "诊断指出第 1 跳: %s", diag);
    put64(OFF(W, 0x220), GI);
}

static void test_players(void) {
    printf("[2] 玩家数组 jfWorldPlayers\n");
    JFWorldDiag d;
    memset(&d, 0, sizeof(d));
    d.world = W;
    d.obj = GS;
    d.objOff = 0x1C0;
    d.arrDataOff = 0x2E0;
    d.arrNumOff = 0x2E8;
    d.arrOK = 1;
    d.data = ARRDATA;
    d.num = 2;

    JFPlayerData out[8];
    memset(out, 0, sizeof(out));
    int n = jfWorldPlayers(&d, out, 8);
    CHECK(n == 2, "读到 %d 条", n);
    if (n >= 2) {
        CHECK(out[0].team == 1 && out[1].team == 2, "team = %d / %d", out[0].team, out[1].team);
        CHECK(out[0].agent == 3001001, "agent[0] = %d", out[0].agent);
        CHECK(out[0].pawn == PAWN0, "pawn[0] = 0x%llX", (unsigned long long)out[0].pawn);
        CHECK(fabsf(out[0].pos[0] - 1000.f) < 0.5f && fabsf(out[0].pos[2] - 200.f) < 0.5f,
              "pos[0] = (%.1f,%.1f,%.1f)", (double)out[0].pos[0],
              (double)out[0].pos[1], (double)out[0].pos[2]);
        CHECK(strcmp(out[0].name, "测试123") == 0, "名字 = 「%s」", out[0].name);
        CHECK(out[0].local == 1, "自己标记 = %d", out[0].local);
        CHECK(out[0].valid == 1, "valid[0] = %d", out[0].valid);
        // 血量/护甲（IDA 实证的条目偏移 + 0x14）
        CHECK(fabsf(out[0].hp - 88.5f) < 0.01f, "hp = %.1f 期望 88.5（条目 0xD8+0x14）", (double)out[0].hp);
        CHECK(fabsf(out[0].hpMax - 100.f) < 0.01f, "hpMax = %.1f 期望 100（0x170+0x14）", (double)out[0].hpMax);
        CHECK(fabsf(out[0].shield - 37.5f) < 0.01f, "shield = %.1f 期望 37.5（0x1A0+0x14）", (double)out[0].shield);
        CHECK(fabsf(out[0].shieldMax - 50.f) < 0.01f, "shieldMax = %.1f 期望 50（0x218+0x14）", (double)out[0].shieldMax);
        CHECK(out[0].weaponId == 10403, "weaponId = %d 期望 10403（0x1528→0x424）", out[0].weaponId);
    }

    // ── 快照读抖动：Num 第一次读失败 → 重读救回，列表不能变空 ──
    {
        uint64_t ok0 = 0, ab0 = 0, rt0 = 0, ok1 = 0, ab1 = 0, rt1 = 0;
        jfWorldSnapStats(&ok0, &ab0, &rt0);
        s_failOnceAddr = OFF(GS, 0x2E8);      // PlayerArray.Num 第一次读失败
        s_failOnceLeft = 1;
        JFPlayerData sv[8]; memset(sv, 0, sizeof(sv));
        int nv = jfWorldPlayers(&d, sv, 8);
        jfWorldSnapStats(&ok1, &ab1, &rt1);
        s_failOnceLeft = 0; s_failOnceAddr = 0;
        CHECK(nv == 2, "Num 抖一次 → 重读救回，仍读到 %d 条", nv);
        CHECK(rt1 > rt0, "快照重读次数 +%llu", (unsigned long long)(rt1 - rt0));
        CHECK(ab1 == ab0, "没有因抖动被误判作废（abort +%llu）", (unsigned long long)(ab1 - ab0));
    }

    // ── 队伍字段来源自选（v222.5：CampGroup > CampID > TeamID > 不可信）──
    // 1) CampGroup 有区分（0/1）→ 必须优先用 CampGroup(0x4C4)
    put64(OFF(PS0, 0x4B8), 0); put64(OFF(PS1, 0x4B8), 0);
    put32(OFF(PS0, 0x4C0), 1); put32(OFF(PS1, 0x4C0), 2);
    put32(OFF(PS0, 0x4C4), 0); put32(OFF(PS1, 0x4C4), 1);
    jfWorldTeamSrcReset();
    JFPlayerData gv[8]; memset(gv, 0, sizeof(gv));
    int ngv = jfWorldPlayers(&d, gv, 8);
    CHECK(ngv >= 2 && gv[0].team == 0 && gv[1].team == 1,
          "CampGroup 有区分 → team = %d / %d（期望 0 / 1）",
          ngv >= 2 ? gv[0].team : -1, ngv >= 2 ? gv[1].team : -1);

    // 2) CampGroup 全同 → 退回 CampID（1 / 2）
    put32(OFF(PS0, 0x4C4), 7); put32(OFF(PS1, 0x4C4), 7);
    jfWorldTeamSrcReset();
    JFPlayerData cv[8]; memset(cv, 0, sizeof(cv));
    int ncv = jfWorldPlayers(&d, cv, 8);
    CHECK(ncv >= 2 && cv[0].team == 1 && cv[1].team == 2,
          "CampGroup 不区分 → 退回 CampID，team = %d / %d（期望 1 / 2）",
          ncv >= 2 ? cv[0].team : -1, ncv >= 2 ? cv[1].team : -1);

    // 3) CampGroup/CampID 都全同、TeamID 有区分 → 用 TeamID
    put32(OFF(PS0, 0x4C0), 5); put32(OFF(PS1, 0x4C0), 5);
    put64(OFF(PS0, 0x4B8), 0); put64(OFF(PS1, 0x4B8), 1);
    jfWorldTeamSrcReset();
    JFPlayerData tv[8]; memset(tv, 0, sizeof(tv));
    int ntv = jfWorldPlayers(&d, tv, 8);
    CHECK(ntv >= 2 && tv[0].team == 0 && tv[1].team == 1,
          "只有 TeamID 有区分 → team = %d / %d（期望 0 / 1）",
          ntv >= 2 ? tv[0].team : -1, ntv >= 2 ? tv[1].team : -1);

    // 4) 三个字段都全同 → 不可信，team = -1（ESP 不分敌我）
    put64(OFF(PS0, 0x4B8), 9); put64(OFF(PS1, 0x4B8), 9);
    jfWorldTeamSrcReset();
    JFPlayerData nv2[8]; memset(nv2, 0, sizeof(nv2));
    int nnv = jfWorldPlayers(&d, nv2, 8);
    CHECK(nnv >= 2 && nv2[0].team == -1 && nv2[1].team == -1,
          "三个字段都不可信 → team = %d / %d（期望 -1 / -1）",
          nnv >= 2 ? nv2[0].team : 0, nnv >= 2 ? nv2[1].team : 0);
    jfWorldTeamSrcReset();

    // RootComponent 断掉 → 必须回退到 Mesh 的 ComponentToWorld 平移，并 +88 回补到胶囊中心
    uint64_t savedRoot = 0;
    memcpy(&savedRoot, s_mem + (OFF(PAWN0, 0x198) - FAKE_BASE), 8);
    put64(OFF(PAWN0, 0x198), 0);
    // jfwPawnSane 会因此判假，Pawn 走 content 选择时可能选到 0x328 同一对象；直接用同一 diag 再读
    JFPlayerData out2[8];
    memset(out2, 0, sizeof(out2));
    int n2 = jfWorldPlayers(&d, out2, 8);
    CHECK(n2 >= 1, "Root 断掉后仍读到 %d 条", n2);
    if (n2 >= 1 && out2[0].pawn) {
        CHECK(fabsf(out2[0].pos[2] - 288.0f) < 0.5f,
              "Mesh 兜底 +88 → z=%.1f 期望 288（脚底 200 + 88）", (double)out2[0].pos[2]);
    }
    put64(OFF(PAWN0, 0x198), savedRoot);
}

static void test_bones(void) {
    printf("[3] 骨骼 jfWorldReadBones\n");
    float b[19][3];
    memset(b, 0, sizeof(b));
    int got = jfWorldReadBones(PAWN0, b);
    CHECK(got == 19, "读到 %d 根", got);
    // ★ v228.72：槽语义改成"几何认槽"——0=头(最高)、13/16=脚(最低)、5=+x 手臂
    CHECK(fabsf(b[0][2] - 380.0f) < 1.0f, "骨0(头) 世界 z = %.1f（期望 380 = 200+180）", (double)b[0][2]);
    CHECK(b[13][2] < b[0][2] - 100.f, "骨13(脚) z = %.1f 必须比头低 100 以上", (double)b[13][2]);
    CHECK(b[16][2] < b[0][2] - 100.f, "骨16(另一只脚) z = %.1f 必须比头低 100 以上", (double)b[16][2]);
    CHECK(b[5][0] > 1000.f, "骨5(+x 侧手臂) 世界 x = %.1f 必须 > 1000（在身体右侧）", (double)b[5][0]);
    CHECK(b[8][0] < 1000.f, "骨8(-x 侧手臂) 世界 x = %.1f 必须 < 1000（在身体左侧）", (double)b[8][0]);
    char bd[320] = {0};
    jfWorldBoneDiag(bd, sizeof(bd));
    printf("     diag: %s\n", bd);

    float nb[19][3];
    CHECK(jfWorldReadBones(0, nb) == 0, "pawn=0 返回 0");
}

static void test_visibility(void) {
    printf("[4] 可见性（纯内存判据：0x358 渲染时间 / 0x6D6 bit14）\n");
    // ★ v228.3：判据改成 vis-fields 的 IDA 结论：
    //   先硬排除 bHidden/bVisible/bHiddenInGame/bRenderInMainPass/bOwnerNoSee/bOnlyOwnerSee，
    //   再用 worldTime - mesh[0x358] < 0.10 主判，降级 mesh[0x6D6] bit14。
    //   假世界里这些字段都是 0 → 必须返回 -1（判不了），绝不染色。
    int v = jfWorldVisibleFlag(PAWN0);
    // bVisible(bit5)=0 → 会被硬排除成"不可见"，这也是合法结果；两种都接受，但不能崩
    CHECK(v == -1 || v == 0 || v == 1, "返回 %d（-1/0/1 都合法，不能崩）", v);

    // 造一个"渲染时间新鲜"的组件 → 必须判可见
    free(s_mem); s_mem = calloc(1, FAKE_SIZE);
    if (!s_mem) { printf("calloc 失败\n"); exit(2); }
    uint64_t comp = B(0x1000);
    put64(OFF(PAWN0, 0x328), comp);
    s_mem[(comp + 0x164) - FAKE_BASE] = 0x20;      // bVisible = bit5
    put64(OFF(comp, 0x27C), 1ull << 17);           // bRenderInMainPass
    putf(OFF(comp, 0x358), 100.0f);                 // LastRenderTime
    char wy[64] = {0};
    // ★ v228.4：判据改成"渲染时间戳有没有在推进"：
    //   第一次见到 → -1（未知，不染色）；值变了 → 可见；连续 0.35s 不变 → 不可见。
    int v1 = jfWorldVisibility(PAWN0, 0.f, wy, sizeof(wy));
    CHECK(v1 == -1, "首次见到 → 未知 -1（实得 %d）", v1);
    putf(OFF(comp, 0x358), 100.5f);                 // 时间戳往前走了
    int v2 = jfWorldVisibility(PAWN0, 0.f, wy, sizeof(wy));
    CHECK(v2 == 1, "时间戳推进 → 可见（实得 %d，%s）", v2, wy);
    int v3 = jfWorldVisibility(PAWN0, 0.f, wy, sizeof(wy));
    CHECK(v3 == 1, "刚变过仍在 0.35s 窗口内 → 仍可见（实得 %d，%s）", v3, wy);
    s_mem[(comp + 0x164) - FAKE_BASE] = 0;          // bVisible=0
    CHECK(jfWorldVisibility(PAWN0, 0.f, wy, sizeof(wy)) == 0, "bVisible=0 → 硬排除为不可见（%s）", wy);
    build_fake_world();          // ★ 恢复完整假世界（后面的用例还依赖它）
}

static void test_score(void) {
    printf("[5] 世界打分（相机硬指纹）\n");
    JFWorldDiag d;
    memset(&d, 0, sizeof(d));
    int s = jfWorldScore(W, &d);
    CHECK(d.camOK == 1, "camOK=1，score=%d", s);
    CHECK(fabsf(d.fov - 90.f) < 0.01f, "score 里 fov=%.1f", (double)d.fov);
}


// ── 投影单测：已知相机 + 已知世界点 → 屏幕像素 ────────────────────────
static void test_projection(void) {
    printf("[6] 世界→屏幕 jfW2S / jfBasis（画布 874x402，FOV 90）\n");
    const double CW = 874.0, CH = 402.0;
    float tanH = jfTanHalfFovH(90.0f);
    float tanV = jfTanHalfFovV(tanH, CW, CH);
    CHECK(fabsf(tanH - 1.0f) < 1e-4f, "tanH(90°) = %.4f", (double)tanH);
    CHECK(fabsf(tanV - (float)(CH / CW)) < 1e-4f, "tanV = H/W = %.4f", (double)tanV);

    float cam[3] = {0, 0, 0}, rot0[3] = {0, 0, 0};
    float x = 0, y = 0, d = 0;

    // 正前方 → 屏幕正中
    float p1[3] = {100, 0, 0};
    CHECK(jfW2S(p1, cam, rot0, tanH, tanV, CW, CH, &x, &y, &d), "正前方点命中");
    CHECK(fabsf(x - 437.f) < 0.5f && fabsf(y - 201.f) < 0.5f,
          "正前方 → (%.1f,%.1f) 期望 (437,201)", (double)x, (double)y);

    // 右侧 45°（vx == vz）→ 正好右边 ✅ 这是 tanH 用对的关键判据
    float p2[3] = {100, 100, 0};
    CHECK(jfW2S(p2, cam, rot0, tanH, tanV, CW, CH, &x, &y, &d), "右侧 45° 命中");
    CHECK(fabsf(x - 874.f) < 0.5f, "右侧 45° → x=%.1f 期望 874（若 x 也除 tanV 会变成 1679）", (double)x);

    // 右偏 14°左右：vx/vz = 0.25 → x = 437 + 0.25*437 = 546.25
    float p3[3] = {200, 50, 0};
    CHECK(jfW2S(p3, cam, rot0, tanH, tanV, CW, CH, &x, &y, &d), "斜前方点命中");
    CHECK(fabsf(x - 546.25f) < 0.5f, "x=%.2f 期望 546.25", (double)x);

    // 正上方 45°（vy == vz，但垂直 FOV 小）→ 出屏幕上方
    float p4[3] = {100, 0, 100};
    CHECK(jfW2S(p4, cam, rot0, tanH, tanV, CW, CH, &x, &y, &d), "上方点命中");
    CHECK(fabsf(y + 236.f) < 1.0f, "上方 45° → y=%.1f 期望 -236（屏幕外）", (double)y);

    // 背后 → 丢弃
    float p5[3] = {-100, 0, 0};
    CHECK(!jfW2S(p5, cam, rot0, tanH, tanV, CW, CH, &x, &y, &d), "背后的点被丢弃");

    // Yaw 转 90° → 原来在 (0,100,0) 的点变成正前方
    float rotY[3] = {0, 90, 0};
    float p6[3] = {0, 100, 0};
    CHECK(jfW2S(p6, cam, rotY, tanH, tanV, CW, CH, &x, &y, &d), "Yaw90 命中");
    CHECK(fabsf(x - 437.f) < 0.5f && fabsf(y - 201.f) < 0.5f, "Yaw90 后 (0,100,0) → 正中");

    // Pitch 转 90°（抬头）→ (0,0,100) 正前方
    float rotP[3] = {90, 0, 0};
    float p7[3] = {0, 0, 100};
    CHECK(jfW2S(p7, cam, rotP, tanH, tanV, CW, CH, &x, &y, &d), "Pitch90 命中");
    CHECK(fabsf(x - 437.f) < 0.5f && fabsf(y - 201.f) < 0.5f, "Pitch90 后 (0,0,100) → 正中");

    // 基向量：正交、单位长、右手 fwd×rgt=up
    float rotX[3] = {15, 40, -5};
    float f2[3], r2[3], u2[3];
    jfBasis(rotX, f2, r2, u2);
    float lf = sqrtf(f2[0]*f2[0]+f2[1]*f2[1]+f2[2]*f2[2]);
    float lr = sqrtf(r2[0]*r2[0]+r2[1]*r2[1]+r2[2]*r2[2]);
    float lu = sqrtf(u2[0]*u2[0]+u2[1]*u2[1]+u2[2]*u2[2]);
    CHECK(fabsf(lf-1)<1e-3f && fabsf(lr-1)<1e-3f && fabsf(lu-1)<1e-3f, "三个基向量都是单位长");
    float dfr = f2[0]*r2[0]+f2[1]*r2[1]+f2[2]*r2[2];
    float dfu = f2[0]*u2[0]+f2[1]*u2[1]+f2[2]*u2[2];
    CHECK(fabsf(dfr)<1e-3f && fabsf(dfu)<1e-3f, "两两正交 (%.4f, %.4f)", (double)dfr, (double)dfu);
    float cx = f2[1]*r2[2]-f2[2]*r2[1];
    float cy = f2[2]*r2[0]-f2[0]*r2[2];
    float cz = f2[0]*r2[1]-f2[1]*r2[0];
    CHECK(fabsf(cx-u2[0])<1e-3f && fabsf(cy-u2[1])<1e-3f && fabsf(cz-u2[2])<1e-3f,
          "fwd × rgt = up（右手系）");

    // 竖屏画布 402x874（旋转 90° 的那套）：只验比例尺是 H/W，不会又翻一倍
    float tanP = jfTanHalfFovV(tanH, 402.0, 874.0);
    float x2=0, y2=0;
    CHECK(jfW2S(p2, cam, rot0, tanH, tanP, 402.0, 874.0, &x2, &y2, &d), "竖屏画布命中");
    CHECK(fabsf(x2 - 402.f) < 0.5f, "竖屏画布右侧 45° → x=%.1f 期望 402", (double)x2);
}


// ── 框/头圈/FOV 圈几何单测 ────────────────────────────────────────────
static void test_geometry(void) {
    printf("[7] 框/头圈/FOV 圈几何（JFProj.h，和 ESP 用的是同一份）\n");
    float sx[19] = {0}, sy[19] = {0};
    int ok[19] = {0};
    // 名字 18 槽（slotMode=1）：头 0、颈 1、脚 14(R_Foot)/17(L_Foot)
    // 头骨 y=100，颈骨 y=112 → 头半径 = 12*0.45 = 5.4
    ok[0] = 1; sy[0] = 100.0f;
    ok[1] = 1; sy[1] = 112.0f;
    // 两条腿的脚骨（槽 14 / 17），分别 y=300 / 305，取最低的 305
    ok[14] = 1; sy[14] = 300.0f;
    ok[17] = 1; sy[17] = 305.0f;

    float top = 0, bot = 0, headR = 0;
    CHECK(jfBoxFromBones(sx, sy, ok, 19, 0, 0, &top, &bot, &headR, 1), "jfBoxFromBones 返回 true");
    CHECK(fabsf(headR - 5.4f) < 0.01f, "头半径 = %.2f 期望 5.4", (double)headR);
    CHECK(fabsf(top - (100.0f - 5.4f * 1.15f)) < 0.01f,
          "框顶 = %.2f 期望 %.2f", (double)top, (double)(100.0f - 5.4f * 1.15f));
    // 脚底 v230.28 起留 3%（最少 2px）余量：305 + (305-93.79)*0.03 = 311.336
    float expBot = 305.0f + fmaxf((305.0f - top) * 0.03f, 2.0f);
    CHECK(fabsf(bot - expBot) < 0.05f, "框底 = %.3f 期望 %.3f（脚骨最低 + 3%% 余量）",
          (double)bot, (double)expBot);

    // 头半径下限夹 3.5（头颈只差 2 → 0.9 → 夹到 3.5）
    float sy2[19] = {0}; int ok2[19] = {0};
    ok2[0] = 1; sy2[0] = 50.f; ok2[1] = 1; sy2[1] = 52.f; ok2[14] = 1; sy2[14] = 200.f;
    float t2, b2, r2;
    jfBoxFromBones(sx, sy2, ok2, 19, 0, 0, &t2, &b2, &r2, 1);
    CHECK(fabsf(r2 - 3.5f) < 0.01f, "头半径下限 = %.2f 期望 3.5", (double)r2);

    // 头半径上限夹 40（v230.28 起近距离覆盖整个头）
    float sy3[19] = {0}; int ok3[19] = {0};
    ok3[0] = 1; sy3[0] = 50.f; ok3[1] = 1; sy3[1] = 150.f;
    float t3, b3, r3;
    jfBoxFromBones(sx, sy3, ok3, 19, 11, 22, &t3, &b3, &r3, 1);
    CHECK(fabsf(r3 - 40.0f) < 0.01f, "头半径上限 = %.2f 期望 40", (double)r3);
    CHECK(fabsf(b3 - 24.f) < 0.01f, "没有脚骨时框底走兜底+2px 余量 = %.1f 期望 24", (double)b3);

    // 一个骨都没读到时，头/脚都走兜底（22 再加 2px 最小余量 = 24）
    int ok4[19] = {0};
    float t4, b4, r4;
    jfBoxFromBones(sx, sy, ok4, 19, 11, 22, &t4, &b4, &r4, 1);
    CHECK(fabsf(t4 - 11.f) < 0.01f && fabsf(b4 - 24.f) < 0.01f && fabsf(r4) < 0.01f,
          "全无效 → 头顶/框底都走兜底 (%.1f,%.1f)", (double)t4, (double)b4);

    // 框宽 = 0.45 × 框高
    CHECK(fabsf(jfBoxWidthFromHeight(200.f) - 90.f) < 0.01f, "框宽(高200) = %.1f 期望 90",
          (double)jfBoxWidthFromHeight(200.f));
    CHECK(jfBoxWidthFromHeight(1.f) >= 2.f, "框宽有下限（%.1f）", (double)jfBoxWidthFromHeight(1.f));

    // 头圈
    float cy = 0, rr = 0;
    jfHeadRing(sy, ok, 19, NULL, &cy, &rr);
    CHECK(fabsf(rr - 5.4f) < 0.01f, "头圈半径 = %.2f 期望 5.4", (double)rr);
    CHECK(fabsf(cy - (100.f - 0.12f * 5.4f)) < 0.01f, "头圈圆心 y = %.2f", (double)cy);

    // FOV 圈：H*0.30*(fov/120)
    CHECK(fabsf(jfFovRingRadius(402.0, 120.f) - 120.6f) < 0.01f, "FOV圈 H=402/FOV120 → %.2f 期望 120.6",
          (double)jfFovRingRadius(402.0, 120.f));
    CHECK(fabsf(jfFovRingRadius(402.0, 90.f) - 90.45f) < 0.01f, "FOV圈 FOV90 → %.2f 期望 90.45",
          (double)jfFovRingRadius(402.0, 90.f));
    CHECK(fabsf(jfFovRingRadius(402.0, 0.f) - 120.6f) < 0.01f, "FOV 非法(0) 兜底 120 → %.2f",
          (double)jfFovRingRadius(402.0, 0.f));
    CHECK(jfFovRingRadius(10.0, 120.f) >= 8.f, "FOV圈最小 8（%.1f）", (double)jfFovRingRadius(10.0, 120.f));
}


static void put_u16s(uint64_t va, const uint16_t *w, int n) {
    memcpy(s_mem + (va - FAKE_BASE), w, (size_t)n * 2);
}

// ── 名字读取：FString(Data/Num) 语义 ──────────────────────────────────
static void test_names(void) {
    printf("[8] 名字读取 jfWorldReadNameFString（按 Num 卡长度 + 文本验收）\n");
    char out[64];

    // a) 中文 "测试123"：Num = 6（含结尾 0）
    {
        const uint16_t w[7] = {0x6D4B, 0x8BD5, 0x31, 0x32, 0x33, 0x00, 0x0000};
        put_u16s(NMBUF, w, 7);
        put64(OFF(FSTR0, 0x00), NMBUF);
        put32(OFF(FSTR0, 0x08), 6);
        int n = jfWorldReadNameFString(FSTR0, out, sizeof(out));
        CHECK(n > 0 && strcmp(out, "测试123") == 0, "中文 → 「%s」", out);
    }
    // b) 英文 "PlayerOne"
    {
        const uint16_t w[11] = {'P','l','a','y','e','r','O','n','e',0,0};
        put_u16s(NMBUF, w, 11);
        put64(OFF(FSTR0, 0x00), NMBUF);
        put32(OFF(FSTR0, 0x08), 10);
        int n = jfWorldReadNameFString(FSTR0, out, sizeof(out));
        CHECK(n > 0 && strcmp(out, "PlayerOne") == 0, "英文 → 「%s」", out);
    }
    // c) Num = 0（空名字）→ 必须返回 0，不崩不读到野内存
    {
        put32(OFF(FSTR0, 0x08), 0);
        int n = jfWorldReadNameFString(FSTR0, out, sizeof(out));
        CHECK(n == 0, "Num=0 → 返回 0（空名字）");
    }
    // d) Num 偏大、后面是垃圾 → 靠 NUL 提前结束，只出 "abc"
    {
        const uint16_t w[10] = {'a','b','c',0,0xABCD,0xDEAD,0xBEEF,0x1234,0x5678,0};
        put_u16s(NMBUF, w, 10);
        put64(OFF(FSTR0, 0x00), NMBUF);
        put32(OFF(FSTR0, 0x08), 9);
        int n = jfWorldReadNameFString(FSTR0, out, sizeof(out));
        CHECK(n > 0 && strcmp(out, "abc") == 0, "Num 偏大 → 停在 NUL：「%s」", out);
    }
    // e) 控制字符（不是文本）→ 判废
    {
        const uint16_t w[4] = {0x01, 0x02, 0x03, 0};
        put_u16s(NMBUF, w, 4);
        put64(OFF(FSTR0, 0x00), NMBUF);
        put32(OFF(FSTR0, 0x08), 4);
        int n = jfWorldReadNameFString(FSTR0, out, sizeof(out));
        CHECK(n == 0, "控制字符 → 判废（返回 0）");
    }
    // f) Data 指针不合法 → 返回 0（不读野地址）
    {
        put64(OFF(FSTR0, 0x00), 0x1234);
        put32(OFF(FSTR0, 0x08), 5);
        int n = jfWorldReadNameFString(FSTR0, out, sizeof(out));
        CHECK(n == 0, "Data 非法 → 返回 0");
    }
}


// ── 换世界采纳判定（纯函数）────────────────────────────────────────────
static void test_pick(void) {
    printf("[9] 槽值采纳判定 jfWorldPickFromDiag\n");
    JFWorldDiag d;
    memset(&d, 0, sizeof(d));

    d.arrOK = 1; d.num = 874299392;                     // 假世界
    CHECK(jfWorldPickFromDiag(&d, 0) == JFW_PICK_REJECT, "Num 离谱(>256) → 拒绝");

    memset(&d, 0, sizeof(d));
    d.camOK = 1; d.fov = 90;                            // 相机通 = 硬指纹
    CHECK(jfWorldPickFromDiag(&d, 0) == JFW_PICK_ACCEPT, "相机通 → 采用");

    memset(&d, 0, sizeof(d));
    d.arrOK = 1; d.num = 12; d.entriesOK = 3;           // 数组合理
    CHECK(jfWorldPickFromDiag(&d, 0) == JFW_PICK_ACCEPT, "数组 Num=12 有 3 条能读 → 采用");

    memset(&d, 0, sizeof(d));
    d.arrOK = 1; d.num = 12; d.entriesOK = 0;           // 数组但有 0 个像样的元素
    CHECK(jfWorldPickFromDiag(&d, 0) == JFW_PICK_REJECT, "数组全是死元素且没别的指纹 → 拒绝");
    CHECK(jfWorldPickFromDiag(&d, 1) == JFW_PICK_ACCEPT, "但 validateUWorld 通过 → 采用");

    memset(&d, 0, sizeof(d));
    d.uobjOK = 1;                                       // 换图瞬间：像 UObject 但相机/数组没通
    CHECK(jfWorldPickFromDiag(&d, 0) == JFW_PICK_WAIT, "uobj 像但相机/数组没通 → 再看一帧（不拉黑）");

    memset(&d, 0, sizeof(d));
    CHECK(jfWorldPickFromDiag(&d, 0) == JFW_PICK_REJECT, "什么都没有 → 拒绝");

    CHECK(jfWorldPickFromDiag(NULL, 1) == JFW_PICK_REJECT, "NULL 诊断块 → 拒绝");
}


// ── 画布 ⇄ 游戏窗口坐标（触摸注入/指示点）─────────────────────────────
static void test_touchmap(void) {
    printf("[10] 画布 ⇄ 游戏窗口坐标 jfCanvasToGame / jfGameToCanvas\n");
    const double CW = 874.0, CH = 402.0;      // 画布（点）
    const double GW = 2622.0, GH = 1206.0;  // 游戏窗口（3x 像素）
    double gx = 0, gy = 0, cx = 0, cy = 0;

    // 中心 → 中心
    jfCanvasToGame(CW, CH, GW, GH, CW * 0.5, CH * 0.5, &gx, &gy);
    CHECK(fabs(gx - GW * 0.5) < 0.01 && fabs(gy - GH * 0.5) < 0.01,
          "画布中心 → 游戏中心 (%.1f,%.1f)", gx, gy);

    // 右下角 → 游戏右下角
    jfCanvasToGame(CW, CH, GW, GH, CW, CH, &gx, &gy);
    CHECK(fabs(gx - GW) < 0.01 && fabs(gy - GH) < 0.01,
          "画布右下角 → 游戏右下角 (%.1f,%.1f)", gx, gy);

    // 往返一致
    jfCanvasToGame(CW, CH, GW, GH, 300.0, 120.0, &gx, &gy);
    jfGameToCanvas(CW, CH, GW, GH, gx, gy, &cx, &cy);
    CHECK(fabs(cx - 300.0) < 0.01 && fabs(cy - 120.0) < 0.01,
          "往返还原 (%.2f,%.2f) ≈ (300,120)", cx, cy);

    // 窗口尺寸未知（<=1）→ 按 1:1，不能把指针甩飞
    jfCanvasToGame(CW, CH, 0, 0, 100.0, 50.0, &gx, &gy);
    CHECK(fabs(gx - 100.0) < 0.01 && fabs(gy - 50.0) < 0.01,
          "窗口尺寸未知 → 1:1 (%.1f,%.1f)", gx, gy);

    // 1:1 场景（画布就是像素）
    jfCanvasToGame(CW, CH, CW, CH, 437.0, 201.0, &gx, &gy);
    CHECK(fabs(gx - 437.0) < 0.01 && fabs(gy - 201.0) < 0.01, "同尺寸 → 原样");

    // 缩放比（游戏窗口比画布小：有些机器上报的是点）
    jfCanvasToGame(CW, CH, 437.0, 201.0, CW, CH, &gx, &gy);
    CHECK(fabs(gx - 437.0) < 0.01 && fabs(gy - 201.0) < 0.01,
          "窗口是点尺寸(437x201) → 右下角映射到 (%.1f,%.1f)", gx, gy);
}


// ── 骨索引表几何自检 ────────────────────────────────────────────────
static void test_bonecheck(void) {
    printf("[11] 骨索引表自检 jfWorldBoneSelfCheck\n");
    float b[19][3];
    char why[400];

    // 正常人形：头 180，颈 165，骨盆 100，膝盖 50，脚 0
    memset(b, 0, sizeof(b));
    for (int i = 0; i < 19; i++) b[i][2] = 100.0f;
    b[0][2] = 180.f; b[1][2] = 165.f; b[2][2] = 100.f;
    b[13][2] = 5.f;  b[14][2] = 8.f;  b[15][2] = 0.f;  b[16][2] = 3.f;
    CHECK(jfWorldBoneSelfCheck(b, why, sizeof(why)) == 1, "正常骨架 → 通过 %s", why);

    // 头不是最高（脚骨比头还高）→ 必须报可疑
    memset(b, 0, sizeof(b));
    for (int i = 0; i < 19; i++) b[i][2] = 100.0f;
    b[0][2] = 90.f;
    b[13][2] = 200.f; b[15][2] = 210.f;
    CHECK(jfWorldBoneSelfCheck(b, why, sizeof(why)) == 0, "脚比头高 → 判可疑");
    CHECK(strstr(why, "脚") != NULL || strstr(why, "最高") != NULL, "诊断里有原因：%s", why);

    // 身高过矮（头脚只差 20）
    memset(b, 0, sizeof(b));
    for (int i = 0; i < 19; i++) b[i][2] = 100.0f;
    b[0][2] = 120.f; b[15][2] = 100.f;
    CHECK(jfWorldBoneSelfCheck(b, why, sizeof(why)) == 0, "头脚只差 20 → 判可疑");

    // 脚骨全无效
    memset(b, 0, sizeof(b));
    for (int i = 0; i < 19; i++) b[i][2] = NAN;
    b[0][2] = 180.f;
    CHECK(jfWorldBoneSelfCheck(b, why, sizeof(why)) == 0, "脚骨全无效 → 判可疑");

    // 全是 NaN
    for (int i = 0; i < 19; i++) b[i][2] = NAN;
    CHECK(jfWorldBoneSelfCheck(b, why, sizeof(why)) == 0, "全 NaN → 判可疑");
}


// ── 验收自检判定规则（纯函数）────────────────────────────────────────
static void test_accept(void) {
    printf("[12] 验收自检判定 jfAcceptEvaluate\n");
    int ok[JF_ACC_ITEMS];
    JFAcceptInput in;

    // 1) 全绿
    memset(&in, 0, sizeof(in));
    in.ready = 1; in.attached = 1; in.mainBaseOK = 1; in.memReady = 1;
    in.world = 0x1391e9b60ULL; in.camOK = 1; in.fov = 103.0f;
    in.players = 12; in.withPawn = 12; in.withHp = 11; in.withName = 12; in.hpBad = 0;
    in.boneCount = 19; in.boneGeomOK = 1; in.hostRegistered = 1; in.hostReady = 1;
    jfAcceptEvaluate(&in, ok);
    int allPass = 1;
    for (int i = 0; i < JF_ACC_ITEMS; i++) if (!ok[i]) allPass = 0;
    CHECK(allPass == 1, "全绿输入 → 全部通过");

    // 2) 什么都没起爆（未 ready / 未挂 / 无世界）
    memset(&in, 0, sizeof(in));
    jfAcceptEvaluate(&in, ok);
    CHECK(ok[JF_ACC_READY] == 0 && ok[JF_ACC_ATTACHED] == 0 && ok[JF_ACC_WORLD] == 0,
          "未起爆 → 1/2/4 全失败");
    CHECK(ok[JF_ACC_HP_SANE] == 1, "没有可读血量时 8b 不算失败（大厅/刚进场）");

    // 3) 挂上了但没定位到世界：2 应该仍通过（只看 attached+mainBase）
    memset(&in, 0, sizeof(in));
    in.attached = 1; in.mainBaseOK = 1;
    jfAcceptEvaluate(&in, ok);
    CHECK(ok[JF_ACC_ATTACHED] == 1, "attached+mainBase → 第 2 项通过");
    CHECK(ok[JF_ACC_WORLD] == 0, "但没有世界 → 第 4 项失败");

    // 4) FOV 越界（读错结构）→ 相机失败
    memset(&in, 0, sizeof(in));
    in.world = 0x1000; in.camOK = 1; in.fov = 3.0f;
    jfAcceptEvaluate(&in, ok);
    CHECK(ok[JF_ACC_CAMERA] == 0, "FOV=3（越界）→ 相机项失败");
    in.fov = 90.0f;
    jfAcceptEvaluate(&in, ok);
    CHECK(ok[JF_ACC_CAMERA] == 1, "FOV=90 → 相机项通过");

    // 5) 血量错位（hp 比 hpMax 多）→ 8b 失败，但 8 仍然通过
    memset(&in, 0, sizeof(in));
    in.players = 5; in.withHp = 5; in.hpBad = 2;
    jfAcceptEvaluate(&in, ok);
    CHECK(ok[JF_ACC_HP] == 1, "有血量 → 第 8 项通过");
    CHECK(ok[JF_ACC_HP_SANE] == 0, "2/5 血量不自洽 → 8b 失败");

    // 6) 骨骼少于 7 根 → 10/11 都失败
    memset(&in, 0, sizeof(in));
    in.boneCount = 3; in.boneGeomOK = 1;
    jfAcceptEvaluate(&in, ok);
    CHECK(ok[JF_ACC_BONES] == 0 && ok[JF_ACC_BONE_GEOM] == 0, "3 根骨 → 10/11 失败");

    // 7) 骨骼够多但几何不成立 → 10 通过、11 失败
    memset(&in, 0, sizeof(in));
    in.boneCount = 19; in.boneGeomOK = 0;
    jfAcceptEvaluate(&in, ok);
    CHECK(ok[JF_ACC_BONES] == 1 && ok[JF_ACC_BONE_GEOM] == 0, "19 根但几何不成立 → 11 失败");

    // 8) NULL 输入不崩
    jfAcceptEvaluate(NULL, ok);
    CHECK(ok[0] == 0, "NULL 输入 → 全 0，不崩");
}


// ── ★ v224.3：LocalPlayers 在 {Data@0x30, Num@0x38} 的备用布局 ──────
//   实机 `GI+0x38` 读到 0x1，一直被当成"垃圾指针"。cam-real 用游戏自己的代码证明：
//   这个实例上 Data 在 +0x30、Num 在 +0x38，而 **1 正好是 Num**（单机只有一个 LocalPlayer）。
static void test_cam_altlocal(void) {
    printf("[13] 相机链：GI 的 LocalPlayers 备用布局\n");
    free(s_mem); s_mem = calloc(1, FAKE_SIZE);
    if (!s_mem) { printf("calloc 失败\n"); exit(2); }

    put64(OFF(W, 0x00),  0x20000000ULL);
    put64(OFF(W, 0x1C0), GS);
    put64(OFF(W, 0x220), GI);        // OwningGameInstance

    // ★ 关键：Data 在 +0x30、Num 在 +0x38（值是 1）
    put64(OFF(GI, 0x30), LPDATA);
    put64(OFF(GI, 0x38), 1);
    put64(OFF(GI, 0x40), 1);
    put64(OFF(LPDATA, 0x00), LP);
    put64(OFF(LP, 0x30), PC);        // ULocalPlayer+0x30 = PlayerController
    put64(OFF(PC, 0x360), PCM);      // PC+0x360 = PlayerCameraManager

    float fov = 103.0f;
    putf3(OFF(POV, 0x00), 100.f, 200.f, 300.f);
    putf3(OFF(POV, 0x18), 10.f, 20.f, 0.f);
    putf(OFF(POV, 0x24), fov);

    float L[3] = {0}, R[3] = {0}, F = 0;
    int ok = jfWorldCameraTrace(W, L, R, &F);
    CHECK(ok == 1, "GI 的 LocalPlayers 在 +0x30（Num@0x38=1）→ 备用布局读到相机");
    CHECK(ok && fabsf(F - 103.f) < 0.01f, "FOV = %.1f（期望 103）", (double)F);
    CHECK(ok && fabsf(L[0] - 100.f) < 0.01f, "Location.x = %.1f（期望 100）", (double)L[0]);
}


// ── ★ v224.6：PAC 签名指针 strip ────────────────────────────────
static void test_pac(void) {
    printf("[14] PAC 指针 strip\n");
    free(s_mem); s_mem = calloc(1, FAKE_SIZE);
    if (!s_mem) { printf("calloc 失败\n"); exit(2); }
    // jf_run 22 现场值：world+0x1C0 读出来是 0x1000001F29CDA09
    //   高位 0x1000001F 是 PAC 签名，低 36 位 0x1F29CDA09 = 8.37GB（合法用户空间）
    uint64_t raw = 0x1000001F29CDA09ULL;
    put64(OFF(W, 0x1C0), raw);
    uint64_t gs = jfWorldGameStateStripped(W);
    CHECK(gs == 0x1F29CDA09ULL, "带签名 0x%llX → strip 成 0x%llX（期望 0x1F29CDA09）",
          (unsigned long long)raw, (unsigned long long)gs);
    CHECK(gs >= 0x100000000ULL && gs < 0x8000000000ULL,
          "strip 后落在合法用户空间（%llu GB）", (unsigned long long)(gs >> 30));
    // 干净指针必须原样返回（不能被 strip 改坏）
    put64(OFF(W, 0x1C0), 0x13063E480ULL);
    CHECK(jfWorldGameStateStripped(W) == 0x13063E480ULL, "干净指针原样返回");
}


// ── ★ v224.8：加密槽解出的是 cell 指针，要再解引用一次才是 UWorld ──────
static void test_cell_deref(void) {
    printf("[15] GWorld 加密单元：cell → *(u64*)cell = UWorld\n");
    free(s_mem); s_mem = calloc(1, FAKE_SIZE);
    if (!s_mem) { printf("calloc 失败\n"); exit(2); }
    // cell 在 0x800040000，里面存着真 UWorld
    uint64_t cell = B(0x1F800);      // 别超 FAKE_SIZE
    put64(OFF(cell, 0x00), W);              // *(u64*)cell == W
    put64(OFF(W, 0x1C0), GS);               // 真世界的 GameState
    uint64_t got = jfWorldDeref(cell);
    CHECK(got == W, "cell(0x%llX) 解引用 → 0x%llX（期望 0x%llX）",
          (unsigned long long)cell, (unsigned long long)got, (unsigned long long)W);
    CHECK(jfWorldGameStateStripped(got) == GS, "再读 +0x1C0 拿到 GameState");
}


// ── ★ v226.9：槽候选归一化（cell → UWorld）+ 世界健康度 + 端到端取世界 ──
//   IDA 事实：0x10743b27c `bl sub_10171E354` 返回的是 **cell**（malloc(8)），
//             0x10743b280 `ldr x8,[x0]` 才取到 UWorld，0x10743b284 `ldr x8,[x8,#0x1C0]` 才是 GameState。
//   所以"明文 / 48位掩码 / 解密"三个候选都是 cell，只有"解密+解引用"是 UWorld。
//   这一段就是钉住这条语义：谁把 cell 当 world 用，这里必红。
static void test_slot_resolve(void) {
    printf("[16] 槽候选归一化（cell→UWorld）/ 世界健康度 / 端到端从槽取世界\n");
    build_fake_world();                       // 重新铺一份完整假世界（相机/数组/玩家都在）

    // 让 UWorld / GameState 成为"真 UObject"：vtable 落在 __DATA.__const
    //   [0x10893CA80, 0x1097EABB0) —— main() 里已经 jfWorldSetVtableRange 过
    // ★ v227.2：**vtable 判据改了** —— 不再看 vtable 自身落在哪，
    //   而是看 vtable[0]（第一个虚函数）是否指向 `__text`。
    //   所以假 vtable 必须"可读 + 内容是代码地址"。
    uint64_t CLS  = B(0x1F000);               // ClassPrivate 指向的 UClass 对象
    uint64_t VT   = B(0x1F100);               // 假 vtable 本体
    put64(OFF(VT, 0x00), 0x100004000ULL);     // vtable[0] → __text
    put64(OFF(VT, 0x08), 0x100004000ULL);
    put64(OFF(CLS, 0x00), VT);                // UClass 的 vtable
    put64(OFF(W,   0x00), VT);                // UWorld::vtable
    put64(OFF(W,   0x10), CLS);               // UWorld::ClassPrivate
    put64(OFF(GS,  0x00), VT);                // AGameStateBase::vtable
    put64(OFF(GS,  0x10), CLS);

    // ① 归一化：cell → UWorld
    uint64_t cell = B(0x1F400);
    put64(OFF(cell, 0x00), W);                // *(u64*)cell == UWorld
    uint64_t out = 0;
    const char *how = "?";
    int r1 = jfWorldResolveCandidate(cell, &out, &how);
    CHECK(r1 == 1 && out == W, "cell(0x%llX) → UWorld 0x%llX（期望 0x%llX）",
          (unsigned long long)cell, (unsigned long long)out, (unsigned long long)W);
    CHECK(r1 == 1 && how && strcmp(how, "解引用") == 0, "归一标签 = 「%s」（期望「解引用」）", how ? how : "?");
    // 已经是 UWorld 的候选：直用，不许再解引用（否则会把 vtable 当对象）
    out = 0; how = "?";
    int r2 = jfWorldResolveCandidate(W, &out, &how);
    CHECK(r2 == 1 && out == W && how && strcmp(how, "直用") == 0,
          "UWorld 候选 → 直用 0x%llX（标签「%s」）", (unsigned long long)out, how ? how : "?");
    // 既不是 UObject 也不是 cell → 0
    CHECK(jfWorldResolveCandidate(B(0x1F600), NULL, NULL) == 0, "全 0 的堆地址 → 归一失败（0）");

    // ② jfWorldScore 收到 cell 也必须自己归一（否则分数在邻接堆上算出来）
    {
        JFWorldDiag d;
        memset(&d, 0, sizeof(d));
        (void)jfWorldScore(cell, &d);
        CHECK(d.world == W, "jfWorldScore(cell) 内部归一 → d.world=0x%llX（期望 0x%llX）",
              (unsigned long long)d.world, (unsigned long long)W);
    }

    // ③ 世界健康度三档
    put64(OFF(W, 0x1C0), GS);
    CHECK(jfWorldHealth(W) == 2, "GameState 正常 → 健康度 2（活），实得 %d", jfWorldHealth(W));
    put64(OFF(W, 0x1C0), 0);
    CHECK(jfWorldHealth(W) == 1, "GameState 还没复制（+0x1C0==0）→ 健康度 1（**必须保留**），实得 %d",
          jfWorldHealth(W));
    put64(OFF(W, 0x1C0), 0x10000400BULL);     // 悬垂：指向 __text 中段
    CHECK(jfWorldHealth(W) == 0, "GameState 指向 __text 垃圾 → 健康度 0（可丢），实得 %d",
          jfWorldHealth(W));
    put64(OFF(W, 0x1C0), GS);

    // ④ 端到端：槽里存的是 cell（明文，+0xA0 bit0=0）→ jfWorldFromSlots 必须返回 UWorld
    uint64_t mainBase = B(0x1F800);
    uint64_t slot = mainBase + 0x100;
    put64(slot, cell);                        // 槽 +0 = cell 的副本（IDA 0x10171e3e4）
    JFWorldDiag sd;
    memset(&sd, 0, sizeof(sd));
    uint64_t offs[1] = { 0x100 };
    uint64_t got = jfWorldFromSlots(mainBase, offs, 1, &sd);
    CHECK(got == W, "从槽取出 world=0x%llX（期望 UWorld 0x%llX，不是 cell 0x%llX）",
          (unsigned long long)got, (unsigned long long)W, (unsigned long long)cell);
    CHECK(got != cell, "★ 返回值绝不能是 cell");
    CHECK(sd.camOK == 1 && sd.world == W, "槽候选的 diag：world=0x%llX 相机=%d",
          (unsigned long long)sd.world, sd.camOK);
}


// ── ★ v227.0：投影三点验收（手算期望值，误差 < 0.5px）────────────────
//   为什么单独再测一遍：用户症状是"框跟着视角动"，只有把"已知相机 + 已知目标点 →
//   期望像素"手算出来对上，才能证明 jfW2S 的**轴向/符号/缩放**没问题：
//     画布 1280x720，FOV 90（水平）→ tanH = tan45 = 1，tanV = tanH·H/W = 0.5625
//     屏幕中心 = (640, 360)
static void test_projection_handcalc(void) {
    printf("[17] 投影三点验收（手算期望，<0.5px）：正前 / 右偏 30° / 上方 20°\n");
    const double CW = 1280.0, CH = 720.0;   // 不用 W/H 名字：上面有 #define W/H 假地址宏
    float tanH = jfTanHalfFovH(90.0f);
    float tanV = jfTanHalfFovV(tanH, CW, CH);
    float cam[3] = {0, 0, 0}, rot[3] = {0, 0, 0};
    float x = -1, y = -1, d = 0;

    CHECK(fabsf(tanH - 1.0f) < 1e-5f, "tanH(90°) = 1（水平 FOV）实得 %.6f", (double)tanH);
    CHECK(fabsf(tanV - 0.5625f) < 1e-5f, "tanV = H/W = 0.5625 实得 %.6f", (double)tanV);

    // ① 正前方：目标在相机 +X 上 300 单位 → 屏幕正中（640,360）
    float pFront[3] = {300.0f, 0.0f, 0.0f};
    CHECK(jfW2S(pFront, cam, rot, tanH, tanV, CW, CH, &x, &y, &d), "①正前方点投影成功");
    CHECK(fabsf(x - 640.0f) < 0.5f && fabsf(y - 360.0f) < 0.5f,
          "①正前方 → (%.2f,%.2f) 期望 (640,360)", (double)x, (double)y);
    CHECK(fabsf(d - 300.0f) < 0.5f, "①深度 = %.2f 期望 300", (double)d);

    // ② 右偏 30°：距离 500，yaw +30° → 目标 (500cos30, 500sin30, 0)
    //    vx/vz = tan30 = 0.577350 → x = 640 + tan30·640 = 1009.504
    float pRight[3] = { 500.0f * cosf(30.0f * (float)M_PI / 180.0f),
                        500.0f * sinf(30.0f * (float)M_PI / 180.0f), 0.0f };
    CHECK(jfW2S(pRight, cam, rot, tanH, tanV, CW, CH, &x, &y, &d), "②右偏 30° 投影成功");
    double wantX = 640.0 + 0.5773502691896257 * 640.0;          // 1009.504
    CHECK(x > 640.0f, "②在中心右侧 x=%.2f > 640", (double)x);
    CHECK(fabs(x - wantX) < 0.5, "②x=%.2f 期望 %.2f（tan30 关系）", (double)x, wantX);
    CHECK(fabsf(y - 360.0f) < 0.5f, "②y 仍在中心线上 %.2f", (double)y);

    // ③ 上方 20°：距离 500，pitch +20° → 目标 (500cos20, 0, 500sin20)
    //    vy/vz = tan20 = 0.363970 → y = 360 − (tan20/tanV)·360 = 360 − 232.948 = 127.05
    float pUp[3] = { 500.0f * cosf(20.0f * (float)M_PI / 180.0f), 0.0f,
                     500.0f * sinf(20.0f * (float)M_PI / 180.0f) };
    CHECK(jfW2S(pUp, cam, rot, tanH, tanV, CW, CH, &x, &y, &d), "③上方 20° 投影成功");
    double wantY = 360.0 - (0.36397023426620234 / 0.5625) * 360.0;   // 127.05
    CHECK(y < 360.0f, "③在中心上方 y=%.2f < 360（屏幕 y 向下）", (double)y);
    CHECK(fabs(y - wantY) < 0.5, "③y=%.2f 期望 %.2f（tan20/tanV 关系）", (double)y, wantY);

    // ④ 相机 yaw 转到 +30°（跟目标同向）→ 该点回到正中（验证 yaw 符号与旋转方向）
    float camRotY[3] = {0, 30.0f, 0};
    CHECK(jfW2S(pRight, cam, camRotY, tanH, tanV, CW, CH, &x, &y, &d), "④yaw=−30° 投影成功");
    CHECK(fabsf(x - 640.0f) < 0.5f && fabsf(y - 360.0f) < 0.5f,
          "④相机 yaw=+30° → 右偏 30° 的点回到正中 (%.2f,%.2f)", (double)x, (double)y);

    // ⑤ yaw 归一化：-330° 与 +30° 是同一个朝向
    float camA[3] = {0, 30.0f, 0}, camB[3] = {0, -330.0f, 0};
    float pYaw[3] = { 300.0f * cosf(30.0f * (float)M_PI / 180.0f),
                      300.0f * sinf(30.0f * (float)M_PI / 180.0f), 0.0f };
    float xa = 0, ya = 0, xb = 0, yb = 0;
    CHECK(jfW2S(pYaw, cam, camA, tanH, tanV, CW, CH, &xa, &ya, &d) &&
          jfW2S(pYaw, cam, camB, tanH, tanV, CW, CH, &xb, &yb, &d), "⑤两种等价 yaw 都投影成功");
    CHECK(fabsf(xa - 640.f) < 0.5f && fabsf(xb - 640.f) < 0.5f,
          "⑤yaw=30° 与 yaw=−330° 结果一致 (%.2f / %.2f)", (double)xa, (double)xb);

    // ⑥ 背后丢弃（vz < 1）：这条保证"框不会在转身时从另一侧穿过来"
    float pBack[3] = {-300.0f, 0.0f, 0.0f};
    CHECK(!jfW2S(pBack, cam, rot, tanH, tanV, CW, CH, &x, &y, &d), "⑥背后点被丢弃");
}

// ── ★ v227.0：相机优先级链 ①..⑤ 逐层验收 ──────────────────────────
//   每一层都单独造一个"只有这一层能通"的现场，验证：
//     · 命中层编号对不对
//     · 读到的 loc/rot/fov 是不是那一层的值（不是别的候选碰巧给的）
//     · 5 层全废时必须返回 0（绝不许拿 loc=(0,0,0) 硬撑）
#define CTRL    B(0x20000)          // AController（pawn+0x300 指向它）
#define PCM2    B(0x21000)          // 备用 APlayerCameraManager
static void test_camera_chain(void) {
    printf("[18] 相机优先级链 ①PC直读 ②上一帧 ③world链 ④pawn链 ⑤ControlRotation\n");
    build_fake_world();
    jfWorldCamReset();
    float L[3] = {0}, R[3] = {0}, F = 0;
    char why[1024] = {0};

    // ③ world 链（PC 缓存是空的时候，只能靠 world+0x220→GI→LP→PC）
    int layer = jfWorldCameraChain(W, L, R, &F, why, sizeof(why));
    CHECK(layer == 3, "③ world 链命中（layer=%d）", layer);
    CHECK(fabsf(L[0] - 100.f) < 0.01f && fabsf(F - 90.f) < 0.01f,
          "③ loc=%.1f fov=%.1f（期望 100 / 90）", (double)L[0], (double)F);

    // ① PC 缓存已经有了 → 直读 PCM+0x350 最快
    L[0] = L[1] = L[2] = 0; F = 0;
    layer = jfWorldCameraChain(W, L, R, &F, why, sizeof(why));
    CHECK(layer == 1, "① PC 直读命中（layer=%d）", layer);
    CHECK(fabsf(F - 90.f) < 0.01f, "① fov=%.1f", (double)F);

    // ② 当前帧废掉，只留上一帧 LastFrameCameraCachePrivate(0x21E0+0x10=0x21F0)
    putf3(OFF(POV, 0x00), 0.f, 0.f, 0.f);            // 当前帧 loc 全 0 → 假相机，必须被否
    putf(OFF(POV, 0x24), 0.f);
    putf3(OFF(PCM + 0x21F0, 0x00), 500.f, 600.f, 700.f);
    putf3(OFF(PCM + 0x21F0, 0x18), -5.f, 120.f, 0.f);
    putf(OFF(PCM + 0x21F0, 0x24), 100.f);
    layer = jfWorldCameraChain(W, L, R, &F, why, sizeof(why));
    CHECK(layer == 2, "② 上一帧命中（layer=%d）", layer);
    CHECK(fabsf(L[0] - 500.f) < 0.01f && fabsf(F - 100.f) < 0.01f,
          "② loc=%.1f fov=%.1f（期望 500 / 100）", (double)L[0], (double)F);
    CHECK(fabsf(R[1] - 120.f) < 0.01f, "② yaw=%.1f（期望 120）", (double)R[1]);

    // 恢复当前帧
    putf3(OFF(POV, 0x00), 100.f, 200.f, 300.f);
    putf3(OFF(POV, 0x18), 10.f, 20.f, 0.f);
    putf(OFF(POV, 0x24), 90.f);

    // ④ world 链断（GI=0）、PC 也读不到 PCM → 只能走 pawn→ctrl→pcm 备用链
    put64(OFF(W, 0x220), 0);
    put64(OFF(PC, 0x360), 0);
    put64(OFF(PC, 0x358), 0);
    put64(OFF(PAWN0, 0x300), CTRL);                  // APawn::Controller = 0x300
    put64(OFF(CTRL, 0x2F8), PAWN0);                  // 回指自证
    put64(OFF(CTRL, 0x360), PCM2);                   // AController::PlayerCameraManager
    put64(OFF(PCM2, 0x2C8), CTRL);                   // PCM 回指自证
    putf3(OFF(PCM2 + 0x350, 0x00), 11.f, 22.f, 33.f);
    putf3(OFF(PCM2 + 0x350, 0x18), 1.f, 2.f, 0.f);
    putf(OFF(PCM2 + 0x350, 0x24), 77.f);
    layer = jfWorldCameraChain(W, L, R, &F, why, sizeof(why));
    CHECK(layer == 4, "④ pawn→ctrl→pcm 命中（layer=%d）", layer);
    CHECK(fabsf(L[0] - 11.f) < 0.01f && fabsf(F - 77.f) < 0.01f,
          "④ loc=%.1f fov=%.1f（期望 11 / 77）", (double)L[0], (double)F);

    // ⑤ 备用 PCM 的 POV 也废掉 → 只剩 ControlRotation(0x330) + 上一次的真值 loc
    putf3(OFF(PCM2 + 0x350, 0x00), 0.f, 0.f, 0.f);
    putf(OFF(PCM2 + 0x350, 0x24), 0.f);
    putf3(OFF(CTRL, 0x330), 5.f, 45.f, 0.f);         // AController::ControlRotation
    layer = jfWorldCameraChain(W, L, R, &F, why, sizeof(why));
    CHECK(layer == 5, "⑤ ControlRotation 兜底命中（layer=%d）", layer);
    CHECK(fabsf(R[1] - 45.f) < 0.01f, "⑤ rot.yaw=%.1f 来自 0x330（期望 45）", (double)R[1]);
    CHECK(fabsf(L[0] - 11.f) < 0.01f,
          "⑤ loc=%.1f 只能是上一次的真值（期望 11，绝不是 0）", (double)L[0]);

    // 5 层全废 → 必须返回 0（宁可没相机，也不许拿 (0,0,0) 去投影）
    putf3(OFF(CTRL, 0x330), 0.f, 0.f, 0.f);          // ControlRotation 全 0 = 没写过
    put64(OFF(PAWN0, 0x300), 0);                     // 连 pawn 链也断
    layer = jfWorldCameraChain(W, L, R, &F, why, sizeof(why));
    CHECK(layer == 0, "全废时返回 0（layer=%d）", layer);
    CHECK(strstr(why, "5 层全失败") != NULL, "诊断写明 5 层全失败");
    printf("     why: %.300s\n", why);

    // 清缓存后 ① 不应再命中旧 PC（换局场景：旧 PC 已被释放）
    jfWorldCamReset();
    int layer2 = jfWorldCameraChain(W, L, R, &F, why, sizeof(why));
    CHECK(layer2 != 1, "清缓存后不会再拿旧 PC 直读（layer=%d）", layer2);
    build_fake_world();                              // 恢复现场给后面的用例
}

// ═══════════════════════════════════════════════════════════════════════
//  ★ v227.1：玩家数据链（ASC 兜底 / 护甲 float / 名字判废 / 死亡判定）
//  ─────────────────────────────────────────────────────────────────────
//  针对实机四个症状：
//    1) hp=0/0 甲=0/0 asc=0x0 —— ASC 是懒缓存（Pawn+0x6E8 常为 0）
//    3) 血条全绿没橙色 —— 乱斗 50 甲读不到
//    2) 名字混入乱码 —— 来源不对 / 编码不对
//    4) 死人还在画
// ═══════════════════════════════════════════════════════════════════════
static void test_player_data_chain(void) {
    printf("[19] 玩家数据链：ASC 兜底 / 护甲 / 名字判废 / 死亡\n");
    JFWorldDiag d;
    memset(&d, 0, sizeof(d));
    d.world = W; d.obj = GS; d.objOff = 0x1C0;
    d.arrDataOff = 0x2E0; d.arrNumOff = 0x2E8;
    d.arrOK = 1; d.data = ARRDATA; d.num = 2;

    jfWorldAscReset();               // 清 ASC 缓存，保证每条用例都从零开始找

    // ── ① 正常：Pawn+0x6E8 有值 → 来源 1，hp/甲 都对 ──
    {
        JFPlayerData v[8]; memset(v, 0, sizeof(v));
        int n = jfWorldPlayers(&d, v, 8);
        CHECK(n == 2, "① 读到 %d 条", n);
        CHECK(n >= 1 && v[0].hpOk == 1, "① hpOk = %d（MaxHP 1..10000 验收通过）", n ? v[0].hpOk : -1);
        CHECK(n >= 1 && v[0].ascSrc == 1, "① ASC 来源 = %d（期望 1 = Pawn+0x6E8）", n ? v[0].ascSrc : -1);
        CHECK(n >= 1 && v[0].asc == ASC0, "① asc = 0x%llX（期望 ASC0）", n ? (unsigned long long)v[0].asc : 0ULL);
        CHECK(n >= 1 && v[0].dead == 0, "① 满血不算死（dead=%d）", n ? v[0].dead : -1);
        // 护甲必须是**浮点**：50 甲要精确等于 50.0f（不是整型位模式解出来的乱码）
        CHECK(n >= 1 && v[0].shieldMax == 50.0f && v[0].shield == 37.5f,
              "① 护甲 float：%.3f / %.3f（期望 37.500 / 50.000）",
              n ? (double)v[0].shield : 0.0, n ? (double)v[0].shieldMax : 0.0);
    }

    // ── ② ASC 懒缓存为 0：把 0x6E8 清零，ASC 只在 PawnStateComp(0x14E8) 上 ──
    {
        put64(OFF(PAWN0, 0x6E8), 0);
        put64(OFF(PAWN0, 0x14E8), ASC0);        // PawnStateComp 兜底
        jfWorldAscReset();
        JFPlayerData v[8]; memset(v, 0, sizeof(v));
        int n = jfWorldPlayers(&d, v, 8);
        CHECK(n >= 1 && v[0].hpOk == 1, "② 0x6E8=0 → 仍然读到血 hpOk=%d", n ? v[0].hpOk : -1);
        CHECK(n >= 1 && fabsf(v[0].hpMax - 100.f) < 0.01f,
              "② 兜底读到的 MaxHP = %.1f（期望 100 = 验收闸 1..10000 内）",
              n ? (double)v[0].hpMax : 0.0);
        CHECK(n >= 1 && v[0].ascSrc == 2, "② ASC 来源 = %d（期望 2 = PawnStateComp 0x14E8）",
              n ? v[0].ascSrc : -1);
        put64(OFF(PAWN0, 0x14E8), 0);
    }

    // ── ③ 0x6E8/0x14E8 都空，ASC 也不是 PlayerState → 靠扫 Pawn 内存块
    //      （等价于"遍历 OwnedComponents"，元素步长 0x18、对象指针在 +0x10）──
    {
        put64(OFF(PAWN0, 0x6E8), 0);
        put64(OFF(PAWN0, 0x14E8), 0);
        put64(OFF(PAWN0, 0x2E8), 0);            // 连 PlayerState 都不给
        // 在 Pawn 里模拟一个组件数组：+0x2A0 → COMPARR0，[0] 是无关组件，[1] 是 ASC
        put64(OFF(PAWN0, 0x2A0), COMPARR0);
        put64(OFF(COMPARR0, 0x10), MESH0);      // 元素0：不是 ASC（+0x20F8 不是合法指针）
        put64(OFF(COMPARR0, 0x28), ASC0);       // 元素1：ASC（0x10 + 0x18）
        jfWorldAscReset();
        JFPlayerData v[8]; memset(v, 0, sizeof(v));
        int n = jfWorldPlayers(&d, v, 8);
        CHECK(n >= 1 && v[0].hpOk == 1, "③ 只有组件数组时仍然读到血 hpOk=%d", n ? v[0].hpOk : -1);
        CHECK(n >= 1 && fabsf(v[0].hp - 88.5f) < 0.01f,
              "③ hp = %.1f（期望 88.5，来自组件数组里的 ASC）", n ? (double)v[0].hp : 0.0);
        CHECK(n >= 1 && fabsf(v[0].shieldMax - 50.f) < 0.01f,
              "③ 甲上限 = %.1f（期望 50 = 乱斗重生 50 护甲）", n ? (double)v[0].shieldMax : 0.0);
        CHECK(n >= 1 && v[0].ascSrc == 4, "③ ASC 来源 = %d（期望 4 = 组件数组扫描）",
              n ? v[0].ascSrc : -1);
        put64(OFF(PAWN0, 0x2A0), 0);
        put64(OFF(PAWN0, 0x2E8), 0);
    }

    // ── ④ 验收闸：MaxHP 不合法（0 / 999999）→ 判废，hpOk=0，且**不许判死** ──
    {
        put64(OFF(PAWN0, 0x6E8), ASC0);          // 恢复正常来源（③ 把它清零过）
        jfWorldAscReset();
        putf(OFF(ATTR0, 0x170 + 0x14), 0.0f);           // MaxHealth = 0
        JFPlayerData v[8]; memset(v, 0, sizeof(v));
        int n = jfWorldPlayers(&d, v, 8);
        CHECK(n >= 1 && v[0].hpOk == 0, "④ MaxHP=0 → ASC 判废 hpOk=%d", n ? v[0].hpOk : -1);
        CHECK(n >= 1 && v[0].dead == 0, "④ **血量读不到时绝不判死**（dead=%d）", n ? v[0].dead : -1);
        CHECK(n >= 1 && v[0].valid == 1, "④ 读不到血但人还在场 → 仍然 valid=1（照画）valid=%d",
              n ? v[0].valid : -1);
        putf(OFF(ATTR0, 0x170 + 0x14), 999999.0f);      // MaxHealth 越界
        jfWorldAscReset();
        JFPlayerData w2[8]; memset(w2, 0, sizeof(w2));
        jfWorldPlayers(&d, w2, 8);
        CHECK(w2[0].hpOk == 0, "④ MaxHP=999999 也判废 hpOk=%d", w2[0].hpOk);
        putf(OFF(ATTR0, 0x170 + 0x14), 100.0f);         // 复原
    }

    // ── ⑤ 死亡：hp=0 且 MaxHP 读得到 → dead=1（鲜血量读准了才判死）──
    {
        jfWorldAscReset();
        putf(OFF(ATTR0, 0x0D8 + 0x14), 0.0f);           // Health = 0
        // ★ v228.7：**判死加了滞后**（连续 8 次读到 hp<=0 才算死）——
        //   实机里 hp 偶尔被读成 0（ASC 换实例/受击瞬间），一帧就判死会把活人隐藏。
        //   所以这里连续调 9 次，第 8 次起才 dead=1。
        JFPlayerData v[8]; memset(v, 0, sizeof(v));
        int n = 0;
        for (int rep = 0; rep < 9; rep++) {
            memset(v, 0, sizeof(v));
            n = jfWorldPlayers(&d, v, 8);
        }
        CHECK(n >= 1 && v[0].hpOk == 1, "⑤ hp=0 但 MaxHP=100 → hpOk=%d（血读到了）",
              n ? v[0].hpOk : -1);
        CHECK(n >= 1 && v[0].dead == 1, "⑤ 连续 9 次 hp<=0 且 MaxHP>1 → dead=%d（期望 1）",
              n ? v[0].dead : -1);
        putf(OFF(ATTR0, 0x0D8 + 0x14), 88.5f);          // 复活
        jfWorldAscReset();
        JFPlayerData r[8]; memset(r, 0, sizeof(r));
        jfWorldPlayers(&d, r, 8);
        CHECK(r[0].dead == 0, "⑤ 复活后 dead=%d（期望 0）", r[0].dead);
    }

    // ── ⑥ PawnState 枚举自标定：样本不足时**不许**用它判死 ──
    {
        // 只给"存活样本"，死亡样本 0 条 → 绝不能启用枚举判死
        put64(OFF(PAWN0, 0x6E8), 0);                    // 故意让血量读不到
        jfWorldAscReset();
        put64(OFF(PAWN0, 0x2E8), 0);
        put64(OFF(PAWN0, 0x14E8), STATE0);
        put64(OFF(STATE0, 0x9A - 0x90 + 0x90), 0);      // 占位，下面用 put32 写清楚
        s_mem[(STATE0 + 0x9A) - FAKE_BASE] = 3;         // PawnHealthState = 3
        JFPlayerData v[8]; memset(v, 0, sizeof(v));
        int n = jfWorldPlayers(&d, v, 8);
        CHECK(n >= 1 && v[0].hpOk == 0, "⑥ 血量读不到 hpOk=%d", n ? v[0].hpOk : -1);
        CHECK(n >= 1 && v[0].dead == 0,
              "⑥ 枚举样本不足 → 不判死（dead=%d，严禁全员判死）", n ? v[0].dead : -1);
        put64(OFF(PAWN0, 0x14E8), 0);
        put64(OFF(PAWN0, 0x2E8), PAWN0 + 0x2E8);        // 复原 PlayerState 指针
        put64(OFF(PAWN0, 0x2E8), 0);
        put64(OFF(PAWN0, 0x6E8), ASC0);                 // 恢复血量来源
        jfWorldAscReset();
    }

    // ── ⑦ 名字：非 BMP(代理对) / 替换符 / 控制字符 → 置空，绝不显示乱码 ──
    {
        static const struct { uint16_t u[6]; const char *why; int reject; } CASES[] = {
            { { 0x6D4B, 0x8BD5, 0x0031, 0, 0, 0 },      "正常中文+数字",          0 },
            { { 0x0047, 0x0068, 0x006F, 0x0073, 0x0074, 0 }, "纯 ASCII Ghost",    0 },
            { { 0xD83D, 0xDE00, 0x6D4B, 0, 0, 0 },      "非 BMP（代理对）→ 判废",  1 },
            { { 0x6D4B, 0xFFFD, 0x8BD5, 0, 0, 0 },      "U+FFFD 替换符 → 判废",   1 },
            { { 0x6D4B, 0x0007, 0x8BD5, 0, 0, 0 },      "控制字符 0x07 → 判废",   1 },
            { { 0x6D4B, 0xFFFE, 0x8BD5, 0, 0, 0 },      "非字符 U+FFFE → 判废",   1 },
            { { 0x6D4B, 0xE000, 0x8BD5, 0, 0, 0 },      "私有区 U+E000 → 判废",   1 },
        };
        for (unsigned ci = 0; ci < sizeof(CASES) / sizeof(CASES[0]); ci++) {
            memset(s_mem + (NMBUF - FAKE_BASE), 0, 64);
            memcpy(s_mem + (NMBUF - FAKE_BASE), CASES[ci].u, sizeof(CASES[ci].u));
            put64(OFF(FSTR0, 0x00), NMBUF);
            put32(OFF(FSTR0, 0x08), 6);                 // Num = 6（含结尾 NUL 的口径）
            char nm[96] = {0};
            int got = jfWorldReadNameFString(FSTR0, nm, sizeof(nm));
            if (CASES[ci].reject) {
                CHECK(got == 0 && nm[0] == 0, "⑦ %s → 不显示（got=%d）", CASES[ci].why, got);
            } else {
                CHECK(got > 0 && nm[0] != 0, "⑦ %s → 「%s」", CASES[ci].why, nm);
            }
        }
    }

    // ── ⑧ Num 口径：Num 含 NUL（7）与不含 NUL（6）必须解出同一个名字 ──
    {
        memset(s_mem + (NMBUF - FAKE_BASE), 0, 64);
        const uint16_t nm5[7] = { 0x6D4B, 0x8BD5, 0x31, 0x32, 0x33, 0, 0 };
        memcpy(s_mem + (NMBUF - FAKE_BASE), nm5, sizeof(nm5));
        put64(OFF(FSTR0, 0x00), NMBUF);
        char a[96] = {0}, b[96] = {0};
        put32(OFF(FSTR0, 0x08), 6);                     // 口径A：Num = 字符数
        int ga = jfWorldReadNameFString(FSTR0, a, sizeof(a));
        put32(OFF(FSTR0, 0x08), 7);                     // 口径B：Num = 字符数+1（UE 原生）
        int gb = jfWorldReadNameFString(FSTR0, b, sizeof(b));
        CHECK(ga > 0 && gb > 0 && strcmp(a, b) == 0,
              "⑧ Num=6 与 Num=7 解出同一个名字「%s」/「%s」", a, b);
        CHECK(strcmp(a, "测试123") == 0, "⑧ 名字 = 「%s」（期望 测试123）", a);
    }

    // ── ⑨ 整条链：名字是乱码（非 BMP）→ 名字留空，但人照样画 ──
    //      jfWorldAscReset() 会连名字缓存一起清，所以这里能真的重读一次
    {
        memset(s_mem + (NMBUF - FAKE_BASE), 0, 64);
        const uint16_t bad[4] = { 0xD83D, 0xDE00, 0x31, 0 };   // 非 BMP → 判废
        memcpy(s_mem + (NMBUF - FAKE_BASE), bad, sizeof(bad));
        put64(OFF(PS0, 0x3A0), NMBUF);
        put32(OFF(PS0, 0x3A8), 4);
        jfWorldAscReset();
        JFPlayerData v[8]; memset(v, 0, sizeof(v));
        int n = jfWorldPlayers(&d, v, 8);
        CHECK(n >= 1, "⑨ 读到 %d 条", n);
        CHECK(n >= 1 && v[0].valid == 1, "⑨ 名字乱码但人还在场 valid=%d", n >= 1 ? v[0].valid : -1);
        CHECK(n >= 1 && v[0].name[0] == 0, "⑨ 乱码名字被置空 name='%s'", n >= 1 ? v[0].name : "?");
        CHECK(n >= 1 && v[0].hpOk == 1, "⑨ 名字判废不影响血量链 hpOk=%d", n >= 1 ? v[0].hpOk : -1);
        // 复原
        put64(OFF(PS0, 0x3A0), NAME0);
        put32(OFF(PS0, 0x3A8), 5);
        memset(s_mem + (NMBUF - FAKE_BASE), 0, 64);
        const uint16_t ok[6] = { 0x6D4B, 0x8BD5, 0x31, 0x32, 0x33, 0 };
        memcpy(s_mem + (NMBUF - FAKE_BASE), ok, sizeof(ok));
        put64(OFF(PS1, 0x4E8), PAWN1);
        jfWorldAscReset();
    }
    put64(OFF(PS0, 0x4E8), PAWN0);
    put64(OFF(PS0, 0x328), PAWN0);
}


// ── ★ v227.3：GameState 判据 = "PlayerArray 能遍历"（不靠 vtable）────────
static void test_gs_traversable(void) {
    printf("[20] GameState：能否遍历 PlayerArray 就是唯一判据\n");
    build_fake_world();
    // 故意把 GS 的 vtable 弄成"读不到"（模拟 jf_run 31 里 vtable 落在堆上）
    put64(OFF(GS, 0x00), 0xDEADBEEF000ULL);
    put64(OFF(GS, 0x2E0), ARRDATA);
    put32(OFF(GS, 0x2E8), 2);
    put64(OFF(GS, 0x2D0), 0);                 // AuthorityGameMode 还没复制
    CHECK(jfWorldGameStateSane(GS) == true, "vtable 不标准但 PlayerArray 能遍历 → 判真");

    put32(OFF(GS, 0x2E8), 0);
    put64(OFF(GS, 0x2E0), 0);
    CHECK(jfWorldGameStateSane(GS) == true, "空数组（未开局）→ 也算真");

    put32(OFF(GS, 0x2E8), 120000000);         // 亿级 Num
    CHECK(jfWorldGameStateSane(GS) == false, "Num 亿级 → 判假");

    put32(OFF(GS, 0x2E8), 2);
    put64(OFF(GS, 0x2D0), 0x10000400BULL);    // AuthorityGameMode 指向 __text
    CHECK(jfWorldGameStateSane(GS) == false, "GameMode 指向代码段 → 判假");
}


// ── ★ v227.4：cell 绝不能抢在"解引用"前面直用 ──────────────────────
static void test_cell_not_direct(void) {
    printf("[21] cell 不许抢答：先验 *(cell) 再验 cell 自己\n");
    build_fake_world();
    uint64_t VT = B(0x1F100);
    put64(VT, 0x100004000ULL);
    uint64_t CLSQ = B(0x1F180);
    put64(CLSQ, VT);
    put64(OFF(W, 0x00), VT);  put64(OFF(W, 0x10), CLSQ);
    put64(OFF(GS, 0x00), VT); put64(OFF(GS, 0x10), CLSQ);

    uint64_t cell = B(0x1F480);
    put64(OFF(cell, 0x00), W);          // cell → UWorld
    // 让 cell "自己看起来像对象"：给它 +0x1C0 / +0x220 填垃圾指针（模拟堆邻接）
    put64(OFF(cell, 0x1C0), GS);
    put64(OFF(cell, 0x220), B(0x1F600));

    uint64_t out = 0; const char *how = "?";
    int r = jfWorldResolveCandidate(cell, &out, &how);
    CHECK(r == 1 && out == W, "cell 的 +0x1C0 也像指针时，仍然解引用到 UWorld（实得 0x%llX）",
          (unsigned long long)out);
    CHECK(strncmp(how, "解引用", strlen("解引用")) == 0, "标签是「解引用」而不是「直用」（实得 %s）", how);
}


// ── ★ v227.5：枚举排序 —— 人数多的世界优先 ─────────────────────────
static void test_enumerate_pick(void) {
    printf("[22] 枚举排序：按 PlayerArray 人数选世界\n");
    build_fake_world();
    uint64_t VT = B(0x1F100);
    put64(VT, 0x100004000ULL);
    uint64_t CLSQ = B(0x1F180);
    put64(CLSQ, VT);

    // 两个"世界"：W（Num=2）和一个只有 1 人的世界 W1
    uint64_t W1 = B(0x1F500), GS1 = B(0x1F600), AR1 = B(0x1F700), PS = B(0x1F780);
    put64(OFF(W1, 0x00), VT); put64(OFF(W1, 0x10), CLSQ);
    put64(OFF(W1, 0x1C0), GS1);
    put64(OFF(W1, 0x30), B(0x1F580));       // PersistentLevel
    put64(OFF(W1, 0x220), B(0x1F5C0));      // OwningGameInstance
    put64(OFF(GS1, 0x00), VT); put64(OFF(GS1, 0x10), CLSQ);
    put64(OFF(GS1, 0x2E0), AR1);
    put32(OFF(GS1, 0x2E8), 1);
    put64(OFF(AR1, 0x00), PS);
    put64(OFF(PS, 0x00), VT); put64(OFF(PS, 0x10), CLSQ);
    put64(OFF(PS, 0x328), B(0x1F7C0));

    // 两个槽，各放一个 cell
    // 注意：每个槽自己要占 0xA8 字节（+0x80 索引表、+0xA0 flag），间隔必须 > 0xA8
    uint64_t slotA = B(0x1F800), slotB = B(0x1FA00);
    uint64_t cellA = B(0x1FB00), cellB = B(0x1FB80);
    // 槽指纹：+0x80 索引都 < 0xA8，+0xA0 flag=1
    for (int i = 0; i < 8; i++) {
        put32(slotA + 0x80 + i * 4, (uint32_t)i);
        put32(slotB + 0x80 + i * 4, (uint32_t)i);
    }
    s_mem[(slotA + 0xA0) - FAKE_BASE] = 1;
    s_mem[(slotB + 0xA0) - FAKE_BASE] = 1;
    put64(cellA, W);      // A → 2 人的世界
    put64(cellB, W1);     // B → 1 人的世界
    put64(slotA, cellA);  // ★ 槽 +0 存的是 cell 的副本（IDA 0x10171e3e4 `*(u16*)slot = v2`）
    put64(slotB, cellB);

    uint32_t offs[2] = { (uint32_t)(slotA - FAKE_BASE), (uint32_t)(slotB - FAKE_BASE) };
    JFWorldCand out[8];
    int n = jfWorldEnumerate(NULL, offs, 2, FAKE_BASE, out, 8);
    CHECK(n >= 2, "枚举出 %d 个候选（期望 ≥2）", n);
    CHECK(n >= 1 && out[0].world == W, "排第一的是 2 人的世界（实得 0x%llX，期望 0x%llX）",
          (unsigned long long)(n >= 1 ? out[0].world : 0), (unsigned long long)W);
    CHECK(n >= 2 && out[1].world == W1, "排第二的是 1 人的世界（实得 0x%llX）",
          (unsigned long long)(n >= 2 ? out[1].world : 0));
}


// ── ★ v228.13：W2S 出口总闸（NaN / 量级）───────────────────────────
static void test_w2s_gate(void) {
    printf("[23] W2S 出口总闸：NaN / 侧面爆坐标都要被判失败\n");
    float cam[3] = {0, 0, 100};
    float rot[3] = {0, 0, 0};        // 朝 +X
    float th = 1.0f, tv = 0.5625f;
    float CWPx = 1280, CHPx = 720;      // 别用 W/H（那是宏）
    float sx = 0, sy = 0, dd = 0;

    // ① 正常点必须成功
    float ok[3] = {500, 0, 100};
    CHECK(jfW2S(ok, cam, rot, th, tv, CWPx, CHPx, &sx, &sy, &dd), "正前方点 → 成功");

    // ② world 里有 NaN → 必须失败（以前返回 true，坐标是 NaN，整段图元被丢）
    float nanw[3] = {NAN, 0, 100};
    CHECK(!jfW2S(nanw, cam, rot, th, tv, CWPx, CHPx, &sx, &sy, &dd), "world 含 NaN → 判失败");

    // ③ 侧面 89°（vz 刚过 1，vx 巨大）→ 坐标几万 px，必须失败
    float side[3] = {20.0f, 2000.0f, 100};        // 几乎正侧面，横向 2000cm
    CHECK(!jfW2S(side, cam, rot, th, tv, CWPx, CHPx, &sx, &sy, &dd),
          "侧面极端值 → 判失败（不让几万 px 的坐标流出去）");

    // ④ 骨点 z=1e6 → 纵向 -87 万，必须失败
    float high[3] = {500, 0, 100 + 1.0e6f};
    CHECK(!jfW2S(high, cam, rot, th, tv, CWPx, CHPx, &sx, &sy, &dd), "z 异常大 → 判失败");

    // ⑤ cam 是 NaN → 必须失败
    float badcam[3] = {NAN, 0, 100};
    CHECK(!jfW2S(ok, badcam, rot, th, tv, CWPx, CHPx, &sx, &sy, &dd), "cam 含 NaN → 判失败");
}


// ── ★ v228.16：护甲 = BaseValue(+0x1B0)，不是 CurrentValue(+0x1B4) ──────
static JFWorldDiag g_diagA;
static void test_armor_base(void) {
    printf("[24] 护甲读 BaseValue（重生 50 甲、未受伤时 Current=0）\n");
    build_fake_world();
    jfWorldAscReset();
    build_fake_world();   // reset 后重铺（reset 会清 ASC 缓存）
    // 造：Health 正常、Shield Current=0（没受伤）、Shield Base=50、MaxShield Base=50
    putf(OFF(ATTR0, 0x0D8 + 0x14), 88.5f);   // Health.Current
    putf(OFF(ATTR0, 0x1A0 + 0x10), 50.0f);   // Shield.BaseValue  (+0x1B0)
    putf(OFF(ATTR0, 0x1A0 + 0x14), 0.0f);    // Shield.CurrentValue(+0x1B4) = 0
    putf(OFF(ATTR0, 0x218 + 0x10), 50.0f);   // MaxShield.Base    (+0x228)
    putf(OFF(ATTR0, 0x218 + 0x14), 50.0f);   // MaxShield.Current (+0x22C)
    putf(OFF(ATTR0, 0x210), 0.0f);           // ShieldDecayed = 0（没被打空过）
    memset(&g_diagA, 0, sizeof(g_diagA));
    g_diagA.world = W; g_diagA.obj = GS; g_diagA.objOff = 0x1C0;
    g_diagA.arrDataOff = 0x2E0; g_diagA.arrNumOff = 0x2E8;
    g_diagA.arrOK = 1; g_diagA.data = ARRDATA; g_diagA.num = 2;
    JFPlayerData v[8]; memset(v, 0, sizeof(v));
    int n = jfWorldPlayers(&g_diagA, v, 8);
    CHECK(n >= 1 && v[0].hpOk == 1, "hpOk=1（实得 %d）", n ? v[0].hpOk : -1);
    CHECK(n >= 1 && fabsf(v[0].shield - 50.f) < 0.01f,
          "未受伤 → 护甲读 BaseValue = %.1f（期望 50，不是 0）", n ? (double)v[0].shield : -1.0);
    CHECK(n >= 1 && fabsf(v[0].shieldMax - 50.f) < 0.01f,
          "护甲上限 = %.1f（期望 50）", n ? (double)v[0].shieldMax : -1.0);

    // 受伤后 Current 有值 → 用 Current
    putf(OFF(ATTR0, 0x1A0 + 0x14), 30.0f);
    memset(v, 0, sizeof(v));
    jfWorldPlayers(&g_diagA, v, 8);
    CHECK(fabsf(v[0].shield - 30.f) < 0.01f, "受伤后 Current=30 → 护甲 %.1f", (double)v[0].shield);

    // 打空：Current=0 且 Decayed>0 → 判 0（不是 50）
    putf(OFF(ATTR0, 0x1A0 + 0x14), 0.0f);
    putf(OFF(ATTR0, 0x210), 50.0f);
    memset(v, 0, sizeof(v));
    jfWorldPlayers(&g_diagA, v, 8);
    CHECK(fabsf(v[0].shield) < 0.01f, "打空（Decayed>0 且 Current=0）→ 护甲 %.1f（期望 0）",
          (double)v[0].shield);
}

// ── 样式2 血环角度：满圈 12 点，扣血缺口从 12 点顺时针 ──
static void test_ring_arc(void) {
    printf("[25] 样式2 血环角度（12 点锚定，缺口顺时针）\n");
    const float TWO = 6.2831855f, TOP = -1.5707963f;
    float a0 = 0, a1 = 0;
    jfHpRingArc(1.0f, &a0, &a1);
    CHECK(fabsf(a0 - TOP) < 1e-4f && fabsf(a1 - (TOP + TWO)) < 1e-4f,
          "满血：起点=终点=12点（整圈）");
    jfHpRingArc(2.0f / 3.0f, &a0, &a1);
    CHECK(fabsf(a0 - (TOP + TWO / 3.0f)) < 1e-4f, "剩 2/3 血：起点在 4 点（%.3f）", (double)a0);
    CHECK(fabsf(a1 - (TOP + TWO)) < 1e-4f, "终点仍钉在 12 点");
    jfHpRingArc(0.5f, &a0, &a1);
    CHECK(fabsf(a0 - (TOP + TWO / 2.0f)) < 1e-4f, "剩 1/2 血：起点在 6 点");
    jfHpRingArc(0.0f, &a0, &a1);
    CHECK(fabsf(a0 - (TOP + TWO)) < 1e-4f, "空血：起点回到 12 点（无弧）");
}

int main(void) {
    printf("=== JFWorld 主机端单测（假地址空间，偏移全部照 IDA 反射表）===\n");
    build_fake_world();
    jfWorldSetReader(fake_rd);
    jfWorldSetImageRange(0x100000000ULL, 0xA840000ULL);
    jfWorldSetVtableRange(0x10893CA80ULL, 0xEB0000ULL);

    test_camera();
    test_players();
    test_bones();
    test_visibility();
    test_score();
    test_projection();
    test_geometry();
    test_names();
    test_pick();
    test_touchmap();
    test_bonecheck();
    test_accept();
    test_cam_altlocal();
    test_pac();
    test_cell_deref();
    test_slot_resolve();
    test_gs_traversable();
    test_cell_not_direct();
    test_enumerate_pick();
    test_w2s_gate();
    test_armor_base();
    test_projection_handcalc();   // ★ v227.0
    test_camera_chain();          // ★ v227.0
    test_player_data_chain();     // ★ v227.1
    test_ring_arc();              // ★ v237

    free(s_mem);
    printf("=== %s（失败 %d 项）===\n", g_fail ? "有失败" : "全部通过", g_fail);
    return g_fail ? 1 : 0;
}
