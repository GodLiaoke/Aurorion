//
//  JFImg.m  （v206 新增）
//  见 JFImg.h 顶部的原理说明。这里只强调两条实现约束：
//
//  ① **每帧只发 3 条远程消息**：remote_write(像素) + setArgument + perform(同步)。
//     千万不要改成 waitUntilDone=0 —— 那正是 v204/v205「开方框就注销」的根因
//     （异步 perform 和下一帧的 setArgument 抢同一块参数区 → 主线程读到撕裂的
//      CGRect → CALayer 收到 NaN → 在主线程 abort → SpringBoard 注销）。
//     同步的代价只是"SpringBoard 主线程忙的时候我们等它一下"，不会崩。
//
//  ② 像素走 remote_write，而 RemoteCall 的写路径是**按页**把目标的物理页映射进本进程
//     （shmem 缓存，默认只有 100 页 = 1.6MB，见 TaskRop/RemoteCall.h 的 SHMEM_CACHE_SIZE）。
//     所以 2.0 倍率下 874×402 的画布 = 5.6MB = 350 页 —— 必须把缓存开大，
//     否则第 101 页开始 remote_write 直接返回 NO（"g_RC_shmemCache full"），
//     而且会把后面所有远程写入（包括 scratch）一起带死。
//     v206 已经把它改成 1024（16MB），并在日志里打出实际用了多少页。
//

#import "JFImg.h"

#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#include <pthread.h>
#include <math.h>

#ifndef JFIMG_LOCAL_ONLY
#import "JFUI.h"
#import "JFRemote.h"
#import "JFInternal.h"
#import <dlfcn.h>
#endif

BOOL jfImgInitLocal(JFImg *im, CGFloat W, CGFloat H, CGFloat scale) {
    if (!im || W < 1 || H < 1) return NO;
    jfImgLoadFont();                     // 随包像素字体（Minecraft.ttf）
    if (scale < 0.25f) scale = 0.25f;
    if (scale > 4.0f) scale = 4.0f;
    int pxW = (int)lround((double)(W * scale));
    int pxH = (int)lround((double)(H * scale));
    if (pxW < 4 || pxH < 4 || pxW > 8192 || pxH > 8192) return NO;
    size_t bytes = (size_t)pxW * 4u * (size_t)pxH;

    uint8_t *mirror = (uint8_t *)calloc(1, bytes);
    if (!mirror) return NO;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(mirror, (size_t)pxW, (size_t)pxH, 8,
                                             (size_t)pxW * 4u, cs,
                                             kCGImageAlphaPremultipliedFirst |
                                             kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    if (!ctx) { free(mirror); return NO; }

    // ★ 关键：投影出来的坐标是"y 向下"（UIKit 屏幕系），而 CGBitmapContext 默认
    //   是 y 向上（左下原点）。不翻的话整屏 ESP 会上下镜像：框挂在脚上、文字倒着。
    //   翻法：先平移到顶边，再 y 方向负缩放 —— 之后所有绘制直接用屏幕坐标。
    CGContextTranslateCTM(ctx, 0, (CGFloat)pxH);
    CGContextScaleCTM(ctx, scale, -scale);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);

    if (im->ctx) CGContextRelease((CGContextRef)im->ctx);
    if (im->mirror) free(im->mirror);
    im->mirror = mirror;
    im->ctx = ctx;
    im->W = W; im->H = H; im->scale = scale;
    im->pxW = pxW; im->pxH = pxH; im->bytes = bytes;
    im->ok = 1;
    return YES;
}


#ifndef JFIMG_LOCAL_ONLY
// ── 目标进程里的 C 函数（共享缓存，同一个虚拟地址在所有进程里都一样）──────
static void *jfImgSymCS(void)  { return dlsym(RTLD_DEFAULT, "CGColorSpaceCreateDeviceRGB"); }
static void *jfImgSymProv(void){ return dlsym(RTLD_DEFAULT, "CGDataProviderCreateWithData"); }
static void *jfImgSymImg(void) { return dlsym(RTLD_DEFAULT, "CGImageCreate"); }
static void *jfImgSymImgRel(void){ return dlsym(RTLD_DEFAULT, "CGImageRelease"); }
#endif /* !JFIMG_LOCAL_ONLY：下面一直到 Attach 之前都只做本进程渲染 */

#pragma mark - 画

// ABGR → CGContext 填充/描边色（和 esp.mm 的 JFU32 同一套字节序）
static inline void jfABGR(CGContextRef ctx, uint32_t c, BOOL stroke) {
    CGFloat r = (c & 0xFF) / 255.0;
    CGFloat g = ((c >> 8) & 0xFF) / 255.0;
    CGFloat b = ((c >> 16) & 0xFF) / 255.0;
    CGFloat a = ((c >> 24) & 0xFF) / 255.0;
    if (stroke) CGContextSetRGBStrokeColor(ctx, r, g, b, a);
    else        CGContextSetRGBFillColor(ctx, r, g, b, a);
}

void jfImgBegin(JFImg *im) {
    if (!im || !im->ok || !im->ctx) return;
    CGContextRef ctx = (CGContextRef)im->ctx;
    CGContextClearRect(ctx, CGRectMake(0, 0, im->W, im->H));
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetAllowsAntialiasing(ctx, true);
    CGContextSetLineCap(ctx, kCGLineCapButt);
    CGContextSetLineJoin(ctx, kCGLineJoinMiter);
}

void jfImgEnd(JFImg *im) { (void)im; }

void jfImgFillRect(JFImg *im, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, uint32_t abgr) {
    if (!im || !im->ok || !im->ctx) return;
    if (x1 < x0) { CGFloat t = x0; x0 = x1; x1 = t; }
    if (y1 < y0) { CGFloat t = y0; y0 = y1; y1 = t; }
    if (x1 - x0 < 0.01f || y1 - y0 < 0.01f) return;
    CGContextRef ctx = (CGContextRef)im->ctx;
    jfABGR(ctx, abgr, NO);
    CGContextFillRect(ctx, CGRectMake(x0, y0, x1 - x0, y1 - y0));
}

void jfImgStrokeRect(JFImg *im, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1,
                     uint32_t abgr, CGFloat w) {
    if (!im || !im->ok || !im->ctx) return;
    if (x1 < x0) { CGFloat t = x0; x0 = x1; x1 = t; }
    if (y1 < y0) { CGFloat t = y0; y0 = y1; y1 = t; }
    if (x1 - x0 < 0.5f || y1 - y0 < 0.5f || w <= 0) return;
    CGContextRef ctx = (CGContextRef)im->ctx;
    jfABGR(ctx, abgr, YES);
    CGContextSetLineWidth(ctx, w);
    CGContextStrokeRect(ctx, CGRectMake(x0, y0, x1 - x0, y1 - y0));
}

void jfImgStrokeLine(JFImg *im, CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1,
                     uint32_t abgr, CGFloat w) {
    if (!im || !im->ok || !im->ctx || w <= 0) return;
    CGContextRef ctx = (CGContextRef)im->ctx;
    jfABGR(ctx, abgr, YES);
    CGContextSetLineWidth(ctx, w);
    CGContextMoveToPoint(ctx, x0, y0);
    CGContextAddLineToPoint(ctx, x1, y1);
    CGContextStrokePath(ctx);
}

void jfImgStrokePoly(JFImg *im, const CGPoint *pts, int n, uint32_t abgr, CGFloat w) {
    if (!im || !im->ok || !im->ctx || !pts || n < 2 || w <= 0) return;
    CGContextRef ctx = (CGContextRef)im->ctx;
    jfABGR(ctx, abgr, YES);
    CGContextSetLineWidth(ctx, w);
    CGContextSetLineJoin(ctx, kCGLineJoinMiter);
    CGContextMoveToPoint(ctx, pts[0].x, pts[0].y);
    for (int i = 1; i < n; i++) CGContextAddLineToPoint(ctx, pts[i].x, pts[i].y);
    CGContextClosePath(ctx);
    CGContextStrokePath(ctx);
}

void jfImgFillPoly(JFImg *im, const CGPoint *pts, int n, uint32_t abgr) {
    if (!im || !im->ok || !im->ctx || !pts || n < 3) return;
    CGContextRef ctx = (CGContextRef)im->ctx;
    jfABGR(ctx, abgr, NO);
    CGContextMoveToPoint(ctx, pts[0].x, pts[0].y);
    for (int i = 1; i < n; i++) CGContextAddLineToPoint(ctx, pts[i].x, pts[i].y);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);
}

void jfImgArc(JFImg *im, CGFloat cx, CGFloat cy, CGFloat r,
              CGFloat a0, CGFloat a1, uint32_t abgr, CGFloat w) {
    if (!im || !im->ok || !im->ctx || r <= 0 || w <= 0) return;
    CGContextRef ctx = (CGContextRef)im->ctx;
    jfABGR(ctx, abgr, YES);
    CGContextSetLineWidth(ctx, w);
    CGContextSetLineCap(ctx, kCGLineCapButt);
    CGContextAddArc(ctx, cx, cy, r, a0, a1, 0);
    CGContextStrokePath(ctx);
}

#pragma mark - 文字（像素字体 + CTLine 缓存）

static char gFontName[128] = {0};
static int  gFontTried = 0;

void jfImgLoadFont(void) {
    if (gFontTried) return;
    gFontTried = 1;
    NSString *p = nil;
    const char *envp = getenv("JF_FONT_PATH");          // 模拟器/命令行自测用
    if (envp && envp[0]) p = [NSString stringWithUTF8String:envp];
    if (!p) p = [[NSBundle mainBundle] pathForResource:@"Minecraft" ofType:@"ttf"];
    if (!p) { NSLog(@"[JFImg] 没找到 Minecraft.ttf，退回系统字体"); return; }
    NSURL *u = [NSURL fileURLWithPath:p];
    CFErrorRef err = NULL;
    if (!CTFontManagerRegisterFontsForURL((__bridge CFURLRef)u, kCTFontManagerScopeProcess, &err)) {
    }
    // ★ 不能拿 "Minecraft" 去 CTFontCreateWithName —— 字体族名不是这个时会**静默回退成 Helvetica**
    //   （第一次就踩了：日志打出来 "ESP 字体 = Helvetica"，字全是系统的）。
    //   正解：从文件里把 descriptor 拿出来，读**注册后的** PostScript 名。
    CFArrayRef descs = CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)u);
    if (descs && CFArrayGetCount(descs) > 0) {
        CTFontDescriptorRef d = (CTFontDescriptorRef)CFArrayGetValueAtIndex(descs, 0);
        CFStringRef ps = CTFontDescriptorCopyAttribute(d, kCTFontNameAttribute);
        if (ps) {
            NSString *s = (__bridge NSString *)ps;
            strncpy(gFontName, s.UTF8String ?: "", sizeof(gFontName) - 1);
            CFRelease(ps);
        }
    }
    if (descs) CFRelease(descs);
    // 验一下：用这个名字真能造出字体，且不是回退
    if (gFontName[0]) {
        CFStringRef nm = CFStringCreateWithCString(NULL, gFontName, kCFStringEncodingUTF8);
        CTFontRef f = nm ? CTFontCreateWithName(nm, 16, NULL) : NULL;
        if (nm) CFRelease(nm);
        if (f) {
            CFStringRef got = CTFontCopyPostScriptName(f);
            if (got) {
                NSString *gs = (__bridge NSString *)got;
                if (![gs isEqualToString:[NSString stringWithUTF8String:gFontName]]) {
                    gFontName[0] = 0;
                }
                CFRelease(got);
            }
            CFRelease(f);
        } else {
            gFontName[0] = 0;
        }
    }
}

static CTFontRef jfImgFont(CGFloat size) {
    static CTFontRef cache[24];
    static int keys[24];
    static int n = 0;
    int key = (int)lround((double)(size * 10.0));
    for (int i = 0; i < n; i++) if (keys[i] == key) return cache[i];
    CTFontRef f = NULL;
    if (gFontName[0]) {
        CFStringRef name = CFStringCreateWithCString(NULL, gFontName, kCFStringEncodingUTF8);
        if (name) { f = CTFontCreateWithName(name, size, NULL); CFRelease(name); }
    }
    if (!f) f = CTFontCreateUIFontForLanguage(kCTFontUIFontEmphasizedSystem, size, NULL);
    if (!f) f = CTFontCreateWithName(CFSTR("Helvetica-Bold"), size, NULL);
    if (f && n < 24) { keys[n] = key; cache[n] = f; n++; }
    return f;
}

static CTLineRef jfImgTextLine(const char *utf8, CGFloat size) {
    if (!utf8 || !utf8[0]) return NULL;
    static NSMutableDictionary *cache;
    static pthread_mutex_t lk = PTHREAD_MUTEX_INITIALIZER;
    NSString *s = [NSString stringWithUTF8String:utf8];
    if (!s) return NULL;
    NSString *key = [NSString stringWithFormat:@"%d|%@", (int)lround((double)(size * 10.0)), s];
    pthread_mutex_lock(&lk);
    if (!cache) cache = [NSMutableDictionary new];
    NSValue *v = cache[key];
    if (v) { pthread_mutex_unlock(&lk); return (CTLineRef)v.pointerValue; }
    NSDictionary *attr = @{ (id)kCTFontAttributeName: (__bridge id)jfImgFont(size),
                            (id)kCTForegroundColorFromContextAttributeName: @YES };
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:s attributes:attr];
    CTLineRef line = as ? CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as) : NULL;
    if (line) {
        if (cache.count > 600) [cache removeAllObjects];
        cache[key] = [NSValue valueWithPointer:line];
    }
    pthread_mutex_unlock(&lk);
    return line;
}

CGSize jfImgTextSize(const char *utf8, CGFloat size) {
    CTLineRef line = jfImgTextLine(utf8, size);
    if (!line) return CGSizeZero;
    CGFloat asc = 0, desc = 0, lead = 0;
    double w = CTLineGetTypographicBounds(line, &asc, &desc, &lead);
    return CGSizeMake((CGFloat)w, asc + desc);
}

void jfImgText(JFImg *im, const char *utf8, CGFloat x, CGFloat y, CGFloat size,
               uint32_t abgr, uint32_t shadowABGR, BOOL center) {
    if (!im || !im->ok || !im->ctx || !utf8 || !utf8[0]) return;
    CTLineRef line = jfImgTextLine(utf8, size);
    if (!line) return;
    CGContextRef ctx = (CGContextRef)im->ctx;
    CGFloat asc = 0, desc = 0, lead = 0;
    double w = CTLineGetTypographicBounds(line, &asc, &desc, &lead);
    CGFloat tx = center ? (x - (CGFloat)w * 0.5f) : x;
    // our CTM is y-down; textMatrix flips glyphs back so the baseline sits at (x, y+asc)
    CGContextSetTextMatrix(ctx, CGAffineTransformMakeScale(1, -1));
    if (shadowABGR) {
        jfABGR(ctx, shadowABGR, NO);
        CGContextSetTextPosition(ctx, tx + 1.0f, y + asc + 1.0f);
        CTLineDraw(line, ctx);
    }
    jfABGR(ctx, abgr, NO);
    CGContextSetTextPosition(ctx, tx, y + asc);
    CTLineDraw(line, ctx);
}

#ifndef JFIMG_LOCAL_ONLY
#pragma mark - 目标进程里的对象

static uint64_t jfImgNewInv(RemoteCall *rc, uint64_t target, const char *sel) {
    uint64_t s = jfUISel(rc, sel);
    if (!s) return 0;
    uint64_t inv = 0;
    jfUILock();
    uint64_t pcls = jfUICls(rc, "NSAutoreleasePool");
    uint64_t pool = 0;
    if (pcls) {
        uint64_t a = jfMsg(rc, pcls, "alloc", 0, 0, 0, 0);
        if (a) pool = jfMsg(rc, a, "init", 0, 0, 0, 0);
    }
    do {
        uint64_t sig = jfMsg(rc, target, "methodSignatureForSelector:", s, 0, 0, 0);
        if (!sig || !rc.trojanMem) break;
        uint64_t icls = jfUICls(rc, "NSInvocation");
        if (!icls) break;
        inv = jfMsg(rc, icls, "invocationWithMethodSignature:", sig, 0, 0, 0);
        if (!inv || !rc.trojanMem) break;
        jfMsg(rc, inv, "setTarget:", target, 0, 0, 0);
        jfMsg(rc, inv, "setSelector:", s, 0, 0, 0);
        jfMsg(rc, inv, "retain", 0, 0, 0, 0);
    } while (0);
    if (pool) jfMsg(rc, pool, "drain", 0, 0, 0, 0);
    jfUIUnlock();
    return inv;
}

// 在 SB 里造色彩空间 + 数据源（建一次，之后每帧复用）
static BOOL jfImgMakeProvider(RemoteCall *rc, JFImg *im) {
    void *fCS   = jfImgSymCS();
    void *fProv = jfImgSymProv();
    if (!fCS || !fProv) return NO;
    jfUILock();
    im->cs = RemoteArbCallWithTimeout(5, rc, fCS, 0);
    if (im->cs)
        im->prov = RemoteArbCallWithTimeout(5, rc, fProv, 0, im->buf,
                                            (uint64_t)im->bytes, 0);
    jfUIUnlock();
    return (im->cs && im->prov);
}

// 用复用的 provider 造一张新 CGImage（不拷像素；每帧一张，保证 CA 一定重新上传）
static uint64_t jfImgMakeImage(RemoteCall *rc, JFImg *im) {
    void *fImg = jfImgSymImg();
    if (!fImg || !im->prov || !im->cs) return 0;
    uint64_t img = 0;
    jfUILock();
    // CGImageCreate(w,h,bpc,bpp,bytesPerRow,space,bmpInfo,provider,decode,interp,intent)
    // bmpInfo = kCGImageAlphaPremultipliedFirst(2) | kCGBitmapByteOrder32Little(2<<12)
    img = RemoteArbCallWithTimeout(5, rc, fImg,
                                   (uint64_t)im->pxW, (uint64_t)im->pxH, 8, 32,
                                   (uint64_t)(im->pxW * 4), im->cs, 8194,
                                   im->prov, 0, 1, 0);
    jfUIUnlock();
    return img;
}

static void jfImgReleaseImage(RemoteCall *rc, uint64_t img) {
    void *fRel = jfImgSymImgRel();
    if (!fRel || !img || !rc || !rc.trojanMem) return;
    jfUILock();
    RemoteArbCallWithTimeout(5, rc, fRel, img, 0, 0);
    jfUIUnlock();
}

#pragma mark - Attach / Present / Detach

int jfImgPages(const JFImg *im) {
    if (!im || !im->bytes) return 0;
    uint64_t pg = (uint64_t)vm_page_size;
    if (pg < 0x1000) pg = 0x4000;
    return (int)((im->bytes + pg - 1) / pg);
}

void jfImgDetach(JFImg *im) {
    if (!im) return;
    if (im->ctx) { CGContextRelease((CGContextRef)im->ctx); im->ctx = NULL; }
    if (im->mirror) { free(im->mirror); im->mirror = NULL; }
    memset(im, 0, sizeof(*im));
}

void jfImgHide(RemoteCall *rc, JFImg *im) {
    if (!im || !im->ok || !im->pid) return;
    if (!rc || !rc.trojanMem) return;
    if (im->pid != (int)rc.pid) return;
    if (im->view) jfUISetU64(rc, im->view, "setHidden:", 1);
    im->hidden = 1;
}

void jfImgShow(RemoteCall *rc, JFImg *im) {
    if (!im || !im->ok || !im->pid) return;
    if (!rc || !rc.trojanMem) return;
    if (im->pid != (int)rc.pid) return;
    if (im->view) jfUISetU64(rc, im->view, "setHidden:", 0);
    im->hidden = 0;
}


BOOL jfImgAttach(RemoteCall *rc, JFImg *im, uint64_t container,
                 CGFloat W, CGFloat H, CGFloat scale, NSString **why) {
    if (!im) return NO;
    memset(im, 0, sizeof(*im));
    if (why) *why = @"参数不对";
    if (!rc || !container || W < 8 || H < 8) return NO;
    if (!rc.trojanMem) { if (why) *why = @"RemoteCall 没有 trojanMem"; return NO; }
    if (scale < 0.5f) scale = 0.5f;
    if (scale > 2.5f) scale = 2.5f;

    int pxW = (int)lround((double)(W * scale));
    int pxH = (int)lround((double)(H * scale));
    size_t bytes = (size_t)pxW * 4u * (size_t)pxH;
    if (pxW < 8 || pxH < 8 || pxW > 4096 || pxH > 4096) {
        if (why) *why = [NSString stringWithFormat:@"位图尺寸不合法 %dx%d", pxW, pxH];
        return NO;
    }
    if (bytes > (size_t)12 * 1024 * 1024) {
        if (why) *why = [NSString stringWithFormat:@"位图太大 %.1f MB", (double)bytes / 1048576.0];
        return NO;
    }

    // ── 1. 本进程的镜像 + CGContext ──────────────────────────────
    if (!jfImgInitLocal(im, W, H, scale)) {
        if (why) *why = @"本进程 CGBitmapContextCreate 失败";
        return NO;
    }
    im->pid = (int)rc.pid;
    im->container = container;

    // ── 2. SB 里挂一个全屏 UIView ─────────────────────────────────
    uint64_t view = jfUINewOnMain(rc, "UIView");
    if (!view) { if (why) *why = @"SB 里 UIView 建不出来（RemoteCall 不健康）"; goto fail; }
    jfUISetU64(rc, view, "setUserInteractionEnabled:", 0);
    jfUISetU64(rc, view, "setOpaque:", 0);
    {
        uint64_t clear = jfUIColorRetained(rc, "clearColor");
        if (clear) jfUISetU64(rc, view, "setBackgroundColor:", clear);
    }
    jfUISetRect(rc, view, "setFrame:", CGRectMake(0, 0, W, H));
    if (!jfUISetObj(rc, container, "addSubview:", view)) {
        if (why) *why = @"addSubview 失败（容器句柄失效？）";
        goto fail;
    }
    {
        uint64_t layer = jfUIGetObj(rc, view, "layer");
        if (!layer) { if (why) *why = @"view.layer 是 0"; goto fail; }
        im->layer = layer;
        uint64_t g = jfUIString(rc, "resize");
        if (g) jfUISetObj(rc, layer, "setContentsGravity:", g);
        jfUISetU64(rc, layer, "setOpaque:", 0);
    }
    im->view = view;

    // ── 3. SB 里一块像素内存（NSMutableData，retain 住，地址不会被搬）──
    {
        uint64_t dcls = jfUICls(rc, "NSMutableData");
        if (!dcls) { if (why) *why = @"取不到 NSMutableData 类"; goto fail; }
        uint64_t data = jfMsg(rc, dcls, "dataWithLength:", (uint64_t)bytes, 0, 0, 0);
        if (!data) { if (why) *why = @"NSMutableData dataWithLength 失败（内存不够？）"; goto fail; }
        jfUIRetain(rc, data);
        uint64_t buf = jfUIGetObj(rc, data, "mutableBytes");
        if (!buf) { if (why) *why = @"mutableBytes 是 0"; goto fail; }
        im->data = data;
        im->buf = buf;
    }

    // ── 4. 色彩空间 + 数据源（一次），再挂第一张图 ────────────────
    if (!jfImgMakeProvider(rc, im)) {
        if (why) *why = [NSString stringWithFormat:
                         @"CGColorSpace/CGDataProvider 建不出来（cs=0x%llx prov=0x%llx）",
                         (unsigned long long)im->cs, (unsigned long long)im->prov];
        goto fail;
    }
    im->cur = jfImgMakeImage(rc, im);
    if (!im->cur) {
        if (why) *why = @"CGImageCreate 失败 —— 目标里调不了 CoreGraphics";
        goto fail;
    }

    // ── 5. setContents: 的 invocation（建一次，用到死）─────────────
    im->inv = jfImgNewInv(rc, im->layer, "setContents:");
    if (!im->inv) { if (why) *why = @"setContents: 的 NSInvocation 建不起来"; goto fail; }

    // ── 6. 回读验证：contents 必须是我们那张图 ────────────────────
    {
        if (!jfUISetObj(rc, im->layer, "setContents:", im->cur)) {
            if (why) *why = @"setContents: 发不出去"; goto fail;
        }
        uint64_t back = jfUIGetObj(rc, im->layer, "contents");
        if (back != im->cur) {
            if (why) *why = [NSString stringWithFormat:
                             @"回读 contents=0x%llx 对不上（应为 0x%llx）—— CA 没吃这张图",
                             (unsigned long long)back, (unsigned long long)im->cur];
            goto fail;
        }
    }

    im->front = 0;
    im->ok = 1;
    im->hidden = 0;
    jfUISetU64(rc, im->view, "setHidden:", 0);
    return YES;

fail:
    // 远端对象一律不 release（JFUI.h 铁律③）；本地资源收干净，句柄清空等下一轮重建。
    if (im->ctx) { CGContextRelease((CGContextRef)im->ctx); im->ctx = NULL; }
    if (im->mirror) { free(im->mirror); im->mirror = NULL; }
    im->ok = 0;
    return NO;
}

BOOL jfImgPresent(RemoteCall *rc, JFImg *im) {
    if (!im || !im->ok || !im->mirror || !im->buf || !rc) return NO;
    if (im->pid != (int)rc.pid || !rc.trojanMem) return NO;

    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    if (![rc remote_write:im->buf from:im->mirror size:im->bytes]) {
        if (++im->fails >= 8) im->ok = 0;
        return NO;
    }
    im->upMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;

    // 每帧一张新图：CA 按对象身份判 contents 变化，复用同一张会停在旧像素上
    uint64_t img = jfImgMakeImage(rc, im);
    if (!img) { if (++im->fails >= 4) im->ok = 0; return NO; }

    BOOL ok = NO;
    CFAbsoluteTime t1 = CFAbsoluteTimeGetCurrent();
    jfUILock();
    do {
        uint64_t scratch = jfUIScratchBuffer(rc, JFUI_SCRATCH_ARGS, 8);
        if (!scratch) break;
        if (![rc remote_write:scratch from:&img size:8]) break;
        jfMsg(rc, im->inv, "setArgument:atIndex:", scratch, 2, 0, 0);
        if (!rc.trojanMem) break;
        uint64_t invoke = jfUISel(rc, "invoke");
        if (!invoke) break;
        // ★ 同步（waitUntilDone=1）：这一条绝不允许异步 —— 见文件头 ①
        jfMsg(rc, im->inv, "performSelectorOnMainThread:withObject:waitUntilDone:",
              invoke, 0, 1, 0);
        ok = (rc.trojanMem != 0);
    } while (0);
    jfUIUnlock();

    im->commitMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000.0;
    if (ok) {
        uint64_t old = im->cur;
        im->cur = img;              // layer.contents 已经 retain 了新的
        if (old) jfImgReleaseImage(rc, old);
        im->front ^= 1;
        im->fails = 0;
    } else {
        jfImgReleaseImage(rc, img);
        if (++im->fails >= 8) im->ok = 0;
    }
    return ok;
}

#endif /* !JFIMG_LOCAL_ONLY */
