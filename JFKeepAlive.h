//
//  JFKeepAlive.h
//  后台常驻保活
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface JFKeepAlive : NSObject
+ (BOOL)start;
+ (void)stop;
+ (BOOL)isRunning;
@end

NS_ASSUME_NONNULL_END
