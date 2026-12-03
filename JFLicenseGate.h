//
//  JFw3p.h  ★ v303
//  卡密弹窗（暗色卡片，盖在主界面上）—— 取代 v301 的系统 UIAlert 流程
//
//  和 v301 的区别（这是用户实测提出的三点）：
//    ① 验证失败/**参数无效**不再“弹一下就没了”：弹窗留着，红字写在下面，改完卡密直接重点激活
//    ② 授权成功、且云下发偏移（BoneSpace/Pawn_Weapon）确实到了，才算真正可用
//       —— 主界面靠 jfCardReadyForBoot() 判断要不要出「提权」圆
//    ③ 环境被判定 HOSTILE（调试器/Frida/注入/代码被改）时红字拒绝，且不允许激活
//
//  主程序用法：
//    [JFw3p installInWindow:self.window];   // didFinishLaunching
//    JFw3p.onAuthorized = ^{ [self buildPanel]; };  // 激活成功 → 重建主界面，提权圆才会出现
//

#ifndef JFLicenseGate_h
#define JFLicenseGate_h

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif
/// 给 C 侧（陷阱降级）用的入口
void jfLicenseGateShow(void);
#ifdef __cplusplus
}
#endif

/// 续时：强制弹出卡密输入框（已激活也弹）
@interface JFw3p : NSObject

/// 装进去（只在没激活时弹；已激活直接不弹）
+ (void)installInWindow:(UIWindow *)window;

/// 主动弹一次
+ (void)show;
+ (void)showRenew;   // 续时：已激活也弹输入框

/// 收窗（内部用，也留给外部在授权失效时收）
+ (void)hideGate;

/// 当前是否已授权（= jfCardActivated）
+ (BOOL)a0xa;

/// 激活成功回调（主线程）。主界面靠它重建，把「提权」圆放出来
@property (class, nonatomic, copy) void (^onAuthorized)(void);

@end

#endif /* JFLicenseGate_h */
