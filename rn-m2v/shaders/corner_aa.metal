// Shared scalar reference and Metal kernel. Packed little-endian BGRA8.
// Only for the final opaque 1920x1080 compositor slot, never app textures.
#ifdef __METAL_VERSION__
#include <metal_stdlib>
using namespace metal;
#define RN_READ device const uint *
#else
#include <stdint.h>
#define RN_READ const uint32_t *
#endif

static inline int rn_luma(unsigned p) {
    return (int)(((p & 255u) + 5u * ((p >> 8) & 255u) + 2u * ((p >> 16) & 255u)) >> 3);
}
static inline int rn_diff(int a, int b) { return a > b ? a - b : b - a; }

static inline int rn_max2(int a, int b) { return a>b ? a : b; }
static inline int rn_min2(int a, int b) { return a<b ? a : b; }

// A stroke can cross both diagonals. Check that it also occupies the open
// area between them, with no second nearby transition or narrow gaps.
static inline int rn_side(RN_READ src, int i, int u, int v, int center, int tol) {
    return rn_diff(rn_luma(src[i+2*u+2*v]),center)<=tol &&
           rn_diff(rn_luma(src[i+3*u+2*v]),center)<=tol &&
           rn_diff(rn_luma(src[i+2*u+3*v]),center)<=tol &&
           rn_diff(rn_luma(src[i+4*u+3*v]),center)<=tol &&
           rn_diff(rn_luma(src[i+3*u+4*v]),center)<=tol &&
           rn_diff(rn_luma(src[i+4*u+4*v]),center)<=tol &&
           rn_diff(rn_luma(src[i+4*u+2*v]),center)<=tol &&
           rn_diff(rn_luma(src[i+2*u+4*v]),center)<=tol &&
           rn_diff(rn_luma(src[i+4*u+v]),center)<=tol &&
           rn_diff(rn_luma(src[i+u+4*v]),center)<=tol &&
           rn_diff(rn_luma(src[i+3*u+v]),center)<=tol &&
           rn_diff(rn_luma(src[i+u+3*v]),center)<=tol;
}
// Bound the second difference on both diagonals and both axes.
// A smooth fill can be tilted. A cluster of small strokes usually has
// more local extrema even when its average contrast is low.
static inline int rn_smooth(RN_READ src, int i, int u, int v, int c, int tolerance) {
    return rn_diff(rn_luma(src[i-u-v])+rn_luma(src[i+u+v]),2*c)<=tolerance &&
           rn_diff(rn_luma(src[i-u+v])+rn_luma(src[i+u-v]),2*c)<=tolerance &&
           rn_diff(rn_luma(src[i-u])+rn_luma(src[i+u]),2*c)<=tolerance &&
           rn_diff(rn_luma(src[i-v])+rn_luma(src[i+v]),2*c)<=tolerance;
}
// An antialiased glyph normally follows a single colour ramp. With
// shaded fills, require an off-ramp sample before editing this boundary.
// Test R and B against luma without dividing by the contrast.
static inline int rn_on_ramp(unsigned p, unsigned lo, unsigned hi, int y, int range) {
    const int t=rn_luma(p)-y;
    const int r=(int)((lo>>16)&255u), b=(int)(lo&255u);
    return rn_diff(((int)((p>>16)&255u)-r)*range, ((int)((hi>>16)&255u)-r)*t)<=2*range &&
           rn_diff(((int)(p&255u)-b)*range, ((int)(hi&255u)-b)*t)<=2*range;
}
static inline int rn_flat(RN_READ src, int i, int u, int v, unsigned fill) {
    return src[i+2*(u+v)]==fill && src[i+4*(u+v)]==fill &&
           src[i+3*u+2*v]==fill && src[i+2*u+3*v]==fill;
}
static inline int rn_between(int x, int lo, int hi) { return x>lo+2 && x<hi-2; }
static inline int rn_corner_ink(unsigned x, unsigned hi, unsigned lo) {
    return x==hi || x==lo;
}
static inline unsigned rn_corner(RN_READ src, int x, int y, int width, int height) {
    const int i=y*width+x;
    const unsigned p=src[i];
    if (x<6 || x>=width-6 || y<6 || y>=height-6 || (p>>24)!=255u) return p;
    const unsigned l=src[i-1], r=src[i+1], t=src[i-width], b=src[i+width];
    // Equal neighbours on either axis force dx or dy to zero, even
    // when the destination still contains a different frame.
    if ((l==p && r==p) || (t==p && b==p)) return p;
    const int c=rn_luma(p), vl=rn_luma(l), vr=rn_luma(r), vt=rn_luma(t), vb=rn_luma(b);
    // One-sided differences retain thin highlights on shallow arcs.
    const int dx=rn_max2(rn_diff(c,vl),rn_diff(c,vr)), dy=rn_max2(rn_diff(c,vt),rn_diff(c,vb));
    if (dx<4 || dy<4 || dx+dy<16 || ((l&r&t&b)>>24)!=255u) return p;
    const int gx=rn_luma(src[i+3])-rn_luma(src[i-3]);
    const int gy=rn_luma(src[i+3*width])-rn_luma(src[i-3*width]);
    if (rn_diff(gx,0)<8 || rn_diff(gy,0)<8) return p;
    const int u=gx>0 ? 1 : -1, v=gy>0 ? width : -width, n=u+v;
    const unsigned high=src[i+3*n], low=src[i-3*n];
    const int hi=rn_luma(high), lo=rn_luma(low), range=hi-lo;
    if (range<20) return p;
    const int tol=range<32 ? 3 : range<48 ? 4 : 7;
    if (!rn_side(src,i,u,v,hi,tol) || !rn_side(src,i,-u,-v,lo,tol)) return p;

    const int mx=rn_max2(c,rn_max2(rn_max2(vl,vr),rn_max2(vt,vb)));
    const int mn=rn_min2(c,rn_min2(rn_min2(vl,vr),rn_min2(vt,vb)));
    const int rim=mx>hi+tol || mn<lo-tol;
    if (mx-hi>range+6 || lo-mn>range+6) return p;
    const int a=rn_luma(src[i+5*(u-v)]), z=rn_luma(src[i-5*(u-v)]);
    if (rn_diff(a,hi)>tol && rn_diff(z,hi)>tol && rn_diff(a,lo)>tol && rn_diff(z,lo)>tol) return p;
    if (rn_diff(c,a)<=tol && rn_diff(c,z)<=tol) return p;

    const int partial=rn_between(c,lo,hi) || rn_between(vl,lo,hi) || rn_between(vr,lo,hi) ||
                      rn_between(vt,lo,hi) || rn_between(vb,lo,hi);
    // A uniform background with just one varying side is often a glyph.
    // For solid regions require the same two fills over a longer distance.
    const int flat=rn_flat(src,i,u,v,high);
    if (flat!=rn_flat(src,i,-u,-v,low)) return p;
    // Avoid saturated small strokes whose colour changes much faster
    // than their brightness, including coloured text over a gradient.
    const int colourSpan=rn_max2(rn_diff((int)(high&255u),(int)(low&255u)),
        rn_max2(rn_diff((int)(high>>8&255u),(int)(low>>8&255u)),
                rn_diff((int)(high>>16&255u),(int)(low>>16&255u))));
    if (!flat && colourSpan*2>5*range) return p;
    const int slopeTol=rim ? tol : 3;
    if (!flat && (!rn_smooth(src,i+3*n,u,v,hi,slopeTol) ||
                  !rn_smooth(src,i-3*n,u,v,lo,slopeTol))) return p;
    if (!flat && rn_on_ramp(p,low,high,lo,range) && rn_on_ramp(l,low,high,lo,range) &&
        rn_on_ramp(r,low,high,lo,range) && rn_on_ramp(t,low,high,lo,range) &&
        rn_on_ramp(b,low,high,lo,range)) return p;
    if (flat) {
        if (src[i+5*n]!=high || src[i-5*n]!=low ||
            src[i+6*u+2*v]!=high || src[i-6*u-2*v]!=low ||
            src[i+2*u+6*v]!=high || src[i-2*u-6*v]!=low) return p;
        if (!rim && (!rn_corner_ink(p,high,low) || !rn_corner_ink(l,high,low) ||
                     !rn_corner_ink(r,high,low) || !rn_corner_ink(t,high,low) ||
                     !rn_corner_ink(b,high,low))) return p;
    }
    // Check both shoulders to reject square ends. A one-pixel highlight
    // can obscure one of the two tangent samples.
    const int du=rn_luma(src[i+3*u-v]), dv=rn_luma(src[i+3*v-u]);
    if (rim) {
        if (rn_diff(du,lo)>tol && rn_diff(du,hi)>tol &&
            rn_diff(dv,lo)>tol && rn_diff(dv,hi)>tol) return p;
    } else {
        const int eu=rn_luma(src[i-3*u+v]), ev=rn_luma(src[i-3*v+u]);
        if ((rn_diff(du,lo)<tol && rn_diff(dv,lo)<tol) ||
            (rn_diff(eu,hi)<tol && rn_diff(ev,hi)<tol)) return p;
        if (rn_diff(hi,rn_luma(src[i+5*u+3*v]))>tol+3 || rn_diff(lo,rn_luma(src[i-5*u-3*v]))>tol+3 ||
            rn_diff(hi,rn_luma(src[i+3*u+5*v]))>tol+3 || rn_diff(lo,rn_luma(src[i-3*u-5*v]))>tol+3 ||
            rn_diff(hi,rn_luma(src[i+5*n]))>tol+4 || rn_diff(lo,rn_luma(src[i-5*n]))>tol+4) return p;
        if (partial && (range>=96 || colourSpan>128)) return p;
    }
    // Weight along the tangent for shallow arcs. Integer weights sum to
    // 32 per channel. Never accumulate an earlier pixel's filtered value.
    const int wx=dy>2*dx ? 8 : dx>2*dy ? 2 : 5;
    const int wy=dx>2*dy ? 8 : dy>2*dx ? 2 : 5;
    // A second intermediate shade on a uniform rim is evidence of
    // pre-existing coverage. Keep those thin lines close to the source.
    const int edge=mx>hi+tol ? mx : mn;
    const int covered=flat && rim && (partial ||
        (c!=edge && c!=hi && c!=lo) || (vl!=edge && vl!=hi && vl!=lo) ||
        (vr!=edge && vr!=hi && vr!=lo) || (vt!=edge && vt!=hi && vt!=lo) ||
        (vb!=edge && vb!=hi && vb!=lo));
    const int limit=rim ? (covered ? 3 : 26) : partial ? 16 : 40;
    unsigned out=p&0xff000000u;
    for (int s=0;s<24;s+=8) {
        const int value=(int)(p>>s&255);
        const int xx=(int)(l>>s&255)+(int)(r>>s&255);
        const int yy=(int)(t>>s&255)+(int)(b>>s&255);
        const int d=(wx*xx+wy*yy+(32-2*(wx+wy))*value+16)/32-value;
        out|=(unsigned)(value+rn_min2(limit,rn_max2(-limit,d)))<<s;
    }
    return out;
}
#undef RN_READ

#ifdef __METAL_VERSION__
kernel void rn_corner_aa(device const uint *src [[buffer(0)]],
                         device uint *dst [[buffer(1)]],
                         uint2 pos [[thread_position_in_grid]]) {
    const int i = (int)(pos.y)*1920+(int)(pos.x);
    const uint p = rn_corner(src,int(pos.x),int(pos.y),1920,1080);
    if (p != src[i]) dst[i] = p;
}

// A rotating output slot can contain a different frame. Write every
// pixel, including unchanged borders and transparency, from the same
// immutable input used by the original integer filter.
kernel void rn_corner_aa_full(device const uint *src [[buffer(0)]],
                              device uint *dst [[buffer(1)]],
                              uint2 pos [[thread_position_in_grid]]) {
    const int i = (int)(pos.y)*1920+(int)(pos.x);
    dst[i] = rn_corner(src,int(pos.x),int(pos.y),1920,1080);
}

// This is a newly leased output slot, not a source of filter samples.
// A full store avoids a read of an unrelated old frame. The unfiltered
// IOSurface below still receives only the words that changed on delta.
inline uint rn_display_word(device const uint *src, device uint *dst, int x, int y) {
    const int i=y*1920+x;
    const uint out=rn_corner(src,x,y,1920,1080);
    dst[i]=out;
    return out;
}

// A confirmed IOSurface baseline is independent of the rotating display
// slot. Only this lane accesses raw[i], host[i] and dst[i]. Always read
// neighbouring pixels from the immutable image, even across workgroups.
kernel void rn_corner_aa_delta(device const uint *src [[buffer(0)]],
                               device uint *dst [[buffer(1)]],
                               device uint *raw [[buffer(2)]],
                               device uint *host [[buffer(3)]],
                               uint2 pos [[thread_position_in_grid]]) {
    const int x=int(pos.x), y=int(pos.y), i=y*1920+x;
    const uint p=src[i];
    if (raw[i]!=p) {
        raw[i]=p;
        host[i]=p;
    }
    rn_display_word(src,dst,x,y);
}

// Compare the final filtered words, not the rotating unfiltered IOSurface.
// Each 16 x 8 group emits a single count. Zero is an invalid result so a
// missing group cannot certify equality. Never contend on PCIe atomics.
inline void rn_measure(uint out, device const uint *previous, device uint *counts,
                       uint2 pos, threadgroup atomic_uint *n) {
    const bool first=!(pos.x%16u || pos.y%8u);
    if (first) atomic_store_explicit(n,0u,memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (previous[pos.y*1920u+pos.x]!=out) atomic_fetch_add_explicit(n,1u,memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (first) counts[(pos.y/8u)*120u+pos.x/16u]=1u+atomic_load_explicit(n,memory_order_relaxed);
}

kernel void rn_corner_compare(device const uint *src [[buffer(0)]],
                              device uint *dst [[buffer(1)]],
                              device const uint *previous [[buffer(2)]],
                              device uint *counts [[buffer(3)]],
                              uint2 pos [[thread_position_in_grid]]) {
    threadgroup atomic_uint n;
    rn_measure(rn_display_word(src,dst,int(pos.x),int(pos.y)),previous,counts,pos,&n);
}

// A pending producer cannot certify a delta baseline. Export *every*
// unfiltered word while also seeding the private reference. A later
// delta still needs this exact writer to finish and publish normally.
kernel void rn_corner_compare_prime(device const uint *src [[buffer(0)]],
                                    device uint *dst [[buffer(1)]],
                                    device uint *raw [[buffer(2)]],
                                    device uint *host [[buffer(3)]],
                                    device const uint *previous [[buffer(4)]],
                                    device uint *counts [[buffer(5)]],
                                    uint2 pos [[thread_position_in_grid]]) {
    threadgroup atomic_uint n;
    const uint i=pos.y*1920u+pos.x;
    const uint p=src[i];
    raw[i]=p;
    host[i]=p;
    rn_measure(rn_display_word(src,dst,int(pos.x),int(pos.y)),previous,counts,pos,&n);
}

kernel void rn_corner_compare_delta(device const uint *src [[buffer(0)]],
                                    device uint *dst [[buffer(1)]],
                                    device uint *raw [[buffer(2)]],
                                    device uint *host [[buffer(3)]],
                                    device const uint *previous [[buffer(4)]],
                                    device uint *counts [[buffer(5)]],
                                    uint2 pos [[thread_position_in_grid]]) {
    threadgroup atomic_uint n;
    const uint i=pos.y*1920u+pos.x;
    const uint p=src[i];
    if (raw[i]!=p) { raw[i]=p; host[i]=p; }
    rn_measure(rn_display_word(src,dst,int(pos.x),int(pos.y)),previous,counts,pos,&n);
}
#endif
