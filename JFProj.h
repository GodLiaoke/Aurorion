//
//  JFProj.h  —— 视角基 + 世界坐标→屏幕坐标（纯 C，设备端和主机端单测共用同一份）
//
//  为什么单独抽出来：
//    "框飘/框乱/转视角就飞" 这类问题九成出在这两个函数里（轴向、FOV 轴向、手性）。
//    抽成 header 以后 tests/ 里的假地址空间单测能直接算"已知相机 + 已知世界点 → 屏幕像素"，
//    在电脑上就能判定偏没偏、偏多少，不用上机肉眼比。
//
//  约定（和 UE4 FRotator 一致）：rot = (Pitch, Yaw, Roll)，单位度；
//    fwd = (cosP·cosY, cosP·sinY, sinP)
//    rgt = (sinR·sinP·cosY − cosR·sinY, sinR·sinP·sinY + cosR·cosY, −sinR·cosP)
//    up  = (−(cosR·sinP·cosY + sinR·sinY), cosY·sinR − cosR·sinP·sinY, cosR·cosP)
//  这是右手系：fwd × rgt = up。
//
//  ★ v162 的 FOV 轴向修正（"框跟不上人 / 一转视角框就飞"的几何根因）：
//    旧代码横轴也除 tanHalfFovV，而 tanHalfFovV = tanH × (H/W)，
//    于是横轴实际用的比例尺是"正确值的 W/H 倍"——横屏 874x402 下就是 2.17 倍。
//    正确：横轴用 tanH，纵轴用 tanV = tanH × H/W（UE 的 FOVAngle 是水平 FOV）。
//
#ifndef JFProj_h
#define JFProj_h

#include <math.h>
#include <stdbool.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static inline void jfBasis(const float rot[3], float fwd[3], float rgt[3], float up[3]) {
    const float D2R = (float)(M_PI / 180.0);
    float P = rot[0] * D2R, Y = rot[1] * D2R, R = rot[2] * D2R;
    float CP = cosf(P), SP = sinf(P), CY = cosf(Y), SY = sinf(Y), CR = cosf(R), SR = sinf(R);

    fwd[0] = CP * CY;                  fwd[1] = CP * SY;                  fwd[2] = SP;
    rgt[0] = SR * SP * CY - CR * SY;   rgt[1] = SR * SP * SY + CR * CY;   rgt[2] = -SR * CP;
    up[0]  = -(CR * SP * CY + SR * SY); up[1] = CY * SR - CR * SP * SY;   up[2] = CR * CP;
}

/// 世界坐标 → 画布坐标（左上角原点，x 向右、y 向下）。
/// 返回 false = 在相机后面 / 深度太近（调用方这一帧丢这个点）。
/// W/H 用 double：设备端传 CGFloat，主机端单测直接传像素。
///
/// ── ★ v227.0 审计结论（对着 UE4 FRotationMatrix / PerspectiveMatrix 逐项核过）──
///   ① 基向量：UE4 FRotationMatrix(Rot) 的三轴就是
///        X = ( CP·CY,              CP·SY,              SP            )
///        Y = ( SR·SP·CY − CR·SY,   SR·SP·SY + CR·CY,  −SR·CP        )
///        Z = ( −(CR·SP·CY + SR·SY), CY·SR − CR·SP·SY,  CR·CP        )
///      与 jfBasis() 逐字相同 → **pitch 正号 = 抬头**（SP 进 fwd.z），yaw 正号 = 向右转。
///      X×Y = Z 数值成立（UE 是左手系，但标准叉积在这里同号），单测里有断言。
///   ② 透视除法：UE4 PerspectiveMatrix(FOV, W, H) 的
///        M[0][0] = 1/TanHalfFOV,  M[1][1] = W/(TanHalfFOV·H)
///      其中 FOV 是 **水平** FOV。所以
///        屏幕 x 偏移占比 = vx/(vz·tanH)，屏幕 y 偏移占比 = vy/(vz·tanV)，tanV = tanH·H/W。
///      横向若也用 tanV，比例尺会差 W/H 倍（横屏 874x402 差 2.17 倍）—— v162 修的就是这个。
///   ③ 屏幕 y 轴**向下**：UE 里 vy>0 是"目标在相机上方"，画布 y 要变小 →
///      `y = H/2 − (vy/(vz·tanV))·H/2`（负号在，单测 [6]/[17] 用"上方 20° → y<中心"钉住）。
///   ④ yaw 归一化：sin/cos 对任意 yaw（含 ±360 外、含负值）天然周期，
///      不需要先归一化；单测断言 yaw=30° 与 yaw=−330° 结果完全一致。
///   ⑤ vz < 1.0f 直接丢弃：这是"转身时框从另一侧穿过来"的唯一防线（UE 世界单位=cm）。
static inline bool jfW2S(const float world[3], const float cam[3], const float rot[3],
                         float tanH, float tanV, double W, double H,
                         float *ox, float *oy, float *depth) {
    float fwd[3], rgt[3], up[3];
    jfBasis(rot, fwd, rgt, up);
    if (tanH < 1e-4f) tanH = 1e-4f;
    if (tanV < 1e-4f) tanV = 1e-4f;

    float d[3] = { world[0] - cam[0], world[1] - cam[1], world[2] - cam[2] };
    float vz = d[0] * fwd[0] + d[1] * fwd[1] + d[2] * fwd[2];
    if (vz < 1.0f) return false;                 // 背后 / 贴脸 → 丢弃
    float vx = d[0] * rgt[0] + d[1] * rgt[1] + d[2] * rgt[2];
    float vy = d[0] * up[0]  + d[1] * up[1]  + d[2] * up[2];

    // ★ v228.13：**出口总闸（prim-bug 实测的三类坏坐标都从这里漏出去的）**。
    //   以前只挡 `vz < 1`，于是：
    //     · 偏角 86~90° 的人 → vx/vz 爆到几百米 → x = 7000~40000 px（超出 8 倍画布）
    //     · world 里有 NaN   → x/y 全是 NaN，而本函数**返回 true**（调用方以为成功）
    //     · 骨点 z 读成 1e6  → y = -873799
    //   这三类会让该玩家整段图元（框 2 + 卡片 7 + 线 28 + 文字 3 + 射线 1 ≈ 49 个）全部被
    //   jfPrimOk 丢掉 —— 日志里"坏图元"就是这么涨起来的。
    //   现在在**出口**统一判：非有限 / 超出画布 6 倍 → 直接返回 false（调用方丢这个点）。
    if (!isfinite(d[0]) || !isfinite(d[1]) || !isfinite(d[2])) return false;
    if (!isfinite(vx) || !isfinite(vy) || !isfinite(vz)) return false;
    float sx = (float)(W * 0.5) + (vx / (vz * tanH)) * (float)(W * 0.5);
    float sy = (float)(H * 0.5) - (vy / (vz * tanV)) * (float)(H * 0.5);
    if (!isfinite(sx) || !isfinite(sy)) return false;
    // 画布 6 倍以外一律不认（8 倍是 jfPrimOk 的最终防线，这里提前一层）
    if (sx < -(float)W * 6.f || sx > (float)W * 7.f) return false;
    if (sy < -(float)H * 6.f || sy > (float)H * 7.f) return false;
    if (ox) *ox = sx;
    if (oy) *oy = sy;
    if (depth) *depth = vz;
    return true;
}


/// ★ v279：**骨骼专用 W2S**（照蝴蝶 DrawFixed.mm 的 W2S）。
///   蝴蝶：`if (oz < 1) oz = 1;` 之后**照样投影**，不因为"贴脸/近平面"丢点。
///   我们原来 `vz<1` 直接 return false → 近距离腿骨（脚/小腿伸向相机）被丢，
///   表现就是"骨骼下半身老是缺、框也不到腿"。
///   其它图元（框/卡片/距离）仍用严格版，避免贴脸巨框。
static inline bool jfW2SClamp(const float world[3], const float cam[3], const float rot[3],
                              float tanH, float tanV, double W, double H,
                              float *ox, float *oy, float *depth) {
    float fwd[3], rgt[3], up[3];
    jfBasis(rot, fwd, rgt, up);
    if (tanH < 1e-4f) tanH = 1e-4f;
    if (tanV < 1e-4f) tanV = 1e-4f;
    float d[3] = { world[0] - cam[0], world[1] - cam[1], world[2] - cam[2] };
    if (!isfinite(d[0]) || !isfinite(d[1]) || !isfinite(d[2])) return false;
    float vz = d[0] * fwd[0] + d[1] * fwd[1] + d[2] * fwd[2];
    if (vz < 1.0f) vz = 1.0f;                 // ★ 蝴蝶同款：夹住，不丢
    float vx = d[0] * rgt[0] + d[1] * rgt[1] + d[2] * rgt[2];
    float vy = d[0] * up[0]  + d[1] * up[1]  + d[2] * up[2];
    if (!isfinite(vx) || !isfinite(vy) || !isfinite(vz)) return false;
    float sx = (float)(W * 0.5) + (vx / (vz * tanH)) * (float)(W * 0.5);
    float sy = (float)(H * 0.5) - (vy / (vz * tanV)) * (float)(H * 0.5);
    if (!isfinite(sx) || !isfinite(sy)) return false;
    if (sx < -(float)W * 6.f || sx > (float)W * 7.f) return false;
    if (sy < -(float)H * 6.f || sy > (float)H * 7.f) return false;
    if (ox) *ox = sx;
    if (oy) *oy = sy;
    if (depth) *depth = vz;
    return true;
}

/// UE 的水平 FOV(度) → tan(h/2)
static inline float jfTanHalfFovH(float fovDeg) {
    if (!(fovDeg > 10.0f && fovDeg < 180.0f)) fovDeg = 90.0f;     // 兜底：和 Core-SET 一致
    return tanf(fovDeg * (float)M_PI / 180.0f * 0.5f);
}

/// 由水平 tan 和画布宽高算垂直 tan
static inline float jfTanHalfFovV(float tanH, double W, double H) {
    double r = (W > 1.0) ? (H / W) : 1.0;
    float v = (float)(tanH * r);
    return (v < 1e-4f) ? 1e-4f : v;
}


// ── 框 / 头圈 / FOV 圈的几何（原来是 JFESP.m 里的内联算式，抽出来给单测用） ──

/// 由 19 个已投影骨骼点算框：头顶、框底、头半径。
/// · 头顶 = 头骨 y − 头半径 × 1.15（照直装 esp.mm）
/// · 框底 = 脚骨（槽 13~16，取屏幕上最低的那个）
/// · 头半径 = |头骨 y − 颈骨 y| × 0.45，夹在 [3.5, 13]
/// 返回 false = 点太少（调用方走缓存/不画）。
static inline bool jfBoxFromBones(const float *sx, const float *sy, const int *ok, int n,
                                  float fallbackTop, float fallbackBot,
                                  float *outTop, float *outBot, float *outHeadR,
                                  int slotMode) {
    (void)sx;
    if (!sy || !ok || n <= 0) return false;
    float headR = 0.0f;
    // ★ v234：颈骨槽位按拓扑选：名字18槽=1(Neck)，几何19槽=4(Spine3，旧槽序里 1 是盆骨)
    int iNeck = slotMode ? 1 : 4;
    if (n > 1 && ok[0] && ok[iNeck]) {
        headR = fabsf(sy[0] - sy[iNeck]) * 0.45f;
        if (headR < 3.5f) headR = 3.5f;
        // ★ v230.28：**上限 13 改成 40**。
        //   近距离（3~6m）头顶在屏幕上就有 30~50px 宽，headR 被卡在 13 时
        //   `top = 头骨.y - 13*1.15` 只到眉毛 → 方框顶在头上，**骨骼的头露在框外**
        //   （用户看的"覆盖不到头"就是这个）。远距离 headR 本来就 <13，不受影响。
        if (headR > 40.0f) headR = 40.0f;
    }
    float top = ok[0] ? (sy[0] - headR * 1.15f) : fallbackTop;
    float bot = -1e9f;
    bool hasBot = false;
    // ★ v234：**脚骨槽位按当前拓扑选**。
    //   旧几何 19 槽：13=R_Foot、16=L_Foot；
    //   名字 18 槽（本作正常模式）：14=R_Foot、17=L_Foot。
    //   老代码写死 {13,14,15,16}，名字槽下会漏掉 L_Foot(17)、混进左右髋/膝 →
    //   蹲下/跑动一只脚低时框底画高，骨骼的脚露在框外。
    static const int kFootOld[2] = { 13, 16 };
    static const int kFootNew[2] = { 14, 17 };
    const int *kFoot = slotMode ? kFootNew : kFootOld;
    for (int i = 0; i < 2; i++) {
        int k = kFoot[i];
        if (k >= n || !ok[k]) continue;
        if (sy[k] > bot) { bot = sy[k]; hasBot = true; }
    }
    if (!hasBot || bot < top + 8.0f) {
        // ★ v285：**脚必须在头下面**。脚骨缺失/被近平面夹到头上时 bot<=top，
        //   以前会落到 fallbackBot（也可能是头顶上方）→ bh<6 夹出"头顶一条 6px 框"。
        if (fallbackBot > top + 8.0f) bot = fallbackBot;
        else bot = top + 62.0f;                 // 最后兜底：成年人最小屏高
        hasBot = true;
    }
    // ★ v230.28：**脚底留一点余量**。原版 bot 就是脚骨 y，脚掌（脚踝以下那截）
    //   永远在框外 → "覆盖不到脚底板"。这里按身高比例往下放 3%（最少 2px）。
    {
        float hgt = bot - top;
        if (hgt > 1.0f) {
            float m = hgt * 0.03f;
            if (m < 2.0f) m = 2.0f;
            bot += m;
        }
    }
    if (outTop) *outTop = top;
    if (outBot) *outBot = bot;
    if (outHeadR) *outHeadR = headR;
    return true;
}

/// 框宽 = 框高 × 0.45
static inline float jfBoxWidthFromHeight(float bh) {
    float w = bh * 0.45f;
    return (w < 2.0f) ? 2.0f : w;
}

/// 头圈（骨骼模式）：半径同上，圆心比头骨略上抬 0.12r
static inline void jfHeadRing(const float *sy, const int *ok, int n,
                              float *outX_unused, float *outCy, float *outR) {
    (void)outX_unused;
    float r = 0.0f;
    if (n > 1 && ok && ok[0] && ok[1]) {
        r = fabsf(sy[0] - sy[1]) * 0.45f;
        if (r < 3.5f) r = 3.5f;
        if (r > 13.0f) r = 13.0f;
    }
    if (outR) *outR = r;
    if (outCy) *outCy = (ok && n > 0 && ok[0]) ? (sy[0] - 0.12f * r) : 0.0f;
}

/// 样式2 血环角度：终点钉在 12 点（-π/2），起点随扣血顺时针后移。
///   满血 → a0 == a1（整圈）；剩 2/3 → 起点在 4 点，弧 4→12。
///   这是"1 连到 12 / 扣血变 4 连到 12"的唯一实现，宿主/位图两条路共用。
static inline void jfHpRingArc(float hp, float *a0, float *a1) {
    const float TWO = 6.2831855f;
    const float TOP = -1.5707963f;          // CG 角度：0=3点，顺时针增大，-π/2=12点
    if (!(hp > 0.f)) hp = 0.f;
    if (hp > 1.f) hp = 1.f;
    float sw = TWO * hp;
    if (a0) *a0 = TOP + (TWO - sw);
    if (a1) *a1 = TOP + TWO;
}

/// FOV 圈半径：H*0.30*(aimFov/120)，最小 8
static inline float jfFovRingRadius(double H, float aimFov) {
    if (!(aimFov > 1.0f && aimFov < 360.0f)) aimFov = 120.0f;
    float r = (float)(H * 0.30) * (aimFov / 120.0f);
    return (r < 8.0f) ? 8.0f : r;
}


// ── 画布坐标 ⇄ 游戏窗口坐标（触摸注入/指示点用）──────────────────────
//   我们画在"画布点空间"（874x402 这种），触摸要喂给"游戏窗口空间"
//   （可能是 2622x1206 像素，也可能跟画布一样）。两个空间只差一个比例尺：
//     k = gameSize / canvasSize
//   ⚠️ 不涉及旋转：游戏窗口坐标本身就是游戏自己的朝向，画布也按同一朝向建（rot 只作用于图层）。
//   gw/gh <= 1（还没拿到窗口尺寸）→ 按 1:1，宁可不动也别把指针甩飞。
static inline void jfCanvasToGame(double W, double H, double gw, double gh,
                                  double cx, double cy, double *gx, double *gy) {
    double kx = (gw > 1.0 && W > 1.0) ? gw / W : 1.0;
    double ky = (gh > 1.0 && H > 1.0) ? gh / H : 1.0;
    if (gx) *gx = cx * kx;
    if (gy) *gy = cy * ky;
}

static inline void jfGameToCanvas(double W, double H, double gw, double gh,
                                  double gx, double gy, double *cx, double *cy) {
    double kx = (gw > 1.0 && W > 1.0) ? W / gw : 1.0;
    double ky = (gh > 1.0 && H > 1.0) ? H / gh : 1.0;
    if (cx) *cx = gx * kx;
    if (cy) *cy = gy * ky;
}

#endif /* JFProj_h */
