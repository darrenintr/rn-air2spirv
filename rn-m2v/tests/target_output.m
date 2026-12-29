// Real compositor encoders, commit, retirement and IOSurface. The C functions
// below replace the GPU and display endpoints. Never opens a device or a service.
#import "objects.h"
#import "target_output.h"
#import "rn_target_transport.h"
#include <time.h>
#import <unistd.h>

#define CHECK(e) do { if (!(e)) { fprintf(stderr, "target:%d %s\n", __LINE__, #e); abort(); } } while (0)
enum { bytes = 7680 * 1080 };
static unsigned char staging[bytes];
static char spare[16];
static rn_m2v_texture *original = (void *)&spare[0], *chosen;
static BOOL refuseExport;
static unsigned exports, restored, nativeRequests;
static unsigned snapshots, joined;
static BOOL rejectSnapshot, joinSnapshot;
static const rn_m2v_buffer *declared;
static unsigned declarations;
static unsigned allocated, acquired, published, aborted, readbacks, localRequests;
static uint32_t outputSeed;
static BOOL busy, failPublish, allowLocal, failCopy;
static dispatch_semaphore_t fence;
static int failAt;
static uint32_t expectedColors = 1;
static MTLRenderPassDescriptor *editAfterCapture;
static BOOL rejectBegin;

struct rn_target_link *rn_target_open(void) { return (void *)&spare[1]; }
void rn_target_close(struct rn_target_link *link) {}
int rn_target_begin(struct rn_target_link *link, uint32_t id, const uint64_t *addresses,
                    struct rn_target_ticket *ticket) {
    CHECK(link && id && addresses[0] && addresses[0]!=addresses[2]);
    if (busy) return 0;
    *ticket=(struct rn_target_ticket){++acquired, 1, 9};
    return 1;
}
unsigned rn_target_native_count(const struct rn_target_link *link) { return 3; }
int rn_target_begin_wide(struct rn_target_link *link, uint32_t id, const uint64_t *addresses,
                         struct rn_target_ticket *ticket) { abort(); }
int rn_target_begin_native(struct rn_target_link *link, uint32_t id, const uint64_t *addresses,
                           struct rn_target_ticket *ticket) {
    nativeRequests++;
    return rn_target_begin(link,id,addresses,ticket);
}
// Simulate both a joined final blit and the generic copy fallback.
int rn_m2v_command_plan_snapshot(rn_m2v_command *cmd, const rn_m2v_buffer *b, const rn_m2v_texture *s) {
    CHECK(b==(void *)&spare[3] && s==original);
    if (!joinSnapshot) return 1;
    joined++;
    return 0;
}
int rn_m2v_use_resource(rn_m2v_command *cmd, const rn_m2v_buffer *b,
        const rn_m2v_texture *tex, const rn_m2v_icb *icb, uint32_t usage, char *err, size_t n) {
    CHECK(b && !tex && !icb && usage==(MTLResourceUsageRead | MTLResourceUsageWrite));
    declared = b;
    declarations++;
    return 0;
}
int rn_m2v_command_export_target(rn_m2v_command *cmd, const rn_m2v_buffer *b, const rn_m2v_texture *s) {
    CHECK(b==(void *)&spare[3] && s==original);
    if (refuseExport) return 1;
    exports++;
    return 0;
}
int rn_m2v_blit_copy_texture(rn_m2v_command *cmd, rn_m2v_texture *src, rn_m2v_texture *dst, char *e, size_t n) {
    CHECK(src==(void *)&spare[6] && dst==original);
    restored++;
    return 0;
}
int rn_target_finish(struct rn_target_link *link, struct rn_target_ticket t, uint32_t seed, int ready) {
    CHECK(link && t.token && t.slot==1 && t.epoch==9);
    if (!ready) {
        CHECK(failCopy ? seed!=0 : seed==0);
        aborted++;
        return 1;
    }
    CHECK(seed);
    if (failPublish) return 0;
    outputSeed=seed;
    published++;
    return 1;
}
int rn_m2v_target_new(rn_m2v_device *dev, uint32_t w, uint32_t h, uint64_t pitch,
                      rn_m2v_buffer **buffer, rn_m2v_texture **texture, char *err, size_t n) {
    CHECK(dev && w==1920 && h==1080 && pitch==7680);
    unsigned i=allocated++ % 3;
    *buffer=(void *)&spare[2+i];
    *texture=(void *)&spare[5+i];
    return 0;
}
uint64_t rn_m2v_buffer_gpu_address(const rn_m2v_buffer *b) { return (uintptr_t)b; }
int rn_m2v_buffer_new(rn_m2v_device *d, uint64_t len, rn_m2v_buffer **b, char *err, size_t n) {
    CHECK(len==bytes);
    *b=(void *)&spare[8];
    return 0;
}
void *rn_m2v_buffer_contents(rn_m2v_buffer *b) { CHECK(b==(void *)&spare[8]); return staging; }
void rn_m2v_buffer_release(rn_m2v_buffer *b) {}
void rn_m2v_texture_release(rn_m2v_texture *t) {}
int rn_m2v_queue_new(rn_m2v_device *d, rn_m2v_queue **q, char *e, size_t n) { *q=(void *)&spare[9]; return 0; }
void rn_m2v_queue_release(rn_m2v_queue *q) {}
int rn_m2v_command_new(rn_m2v_queue *q, rn_m2v_command **c, char *e, size_t n) {
    CHECK(q==(void *)&spare[9]); *c=(void *)&spare[10]; return 0;
}
void rn_m2v_command_release(rn_m2v_command *c) {}
int rn_m2v_blit_begin(rn_m2v_command *c, char *e, size_t n) { return 0; }
int rn_m2v_blit_copy_texture_to_buffer(rn_m2v_command *c, rn_m2v_texture *src,
        uint32_t slice, uint32_t level, uint32_t x, uint32_t y, uint32_t z,
        uint32_t w, uint32_t h, uint32_t depth, rn_m2v_buffer *dst,
        uint64_t off, uint64_t row, uint64_t image, uint32_t opts, char *err, size_t len) {
    CHECK(src==original && dst==(void *)&spare[3]);
    CHECK(!slice && !level && !x && !y && !z && !off && !opts);
    CHECK(w==1920 && h==1080 && depth==1 && row==7680 && image==bytes);
    snapshots++;
    return rejectSnapshot;
}
int rn_m2v_blit_copy_buffer_to_buffer(rn_m2v_command *c, rn_m2v_buffer *src, uint64_t x,
                                      rn_m2v_buffer *dst, uint64_t y, uint64_t count, char *e, size_t n) {
    CHECK(src==(void *)&spare[3] && dst==(void *)&spare[8] && !x && !y && count==bytes);
    for (unsigned i=0; i<bytes; i++) staging[i]=(i*31+3) & 255;
    readbacks++;
    return failCopy;
}
void rn_m2v_blit_end(rn_m2v_command *c) {}
int rn_m2v_command_commit(rn_m2v_command *c, char *err, size_t n) { CHECK(c==(void *)&spare[10]); return 0; }
int rn_m2v_render_begin_samples(rn_m2v_command *cmd, const rn_m2v_render_color_pass *colors, uint32_t n,
        const rn_m2v_render_depth_pass *depth, const rn_m2v_render_stencil_pass *stencil,
        const rn_m2v_render_pass_info *info, const float (*xy)[2], uint32_t count, char *err, size_t len) {
    CHECK(n==expectedColors && colors && colors[0].texture);
    if (n > 1) {
        for (unsigned i=1; i+1<n; ++i) CHECK(!colors[i].texture && !colors[i].resolve_texture);
        CHECK(colors[n-1].texture == original);
    }
    chosen=colors[0].texture;
    if (rejectBegin) {
        snprintf(err,len,"test pass refused");
        return 1;
    }
    if (editAfterCapture) {
        const rn_m2v_render_color_pass *c = &colors[0];
        CHECK(c->level == 1 && c->slice == 2 && c->depth_plane == 3);
        CHECK(c->resolve_texture == (void *)&spare[13]);
        CHECK(c->resolve_level == 4 && c->resolve_slice == 5 && c->resolve_depth_plane == 6);
        CHECK(c->store_action == MTLStoreActionMultisampleResolve);
        CHECK(depth && depth->texture == original && depth->level == 7 && depth->slice == 8);
        CHECK(depth->resolve_texture == c->resolve_texture && depth->resolve_level == 9 &&
              depth->resolve_slice == 10 && depth->resolve_depth_plane == 11);
        CHECK(stencil && stencil->texture == original && stencil->level == 12 && stencil->slice == 13);
        CHECK(stencil->resolve_texture == c->resolve_texture && stencil->resolve_level == 14 &&
              stencil->resolve_slice == 15 && stencil->resolve_depth_plane == 16);
        // Re-enter synchronously to detect any reads after the ABI boundary.
        editAfterCapture.colorAttachments[0].resolveTexture = nil;
        editAfterCapture.colorAttachments[0].storeAction = MTLStoreActionStore;
        editAfterCapture = nil;
    }
    return 0;
}
void rn_m2v_render_end(rn_m2v_command *c) {}
int rn_m2v_command_keep_local(rn_m2v_command *c, const rn_m2v_texture *t) {
    CHECK(t==original); localRequests++; return !allowLocal;
}
int rn_m2v_render_set_fragment_texture(rn_m2v_command *c, rn_m2v_texture *t, uint32_t i, char *e, size_t n) {
    return 0;
}
@interface MockDevice : NSObject @end
@implementation MockDevice
- (rn_m2v_device *)rnHandle { return (void *)&spare[11]; }
@end
@interface RedNaviM2VCommandBuffer (SubmitSPI)
- (BOOL)commitAndWaitUntilSubmitted;
@end
@interface TestCommand : RedNaviM2VCommandBuffer @end
@implementation TestCommand
- (BOOL)rnSubmit {
    if (failAt==1) [self recordFailure:@"submission refused"];
    return failAt!=1;
}
- (BOOL)rnAwaitSchedule { return YES; }
- (void)rnAwaitRetirement {
    if (fence) CHECK(!dispatch_semaphore_wait(fence,dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC)));
    if (failAt==2) [self recordFailure:@"retirement failed"];
}
@end

static TestCommand *encode(RedNaviM2VQueue *queue, MTLRenderPassDescriptor *pass,
                           RNM2VOutputContract contract, BOOL direct, BOOL alias) {
    TestCommand *cb=[TestCommand new];
    cb.queue=queue;
    chosen=NULL;
    id<MTLRenderCommandEncoder> enc=[(id<RNM2VFinalOutput>)cb rnFinalEncoder:pass contract:contract];
    CHECK(enc && chosen==(direct ? (void *)&spare[6] : original));
    if (alias) [enc setFragmentTexture:pass.colorAttachments[0].texture atIndex:0];
    [enc endEncoding];
    return cb;
}

static TestCommand *standard(RedNaviM2VQueue *queue, MTLRenderPassDescriptor *pass, BOOL direct, BOOL alias) {
    TestCommand *cb=[TestCommand new];
    cb.queue=queue;
    chosen=NULL;
    id<MTLRenderCommandEncoder> enc=[(id<MTLCommandBuffer>)cb renderCommandEncoderWithDescriptor:pass];
    CHECK(enc && chosen==(direct ? (void *)&spare[6] : original));
    if (alias) [enc setFragmentTexture:pass.colorAttachments[0].texture atIndex:0];
    [enc endEncoding];
    return cb;
}

@interface TrackingSet : RNM2VResidencySet
@property(nonatomic) NSUInteger declarations;
@end
@implementation TrackingSet
- (NSArray *)rnCommitted {
    ++_declarations;
    return [super rnCommitted];
}
@end

// Queue membership can change between encoders on the same command. Even
// when membership is unchanged, every encoder needs each set's latest commit.
static void checkResidency(RedNaviM2VQueue *queue, MTLRenderPassDescriptor *pass) {
    TrackingSet *a = [TrackingSet new], *b = [TrackingSet new];
    a.device = b.device = queue.device;
    RedNaviM2VBuffer *old = [RedNaviM2VBuffer new], *next = [RedNaviM2VBuffer new];
    old.device = next.device = queue.device;
    old.handle = (void *)&spare[11];
    next.handle = (void *)&spare[12];
    [a addAllocation:(id)old];
    [a commit];
    id<MTLCommandQueue> q = (id)queue;
    TestCommand *cmd = [TestCommand new];
    cmd.queue = queue;
    for (unsigned i = 0; i < 7; ++i) {
        switch (i) {
        case 1: [q addResidencySet:a]; [q addResidencySet:a]; break;
        case 2: [a removeAllAllocations]; [a addAllocation:(id)next]; [a commit]; break;
        case 3: [q addResidencySet:b]; break;
        case 4: [q removeResidencySet:a]; break;
        case 5: [q removeResidencySet:b]; break;
        case 6: [q addResidencySet:b]; break;
        }
        declared = NULL;
        id<MTLRenderCommandEncoder> enc = [(id<MTLCommandBuffer>)cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(enc && chosen == original);
        CHECK(declared == (i == 1 ? old.handle : i == 2 || i == 3 ? next.handle : NULL));
        [enc endEncoding];
    }
    CHECK(a.declarations == 3 && b.declarations == 3 && declarations == 3);
    [q removeResidencySet:b];
    CHECK(!cmd.error);
}

// Slot 7 extends the color array across a hole. No source at slot 3
// means no resolve in the ABI and no corresponding host publication.
static void checkSparseResolve(RedNaviM2VQueue *queue, MTLRenderPassDescriptor *base) {
    IOSurfaceRef untouched = IOSurfaceCreate((__bridge CFDictionaryRef)@{
        (id)kIOSurfaceWidth:@8, (id)kIOSurfaceHeight:@8,
        (id)kIOSurfaceBytesPerRow:@64, (id)kIOSurfaceBytesPerElement:@4,
        (id)kIOSurfacePixelFormat:@(0x42475241)});
    CHECK(untouched);
    RedNaviM2VTexture *resolve = [RedNaviM2VTexture new];
    resolve.device = queue.device;
    resolve.iosurface = untouched;
    resolve.handle = (void *)&spare[13];
    MTLRenderPassDescriptor *pass = [base copy];
    pass.colorAttachments[3].resolveTexture = (id)resolve;
    pass.colorAttachments[3].storeAction = MTLStoreActionMultisampleResolve;
    pass.colorAttachments[7].texture = pass.colorAttachments[0].texture;
    pass.colorAttachments[7].storeAction = MTLStoreActionStore;
    uint32_t seed = IOSurfaceGetSeed(untouched);
    expectedColors = 8;
    CHECK([standard(queue,pass,NO,NO) commitAndWaitUntilSubmitted]);
    expectedColors = 1;
    CHECK(IOSurfaceGetSeed(untouched) == seed);
    CFRelease(untouched);
}

// The stub consumes subresource indices without submitting them to a GPU.
// Only the captured resolve is stored, even if the caller reuses the descriptor.
static void checkAttachmentCapture(RedNaviM2VQueue *queue, MTLRenderPassDescriptor *base) {
    IOSurfaceRef out = IOSurfaceCreate((__bridge CFDictionaryRef)@{
        (id)kIOSurfaceWidth:@8, (id)kIOSurfaceHeight:@8,
        (id)kIOSurfaceBytesPerRow:@64, (id)kIOSurfaceBytesPerElement:@4,
        (id)kIOSurfacePixelFormat:@(0x42475241)});
    CHECK(out);
    RedNaviM2VTexture *resolve = [RedNaviM2VTexture new];
    resolve.device = queue.device;
    resolve.handle = (void *)&spare[13];
    resolve.iosurface = out;
    MTLRenderPassDescriptor *pass = [base copy];
    MTLRenderPassColorAttachmentDescriptor *c = pass.colorAttachments[0];
    c.level = 1; c.slice = 2; c.depthPlane = 3;
    c.resolveTexture = (id)resolve;
    c.resolveLevel = 4; c.resolveSlice = 5; c.resolveDepthPlane = 6;
    c.storeAction = MTLStoreActionMultisampleResolve;
    MTLRenderPassDepthAttachmentDescriptor *d = pass.depthAttachment;
    d.texture = c.texture; d.level = 7; d.slice = 8;
    d.resolveTexture = (id)resolve;
    d.resolveLevel = 9; d.resolveSlice = 10; d.resolveDepthPlane = 11;
    MTLRenderPassStencilAttachmentDescriptor *t = pass.stencilAttachment;
    t.texture = c.texture; t.level = 12; t.slice = 13;
    t.resolveTexture = (id)resolve;
    t.resolveLevel = 14; t.resolveSlice = 15; t.resolveDepthPlane = 16;
    IOSurfaceRef src = c.texture.iosurface;
    uint32_t before = IOSurfaceGetSeed(src), result = IOSurfaceGetSeed(out);
    TestCommand *bad = [TestCommand new];
    bad.queue = queue;
    rejectBegin = YES;
    CHECK(![(id<MTLCommandBuffer>)bad renderCommandEncoderWithDescriptor:pass]);
    rejectBegin = NO;
    CHECK(bad.error && ![bad rnCanEncode]);
    CHECK(![(id<MTLCommandBuffer>)bad renderCommandEncoderWithDescriptor:pass]);
    CHECK(![bad commitAndWaitUntilSubmitted]);
    CHECK(IOSurfaceGetSeed(src) == before && IOSurfaceGetSeed(out) == result);
    editAfterCapture = pass;
    TestCommand *good = standard(queue,pass,NO,NO);
    CHECK(!editAfterCapture && [good commitAndWaitUntilSubmitted]);
    CHECK(![good rnCanEncode] && ![(id<MTLCommandBuffer>)good renderCommandEncoderWithDescriptor:base]);
    CHECK(IOSurfaceGetSeed(src) == before && IOSurfaceGetSeed(out) != result);
    CFRelease(out);
}

// A rejected first clear must never turn into a late snapshot. The same
// restrictions apply to LOAD even though only the late path can handle it.
static void checkExclusions(RedNaviM2VQueue *queue, MTLRenderPassDescriptor *base) {
    const unsigned requests = nativeRequests, copies = snapshots;
    for (unsigned load = 0; load < 2; ++load) {
        for (unsigned i = 0; i < 12; ++i) {
            MTLRenderPassDescriptor *pass = [base copy];
            MTLRenderPassColorAttachmentDescriptor *color = pass.colorAttachments[0];
            color.loadAction = load ? MTLLoadActionLoad : MTLLoadActionClear;
            switch (i) {
            case 0: pass.renderTargetWidth = 1919; break;
            case 1: pass.renderTargetHeight = 1079; break;
            case 2: pass.renderTargetArrayLength = 2; break;
            case 3: pass.colorAttachments[7].texture = color.texture; expectedColors = 8; break;
            case 4: pass.colorAttachments[7].resolveTexture = color.texture; break;
            case 5: color.resolveTexture = color.texture; break;
            case 6: color.storeActionOptions = MTLStoreActionOptionCustomSamplePositions; break;
            case 7: color.level = 1; break;
            case 8: pass.depthAttachment.texture = color.texture; break;
            case 9: pass.stencilAttachment.texture = color.texture; break;
            case 10: {
                MTLSamplePosition samples[] = {{0.25f,0.25f}, {0.75f,0.25f},
                                               {0.25f,0.75f}, {0.75f,0.75f}};
                [pass setSamplePositions:samples count:4];
                break;
            }
            case 11: {
                // The object itself rules out a target even with a null handle.
                RedNaviM2VBuffer *buffer = [RedNaviM2VBuffer new];
                buffer.device = queue.device;
                pass.visibilityResultBuffer = (id)buffer;
                break;
            }
            }
            CHECK([standard(queue,pass,NO,NO) commitAndWaitUntilSubmitted]);
            CHECK(nativeRequests == requests && snapshots == copies);
            expectedColors = 1;
        }
    }
}

// This times the real Metal descriptor and encoder, stopping at the ABI
// stubs above. Include command allocation, but no commit, queue or GPU.
static void measurePasses(RedNaviM2VQueue *queue, MTLRenderPassDescriptor *pass,
                          const char *label, unsigned passes) {
    const unsigned iterations = 32768 / passes;
    uint64_t start = 0;
    for (unsigned i = 0; i < iterations + 64; ++i) {
        if (i == 64) start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        @autoreleasepool {
            TestCommand *cb = [TestCommand new];
            cb.queue = queue;
            for (unsigned j = 0; j < passes; ++j) {
                chosen = NULL;
                id<MTLRenderCommandEncoder> enc =
                    [(id<MTLCommandBuffer>)cb renderCommandEncoderWithDescriptor:pass];
                CHECK(enc && chosen == original);
                [enc endEncoding];
            }
            CHECK(!cb.error);
        }
    }
    const uint64_t elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start;
    printf("pass=%s passes_per_command=%u samples=%u ns_per_pass=%.2f\n",
           label, passes, passes * iterations, (double)elapsed / (passes * iterations));
}

int main(int argc, char **argv) {
    @autoreleasepool {
        alarm(15);
        IOSurfaceRef s=IOSurfaceCreate((__bridge CFDictionaryRef)@{
            (id)kIOSurfaceWidth:@1920,(id)kIOSurfaceHeight:@1080,(id)kIOSurfaceBytesPerRow:@7680,
            (id)kIOSurfaceBytesPerElement:@4,(id)kIOSurfacePixelFormat:@(0x42475241)});
        CHECK(s && !IOSurfaceLock(s,0,NULL));
        memset(IOSurfaceGetBaseAddress(s),0x55,bytes);
        CHECK(!IOSurfaceUnlock(s,0,NULL));
        RedNaviM2VQueue *queue=[RedNaviM2VQueue new];
        queue.device=[MockDevice new];
        RedNaviM2VTexture *tex=[RedNaviM2VTexture new];
        tex.width=1920; tex.height=1080; tex.iosurface=s; tex.device=queue.device;
        tex.usage=MTLTextureUsageRenderTarget; tex.handle=original; tex.pixelFormat=MTLPixelFormatBGRA8Unorm;
        MTLRenderPassDescriptor *pass=[MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture=(id)tex;
        pass.colorAttachments[0].loadAction=MTLLoadActionClear;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
        if (argc == 2 && !strcmp(argv[1], "--bench")) {
            pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
            measurePasses(queue, pass, "no-pool", 16);
            RNM2VResidencySet *set = [RNM2VResidencySet new];
            set.device = queue.device;
            [(id<MTLCommandQueue>)queue addResidencySet:set];
            measurePasses(queue, pass, "residency", 16);
            [(id<MTLCommandQueue>)queue removeResidencySet:set];
            RNM2VEnableTargets(queue.device);
            measurePasses(queue, pass, "load", 1);
            measurePasses(queue, pass, "load", 16);
            tex.width = 1919;
            measurePasses(queue, pass, "wrong-size", 16);
            tex.width = 1920;
            busy = YES;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            measurePasses(queue, pass, "clear-busy", 1);
            CHECK(nativeRequests == 32768 + 64 && !acquired && !published && !snapshots);
            CFRelease(s);
            return 0;
        }
        CHECK(argc == 1);
        checkResidency(queue, pass);
        checkSparseResolve(queue, pass);
        checkAttachmentCapture(queue, pass);
        RNM2VOutputContract full={YES,YES,YES}, none={NO,NO,NO};
        CHECK([encode(queue,pass,full,NO,NO) commitAndWaitUntilSubmitted]); // ordinary client
        RNM2VEnableTargets(queue.device);
        for (int i=0;i<7;i++) {
            RNM2VOutputContract invalid={!!(i&1),!!(i&2),!!(i&4)};
            CHECK([encode(queue,pass,invalid,NO,NO) commitAndWaitUntilSubmitted]);
        }
        pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
        CHECK([encode(queue,pass,full,NO,NO) commitAndWaitUntilSubmitted]);
        pass.colorAttachments[0].loadAction=MTLLoadActionClear;
        CHECK(!allocated);
        busy=YES;
        CHECK([encode(queue,pass,full,NO,NO) commitAndWaitUntilSubmitted]);
        busy=NO;
        CHECK(allocated==3 && !acquired);
        uint32_t before=IOSurfaceGetSeed(s);
        CHECK([encode(queue,pass,full,YES,NO) commitAndWaitUntilSubmitted]);
        CHECK(published==1 && outputSeed==IOSurfaceGetSeed(s) && before!=outputSeed && !readbacks);
        CHECK(*(unsigned char *)IOSurfaceGetBaseAddress(s)==0x55);
        before=outputSeed;
        CHECK(![encode(queue,pass,full,YES,YES) commitAndWaitUntilSubmitted]);
        failAt=1;
        CHECK(![encode(queue,pass,full,YES,NO) commitAndWaitUntilSubmitted]);
        CHECK(aborted==2 && published==1 && before==IOSurfaceGetSeed(s));
        failAt=0;
        failPublish=YES;
        CHECK([encode(queue,pass,full,YES,NO) commitAndWaitUntilSubmitted]);
        CHECK(aborted==3 && published==1 && readbacks==1);
        CHECK(!IOSurfaceLock(s,kIOSurfaceLockReadOnly,NULL));
        CHECK(!memcmp(staging,IOSurfaceGetBaseAddress(s),bytes));
        CHECK(!IOSurfaceUnlock(s,kIOSurfaceLockReadOnly,NULL));
        CHECK([encode(queue,pass,full,NO,NO) commitAndWaitUntilSubmitted]); // quarantine
        RNM2VEnableTargets(queue.device);
        failCopy=YES;
        CHECK(![encode(queue,pass,full,YES,NO) commitAndWaitUntilSubmitted]);
        CHECK(readbacks==2 && published==1);
        failCopy=failPublish=NO;
        RNM2VEnableTargets(queue.device);
        failAt=2;
        before=IOSurfaceGetSeed(s);
        CHECK(![encode(queue,pass,full,YES,NO) commitAndWaitUntilSubmitted]);
        CHECK(IOSurfaceGetSeed(s)==before && published==1 && aborted==4);
        failAt=0;
        CHECK([encode(queue,pass,full,NO,NO) commitAndWaitUntilSubmitted]);
        before=IOSurfaceGetSeed(s);
        for (unsigned i=0;i<2;i++) {
            allowLocal=YES; failAt=i ? 2 : 0;
            fence=dispatch_semaphore_create(0);
            TestCommand *cb=encode(queue,pass,none,NO,NO);
            [(id<RNM2VQueueHandoff>)cb rnKeepOutputOnQueue:(id)tex];
            CHECK([cb commitAndWaitUntilSubmitted] && !cb.error && IOSurfaceGetSeed(s)==before);
            dispatch_semaphore_signal(fence);
            [(id<MTLCommandBuffer>)cb waitUntilCompleted];
            CHECK(!!cb.error==!!i && IOSurfaceGetSeed(s)==before);
            fence=nil;
        }
        failAt=0; allowLocal=NO;
        TestCommand *normal=encode(queue,pass,none,NO,NO);
        [(id<RNM2VQueueHandoff>)normal rnKeepOutputOnQueue:(id)tex];
        CHECK([normal commitAndWaitUntilSubmitted] && IOSurfaceGetSeed(s)!=before && localRequests==3);
        CHECK(!nativeRequests);
        RNM2VEnableTargets(queue.device);
        checkExclusions(queue,pass);
        pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
        busy=YES;
        CHECK([standard(queue,pass,NO,NO) commitAndWaitUntilSubmitted]);
        CHECK(nativeRequests==1 && !snapshots);
        nativeRequests=0;
        pass.colorAttachments[0].loadAction=MTLLoadActionDontCare;
        busy=YES;
        CHECK([standard(queue,pass,NO,NO) commitAndWaitUntilSubmitted]);
        busy=NO;
        before=IOSurfaceGetSeed(s);
        CHECK([standard(queue,pass,YES,NO) commitAndWaitUntilSubmitted]);
        CHECK(nativeRequests==2 && exports==1 && published==2 && outputSeed!=before &&
              outputSeed==IOSurfaceGetSeed(s));
        pass.colorAttachments[0].loadAction=MTLLoadActionClear;
        TestCommand *continued=standard(queue,pass,YES,NO);
        id<MTLRenderCommandEncoder> later=[(id<MTLCommandBuffer>)continued renderCommandEncoderWithDescriptor:pass];
        CHECK(later && chosen==original && restored==1 && aborted==4);
        [later endEncoding];
        CHECK([continued commitAndWaitUntilSubmitted] && aborted==5 && published==2);
        CHECK([standard(queue,pass,YES,YES) commitAndWaitUntilSubmitted]);
        CHECK(restored==2 && exports==1 && published==2 && aborted==6);
        refuseExport=YES;
        CHECK([standard(queue,pass,YES,NO) commitAndWaitUntilSubmitted]);
        CHECK(restored==3 && aborted==7 && published==2);
        refuseExport=NO;
        failPublish=YES;
        before=IOSurfaceGetSeed(s);
        CHECK([standard(queue,pass,YES,NO) commitAndWaitUntilSubmitted]);
        CHECK(IOSurfaceGetSeed(s)!=before && published==2 && exports==2 && readbacks==2 && aborted==8);
        failPublish=NO;
        failAt=2;
        before=IOSurfaceGetSeed(s);
        CHECK(![standard(queue,pass,YES,NO) commitAndWaitUntilSubmitted]);
        CHECK(IOSurfaceGetSeed(s)==before && published==2 && aborted==8);
        failAt=0;
        CHECK([standard(queue,pass,NO,NO) commitAndWaitUntilSubmitted]);
        puts("rn-m2v native: standard encoder, host export, late encoders, alias, refusal and GPU failure passed");
        RNM2VEnableTargets(queue.device);
        pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
        unsigned pubs=published, cancels=aborted, requests=nativeRequests;
        TestCommand *load=standard(queue,pass,NO,NO);
        CHECK(nativeRequests==requests && !snapshots);
        before=IOSurfaceGetSeed(s);
        CHECK([load commitAndWaitUntilSubmitted]);
        CHECK(nativeRequests==requests+1 && snapshots==1 && published==pubs+1);
        CHECK(outputSeed!=before && outputSeed==IOSurfaceGetSeed(s));
        CHECK([standard(queue,pass,NO,YES) commitAndWaitUntilSubmitted]);
        CHECK(snapshots==1 && nativeRequests==requests+1);
        rejectSnapshot=YES;
        before=IOSurfaceGetSeed(s);
        CHECK([standard(queue,pass,NO,NO) commitAndWaitUntilSubmitted]);
        CHECK(aborted==cancels+1 && snapshots==2 && published==pubs+1 && before!=IOSurfaceGetSeed(s));
        rejectSnapshot=NO;
        TestCommand *multi=standard(queue,pass,NO,NO);
        id<MTLRenderCommandEncoder> final=[(id<MTLCommandBuffer>)multi renderCommandEncoderWithDescriptor:pass];
        CHECK(final && chosen==original);
        [final endEncoding];
        CHECK([multi commitAndWaitUntilSubmitted] && snapshots==3 && published==pubs+2);
        tex.width=1919;
        CHECK([standard(queue,pass,NO,NO) commitAndWaitUntilSubmitted] && snapshots==3);
        tex.width=1920;
        pass.colorAttachments[0].storeAction=MTLStoreActionDontCare;
        CHECK([standard(queue,pass,NO,NO) commitAndWaitUntilSubmitted] && snapshots==3);
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
        failAt=2;
        before=IOSurfaceGetSeed(s);
        CHECK(![standard(queue,pass,NO,NO) commitAndWaitUntilSubmitted]);
        CHECK(snapshots==4 && published==pubs+2 && before==IOSurfaceGetSeed(s));
        failAt=0;
        CHECK([standard(queue,pass,NO,NO) commitAndWaitUntilSubmitted] && snapshots==4);
        RNM2VEnableTargets(queue.device);
        joinSnapshot=YES;
        before=IOSurfaceGetSeed(s);
        CHECK([standard(queue,pass,NO,NO) commitAndWaitUntilSubmitted]);
        CHECK(joined==1 && snapshots==4 && published==pubs+3 && readbacks==2);
        CHECK(outputSeed!=before && outputSeed==IOSurfaceGetSeed(s));
        failAt=2;
        before=IOSurfaceGetSeed(s);
        CHECK(![standard(queue,pass,NO,NO) commitAndWaitUntilSubmitted]);
        CHECK(joined==2 && snapshots==4 && published==pubs+3 && before==IOSurfaceGetSeed(s));
        failAt=0;
        puts("Native LOAD: deferred copy, final pass, alias, busy, geometry, discard, failure and quarantine passed");
        CFRelease(s);
        puts("rn-m2v P0: real IOSurface, pass routing, busy/alias, retirement, full repair, quarantine and queue handoff passed");
    }
}
