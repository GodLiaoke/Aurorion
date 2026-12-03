//
//  JFLuminMenu.h
//  ★ v213.13：直装版 Lumin 风格的悬浮菜单（UIKit 复刻；不依赖 ImGui/Metal）
//  布局：560x400 横向面板（在 560x560 窗口里居中，随宿主一起旋转 90°）
//    顶栏：JF / VALORANT / 用户
//    左栏：绘制 / 自瞄 / 设置
//    内容：3 列开关格子 + 右侧参数滑条
//
#import <UIKit/UIKit.h>

/// ★ v306：激活成功后刷新右下角水印（"Aurorion yyyy-MM-dd HH:mm:ss"）。
/// 面板是建一次就不再重建的，所以激活后要单独刷一下，否则一直停在"未激活"。
void jfMenuRefreshWatermark(void);

@interface JFLuminMenuView : UIView

/// 预览/自检用：直接切到某一页（0 Home 1 Players 2 Main 3 Config 4 日志）
- (void)showTab:(int)tab;
- (void)refresh;

/// 面板在"屏幕坐标"里的外接矩形（菜单视图 bounds = 整屏时，就是屏幕坐标）。
/// 宿主用它把交互窗收口到面板大小 —— 全屏交互窗会把整屏触摸都吃掉。
- (CGRect)jfPanelRect;
@end
