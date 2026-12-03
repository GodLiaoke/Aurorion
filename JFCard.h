//
//  JFCard.h  ★ v298
//  卡密云下发：验证卡密 -> 取功能/偏移（card.ink-studio.icu / aurorion_esp）
//
#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 是否已激活（激活成功后水印才显示、ESP 才放行）
BOOL jfCardActivated(void);
/// 最近一次激活的到期时间字符串（服务端返回）
NSString *jfCardExpiry(void);
/// 云下发的功能表（features）与偏移表（offsets）
NSDictionary *jfCardFeatures(void);
NSDictionary *jfCardOffsets(void);
/// 设备 ID（identifierForVendor，卡密绑定用）
NSString *jfCardDeviceId(void);
/// 激活（异步；回调在主线程）
void jfCardActivate(NSString *code, void (^done)(BOOL ok, NSString *msg));
/// 先探网：没网直接不给输入卡密（会触发系统的"允许联网"弹窗）
void jfCardCheckNetwork(void (^done)(BOOL ok));
/// 到期时间的中文格式（2026年12月1日18时，本地时区）
NSString *jfCardExpiryCN(void);

/// ★ v314：到期时间的水印格式 "2026-12-08 03:20:30"（本地时区；没激活返回 @""）
NSString *jfCardExpiryStamp(void);

/// ★ v326：运行时链式体检（点提权时现算：bundle/偏移数/包UUID/代码hook）
BOOL jfRuntimeTampered(void);

/// 手上有没有服务器签发的 token（没有 = 激活状态是本地伪造/patch 出来的）
BOOL jfCardHasToken(void);

/// 云端已下发 28 项偏移 + 许可有效 = 完全信任（不做任何拦截/陷阱）
BOOL jfTrustedByCloud(void);

/// 八环封条是否对得上（偏移/许可/镜像/token/包UUID/项数/到期 互相印证）
BOOL jfChainSealValid(void);

/// 服务器时间（本地时间 + 校准偏移）
NSTimeInterval jfCardServerNow(void);

/// ★ v321：心跳（只传 token）—— 服务端回 valid / 到期 / 最新公告，客户端每 10 分钟一次
void jfCardCheckOnLaunch(void);

/// 续时：用 keychain 里存的卡密重新走一次验证，刷新到期时间
void jfCardRenew(void (^done)(BOOL ok, NSString *msg));

/// 当前本地存的卡密（续时判定"是不是同一张"用）
NSString *jfCardCurrentCode(void);

void jfCardHeartbeat(void (^done)(BOOL ok, NSString *msg));

/// ★ v315：公告（热更新）
/// 服务端改 /notice.json 就能换内容，客户端不需要发版。
/// 拉取成功会写进 UserDefaults，下次启动先用缓存（断网也有内容）。
void jfCardFetchNotice(void (^done)(NSString *text));
NSString *jfCardNoticeText(void);
NSString *jfCardNoticeTitle(void);
/// 退出激活（本地清状态，不改服务端）
void jfCardDeactivate(void);

/// ★ v302：token 快过期时用存的卡密静默重验一次（无界面、无感）
void jfCardRefreshIfNeeded(void);

/// ★ v303：能不能提权 —— 必须"已激活 + 云下发偏移已到"两条都满足。
/// 只激活但没拿到 BoneSpace/Pawn_Weapon 时不给提权（喂给读取层的是 0，提了也白提）
BOOL jfCardReadyForBoot(void);

#ifdef __cplusplus
}
#endif
