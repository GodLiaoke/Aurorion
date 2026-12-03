//
//  JFCloud.m
//  签名脚本云下发（JavaScriptCore，解释执行，非 JIT）
//

#import "JFCloud.h"
#import "JFAuth.h"
#import <JavaScriptCore/JavaScriptCore.h>
#import "JFEndpoint.h"
#import <UIKit/UIKit.h>

@implementation JFCloud {
    NSMutableDictionary<NSString *, id (^)(id)> *_caps;
    NSMutableDictionary<NSString *, id (^)(NSArray *)> *_fallbacks;
    JSContext *_ctx;
    NSInteger _funcVersion;
}

+ (instancetype)shared {
    static JFCloud *s; static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [JFCloud new];
        s->_caps = [NSMutableDictionary dictionary];
        s->_fallbacks = [NSMutableDictionary dictionary];
        s.publicKeyB64 = nil;   // 默认走 JFAuth 内置公钥
    });
    return s;
}

- (void)log:(NSString *)fmt, ... {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (self.logger) self.logger(s);
}

- (void)registerCapability:(NSString *)name handler:(id (^)(id))handler {
    if (!name.length || !handler) return;
    // ★ v163：脚本线程（callFunc）会同时读这个字典，写的时候加锁
    @synchronized (self) { _caps[name] = [handler copy]; }
}

#pragma mark - JS 上下文

- (JSContext *)context {
    // ★ v163：JSContext 不是线程安全的；ESP 线程会调 callFunc，主线程可能同时在跑新脚本。
    //   建上下文和用上下文都串起来（@synchronized 可重入，嵌套调用没问题）。
    @synchronized (self) {
        if (_ctx) return _ctx;
        _ctx = [[JSContext alloc] init];

        __weak typeof(self) ws = self;
        _ctx.exceptionHandler = ^(JSContext *c, JSValue *e) {
            [ws log:@"脚本异常: %@", e.toString];
        };

        // 只桥接三个东西：log / call / env。没有 NSObject、没有 require、没有文件。
        _ctx[@"__log"] = ^(JSValue *v) {
            [ws log:@"[js] %@", v.toString];
        };
        _ctx[@"__call"] = ^JSValue *(JSValue *name, JSValue *arg) {
            JFCloud *ss = ws;
            if (!ss) return [JSValue valueWithUndefinedInContext:name.context];
            id (^h)(id) = nil;
            @synchronized (ss) { h = ss->_caps[name.toString]; }   // ★ v163：字典读也加锁
            if (!h) {
                [ss log:@"脚本调了没注册的能力: %@", name.toString];
                return [JSValue valueWithUndefinedInContext:name.context];
            }
            id r = h(arg.isUndefined ? nil : arg.toObject);
            return [JSValue valueWithObject:r inContext:name.context];
        };
        _ctx[@"__env"] = @{ @"platform": @"ios",
                            @"sysver": [[UIDevice currentDevice] systemVersion] ?: @"",
                            @"bundle": [[NSBundle mainBundle] bundleIdentifier] ?: @"" };

        // 脚本能用的外壳（故意做成最小的 API）
        NSString *prelude =
            @"var JF = {\n"
            @"  log: function(s){ __log(String(s)); },\n"
            @"  call: function(n, a){ return __call(String(n), a); },\n"
            @"  env: __env,\n"
            @"  on: {},            // 脚本注册的策略钩子\n"
            @"};\n";
        [_ctx evaluateScript:prelude];
        return _ctx;
    }
}

- (BOOL)runScriptData:(NSData *)js error:(NSString **)err {
    if (!js.length) { if (err) *err = @"空脚本"; return NO; }
    NSString *src = [[NSString alloc] initWithData:js encoding:NSUTF8StringEncoding];
    if (!src) { if (err) *err = @"脚本不是 UTF-8"; return NO; }
    @synchronized (self) {
        JSContext *ctx = [self context];
        // ★ v163：JSC 的 exception 会留着上一段脚本的异常，脚本返回 undefined 时
        //   老代码还会把它当成这次失败。执行前清、读完立刻清，只认本次的。
        ctx.exception = nil;
        [ctx evaluateScript:src];
        NSString *ex = ctx.exception.toString;
        ctx.exception = nil;
        if (ex.length) { if (err) *err = ex; return NO; }
    }
    [self log:@"脚本执行完成（%lu 字节）", (unsigned long)js.length];
    return YES;
}

#pragma mark - 拉取 + 验签

// ★ v163：base 为空时 URLWithString:@"/v1/script" 是"相对 URL"（非 nil），
// 直接交给 NSURLSession 会抛 NSInvalidArgumentException 闪退。scheme/host 一起校验。
- (NSURL *)urlForPath:(NSString *)path {
    NSString *base = [self baseURL] ?: @"";
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    if (!base.length || !path.length) return nil;
    NSURL *u = [NSURL URLWithString:[base stringByAppendingString:path]];
    if (!u.scheme.length || !u.host.length) return nil;
    return u;
}

- (void)fetchAndRun:(void (^)(BOOL, NSString *))done {
    // 走 JFAuth 的会话（复用 appid/client_id/device_id/时间漂移），
    // 这里只负责"取脚本 + 验签 + 执行"。
    // 注：真的是要自己拼请求也行，但别把 appid/device 逻辑写第二份。
    [self log:@"请求 /v1/script …"];

    // 地址走 JFEndpoint（内置密文 / 服务器下发），这里没有明文域名
    NSURL *url = [self urlForPath:@"/v1/script"];
    if (!url) {
        [self log:@"服务器地址没配置/不合法，拉不了脚本"];
        if (done) done(NO, @"服务器地址没配置");
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 15;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    // ★ v163：以前这里自己拼 body，只有 appid/client_id/ts，缺 nonce/sign/device_id，
    //   服务器 check_common 直接拒 → 云脚本永远拉不到。改走 JFAuth 的签名体。
    NSDictionary *body = [[JFAuth shared] signedRequestBody:nil];
    NSData *jsonBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    if (!jsonBody) {
        [self log:@"请求体编码失败"];
        if (done) done(NO, @"请求体编码失败");
        return;
    }
    req.HTTPBody = jsonBody;

    [[[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *e) {
        if (e || !data.length) {
            [self log:@"拉脚本失败: %@", e.localizedDescription ?: @"空响应"];
            if (done) done(NO, e.localizedDescription ?: @"网络失败");
            return;
        }
        // ★ v163：返回可能是数组/标量，root[@"data"] 用字符串下标会直接崩
        id rootObj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![rootObj isKindOfClass:[NSDictionary class]]) {
            [self log:@"返回不是 JSON 对象，拒绝执行"];
            if (done) done(NO, @"返回格式不对");
            return;
        }
        NSDictionary *root = (NSDictionary *)rootObj;
        id codeObj = root[@"code"];
        if ([codeObj respondsToSelector:@selector(integerValue)] && [codeObj integerValue] != 0) {
            NSString *m = [root[@"msg"] isKindOfClass:[NSString class]] ? root[@"msg"] : @"";
            [self log:@"服务端拒绝 code=%ld %@", (long)[codeObj integerValue], m];
            if (done) done(NO, m.length ? m : @"服务端拒绝");
            return;
        }
        NSDictionary *d = [root[@"data"] isKindOfClass:[NSDictionary class]] ? root[@"data"] : nil;
        NSString *scriptB64 = d[@"script_b64"];
        NSString *scriptSig = d[@"script_sig"];
        if (![scriptB64 isKindOfClass:[NSString class]] || ![scriptSig isKindOfClass:[NSString class]]) {
            [self log:@"返回里没有 script_b64 / script_sig，拒绝执行"];
            if (done) done(NO, @"脚本字段缺失");
            return;
        }
        NSData *js = [[NSData alloc] initWithBase64EncodedString:scriptB64
                                                         options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (!js.length) { if (done) done(NO, @"脚本解不开"); return; }

        // ★ 脚本本体单独验签：别让只改 script_b64 的人过关
        if (![JFAuth verifySignature:scriptSig message:js publicKeyB64:self.publicKeyB64]) {
            [self log:@"⛔ 脚本签名验不过（被改过 / 公钥不对），不执行"];
            if (done) done(NO, @"脚本验签失败");
            return;
        }
        [self log:@"脚本验签 ✅，开始执行"];
        NSString *err = nil;
        BOOL ok = [self runScriptData:js error:&err];
        if (done) done(ok, ok ? @"脚本已生效" : (err ?: @"执行失败"));
    }] resume];
}

#pragma mark - 函数云下发

- (NSString *)cachePath {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"jf_funcs.js"];
}

- (void)registerFallback:(NSString *)name block:(id (^)(NSArray *))blk {
    if (name.length && blk) @synchronized (self) { _fallbacks[name] = [blk copy]; }
}

// 从缓存加载（没网也能用上一版函数）
- (BOOL)loadCachedFunctions {
    NSData *d = [NSData dataWithContentsOfFile:[self cachePath]];
    if (!d.length) return NO;
    NSInteger v = [[NSUserDefaults standardUserDefaults] integerForKey:@"jf.funcs.version"];
    NSString *err = nil;
    if (![self runScriptData:d error:&err]) { [self log:@"缓存函数跑不起来: %@", err]; return NO; }
    @synchronized (self) { _funcVersion = v; }   // ★ v163：可能和 callFunc 并发
    [self log:@"载入缓存函数包 v%ld", (long)v];
    return YES;
}

- (void)fetchFunctions:(void (^)(BOOL, NSString *))done {
    [self loadCachedFunctions];         // 先垫一份旧的，网络挂了也能跑

    NSURL *url = [self urlForPath:@"/v1/funcs"];
    if (!url) {
        [self log:@"服务器地址没配置/不合法，拉不了函数包"];
        if (done) done(NO, @"服务器地址没配置");
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 15;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    // ★ v163：同 fetchAndRun —— 自己拼的 body 缺 nonce/sign，服务器必拒
    NSDictionary *body = [[JFAuth shared] signedRequestBody:nil];
    NSData *jsonBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    if (!jsonBody) {
        [self log:@"请求体编码失败"];
        if (done) done(NO, @"请求体编码失败");
        return;
    }
    req.HTTPBody = jsonBody;

    [[[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *e) {
        if (e || !data.length) {
            [self log:@"拉函数包失败: %@（继续用缓存）", e.localizedDescription ?: @"空响应"];
            if (done) done(NO, @"网络失败，用缓存");
            return;
        }
        // ★ v163：返回非字典时下面 root[@"data"] 会崩，先校验
        id rootObj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![rootObj isKindOfClass:[NSDictionary class]]) {
            [self log:@"函数包返回不是 JSON 对象，继续用缓存"];
            if (done) done(NO, @"返回格式不对");
            return;
        }
        NSDictionary *root = (NSDictionary *)rootObj;
        id codeObj = root[@"code"];
        if ([codeObj respondsToSelector:@selector(integerValue)] && [codeObj integerValue] != 0) {
            NSString *m = [root[@"msg"] isKindOfClass:[NSString class]] ? root[@"msg"] : @"";
            [self log:@"服务端拒绝 code=%ld %@", (long)[codeObj integerValue], m];
            if (done) done(NO, m.length ? m : @"服务端拒绝");
            return;
        }
        NSDictionary *d = [root[@"data"] isKindOfClass:[NSDictionary class]] ? root[@"data"] : nil;
        NSString *b64 = d[@"funcs_b64"], *sig = d[@"funcs_sig"];
        NSInteger ver = 0;
        if ([d[@"version"] respondsToSelector:@selector(integerValue)]) ver = [d[@"version"] integerValue];
        if (![b64 isKindOfClass:[NSString class]] || ![sig isKindOfClass:[NSString class]]) {
            if (done) done(NO, @"函数包字段缺失");
            return;
        }
        NSInteger curVer = 0;
        @synchronized (self) { curVer = self->_funcVersion; }
        if (ver <= curVer) {
            [self log:@"函数包版本没变（v%ld），不重载", (long)ver];
            if (done) done(YES, @"已是最新");
            return;
        }
        NSData *js = [[NSData alloc] initWithBase64EncodedString:b64
                                                         options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (!js.length) { if (done) done(NO, @"函数包解不开"); return; }

        // ★ 函数包本体单独验签 —— 只改 funcs_b64 的人过不了
        if (![JFAuth verifySignature:sig message:js publicKeyB64:self.publicKeyB64]) {
            [self log:@"⛔ 函数包验签失败，拒绝加载"];
            if (done) done(NO, @"函数包验签失败");
            return;
        }
        if (![self runScriptData:js error:nil]) {
            if (done) done(NO, @"函数包执行失败");
            return;
        }
        // ★ v163：写盘失败也要说一声，不然"更新成功"但下次启动还是旧函数
        NSError *we = nil;
        if (![js writeToFile:[self cachePath] options:NSDataWritingAtomic error:&we]) {
            [self log:@"函数包缓存写盘失败: %@", we.localizedDescription ?: @"未知"];
        }
        [[NSUserDefaults standardUserDefaults] setInteger:ver forKey:@"jf.funcs.version"];
        [[NSUserDefaults standardUserDefaults] synchronize];
        @synchronized (self) { self->_funcVersion = ver; }
        [self log:@"函数包已更新到 v%ld（%lu 字节）", (long)ver, (unsigned long)js.length];
        if (done) done(YES, [NSString stringWithFormat:@"函数包 v%ld", (long)ver]);
    }] resume];
}

- (id)callFunc:(NSString *)name args:(NSArray *)args {
    if (!name.length) return nil;
    // ★ v163：ESP 每帧都可能进来调，主线程同时可能在 evaluate 新脚本 —— JSContext 必须串起来
    @synchronized (self) {
        JSContext *ctx = [self context];
        ctx.exception = nil;
        JSValue *fnTable = ctx[@"JF"][@"fn"];
        JSValue *fn = fnTable[name];
        if (fn && !fn.isUndefined && ![fn isNull] && fn.isObject) {
            NSMutableArray *ja = [NSMutableArray array];
            for (id a in (args ?: @[])) [ja addObject:[JSValue valueWithObject:a inContext:ctx]];
            JSValue *r = [fn callWithArguments:ja];
            if (ctx.exception) {
                [self log:@"函数 %@ 抛异常: %@", name, ctx.exception.toString];
                ctx.exception = nil;
            }
            return r.isUndefined ? nil : r.toObject;
        }
    }
    // 云端没给 → 本地兜底
    id (^fb)(NSArray *) = nil;
    @synchronized (self) { fb = _fallbacks[name]; }
    if (fb) { [self log:@"函数 %@ 云端没有，用本地兜底", name]; return fb(args ?: @[]); }
    [self log:@"函数 %@ 不存在（云端没定义、本地也没兜底）", name];
    return nil;
}

- (NSString *)baseURL {
    NSString *p = [JFEndpoint primary];
    if (p.length) return p;
    NSString *u = [[NSBundle mainBundle] infoDictionary][@"JFAuthBaseURL"];
    return [u isKindOfClass:[NSString class]] ? u : @"";
}

@end
