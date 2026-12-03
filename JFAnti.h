#import <Foundation/Foundation.h>

typedef NS_OPTIONS(NSUInteger, JFAntiFlag) {
    JFAntiNone          = 0,
    JFAntiDebugger      = 1 << 0,
    JFAntiTrollStore    = 1 << 1,
    JFAntiJailbreakTool = 1 << 2,
    JFAntiHostsHijack   = 1 << 3,
    JFAntiLocalDNS      = 1 << 4,
    JFAntiProxy         = 1 << 5,
    JFAntiPrivateIP     = 1 << 6,
};

const char *jfAntiPath(int idx);   // 内部：异或表里的第 idx 条

JFAntiFlag jfAntiScan(void);
NSString  *jfAntiReport(void);
BOOL       jfAntiDomainHijacked(void);
BOOL       jfAntiTrollStore(void);


/// 有没有从系统/自身 Bundle 之外加载的 dylib（TrollFools / insert_dylib 注入）
BOOL       jfAntiInjectedImage(void);
