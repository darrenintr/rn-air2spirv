// CPU checks do not open a Metal device or capture the screen.
#import <AppKit/AppKit.h>
#include <assert.h>
#include "corner_aa.h"

static void guards(void) {
    enum { W=480,H=110 };
    unsigned src[W*H], dst[W*H];
    for (int k=0;k<6;k++) {
        for(int y=0;y<H;y++) for(int x=0;x<W;x++) {
            int v=k==0 ? (x&1) : k==1 ? (y&1) : k==2 ? ((x+y)&1) :
                  k==3 ? (x>=y) : k==4 ? (x>60 && x<330 && y>12 && y<91) :
                  ((x%9==0) || (y%6==0));
            src[y*W+x]=v ? 0xffeeeeee : 0xff161616;
        }
        assert(!cornerExpected(src,dst,W,H));
    }
    for (int smooth=0;smooth<=1;smooth++) {
        memset(src,255,sizeof(src));
        CGColorSpaceRef space=CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c=CGBitmapContextCreate(src,W,H,8,W*4,space,kCGImageAlphaPremultipliedFirst|kCGBitmapByteOrder32Little);
        CGColorSpaceRelease(space);
        assert(c);
        CGContextSetShouldSmoothFonts(c,smooth);
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext=[NSGraphicsContext graphicsContextWithCGContext:c flipped:NO];
        for (int i=0;i<4;i++) {
            [@"顯示器設定　微細文字測試　系統偏好設定　Quick brown fox 012345"
                drawAtPoint:NSMakePoint(0,i*26) withAttributes:@{
                NSFontAttributeName:[NSFont systemFontOfSize:11+2*i], NSForegroundColorAttributeName:NSColor.blackColor}];
        }
        [NSGraphicsContext restoreGraphicsState];
        CGContextRelease(c);
        assert(!cornerExpected(src,dst,W,H));
    }
    puts("Unchanged: 1px stripes, checkerboard, 45 degree edge, square, grid, 11-17pt text (two smoothing states)");
}

// AppKit at 1x. Vary subpixel origin, contrast, weight, smoothing and
// background together. Keep every pixel of the full text tile unchanged.
static void textGuards(void) {
    enum { W=1200,H=648 };
    unsigned *src=malloc(W*H*4), *dst=malloc(W*H*4);
    assert(src && dst);
    CGColorSpaceRef cs=CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx=CGBitmapContextCreate(src,W,H,8,W*4,cs,kCGImageAlphaPremultipliedFirst|kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    assert(ctx);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext=[NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
    const NSFontWeight weights[]={NSFontWeightRegular,NSFontWeightSemibold,NSFontWeightBold};
    for (int m=0;m<144;m++) { @autoreleasepool {
        const int dark=(m>>1)&1;
        CGContextSetShouldSmoothFonts(ctx,(m&1)!=0);
        NSColor *fg=dark ? NSColor.whiteColor : NSColor.blackColor;
        switch ((m/12)%4) {
            case 1: fg=[NSColor colorWithSRGBRed:.08 green:.49 blue:.91 alpha:1]; break;
            case 2: fg=[NSColor colorWithSRGBRed:.5 green:.5 blue:.5 alpha:1]; break;
            case 3: {
                CGFloat g=dark ? .28 : .80;
                fg=[NSColor colorWithSRGBRed:g green:g blue:g alpha:1];
                break;
            }
        }
        if (m<48) {
            NSColor *bg=dark ? [NSColor colorWithSRGBRed:.11 green:.12 blue:.15 alpha:1] : NSColor.whiteColor;
            [bg setFill];
            NSRectFill(NSMakeRect(0,0,W,H));
        } else {
            for (int y=0;y<H;y++) for (int x=0;x<W;x++) {
                int k=(x+3*y)%240;
                unsigned base=m<96 ? (dark ? 24 : 232) : (dark ? 28 : 209);
                unsigned shade=base+(k<120 ? k : 239-k)/8;
                src[y*W+x]=0xff000000u|(0x010101u*shade+(m<96 ? 0u : 0x000810u));
            }
        }
        for (int i=0;i<18;i++) {
            NSFont *font=[NSFont systemFontOfSize:9+i weight:weights[(m/4)%3]];
            NSString *sample=m<96 ?
                @"AaO0Oo RQDBSGC 3&6@ 1234.56789 Quick brown fox. 預設桌面、圓角顯示測試 高畫質螢幕 系統設定  繁體中文" :
                @"Apple  資料夾名稱  桌面  搜尋   列印   儲存   回到上一頁  底色漸層   AaBbCc 08:26 100 Hz  HoQ9  Tech office www.apple.com";
            [sample
                drawAtPoint:NSMakePoint(22+(i%4)*.25,36*i+2)
                withAttributes:@{NSFontAttributeName:font, NSForegroundColorAttributeName:fg}];
        }
        CGContextFlush(ctx);
        unsigned changed=cornerExpected(src,dst,W,H);
        if (changed) fprintf(stderr,"text tile %d changed %u pixels\n",m,changed);
        assert(!changed);
    }}
    [NSGraphicsContext restoreGraphicsState];
    CGContextRelease(ctx);
    free(src);
    free(dst);
    puts("Unchanged: 2592 text rows (9-26pt, three weights, two smoothing states, four inks, six backgrounds)");
}

int main(void) { @autoreleasepool {
    [NSApplication sharedApplication];
    guards();
    textGuards();
    enum { W=96, H=96 };
    unsigned src[W*H], dst[W*H];
    for (int i=0;i<6;i++) {
        for (int y=0;y<H;y++) for(int x=0;x<W;x++) src[y*W+x]=cornerFixture(x,y+192,i);
        unsigned changed=cornerExpected(src,dst,W,H);
        assert(changed && changed<4u*4u*(6u+4u*i));
        for (int y=0;y<H;y++) for(int x=0;x<W;x++) {
            int k=y*W+x;
            assert(dst[k]==dst[(H-1-y)*W+x] && dst[k]==dst[y*W+W-1-x]);
            assert(dst[k]==dst[x*W+y]);
            assert((dst[k]>>24)==255u);
            assert(rn_diff(rn_luma(dst[k]),rn_luma(src[k]))<=26);
            if (x==W/2 || y==H/2) assert(dst[k]==src[k]);
            src[k]&=0x7fffffffu;
        }
        assert(!cornerExpected(src,dst,W,H));
        printf("radius=%d changed=%u symmetric; nonopaque bypass passed\n",6+i*4,changed);
    }
} }
