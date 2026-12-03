//
//  JFGPU.h  （v213.49）
//  照 和平/Core-SET 的绘制方式：**自己进程里的 CAMetalLayer + 一次 draw call**。
//  和 CoreGraphics 那条路并存：GPU 起不来就自动退回 CG（绝不白屏）。
//
#import <UIKit/UIKit.h>
#import "JFHostPrim.h"

@interface JFGPUView : UIView
+ (BOOL)gpuAvailable;      // Metal 初始化成功过
- (void)drawPrims:(const JFHostPrim *)p count:(int)n
            origin:(CGPoint)ofs canvas:(CGSize)canvas;
@end

void jfGPUEnable(BOOL on);
BOOL jfGPUEnabled(void);

/// ★ v214.3：按**渲染器真实的字形步进**量宽度（每个字形 = 位图宽 + 1px）。
/// 右对齐 / 裁剪框必须用它，别再用 CoreText 的宽度 —— 两套字体步进不一样，
/// 这就是「右下角水印永远少几个像素」「贴着右边缘的字被切」的根因。
float jfGPUTextWidth(const char *utf8, float px);
/// ★ v214.8：真提交了几帧 / drawPrims 被调了几次（自愈判据）
unsigned jfGPUFrameCount(void);
unsigned jfGPUDrawCalls(void);
