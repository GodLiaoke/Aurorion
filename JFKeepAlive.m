//
//  JFKeepAlive.m
//  后台常驻：循环播放静音音频，让 app 在切到游戏后不被挂起。
//
//  没有这个，一切外部方案都不成立——你一按 Home 键，tick 循环就停了，
//  ESP 会僵在最后一帧。Info.plist 里必须同时声明 UIBackgroundModes=audio。
//

#import "JFKeepAlive.h"
#import <AVFoundation/AVFoundation.h>
#import "JFInternal.h"

static AVAudioPlayer *gPlayer = nil;
static id gInterruptObs = nil;   // ★ v163：系统中断（来电/闹钟/Siri）后要能自己恢复
static id gResetObs = nil;       // ★ v163：媒体服务崩了重建
static id gRouteObs = nil;       // ★ v163：拔耳机/切路由后继续播

// ★ v163：私有方法前置声明（下面的 block 里会互相调用）
@interface JFKeepAlive ()
+ (void)installSessionObservers;
+ (void)resumeIfNeeded;
@end

@implementation JFKeepAlive

// 现场生成 1 秒 44.1k/16bit/单声道 静音 WAV，避免额外资源文件
static NSData *jfSilentWAV(double seconds) {
    const uint32_t sampleRate = 44100;
    const uint16_t channels = 1;
    const uint16_t bits = 16;
    uint32_t dataLen = (uint32_t)(sampleRate * seconds) * channels * (bits / 8);

    NSMutableData *d = [NSMutableData dataWithCapacity:dataLen + 44];
    const char *riff = "RIFF";
    [d appendBytes:riff length:4];
    uint32_t chunkSize = 36 + dataLen;
    [d appendBytes:&chunkSize length:4];
    const char *wave = "WAVEfmt ";
    [d appendBytes:wave length:8];
    uint32_t fmtLen = 16;
    [d appendBytes:&fmtLen length:4];
    uint16_t pcm = 1;
    [d appendBytes:&pcm length:2];
    [d appendBytes:&channels length:2];
    [d appendBytes:&sampleRate length:4];
    uint32_t byteRate = sampleRate * channels * (bits / 8);
    [d appendBytes:&byteRate length:4];
    uint16_t blockAlign = channels * (bits / 8);
    [d appendBytes:&blockAlign length:2];
    [d appendBytes:&bits length:2];
    const char *dataTag = "data";
    [d appendBytes:dataTag length:4];
    [d appendBytes:&dataLen length:4];
    [d increaseLengthBy:dataLen];   // 全 0 = 静音
    return d;
}

// ★ v163：以前完全没有中断处理 —— 来电/闹钟/Siri 一打断，静音音频就被系统暂停，
//   主线程不再被"音频保活"撑着，切到游戏后 ESP 直接僵住，而且再也不会自己恢复
//   （isRunning 返回 NO，但没人会去重新 start）。这里挂上三种通知自己爬起来。
+ (void)installSessionObservers {
    if (gInterruptObs) return;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    gInterruptObs = [nc addObserverForName:AVAudioSessionInterruptionNotification
                                    object:nil
                                     queue:[NSOperationQueue mainQueue]
                                usingBlock:^(NSNotification *n) {
        NSNumber *type = n.userInfo[AVAudioSessionInterruptionTypeKey];
        if (type && type.unsignedIntegerValue == AVAudioSessionInterruptionTypeBegan) {
            return;
        }
        NSNumber *opt = n.userInfo[AVAudioSessionInterruptionOptionKey];
        if (!opt || (opt.unsignedIntegerValue & AVAudioSessionInterruptionOptionShouldResume)) {
            [self resumeIfNeeded];
        }
    }];

    gResetObs = [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification
                                object:nil
                                 queue:[NSOperationQueue mainQueue]
                            usingBlock:^(NSNotification *n) {
        @synchronized (self) { gPlayer = nil; }   // 旧 player 已经没用了
        [self start];
    }];

    gRouteObs = [nc addObserverForName:AVAudioSessionRouteChangeNotification
                                object:nil
                                 queue:[NSOperationQueue mainQueue]
                            usingBlock:^(NSNotification *n) {
        NSNumber *reason = n.userInfo[AVAudioSessionRouteChangeReasonKey];
        if (reason && reason.unsignedIntegerValue == AVAudioSessionRouteChangeReasonOldDeviceUnavailable) {
            [self resumeIfNeeded];
        }
    }];
}

// ★ v213.37：保活看门狗（照 Core-SET 的 keepalive-watchdog / q47.audio.recovery）
//   为什么要它：中断通知不一定来（后台被系统掐、媒体服务静默死掉、路由异常），
//   这时候 isPlaying 早就是 NO，但**没人会再调 start** → 主线程不再被音频撑着 →
//   切到游戏后整个 ESP 僵住，而且永远不恢复。
//   这里每 2 秒自己看一眼，死了就重建 + 打一行日志。
static dispatch_source_t gKeepDog = NULL;
static int             gKeepRevive = 0;

+ (void)startWatchdog {
    if (gKeepDog) return;
    gKeepDog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                      dispatch_get_global_queue(0, 0));
    dispatch_source_set_timer(gKeepDog,
                              dispatch_time(DISPATCH_TIME_NOW, 2ull * NSEC_PER_SEC),
                              2ull * NSEC_PER_SEC, 300ull * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(gKeepDog, ^{
        BOOL alive = NO;
        @synchronized (self) { alive = (gPlayer != nil && gPlayer.isPlaying); }
        if (alive) return;
        gKeepRevive++;
        [self resumeIfNeeded];
        BOOL ok2 = NO;
        @synchronized (self) { ok2 = (gPlayer != nil && gPlayer.isPlaying); }
        if (!ok2) [self start];
        @synchronized (self) { ok2 = (gPlayer != nil && gPlayer.isPlaying); }
        
    });
    dispatch_resume(gKeepDog);
}

// ★ v163：中断结束后把同一个 player 拉起来（不用重建，省得反复申请音频资源）
+ (void)resumeIfNeeded {
    @synchronized (self) {
        if (!gPlayer || gPlayer.isPlaying) return;
        AVAudioSession *session = [AVAudioSession sharedInstance];
        NSError *err = nil;
        if (![session setCategory:AVAudioSessionCategoryPlayback
                             mode:AVAudioSessionModeDefault
                          options:AVAudioSessionCategoryOptionMixWithOthers
                            error:&err]) {
        }
        err = nil;
        if (![session setActive:YES error:&err]) {
        }
        gPlayer.currentTime = 0;
        BOOL ok = [gPlayer play];
    }
}

+ (BOOL)start {
    [self installSessionObservers];
    [self startWatchdog];   // ★ v213.37：保活看门狗（每 2 秒自检一次）
    @synchronized (self) {
        NSError *err = nil;

        // ★ v163：原来这里只判断 isPlaying，不 playing 就直接 new 一个新的 player，
        //   旧的那个既不 stop 也不释放（被系统暂停后每次点「开ESP」都漏一个）。
        //   先试原 player 能不能继续播，真不行再重建。
        if (gPlayer) {
            if (gPlayer.isPlaying) return YES;
            AVAudioSession *s0 = [AVAudioSession sharedInstance];
            [s0 setCategory:AVAudioSessionCategoryPlayback
                       mode:AVAudioSessionModeDefault
                    options:AVAudioSessionCategoryOptionMixWithOthers
                      error:&err];
            err = nil;
            [s0 setActive:YES error:&err];
            if (err)            err = nil;
            gPlayer.currentTime = 0;
            if ([gPlayer play]) return YES;
            gPlayer = nil;              // 真起不来再重建
        }

        AVAudioSession *session = [AVAudioSession sharedInstance];
        NSError *catErr = nil, *actErr = nil, *plErr = nil;
        // ★ v163：以前 setCategory/setActive 共用一个 NSError 而且完全不看返回值 ——
        //   配置失败也照样往下走，日志里只说 "init failed"，看不出是哪一步失败的。
        if (![session setCategory:AVAudioSessionCategoryPlayback
                             mode:AVAudioSessionModeDefault
                          options:AVAudioSessionCategoryOptionMixWithOthers
                            error:&catErr]) {
        }
        if (![session setActive:YES error:&actErr]) {
            return NO;      // 会话没起来，play 必失败 → 让 UI 如实报"保活失败"
        }

        gPlayer = [[AVAudioPlayer alloc] initWithData:jfSilentWAV(1.0) error:&plErr];
        if (!gPlayer) {
            return NO;
        }
        gPlayer.numberOfLoops = -1;
        gPlayer.volume = 0.0;
        BOOL ok = [gPlayer play];
        if (!ok) gPlayer = nil;
        return ok;
    }
}

+ (void)stop {
    @synchronized (self) {
        if (gPlayer) {
            [gPlayer stop];
            gPlayer = nil;
        }
        // ★ v163：停的时候把 audio session 也交出去，否则别的 app 的音乐一直被你 duck 着
        NSError *err = nil;
        if (![[AVAudioSession sharedInstance] setActive:NO
                                            withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                                  error:&err]) {
        }
    }
}

+ (BOOL)isRunning {
    @synchronized (self) {
        return gPlayer != nil && gPlayer.isPlaying;
    }
}

@end
