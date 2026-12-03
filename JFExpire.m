#import "JFExpire.h"
#import "JFCard.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#include <signal.h>
#include <sys/sysctl.h>
#include <stdlib.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>
#include <string.h>

extern char **environ;

static BOOL jfExpireStamp(void) {
    NSString *s = jfCardExpiryStamp();
    if (!s.length) return YES;
    static NSDateFormatter *df = nil;
    if (!df) {
        df = [NSDateFormatter new];
        df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        df.timeZone = [NSTimeZone localTimeZone];
        df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    }
    NSDate *d = [df dateFromString:s];
    if (!d) return NO;
    extern NSTimeInterval jfCardServerNow(void);   // 服务器时间为准（改本地时间无效）
    return [d timeIntervalSince1970] <= jfCardServerNow();
}

BOOL jfExpireDue(void) {
    if (!jfCardExpiryStamp().length) return NO;
    if (!jfCardActivated()) return NO;
    return jfExpireStamp();
}

static pid_t jfPidByName(const char *want) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t sz = 0;
    if (sysctl(mib, 4, NULL, &sz, NULL, 0) != 0 || sz == 0) return 0;
    struct kinfo_proc *procs = malloc(sz);
    if (!procs) return 0;
    if (sysctl(mib, 4, procs, &sz, NULL, 0) != 0) { free(procs); return 0; }
    int n = (int)(sz / sizeof(struct kinfo_proc));
    pid_t hit = 0;
    for (int i = 0; i < n; i++) {
        if (strcmp(procs[i].kp_proc.p_comm, want) == 0) {
            hit = procs[i].kp_proc.p_pid;
            break;
        }
    }
    free(procs);
    return hit;
}

static pid_t jfGamePid(void) {
    Class core = NSClassFromString(@"JFCore");
    if (core && [core respondsToSelector:@selector(shared)]) {
        id c = ((id (*)(id, SEL))objc_msgSend)(core, @selector(shared));
        if (c && [c respondsToSelector:@selector(findGameProcLoose:)]) {
            // 返回的是内核 proc 指针，pid 要从内核读；这里退化用进程名找
        }
    }
    const char *names[] = { "CodeV", "VALORANT" };
    for (int i = 0; i < 2; i++) {
        pid_t p = jfPidByName(names[i]);
        if (p) return p;
    }
    return 0;
}

// 非越狱机上 kill() 没有跨进程权限 → 用内核写 proc->p_flag |= P_WEXIT 让目标退出
extern uint32_t off_proc_p_flag;
extern uint32_t ds_kread32(uint64_t addr);
extern void ds_kwrite32(uint64_t addr, uint32_t val);

#define kJF_P_WEXIT 0x00004000

static BOOL jfKillGameViaKernel(void) {
    Class core = NSClassFromString(@"JFCore");
    if (!core || ![core respondsToSelector:@selector(shared)]) return NO;
    id c = ((id (*)(id, SEL))objc_msgSend)(core, @selector(shared));
    if (!c || ![c respondsToSelector:@selector(findGameProcLoose:)]) return NO;
    uint64_t proc = ((uint64_t (*)(id, SEL, NSString **))objc_msgSend)(c, @selector(findGameProcLoose:), NULL);
    if (!proc || !off_proc_p_flag) return NO;
    uint32_t fl = ds_kread32(proc + off_proc_p_flag);
    if (!fl) return NO;
    ds_kwrite32(proc + off_proc_p_flag, fl | kJF_P_WEXIT);
    return YES;
}

static void jfSpawnKillall(const char *arg) {
    pid_t pid = 0;
    char *argv[] = { "/usr/bin/killall", "-9", (char *)arg, NULL };
    if (posix_spawn(&pid, "/usr/bin/killall", NULL, NULL, argv, environ) == 0) {
        int st = 0; waitpid(pid, &st, 0); return;
    }
    char *argv2[] = { "/var/jb/usr/bin/killall", "-9", (char *)arg, NULL };
    if (posix_spawn(&pid, "/var/jb/usr/bin/killall", NULL, NULL, argv2, environ) == 0) {
        int st = 0; waitpid(pid, &st, 0);
    }
}

void jfExpireEnforce(void) {
    // ① 杀游戏：先正常 kill，失败再走内核（非越狱机只有内核这条路能杀别的进程）
    pid_t g = jfGamePid();
    BOOL killed = NO;
    if (g > 1 && kill(g, SIGKILL) == 0) killed = YES;
    if (!killed) jfKillGameViaKernel();
    if (g > 1) jfSpawnKillall("CodeV");

    // ② 杀 SpringBoard（= 注销，游戏一起没了）
    pid_t sb = jfPidByName("SpringBoard");
    if (sb > 1) kill(sb, SIGKILL);
    jfSpawnKillall("SpringBoard");

    // ③ 退自己
    exit(0);
}

void jfExpireWatchStart(void) {
    static dispatch_source_t t = nil;
    if (t) return;
    t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                               dispatch_get_global_queue(0, 0));
    if (!t) return;
    dispatch_source_set_timer(t,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)),
                              (uint64_t)(60 * NSEC_PER_SEC),
                              (uint64_t)(5 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(t, ^{
        if (jfExpireDue()) jfExpireEnforce();
    });
    dispatch_resume(t);
}
