// Compare a synthetic rounded rectangle against a 16x16 box integration
// of its analytic geometry. Score only non-axis-aligned corner squares.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include "../shaders/corner_aa.metal"
#include <cassert>
static void measure(bool rim) {
    constexpr int S=96,N=16;
    unsigned raw[S*S],aa[S*S];
    double ref[S*S];
    double total[4]={};
    for (int r=6;r<=26;r+=4) {
        double scores[4]={};
        int pixels=0;
        for (int phase=0;phase<8;phase++) {
            auto inside=[&](double x, double y) {
                double dx=std::max(0.,fabs(x-48.-phase/8.)-32.+r);
                double dy=std::max(0.,fabs(y-48.-(3*phase%8)/8.)-32.+r);
                double rr=dx*dx+dy*dy;
                return rr>r*r ? 42 : rim && rr<(r-1)*(r-1) ? 134 : 205;
            };
            for(int i=0;i<S*S;i++) {
                int x=i%S,y=i/S;
                int sum=0;
                for(int u=0;u<N;u++)for(int v=0;v<N;v++)sum+=inside(x+(u+.5)/N,y+(v+.5)/N);
                ref[i]=1.*sum/(N*N);
                raw[i]=0xff000000u+0x010101u*inside(x+.5,y+.5);
                aa[i]=0xff000000u+0x010101u*(unsigned)lround(ref[i]);
            }
            for(int i=0;i<S*S;i++) {
                int x=i%S,y=i/S;
                if(abs(x-48)<32-r || abs(y-48)<32-r)continue;
                if(x<14 || x>82 || y<14 || y>82)continue;
                if(ref[i]==42 || ref[i]==205 || (rim && ref[i]==134)) {
                    if(aa[i]==aa[i+1] && aa[i]==aa[i-1] && aa[i]==aa[i-S] && aa[i]==aa[i+S])continue;
                }
                unsigned pixelsToScore[]={raw[i],rn_corner(raw,x,y,S,S),aa[i],rn_corner(aa,x,y,S,S)};
                for(int j=0;j<4;j++) {double d=rn_luma(pixelsToScore[j])-ref[i]; scores[j]+=d*d; total[j]+=d*d;}
                pixels++;
            }
        }
        assert(scores[1] < scores[0]);
        if (!rim) assert(scores[2] == scores[3]);
        else assert(sqrt(scores[3]/pixels) < 2.5);
        printf("radius %d: raw RMS %.2f to %.2f (%.1f%% lower), pre-AA RMS %.2f to %.2f\n",r,sqrt(scores[0]/pixels),sqrt(scores[1]/pixels),100*(1-sqrt(scores[1]/scores[0])),sqrt(scores[2]/pixels),sqrt(scores[3]/pixels));
    }
    assert(sqrt(total[1]/total[0]) < (rim ? .82 : .80));
    printf("Aggregate raw RMS improvement %.2f%%, pre-AA squared error %.1f to %.1f\n",100*(1-sqrt(total[1]/total[0])),total[2],total[3]);
}

int main() {
    puts("Solid corners");
    measure(false);
    puts("One-pixel contrasting rims");
    measure(true);
}
