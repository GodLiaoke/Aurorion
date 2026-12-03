//
//  JFGPU.m  （v213.49）
//  Metal 版叠层渲染器 —— 照 和平/Core-SET 的做法：自己进程里的 CAMetalLayer，
//  把方框/线/多边形/文字全部压成一批三角形，**一帧一次 draw call**。
//
//  和 CoreGraphics 那条路的区别：
//    · CG：CPU 光栅化 + 每帧上传整张位图（大）；
//    · Metal：CPU 只拼顶点（几百个三角形），像素在 GPU 上画；
//    · 文字用**按需生成的字形图集**（1024×1024 R8），只有新字形时才上传一次。
//
//  只有一张纹理（图集），白色像素在 (0,0) 给实心图形用 → 永远 1 个 draw call。
//  任何一步失败 → gpuAvailable=NO，调用方自动退回 CoreGraphics（不会白屏）。
//
#import "JFGPU.h"
#import "JFCore.h"
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreText/CoreText.h>
#include "font_inter.h"

static BOOL g_gpuOK   = NO;
// ★ v214.8：**Metal 默认关**。
//   证据：jf_run 14 里 B 交互窗（悬浮球，普通 CALayer）看得见，
//   A 绘制窗（CAMetalLayer）连水印都没有 —— 两个窗注册方式一模一样，只有图层类不同。
//   也就是说"本进程的 CAMetalLayer 被 SpringBoard 远程合成"这条路在真机上不成立
//   （drawable 交出去了，合成器不取）。v214.2 用 CoreGraphics 是能画的（draw=205）。
//   所以默认走 CG，Metal 留成菜单里的实验开关。
// ★ v217.6：注释写着"默认关"，代码却是 YES —— 这就是个定时炸弹。
//   着色器修好以后 Metal 会**初始化成功**，于是绘制自动切到 CAMetalLayer，
//   而 v214.8 的真机证据是"这条远程合成路不成立（连水印都没有）"。
//   现在按注释来：默认走 CoreGraphics（能画、draw=205 那条），Metal 只在菜单里手动开。
static BOOL g_gpuWant = NO;
void jfGPUEnable(BOOL on) { g_gpuWant = on; }
BOOL jfGPUEnabled(void)   { return NO; }   // 纯 CoreGraphics

#define kJFGAtlas   1024
#define kJFGMaxVerts (96 * 1024)

// ★ v214.3：顶点结构必须和 MSL 完全一致。
//   MSL 里 float2 的对齐是 8 → struct V 会被补到 24 字节；
//   原来 CPU 侧是 20 字节（4×float + uint），stride 对不上 → 顶点全错、图乱画。
//   现在两边都是 24 字节：pos(8) + uv(8) + col(4) + pad(4)。
typedef struct { float x, y, u, v; uint32_t rgba; } JFGVert;

static const char *kMSL =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float2 pos; float2 uv; uchar4 col; };\n"
"struct VOut { float4 position [[position]]; float2 uv; float4 col; };\n"
"vertex VOut vs_main(uint vid [[vertex_id]], constant V *verts [[buffer(0)]],\n"
"                    constant float2 *screen [[buffer(1)]])\n"
"{\n"
"  V v = verts[vid];\n"
"  VOut o;\n"
// ★ 修复：MSL 里 `screen` 是 `constant float2 *`（指针），`screen.x` 是
//   "member reference base type 'const constant float2 *' is not a structure or union"，
//   运行时 newLibraryWithSource 直接编译失败 → 永远退回 CoreGraphics。
//   正确写法是先解引用成值（screen[0]），再取分量。
"  float2 scr = screen[0];\n"
"  float2 ndc = float2(v.pos.x / scr.x * 2.0 - 1.0, 1.0 - v.pos.y / scr.y * 2.0);\n"
"  o.position = float4(ndc, 0.0, 1.0);\n"
"  o.uv = v.uv;\n"
"  o.col = float4(v.col.r / 255.0, v.col.g / 255.0, v.col.b / 255.0, v.col.a / 255.0);\n"
"  return o;\n"
"}\n"
"fragment float4 fs_main(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]],\n"
"                        sampler smp [[sampler(0)]])\n"
"{\n"
"  float a = tex.sample(smp, in.uv).r;\n"
"  return float4(in.col.rgb, in.col.a * a);\n"
"}\n";

// ── 字形图集（全局，按需生成）──
static uint8_t    sAtlas[kJFGAtlas * kJFGAtlas];
static int        sAtlasX = 2, sAtlasY = 1, sAtlasRowH = 1;
static CGRect     sGlyphRect[4096];
static int        sGlyphPx[4096];
static BOOL       sAtlasDirty = YES;
static CTFontRef  sCTFont = NULL;
static int        sCTPx = 0;

static CTFontRef jfgFont(int px) {
    if (sCTFont && sCTPx == px) return sCTFont;
    if (sCTFont) { CFRelease(sCTFont); sCTFont = NULL; }
    CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, kJFInterMedium,
                                                          sizeof(kJFInterMedium), NULL);
    if (!prov) return NULL;
    CGFontRef cg = CGFontCreateWithDataProvider(prov);
    CGDataProviderRelease(prov);
    if (!cg) return NULL;
    sCTFont = CTFontCreateWithGraphicsFont(cg, px, NULL, NULL);
    CGFontRelease(cg);
    sCTPx = px;
    return sCTFont;
}

static void jfgAtlasReset(void) {
    memset(sAtlas, 0, sizeof(sAtlas));
    sAtlas[0] = 255;                 // (0,0) 纯白，给实心图形
    sAtlasX = 2; sAtlasY = 1; sAtlasRowH = 1;
    memset(sGlyphRect, 0, sizeof(sGlyphRect));
    memset(sGlyphPx, 0, sizeof(sGlyphPx));
    sAtlasDirty = YES;
}

// 生成一个字形到图集，返回 atlas 里的矩形（不含 1px 边）
static CGRect jfgGlyph(uint32_t cp, int px) {
    if (cp < 32) return CGRectNull;
    int idx = (int)(cp % 4096);
    if (sGlyphRect[idx].size.width > 0 && sGlyphPx[idx] == px) return sGlyphRect[idx];

    CTFontRef f = jfgFont(px);
    if (!f) return CGRectNull;
    UniChar str[2]; int n16 = 1;
    if (cp < 0x10000) str[0] = (UniChar)cp;
    else {
        uint32_t t = cp - 0x10000;
        str[0] = (UniChar)(0xD800 + (t >> 10));
        str[1] = (UniChar)(0xDC00 + (t & 0x3FF));
        n16 = 2;
    }
    CGGlyph gl[2] = {0, 0};
    if (!CTFontGetGlyphsForCharacters(f, str, gl, n16) || !gl[0]) {
        sGlyphRect[idx] = CGRectNull; sGlyphPx[idx] = px;
        return CGRectNull;
    }
    CGRect bb = CTFontGetBoundingRectsForGlyphs(f, kCTFontOrientationHorizontal, gl, NULL, 1);
    int gw = (int)ceilf(bb.size.width) + 2, gh = (int)ceilf(bb.size.height) + 2;
    if (gw <= 2 || gh <= 2 || gw > 200 || gh > 200) {
        sGlyphRect[idx] = CGRectNull; sGlyphPx[idx] = px;
        return CGRectNull;
    }
    uint8_t *buf = calloc(1, (size_t)gw * gh);
    if (!buf) return CGRectNull;
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGContextRef c = CGBitmapContextCreate(buf, gw, gh, 8, gw, gray, (CGBitmapInfo)kCGImageAlphaNone);
    CGColorSpaceRelease(gray);
    if (!c) { free(buf); return CGRectNull; }
    CGContextSetGrayFillColor(c, 1.0, 1.0);
    CGPoint pos = CGPointMake(-bb.origin.x + 1, -bb.origin.y + 1);
    CTFontDrawGlyphs(f, gl, &pos, 1, c);
    CGContextRelease(c);

    if (sAtlasX + gw + 1 >= kJFGAtlas) { sAtlasX = 1; sAtlasY += sAtlasRowH + 1; sAtlasRowH = 1; }
    if (sAtlasY + gh + 1 >= kJFGAtlas) {
        jfgAtlasReset();                       // 满了整张重建（白色像素保留）
        if (sAtlasY + gh + 1 >= kJFGAtlas) { free(buf); return CGRectNull; }
    }
    for (int y = 0; y < gh; y++)
        memcpy(sAtlas + (size_t)(sAtlasY + y) * kJFGAtlas + sAtlasX, buf + (size_t)y * gw, gw);
    free(buf);

    CGRect r = CGRectMake(sAtlasX + 1, sAtlasY + 1, gw - 2, gh - 2);
    sGlyphRect[idx] = r;
    sGlyphPx[idx] = px;
    sAtlasX += gw + 1;
    if (gh > sAtlasRowH) sAtlasRowH = gh;
    sAtlasDirty = YES;
    return r;
}

#pragma mark - View

static int  jfgUtf8Next(const char **pp, uint32_t *cp);
static CGRect jfgGlyph(uint32_t cp, int px);

// ★ v214.3：和 drawPrims 里 kJFHostText 分支**同一套步进**（gw + 1）量宽度。
float jfGPUTextWidth(const char *utf8, float px) {
    if (!utf8 || !utf8[0]) return 0;
    int p = (int)lroundf(px > 4 ? px : 12);
    if (p > 96) p = 96;
    float total = 0;
    const char *t = utf8; uint32_t cp;
    while (jfgUtf8Next(&t, &cp)) {
        CGRect gr = jfgGlyph(cp, p);
        total += CGRectIsNull(gr) ? p * 0.5f : (float)(gr.size.width + 1);
    }
    return total;
}

@interface JFGPUView ()
@property (nonatomic, strong) id<MTLDevice> dev;
@property (nonatomic, strong) id<MTLCommandQueue> queue;
@property (nonatomic, strong) id<MTLRenderPipelineState> pipe;
@property (nonatomic, strong) id<MTLTexture> atlas;
@property (nonatomic, strong) id<MTLSamplerState> smp;
@end

@implementation JFGPUView

+ (Class)layerClass { return [CAMetalLayer class]; }
+ (BOOL)gpuAvailable { return g_gpuOK; }

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.opaque = NO;
        self.backgroundColor = [UIColor clearColor];
        self.layer.contentsScale = 1.0;
        [self jfgSetup];
    }
    return self;
}

- (void)jfgSetup {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) {
        
        return;
    }
    self.dev = dev;
    self.queue = [dev newCommandQueue];
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:kMSL]
                                           options:nil error:&err];
    if (!lib) {        
        return; }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction   = [lib newFunctionWithName:@"vs_main"];
    pd.fragmentFunction = [lib newFunctionWithName:@"fs_main"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pd.colorAttachments[0].blendingEnabled = YES;
    pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    self.pipe = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!self.pipe) {        
        return; }

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                        width:kJFGAtlas height:kJFGAtlas mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    self.atlas = [dev newTextureWithDescriptor:td];
    jfgAtlasReset();
    [self.atlas replaceRegion:MTLRegionMake2D(0, 0, kJFGAtlas, kJFGAtlas)
                  mipmapLevel:0 withBytes:sAtlas bytesPerRow:kJFGAtlas];

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterNearest;
    sd.magFilter = MTLSamplerMinMagFilterNearest;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    self.smp = [dev newSamplerStateWithDescriptor:sd];

    CAMetalLayer *l = (CAMetalLayer *)self.layer;
    l.device = dev;
    l.pixelFormat = MTLPixelFormatBGRA8Unorm;
    l.framebufferOnly = YES;
    l.presentsWithTransaction = NO;
    l.opaque = NO;
    l.contentsScale = 1.0;

    g_gpuOK = YES;
}

static inline uint32_t jfgRGBA(uint32_t abgr) {
    uint32_t a = (abgr >> 24) & 0xFF, b = (abgr >> 16) & 0xFF, g = (abgr >> 8) & 0xFF, r = abgr & 0xFF;
    return (r) | (g << 8) | (b << 16) | (a << 24);
}

static int jfgUtf8Next(const char **pp, uint32_t *cp) {
    const unsigned char *t = (const unsigned char *)*pp;
    if (!*t) return 0;
    uint32_t c = *t;
    if (c < 0x80) { *cp = c; *pp += 1; return 1; }
    if ((c >> 5) == 0x6 && t[1]) { *cp = ((c & 0x1F) << 6) | (t[1] & 0x3F); *pp += 2; return 1; }
    if ((c >> 4) == 0xE && t[1] && t[2]) { *cp = ((c & 0x0F) << 12) | ((t[1] & 0x3F) << 6) | (t[2] & 0x3F); *pp += 3; return 1; }
    if ((c >> 3) == 0x1E && t[1] && t[2] && t[3]) {
        *cp = ((c & 0x07) << 18) | ((t[1] & 0x3F) << 12) | ((t[2] & 0x3F) << 6) | (t[3] & 0x3F);
        *pp += 4; return 1;
    }
    *cp = '?'; *pp += 1; return 1;
}

- (void)drawPrims:(const JFHostPrim *)p count:(int)cnt origin:(CGPoint)ofs canvas:(CGSize)canvas {
    if (!g_gpuOK || !g_gpuWant || !p || cnt <= 0) return;
    CAMetalLayer *layer = (CAMetalLayer *)self.layer;
    if (!layer.device) return;
    CGSize vs = self.bounds.size;
    if (vs.width < 2 || vs.height < 2) return;

    JFGVert *v = (JFGVert *)calloc(sizeof(JFGVert), kJFGMaxVerts);
    if (!v) return;
    int n = 0;
    const float ow = 1.0f / kJFGAtlas, oh = 1.0f / kJFGAtlas;
    const float wu = 0.5f * ow, wv = 0.5f * oh;

#define PUSH(px_, py_, u_, v_, c_) do { \
        if (n < kJFGMaxVerts) { v[n].x=(px_); v[n].y=(py_); v[n].u=(u_); v[n].v=(v_); v[n].rgba=(c_); n++; } \
    } while (0)
#define TRI(ax,ay,bx,by,cx,cy,c_) do { \
        PUSH(ax,ay,wu,wv,c_); PUSH(bx,by,wu,wv,c_); PUSH(cx,cy,wu,wv,c_); \
    } while (0)

    for (int i = 0; i < cnt; i++) {
        const JFHostPrim *q = &p[i];
        float x0 = q->x0 - ofs.x, y0 = q->y0 - ofs.y, x1 = q->x1 - ofs.x, y1 = q->y1 - ofs.y;
        uint32_t c = jfgRGBA(q->col);
        switch (q->type) {
            case kJFHostFill:
                TRI(x0,y0, x1,y0, x1,y1, c); TRI(x0,y0, x1,y1, x0,y1, c);
                break;
            case kJFHostBox: {
                float t = q->w > 0.1f ? q->w : 1.0f;
                TRI(x0,y0, x1,y0, x1,y0+t, c);      TRI(x0,y0, x1,y0+t, x0,y0+t, c);
                TRI(x0,y1-t, x1,y1-t, x1,y1, c);    TRI(x0,y1-t, x1,y1, x0,y1, c);
                TRI(x0,y0+t, x0+t,y0+t, x0+t,y1-t, c); TRI(x0,y0+t, x0+t,y1-t, x0,y1-t, c);
                TRI(x1-t,y0+t, x1,y0+t, x1,y1-t, c);   TRI(x1-t,y0+t, x1,y1-t, x1-t,y1-t, c);
                break;
            }
            case kJFHostLine: {
                float dx = x1-x0, dy = y1-y0, len = sqrtf(dx*dx+dy*dy);
                if (len < 0.01f) break;
                float hw = (q->w > 0.1f ? q->w : 1.0f) * 0.5f;
                float nx = -dy/len*hw, ny = dx/len*hw;
                TRI(x0+nx,y0+ny, x1+nx,y1+ny, x1-nx,y1-ny, c);
                TRI(x0+nx,y0+ny, x1-nx,y1-ny, x0-nx,y0-ny, c);
                break;
            }
            case kJFHostPoly: {
                int pn = q->pn > kJFHostMaxPoly ? kJFHostMaxPoly : q->pn;
                if (pn < 2) break;
                if (q->fill) {
                    for (int k = 1; k + 1 < pn; k++)
                        TRI(q->px[0]-ofs.x, q->py[0]-ofs.y, q->px[k]-ofs.x, q->py[k]-ofs.y,
                            q->px[k+1]-ofs.x, q->py[k+1]-ofs.y, c);
                } else {
                    float hw = (q->w > 0.1f ? q->w : 1.0f) * 0.5f;
                    for (int k = 0; k + 1 < pn; k++) {
                        float ax = q->px[k]-ofs.x, ay = q->py[k]-ofs.y;
                        float bx = q->px[k+1]-ofs.x, by = q->py[k+1]-ofs.y;
                        float dx = bx-ax, dy = by-ay, len = sqrtf(dx*dx+dy*dy);
                        if (len < 0.01f) continue;
                        float nx = -dy/len*hw, ny = dx/len*hw;
                        TRI(ax+nx,ay+ny, bx+nx,by+ny, bx-nx,by-ny, c);
                        TRI(ax+nx,ay+ny, bx-nx,by-ny, ax-nx,ay-ny, c);
                    }
                }
                break;
            }
            case kJFHostText: {
                if (!q->text[0]) break;
                int px = (int)lroundf(q->size > 4 ? q->size : 12);
                if (px > 96) px = 96;
                // 量宽
                float total = 0;
                { const char *t = q->text; uint32_t cp;
                  while (jfgUtf8Next(&t, &cp)) {
                      CGRect gr = jfgGlyph(cp, px);
                      total += CGRectIsNull(gr) ? px * 0.5f : (gr.size.width + 1);
                  } }
                float cx = q->center ? (x0 - total * 0.5f) : x0;
                int passes = q->shadow ? 2 : 1;
                for (int pass = 0; pass < passes; pass++) {
                    float ox = pass ? 1.0f : 0.f, oy = pass ? 1.0f : 0.f;
                    uint32_t cc = pass ? jfgRGBA(q->shadow) : c;
                    float tx = cx;
                    const char *t = q->text; uint32_t cp;
                    while (jfgUtf8Next(&t, &cp)) {
                        CGRect gr = jfgGlyph(cp, px);
                        if (CGRectIsNull(gr)) { tx += px * 0.5f; continue; }
                        float gw = gr.size.width, gh = gr.size.height;
                        float u0 = gr.origin.x * ow, u1 = (gr.origin.x + gw) * ow;
                        float v0 = gr.origin.y * oh, v1 = (gr.origin.y + gh) * oh;
                        float gx = tx + ox, gy = y0 + oy;
                        PUSH(gx,    gy,    u0, v0, cc); PUSH(gx+gw, gy,    u1, v0, cc); PUSH(gx+gw, gy+gh, u1, v1, cc);
                        PUSH(gx,    gy,    u0, v0, cc); PUSH(gx+gw, gy+gh, u1, v1, cc); PUSH(gx,    gy+gh, u0, v1, cc);
                        tx += gw + 1;
                    }
                }
                break;
            }
            default: break;
        }
    }
#undef TRI
#undef PUSH

    if (n <= 0) { free(v); return; }

    if (sAtlasDirty) {
        sAtlasDirty = NO;
        [self.atlas replaceRegion:MTLRegionMake2D(0, 0, kJFGAtlas, kJFGAtlas)
                      mipmapLevel:0 withBytes:sAtlas bytesPerRow:kJFGAtlas];
    }

    id<CAMetalDrawable> dr = [layer nextDrawable];
    if (!dr) { free(v); return; }
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dr.texture;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLBuffer> buf = [self.dev newBufferWithBytes:v length:sizeof(JFGVert) * (size_t)n
                                            options:MTLResourceStorageModeShared];
    free(v);
    float screen[2] = { (float)vs.width, (float)vs.height };
    id<MTLCommandBuffer> cb = [self.queue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:self.pipe];
    [enc setVertexBuffer:buf offset:0 atIndex:0];
    [enc setVertexBytes:screen length:sizeof(screen) atIndex:1];
    [enc setFragmentTexture:self.atlas atIndex:0];
    [enc setFragmentSamplerState:self.smp atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:(NSUInteger)n];
    [enc endEncoding];
    [cb presentDrawable:dr];
    [cb commit];
}

@end
