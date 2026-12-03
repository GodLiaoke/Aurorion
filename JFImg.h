//
//  JFImg.h  （v206 新增）
//  "一帧一张图"：整屏 ESP 在本进程用 CoreGraphics 画成位图，
//  SpringBoard 里只留 **一个** 全屏 UIView（layer.contents = CGImage）。
//
//  ── 为什么要把视图体系整个换掉 ────────────────────────────────────
//  v1xx~v205 的画法是"每个玩家一堆 UIView，每帧远程改几何"：
//      10 个玩家 × (方框 + 卡片 + 血条 + 名字 + 距离 + 射线 …) ≈ 每帧 60~180 条远程消息
//  每一条消息都要 hijack SpringBoard 的一条线程、跑一次 objc_msgSend、再把栈换回来。
//  两个后果，缺一不可地都要命：
//    ① **注销**：异步 perform 和下一帧的 setArgument: 抢同一个 NSInvocation 的参数区，
//       主线程 invoke 的时候读到的是"两帧各一半"的字节。两个 double 拼出来的
//       CGRect 很容易是 NaN —— CALayer 一收到 NaN 的 position 就抛异常 abort。
//       SpringBoard 主线程 abort == 注销。**这就是「只开方框也注销」的真正原因**，
//       和"视图太多"没关系，1 个框也照样中。
//    ② **上不了高帧**：就算全部改同步（不撕裂），10 个玩家也要 60 条消息/帧，
//       按每条 100~300µs 算 = 6~18ms，天生锁死在 30~60fps，怎么调参数都是蚊子腿。
//
//  v206 的解法：**每帧只发 1 条消息**（layer setContents:，而且同步、不会撕裂），
//  像素用 remote_write 直接 memcpy 进 SpringBoard 的堆（那几页映射一次就缓存住）。
//  于是：
//    · 远程消息 3 条/帧（write + setArgument + perform），120fps = 360 条/秒（以前 2 万+）
//    · 不再有 NSInvocation 参数被两帧同时改 → 不再有 NaN → 不再注销
//    · 全部画法（方框/血条/卡片/名字/距离/骨骼/射线/预警/瞄准线/FOV圈/触摸点）
//      都进同一张图，加功能**不增加**任何远程消息
//

#ifndef JFImg_h
#define JFImg_h

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#ifdef JFIMG_LOCAL_ONLY
@class RemoteCall;                 // 模拟器里的渲染测试不碰 RemoteCall
#else
#import "TaskRop/RemoteCall.h"
#endif

typedef struct {
    int      pid;
    uint64_t container;     // 挂在哪个容器里（_hud.container）
    CGFloat  W, H;          // 画布点数（和 JFFrameInv 的坐标系一致）
    CGFloat  scale;         // 位图倍率（2.0 = 清晰，1.0 = 省带宽）
    int      pxW, pxH;
    size_t   bytes;
    uint8_t *mirror;        // 本进程镜像（CGBitmapContext 直接画在这里）
    void    *ctx;           // CGBitmapContextRef
    uint64_t data;          // SB 里的 NSMutableData（retain 住，缓冲不会被回收/搬家）
    uint64_t buf;           // data.mutableBytes（SB 里的像素地址）
    uint64_t cs;            // SB 里的 DeviceRGB 色彩空间（建一次）
    uint64_t prov;          // SB 里的 CGDataProvider（永远指向 buf，建一次）
    uint64_t cur;           // 当前挂在 layer.contents 上的 CGImageRef
    // ★ 为什么"每帧新建一张 CGImage"而不是复用两张交替：
    //   CA 的 contents 是**按对象身份**判定的，同一个 CGImageRef 再 set 一次可能命中
    //   渲染树里的旧纹理（画面停在上一次上传的像素上）。每帧新建一张（provider 复用，
    //   不拷数据）+ 设完把上一张 release，才能保证这一帧的像素一定被重新上传。
    //   代价只有 2 次远程 C 调用/帧。
    uint64_t view;          // SB 里的全屏 UIView
    uint64_t layer;         // view.layer
    uint64_t inv;           // layer setContents: 的 NSInvocation（retain 住，建一次用到底）
    int      front;
    int      ok;
    int      hidden;       // 我们主动藏过（全部停止/世界失效）→ 下一帧要重新显示
    int      fails;
    double   upMs;          // 这一帧上传像素花了多久
    double   commitMs;      // 这一帧 setContents 花了多久
} JFImg;

/// 只建本进程那半边（镜像内存 + CGBitmapContext）。真机 attach 内部会调它；
/// 也单独暴露出来给模拟器里的"渲染截图测试"用。
BOOL jfImgInitLocal(JFImg *im, CGFloat W, CGFloat H, CGFloat scale);

/// 建位图通道：SB 里造一个全屏 UIView + 一块 NSMutableData + 一个 CGImage。
/// 失败会填 why（中文），调用方应该退回旧视图模式或者先不画。
BOOL jfImgAttach(RemoteCall *rc, JFImg *im, uint64_t container,
                 CGFloat W, CGFloat H, CGFloat scale, NSString **why);

/// 上传这一帧的像素 + setContents（**同步**，主线程跑完才回来；不会撕裂参数）
BOOL jfImgPresent(RemoteCall *rc, JFImg *im);

/// 只丢本地句柄（远端对象一律不 release —— 见 JFUI.h 铁律③）
void jfImgDetach(JFImg *im);

/// 藏/显（全部停止、世界失效、切开关时用）
void jfImgHide(RemoteCall *rc, JFImg *im);
void jfImgShow(RemoteCall *rc, JFImg *im);

/// 位图占多少页（16KB/页，RemoteCall 的 shmem 缓存是按页算的，日志里要能看到）
int jfImgPages(const JFImg *im);

#pragma mark - 画（全部在本进程；点坐标系，内部按 scale 放大）
//
// ★ 颜色统一用 **ABGR**（和直装源码 esp.mm 的 0xFF32D632 那套完全一致）：
//      A = (c >> 24) & 0xFF, B = (c >> 16) & 0xFF, G = (c >> 8) & 0xFF, R = c & 0xFF
//   这样源码里的常量能一个字节不改地搬过来。

void jfImgBegin(JFImg *im);            // 清屏（每帧第一句）
void jfImgEnd(JFImg *im);

void jfImgFillRect(JFImg *im, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, uint32_t abgr);
void jfImgStrokeRect(JFImg *im, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1,
                     uint32_t abgr, CGFloat w);
void jfImgStrokeLine(JFImg *im, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1,
                     uint32_t abgr, CGFloat w);
void jfImgStrokePoly(JFImg *im, const CGPoint *pts, int n, uint32_t abgr, CGFloat w);
void jfImgFillPoly(JFImg *im, const CGPoint *pts, int n, uint32_t abgr);
void jfImgArc(JFImg *im, CGFloat cx, CGFloat cy, CGFloat r,
              CGFloat a0, CGFloat a1, uint32_t abgr, CGFloat w);

/// y = 文字**顶端**（和 UIKit 的 drawAtPoint: 语义一致）；center=YES 时 x 是中心
void   jfImgText(JFImg *im, const char *utf8, CGFloat x, CGFloat y, CGFloat size,
                 uint32_t abgr, uint32_t shadowABGR, BOOL center);
CGSize jfImgTextSize(const char *utf8, CGFloat size);

/// 注册随包像素字体（Minecraft.ttf，直装版 esp.mm 用的就是它）；没注册上就用系统 semibold
void jfImgLoadFont(void);

#endif /* JFImg_h */
