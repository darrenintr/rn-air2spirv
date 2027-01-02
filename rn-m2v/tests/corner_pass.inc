// Called after the normal native readback checks. All DCN addresses are
// still fixture tickets. Exercise every slot with different source frames.
#include "corner_aa.h"
#include <time.h>
#include <string.h>
@protocol RNTestCornerHandle
- (rn_m2v_command *)handle;
@end
static int orderTime(const void *a,const void *b) {
    uint64_t x=*(const uint64_t *)a,y=*(const uint64_t *)b;
    return (x>y)-(x<y);
}
static void checkCorners(id<MTLCommandQueue> q, MTLRenderPassDescriptor *pass, uint32_t *pattern,
                         id<MTLRenderPipelineState> pso) {
    const size_t bytes=7680*1080;
    unsigned *expected=malloc(bytes);
    REQUIRE(expected);
    pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
    pass.renderTargetWidth=pass.renderTargetHeight=0;
    unsigned prior=ready;
    // Optional interval proof on the production runtime. No display
    // connection or test-only runtime entry point is required.
    const int trace=RN_TEST_CORNER_AA && getenv("RN_TEST_CORNER_PATH")!=NULL;
    char stats[768];
    uint64_t times[48];
    for(unsigned i=0;i<54;i++) { @autoreleasepool {
        if (i<6) {
            for(int y=0;y<1080;y++) for(int x=0;x<1920;x++)
                pattern[y*1920+x]=cornerFixture(x,y,i);
            unsigned count=cornerExpected(pattern,expected,1920,1080);
            REQUIRE(count>100 && !memcmp(pattern,expected,7680*96));
            printf("corner reference frame=%u changes=%u\n",i,count);
            REQUIRE(!IOSurfaceLock(surface,0,NULL));
            memcpy(IOSurfaceGetBaseAddress(surface),pattern,bytes);
            REQUIRE(!IOSurfaceUnlock(surface,0,NULL));
        }
        uint64_t start=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        id<MTLCommandBuffer> cb=[q commandBuffer];
        id<MTLRenderCommandEncoder> enc=[cb renderCommandEncoderWithDescriptor:pass];
        REQUIRE(enc);
        [enc endEncoding];
        finish(cb);
        uint64_t elapsed=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)-start;
        REQUIRE(ready==prior+i+1);
        if (trace) REQUIRE(!rn_m2v_command_desktop_stats(gpu,[(id<RNTestCornerHandle>)cb handle],
                                                       stats,sizeof(stats)));
        if (i>=6) times[i-6]=elapsed;
        if (i<6 || i==53) {
            REQUIRE(!IOSurfaceLock(surface,kIOSurfaceLockReadOnly,NULL));
            REQUIRE(!memcmp(IOSurfaceGetBaseAddress(surface),pattern,bytes));
            REQUIRE(!IOSurfaceUnlock(surface,kIOSurfaceLockReadOnly,NULL));
            verifySlot(RN_TEST_CORNER_AA ? expected : pattern);
        }
    }}
    qsort(times,48,sizeof(times[0]),orderTime);
    printf("corner-aa=%d LOAD+retire 1080p n=48 p50=%.3fms p95=%.3fms\n",
           RN_TEST_CORNER_AA, times[23]/1e6, times[45]/1e6);
    // Reuse every previously filtered slot with a completely different
    // constant frame. The shader has no edges to patch and must still
    // replace every pixel, even the border and nonopaque samples.
    for (unsigned i=0;i<RN_TARGET_MAX_SLOTS;i++) { @autoreleasepool {
        uint32_t flat=0xff304080u+i*0x030201u;
        for (unsigned j=0;j<1920*1080;j++) pattern[j]=flat;
        pattern[0]=0x00010203u+i;
        pattern[540*1920+960]=0x77123456u+i;
        pattern[1920*1080-1]=0x12345678u+i;
        REQUIRE(cornerExpected(pattern,expected,1920,1080)==0);
        REQUIRE(!IOSurfaceLock(surface,0,NULL));
        memcpy(IOSurfaceGetBaseAddress(surface),pattern,bytes);
        REQUIRE(!IOSurfaceUnlock(surface,0,NULL));
        id<MTLCommandBuffer> cb=[q commandBuffer];
        id<MTLRenderCommandEncoder> e=[cb renderCommandEncoderWithDescriptor:pass];
        REQUIRE(e);
        [e endEncoding];
        finish(cb);
        REQUIRE(ready==prior+55+i);
        verifySlot(pattern);
        REQUIRE(!IOSurfaceLock(surface,kIOSurfaceLockReadOnly,NULL));
        REQUIRE(!memcmp(IOSurfaceGetBaseAddress(surface),pattern,bytes));
        REQUIRE(!IOSurfaceUnlock(surface,kIOSurfaceLockReadOnly,NULL));
        if (trace) REQUIRE(!rn_m2v_command_desktop_stats(gpu,[(id<RNTestCornerHandle>)cb handle],
                                                       stats,sizeof(stats)));
    }}
    prior+=RN_TARGET_MAX_SLOTS;
    printf("corner-aa=%d full slot replacement, border and alpha passed\n",RN_TEST_CORNER_AA);
    if (trace) {
        struct timespec delay={12,100000000};
        REQUIRE(!nanosleep(&delay,NULL));
    }
    // A first CLEAR uses the direct attachment (no texture snapshot).
    // Draw a stepped disk, then compare the slot and unfiltered export.
    pass.colorAttachments[0].loadAction=MTLLoadActionClear;
    pass.colorAttachments[0].clearColor=MTLClearColorMake(0,0,0,1);
    id<MTLCommandBuffer> cb=[q commandBuffer];
    id<MTLRenderCommandEncoder> enc=[cb renderCommandEncoderWithDescriptor:pass];
    REQUIRE(enc);
    const float v[]={-1,-1,3,-1,-1,3}, uv[]={0,1,2,1,0,-1};
    const float white[]={1,1,1,1};
    const float mvp[]={1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1};
    [enc setRenderPipelineState:pso];
    [enc setViewport:(MTLViewport){0,0,1920,1080,0,1}];
    [enc setVertexBytes:v length:sizeof(v) atIndex:0];
    [enc setVertexBytes:uv length:sizeof(uv) atIndex:1];
    [enc setVertexBytes:mvp length:sizeof(mvp) atIndex:2];
    [enc setFragmentBytes:white length:sizeof(white) atIndex:0];
    for (int i=0;i<1920*1080;i++) pattern[i]=0xff000000u;
    for (int y=-16;y<=16;y++) {
        unsigned half=(unsigned)sqrt(256-y*y);
        MTLScissorRect rect={960-half,(unsigned)(540+y),2*half+1,1};
        [enc setScissorRect:rect];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        memset(pattern+rect.y*1920+rect.x,255,rect.width*4);
    }
    [enc endEncoding];
    finish(cb);
    REQUIRE(ready==prior+55);
    REQUIRE(!IOSurfaceLock(surface,kIOSurfaceLockReadOnly,NULL));
    REQUIRE(!memcmp(IOSurfaceGetBaseAddress(surface),pattern,bytes));
    REQUIRE(!IOSurfaceUnlock(surface,kIOSurfaceLockReadOnly,NULL));
    unsigned changed=cornerExpected(pattern,expected,1920,1080);
    REQUIRE(changed>0);
    verifySlot(RN_TEST_CORNER_AA ? expected : pattern);
    printf("corner-aa=%d CLEAR direct matched, reference changes=%u\n",RN_TEST_CORNER_AA,changed);
    if (trace) {
        REQUIRE(rn_m2v_command_desktop_stats(gpu,[(id<RNTestCornerHandle>)cb handle],stats,sizeof(stats)));
        printf("corner path evidence %s\n",stats);
        char counts[96];
        snprintf(counts,sizeof(counts)," corner_aa_cmds=%u aa_linear=%u",
                 55u+RN_TARGET_MAX_SLOTS,54u+RN_TARGET_MAX_SLOTS);
        REQUIRE(strstr(stats,counts));
        // Six distinct sources and six replacement slots require full
        // synchronization. Only the stable LOAD run can use the reference.
        REQUIRE(strstr(stats," aa_delta=47 aa_prime=1"));
    }
    free(expected);
}
