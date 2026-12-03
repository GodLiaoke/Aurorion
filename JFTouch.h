//
//  JFTouch.h  （v150 新增）
//  触摸注入：把合成的 UITouch 事件送进目标进程（CodeV）的 UIKit 队列。
//
//  ── 为什么走这条路 ────────────────────────────────────────────────
//  原 dylib 的 `ptFakeTouch`（见 01_阿波罗_外挂逆向/fullsrc/source/handwritten/Touch_inject.m
//  和 source/thirdparty_real/PTFakeTouch.m）根本不是 IOHID 那一套，它是纯 UIKit 层：
//
//      UITouch *t = [[UITouch alloc] init];
//      [t setValue:[NSValue valueWithCGPoint:pt] forKey:@"locationInWindow"];
//      [t setValue:@(phase) forKey:@"phase"];
//      UITouchesEvent *ev = [UITouchesEvent eventWithTouches:@[t]];
//      [[UIApplication sharedApplication] sendEvent:ev];
//
//  好处：**不需要任何 HID entitlement**，也不用碰 d 寄存器（浮点全在 NSValue 的内存里）。
//  原 dylib 是注入在游戏里的，所以它直接调；我们是外部进程，就用 RemoteCall 在 CodeV 里替它调。
//
//  所有 selector 都只吃指针/整数参数 → 正好塞进 remote_msg 的 x0-x3，一条消息一次。
//  sendEvent: 走 performSelectorOnMainThread（也是指针参数），保证在游戏主线程处理。
//

#ifndef JFTouch_h
#define JFTouch_h

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "TaskRop/RemoteCall.h"

// 触摸相位（跟 UITouchPhase 对齐）
enum {
    kJFTouchBegan   = 1,
    kJFTouchMoved   = 2,
    kJFTouchEnded   = 3,
};

/// 初始化：拿 app / keyWindow / UITouch / NSMutableArray / UITouchesEvent
BOOL jfTouchSetup(RemoteCall *rc, NSString **why);

/// 发一次触摸事件。x/y 用**游戏窗口坐标**（点）。
BOOL jfTouchAt(RemoteCall *rc, int phase, CGFloat x, CGFloat y, NSString **why);

/// 自检（老路：在游戏进程里合成 UITouch —— **会注入游戏进程，实测会被杀**，默认不用）
BOOL jfTouchProbe(RemoteCall *rc);

/// ★ v213.24：SpringBoard 里的**系统级 HID 触摸**（不碰游戏进程）
///   一次性成本 6 次远程调用（create/finger/setint×2/append/dispatch），
///   所以**只能做单次点按**（开火/技能/探针），不能拿来做每帧自瞄 ——
///   120fps 下就是 720 次/秒跨进程调用，必卡死。
BOOL jfTouchSBSetup(RemoteCall *rcSB, NSString **why);
BOOL jfTouchSBReady(void);
BOOL jfTouchSBStubSetup(RemoteCall *rcSB);
BOOL jfTouchDoubleSetup(RemoteCall *rcSB, NSString **why);
uint64_t jfSBMakeHand(RemoteCall *rcSB, uint64_t ts, uint32_t mask, double x, double y);
uint64_t jfSBMakeFinger(RemoteCall *rcSB, uint64_t ts, uint32_t index, uint32_t ident,
                        uint32_t mask, double x, double y);
extern int g_sbStubOK;
BOOL jfTouchCoordReadback(RemoteCall *rcSB, uint64_t ev, double *x, double *y);
BOOL jfTouchSBAt(RemoteCall *rcSB, int phase, CGFloat x, CGFloat y, NSString **why);
/// 探针：在屏幕中心点一下（Began→Moved→Ended），看设备有没有真响应
BOOL jfTouchSBTapTest(RemoteCall *rcSB, CGFloat cx, CGFloat cy);

/// ★ v213.33：触摸"流"（自瞄专用）—— Began 时把 HID 事件对象建好留着，
///   之后每帧 Move 只做 setInt(X) + setInt(Y) + dispatch（3 次跨进程调用，不是 8 次）。
///   坐标是**显示坐标（竖屏点）**，横屏游戏的旋转/正负由自瞄那边用 2×2 矩阵实测标定。
BOOL jfTouchSBStreamActive(void);
BOOL jfTouchSBStreamBegin(RemoteCall *rcSB, CGFloat x, CGFloat y, NSString **why);
BOOL jfTouchSBStreamMove(RemoteCall *rcSB, CGFloat x, CGFloat y);
BOOL jfTouchSBStreamEnd(RemoteCall *rcSB);

/// 自检（新路：在 SpringBoard 里走 HID —— 不碰游戏进程）
/// 这一版只做"探路"：解析符号、建 IOHIDEventSystemClient、试造一个事件，每步打日志。
BOOL jfTouchProbeSB(RemoteCall *rcSB);

/// 释放（清掉缓存的句柄；不会 release 远程对象）
void jfTouchReset(void);

/// 当前是否已经初始化好
BOOL jfTouchReady(void);

/// 拿游戏窗口尺寸（点）——自瞄算触摸坐标要用
BOOL jfTouchWindowSize(RemoteCall *rc, CGFloat *w, CGFloat *h);

/// ★ v213.38：陀螺仪注入（系统 HID 层喂样本；用布桩把 double 位模式搬进 d0-d2）

/// ★ v213.39：给合成手指补物理特征（float 走 s0，用第二段布桩）
BOOL jfTouchFloatSetup(RemoteCall *rcSB, NSString **why);
BOOL jfTouchSetFloat(RemoteCall *rcSB, uint64_t ev, uint32_t field, float v);

BOOL jfTouchLocalSetup(void);
BOOL jfTouchLocalReady(void);
BOOL jfTouchBBSetup(RemoteCall *rcBB);
BOOL jfTouchBBPress(CGFloat x, CGFloat y, int phase);   // backboardd: IOHIDServiceDispatchEvent   // ★ v12：派发一个音量+按钮事件，判断 HID 有没有权限
BOOL jfTouchLocalBegin(CGFloat x, CGFloat y);
BOOL jfTouchLocalMove(CGFloat x, CGFloat y);
BOOL jfTouchLocalEnd(void);

/// ★ v274：辅助线（纯视觉）—— 本进程 HID Monitor 读全局触点，统计"滑视角手指"位置
void jfGuideStart(void);
void jfGuideSlideTick(void);                    // 相机转视角时调用：把当前触点累进直方图
int  jfGuideCenter(float *nx, float *ny);       // 1=有统计点（0~1 归一化坐标），0=还没有
void jfGuideReset(void);

/// ★ v214.2：自瞄触摸统一入口（本进程直发优先，SB 兜底）
BOOL jfAimTouchBegin(RemoteCall *rcSB, CGFloat x, CGFloat y, NSString **why);
BOOL jfAimTouchMove(RemoteCall *rcSB, CGFloat x, CGFloat y);
BOOL jfAimTouchEnd(RemoteCall *rcSB);

#endif /* JFTouch_h */
extern int g_lastChannel;   // 1=本进程 2=SpringBoard（自瞄日志用）
