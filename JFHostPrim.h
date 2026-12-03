//
//  JFHostPrim.h  （v213.49）
//  把"显示列表"的图元结构单独抽出来，让 CoreGraphics 渲染器和 Metal 渲染器共用同一份。
//
#ifndef JFHostPrim_h
#define JFHostPrim_h

#include <stdint.h>

enum { kJFHostBox = 1, kJFHostFill = 2, kJFHostLine = 3, kJFHostText = 4, kJFHostPoly = 5 };
#ifndef kJFHostMaxPrim
#define kJFHostMaxPrim 2048
#endif
#ifndef kJFHostMaxPoly
#define kJFHostMaxPoly 64
#endif

typedef struct {
    int      type;
    float    x0, y0, x1, y1;
    uint32_t col, shadow;
    float    w, size;
    int      center;
    int      pn;
    int      fill;
    float    px[kJFHostMaxPoly], py[kJFHostMaxPoly];
    char     text[40];
} JFHostPrim;

typedef struct {
    int        n;
    JFHostPrim p[kJFHostMaxPrim];
} JFHostList;

#endif /* JFHostPrim_h */
