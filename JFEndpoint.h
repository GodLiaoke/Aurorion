//
//  JFEndpoint.h
//  服务器地址解析（域名混淆 + 多端点故障切换 + 服务器下发轮换）
//
//  为什么单独做一层：
//    · 域名是二进制里最值钱的字面量 —— `strings | grep http` 一秒就抄走
//    · 所以这里不放明文：拆成三段、各用一把 key 异或，运行时拼
//    · 而且域名可以**由服务器下发轮换**：主域名挂了/被墙了，配置里换一个，
//      已装的客户端下次启动就跟着换，不用重新签名发版
//
//  生成新域名（换成你自己的）：
//      python3 tools/encstr.py jfs_ep_a "https://你的域名前缀部分"
//      python3 tools/encstr.py jfs_ep_b "中间部分"
//      python3 tools/encstr.py jfs_ep_c "后缀部分"
//    把输出替换下面三段即可。**拆成几段无所谓，关键是别出现完整明文。**
//

#ifndef JFEndpoint_h
#define JFEndpoint_h

#import <Foundation/Foundation.h>

@interface JFEndpoint : NSObject

/// 当前主地址（不带尾斜杠）。顺序：服务器下发过 > Info.plist（调试用）> 内置密文
+ (NSString *)primary;

/// 全部候选（主 + 服务器下发的备）
+ (NSArray<NSString *> *)all;

/// 服务器在 /v1/config 里下发新端点列表后调这个（落地到 keychain，重启还在）
+ (void)adoptRemoteEndpoints:(NSArray *)list;

/// 把"这次用哪个"的偏好复位（换域名/排障用）
+ (void)resetPreferred;

/// 记一次失败，下次请求会先试别的端点
+ (void)markFailed:(NSString *)base;

@end

#endif /* JFEndpoint_h */
