// Host reference for the same packed bytes as the experimental Metal pass.
#include "../shaders/corner_aa.metal"
#include <math.h>
#include <stdlib.h>

static unsigned cornerFixture(unsigned x, unsigned y, int frame) {
    int sx=(int)(x%96), sy=(int)(y%96);
    if (y<96) {
        if (x<480) return (x&1) ? 0xffffffffu : 0xff000000u;
        if (x<960) return (y&1) ? 0xffffffffu : 0xff000000u;
        if (x<1440) return ((x+y)&1) ? 0xffffffffu : 0xff000000u;
        return (sx>=16 && sx<80 && sy>=16 && sy<80) ? 0xffffffffu : 0xff000000u;
    }
    int radius=6+((x/96+frame)%6)*4;
    int a=abs(2*sx-95)-64+2*radius, b=abs(2*sy-95)-64+2*radius;
    a=a>0?a:0;
    b=b>0?b:0;
    int d=a*a+b*b;
    // 1x analytic edge with a narrow contrasting rim. Alternate polarity.
    double dist=sqrt((double)d)*.5-radius;
    int value=dist>=.5 ? 35 : dist>-.5 ? (int)(35+(.5-dist)*186) :
              dist>-1.5 ? (int)(221+(dist+.5)*58) : 163;
    if ((x/96+y/96)&1) value=255-value;
    return 0xff000000u | (unsigned)value*0x010101u;
}

static unsigned cornerExpected(const unsigned *src, unsigned *dst, int w, int h) {
    unsigned changes=0;
    for (int y=0;y<h;y++) for (int x=0;x<w;x++){
        int i=y*w+x;
        dst[i]=rn_corner(src,x,y,w,h);
        changes+=dst[i]!=src[i];
    }
    return changes;
}
