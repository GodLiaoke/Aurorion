//
//  JFBundle.h  ★ v320
//  Bundle / 环境完整性验证（把"各种验证"收成一个出口）
//
//  查什么：
//    ① Bundle ID、可执行名、安装路径（重打包/改包名会变）
//    ② Info.plist 关键键（图标键、我们自己的键）是否被删
//    ③ 资源清单：Minecraft.ttf / kernelcache 的大小（换负载必变）
//    ④ entitlements：platform-application 是否还在（越狱权限被剥就起不来，剥了说明被改签）
//    ⑤ Mach-O 的 LC_UUID 是否还是本包（文档里的 jf_card_build_uuid 对账）
//    ⑥ 时间回拨：和 keychain 里记的"最后见到的时间"比，倒退太多 = 改系统时间续期
//
//  结果不是直接杀，交给上层决定：
//    · 轻微（图标键缺失/资源被删）→ 只记录 + 软档
//    · 严重（bundle id / 路径 / 权限被改）→ 强档
//

#ifndef JFBundle_h
#define JFBundle_h

#import <Foundation/Foundation.h>

typedef NS_OPTIONS(NSUInteger, JFBundleFlag) {
    JFBundleOK              = 0,
    JFBundleBadID           = 1 << 0,   // bundle id 不对
    JFBundleBadExecutable   = 1 << 1,   // 可执行名不对
    JFBundleBadPath         = 1 << 2,   // 不在系统 App 安装目录（被塞进别的地方跑）
    JFBundleBadPlist        = 1 << 3,   // Info.plist 关键键被删
    JFBundleBadResource     = 1 << 4,   // 资源（字体/kernelcache）被换或删
    JFBundleBadEntitlement  = 1 << 5,   // platform-application 被剥 / get-task-allow 被改
    JFBundleTimeRollback    = 1 << 6,   // 系统时间倒退
    JFBundleBadSignatureDir = 1 << 7,   // _CodeSignature 缺失/被改
};

/// 全量体检（幂等、几十微秒级）
JFBundleFlag jfBundleCheck(void);

/// 人类可读报告（日志用）
NSString *jfBundleReport(void);

/// 严重项（会被当"确定被改"处理的那些）
static const JFBundleFlag JFBundleFatalMask =
    JFBundleBadID | JFBundleBadExecutable | JFBundleBadPath |
    JFBundleBadEntitlement | JFBundleBadSignatureDir;

#endif /* JFBundle_h */
