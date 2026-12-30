// Real IOSurface + production command/queue code. Replace only the GPU fence
// operations; this test never loads a Vulkan driver or acquires a display slot.
#import "objects.h"
#include <math.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "display:%d: %s\n", __LINE__, #x); abort(); } } while (0)

@interface RedNaviM2VCommandBuffer (SPI)
- (BOOL)commitAndWaitUntilSubmitted;
- (void)commitAndWaitUntilScheduled;
- (void)commitAndWaitUntilCompleted;
@end

@interface TestCommand : RedNaviM2VCommandBuffer
@property(nonatomic) int failAt;
@property(nonatomic) int submits;
@property(nonatomic) int waits;
@property(nonatomic, strong) dispatch_semaphore_t fence;
@end
@implementation TestCommand
- (BOOL)rnSubmit {
    self.submits++;
    if (self.failAt == 1) [self recordFailure:@"submit refused"];
    return self.failAt != 1;
}
- (BOOL)rnAwaitSchedule {
    if (self.failAt == 2) [self recordFailure:@"schedule failed"];
    return self.failAt != 2;
}
- (void)rnAwaitRetirement {
    self.waits++;
    if (self.fence) CHECK(!dispatch_semaphore_wait(self.fence, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC)));
    if (self.failAt == 3) [self recordFailure:@"GPU lost"];
}
@end

@interface TestDrawable : NSObject
@property(nonatomic) int mode;
@property(nonatomic) double time;
@property(nonatomic,copy) void (^onPresent)(void);
@end
@implementation TestDrawable
- (void)present { CHECK(!self.mode); self.mode = 1; if (self.onPresent) self.onPresent(); }
- (void)presentAtTime:(double)t { CHECK(!self.mode); self.mode = 2; self.time = t; if (self.onPresent) self.onPresent(); }
- (void)presentAfterMinimumDuration:(double)t { CHECK(!self.mode); self.mode = 3; self.time = t; if (self.onPresent) self.onPresent(); }
@end

@interface TestEqualDrawable : TestDrawable
@end
@implementation TestEqualDrawable
- (BOOL)isEqual:(id)other { return [other isKindOfClass:TestEqualDrawable.class]; }
- (NSUInteger)hash { return 0; }
@end

static TestCommand *command(RedNaviM2VQueue *queue) {
    TestCommand *cb = [TestCommand new];
    cb.queue = queue;
    return cb;
}

@interface GatedCommand : TestCommand
@property(nonatomic, strong) dispatch_semaphore_t submitGate;
@end
@implementation GatedCommand
- (BOOL)rnSubmit {
    CHECK(!dispatch_semaphore_wait(_submitGate,dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC)));
    return [super rnSubmit];
}
@end

// Concurrent callers must share an outstanding wait and late callers must
// observe closure. Completion includes callbacks, unlike surface publication.
static void concurrentWaitsTest(void) {
    RedNaviM2VQueue *queue = [RedNaviM2VQueue new];
    for (unsigned fail = 0; fail <= 1; ++fail) {
        GatedCommand *cmd = [GatedCommand new];
        cmd.queue = queue;
        cmd.failAt = fail;
        cmd.submitGate = dispatch_semaphore_create(0);
        cmd.fence = dispatch_semaphore_create(0);
        id<MTLCommandBuffer> cb = (id)cmd;
        dispatch_semaphore_t callback = dispatch_semaphore_create(0);
        [cb addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
            [buffer waitUntilCompleted];
            CHECK(!dispatch_semaphore_wait(callback,dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC)));
        }];
        [cb commit];
        dispatch_queue_t workers = dispatch_get_global_queue(QOS_CLASS_DEFAULT,0);
        dispatch_group_t scheduled = dispatch_group_create(), published = dispatch_group_create();
        dispatch_group_t completed = dispatch_group_create();
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        for (unsigned i = 0; i < 2; ++i) {
            dispatch_group_async(scheduled,workers,^{
                dispatch_semaphore_signal(ready);
                [cb waitUntilScheduled];
            });
            dispatch_group_async(published,workers,^{
                dispatch_semaphore_signal(ready);
                CHECK([cmd commitAndWaitUntilSubmitted] == !fail);
            });
            dispatch_group_async(completed,workers,^{
                dispatch_semaphore_signal(ready);
                [cb waitUntilCompleted];
            });
        }
        for (unsigned i = 0; i < 6; ++i)
            CHECK(!dispatch_semaphore_wait(ready,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC)));
        CHECK(dispatch_group_wait(scheduled,DISPATCH_TIME_NOW));
        CHECK(dispatch_group_wait(published,DISPATCH_TIME_NOW));
        CHECK(dispatch_group_wait(completed,DISPATCH_TIME_NOW));
        dispatch_semaphore_signal(cmd.submitGate);
        CHECK(!dispatch_group_wait(scheduled,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC)));
        [cb waitUntilScheduled];
        if (!fail) {
            CHECK(dispatch_group_wait(published,DISPATCH_TIME_NOW));
            dispatch_semaphore_signal(cmd.fence);
        }
        CHECK(!dispatch_group_wait(published,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC)));
        CHECK([cmd commitAndWaitUntilSubmitted] == !fail);
        CHECK(dispatch_group_wait(completed,DISPATCH_TIME_NOW));
        dispatch_semaphore_signal(callback);
        CHECK(!dispatch_group_wait(completed,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC)));
        [cb waitUntilCompleted];
        CHECK(cmd.submits == 1 && cmd.waits == !fail);
    }
}

static void handlerRegistrationTest(void) {
    RedNaviM2VQueue *queue = [RedNaviM2VQueue new];
    for (int fail = 0; fail <= 3; ++fail) {
        TestCommand *cmd = command(queue);
        cmd.failAt = fail;
        id<MTLCommandBuffer> cb = (id)cmd;
        __block unsigned scheduled = 0, completed = 0;
        const BOOL shouldSchedule = fail == 0 || fail == 3;
        for (unsigned i = 0; i < 4; ++i) {
            [cb addScheduledHandler:^(id<MTLCommandBuffer> b) {
                CHECK(shouldSchedule && scheduled++ == i && !completed);
            }];
            [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
                CHECK(scheduled == (shouldSchedule ? 4 : 0) && completed++ == i);
            }];
        }
        [cmd commitAndWaitUntilCompleted];
        CHECK(completed == 4);
        [cb addScheduledHandler:^(id<MTLCommandBuffer> b) {
            CHECK(shouldSchedule && scheduled++ == 4);
        }];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> b) { CHECK(completed++ == 4); }];
        // Drain the same serial lane, including a permitted late scheduled
        // notification. Failed scheduling must never reopen registration.
        [command(queue) commitAndWaitUntilCompleted];
        CHECK(completed == 5 && scheduled == (shouldSchedule ? 5 : 0));
    }
}

// Even a buffer without its own handlers drains earlier work in the same
// lane. Include direct use of the default target returned to a client.
static void emptyCompletionOrderTest(void) {
    for (int mode = 0; mode < 5; ++mode) {
        RedNaviM2VQueue *queue = [RedNaviM2VQueue new];
        dispatch_semaphore_t entered = dispatch_semaphore_create(0);
        dispatch_semaphore_t release = dispatch_semaphore_create(0);
        dispatch_semaphore_t waiting = dispatch_semaphore_create(0);
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_block_t hold = ^{
            dispatch_semaphore_signal(entered);
            CHECK(!dispatch_semaphore_wait(release, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC)));
        };
        if (mode < 3) {
            TestCommand *earlier = command(queue);
            id<MTLCommandBuffer> cb = (id)earlier;
            if (mode == 0) [cb addScheduledHandler:^(id<MTLCommandBuffer> b) { hold(); }];
            if (mode == 1) [cb addCompletedHandler:^(id<MTLCommandBuffer> b) { hold(); }];
            CHECK([earlier commitAndWaitUntilSubmitted]);
            if (mode == 2) [cb addScheduledHandler:^(id<MTLCommandBuffer> b) { hold(); }];
        } else {
            dispatch_queue_t target;
            if (mode == 3) target = queue.completionQueue;
            else {
                target = dispatch_queue_create("test.external", DISPATCH_QUEUE_SERIAL);
                queue.completionQueue = target;
            }
            dispatch_async(target, hold);
        }
        CHECK(!dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)));
        TestCommand *later = command(queue);
        CHECK([later commitAndWaitUntilSubmitted]);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            dispatch_semaphore_signal(waiting);
            [(id<MTLCommandBuffer>)later waitUntilCompleted];
            dispatch_semaphore_signal(done);
        });
        CHECK(!dispatch_semaphore_wait(waiting, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)));
        CHECK(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20*NSEC_PER_MSEC)));
        dispatch_semaphore_signal(release);
        CHECK(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)));
        CHECK(later.waits == 1 && !later.error);
    }
}

static void compositorQueueTest(void) {
    static char key;
    static int first, second;
    dispatch_queue_t a = dispatch_queue_create("test.skyLight.serial", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_t b = dispatch_queue_create("test.skyLight.concurrent", DISPATCH_QUEUE_CONCURRENT);
    dispatch_queue_set_specific(a, &key, &first, NULL);
    dispatch_queue_set_specific(b, &key, &second, NULL);
    RedNaviM2VQueue *queue = [RedNaviM2VQueue new];
    dispatch_queue_t fallback = queue.completionQueue;
    queue.completionQueue = a;
    queue.submissionQueue = a;
    CHECK(queue.completionQueue == a);
    id<MTLCommandBuffer> reentrant = (id)command(queue);
    __block unsigned deliveries = 0;
    [reentrant addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
        CHECK(dispatch_get_specific(&key) == &first && deliveries++ == 0);
        [buffer addCompletedHandler:^(id<MTLCommandBuffer> nested) {
            CHECK(nested == buffer && dispatch_get_specific(&key) == &first && deliveries++ == 1);
        }];
    }];
    for (unsigned i = 2; i < 5; ++i) {
        [reentrant addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
            CHECK(dispatch_get_specific(&key) == &first && deliveries++ == i);
        }];
    }
    [reentrant commit];
    [reentrant waitUntilCompleted];
    CHECK(deliveries == 5);
    TestCommand *c = command(queue);
    c.fence = dispatch_semaphore_create(0);
    id<MTLCommandBuffer> cb = (id)c;
    __block int count = 0;
    [cb addScheduledHandler:^(id<MTLCommandBuffer> buffer) {
        CHECK(dispatch_get_specific(&key) == &first && count++ == 0);
    }];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
        CHECK(dispatch_get_specific(&key) == &first && count++ == 1);
        [buffer waitUntilCompleted];
    }];
    [c commitAndWaitUntilScheduled];
    queue.completionQueue = b; // must not redirect callbacks of the first buffer
    dispatch_semaphore_signal(c.fence);
    [cb waitUntilCompleted];
    CHECK(count == 2);
    dispatch_semaphore_t late = dispatch_semaphore_create(0);
    [cb addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
        CHECK(dispatch_get_specific(&key) == &first);
        dispatch_semaphore_signal(late);
    }];
    CHECK(!dispatch_semaphore_wait(late, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)));
    TestCommand *next = command(queue);
    [(id<MTLCommandBuffer>)next addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
        CHECK(dispatch_get_specific(&key) == &second && count++ == 2);
    }];
    [next commitAndWaitUntilCompleted];
    CHECK(count == 3);

    // SkyLight may commit and wait directly on its serial completion target.
    queue.completionQueue = a;
    RedNaviM2VQueue *other = [RedNaviM2VQueue new];
    other.completionQueue = a;
    dispatch_sync(a, ^{
        [command(queue) commitAndWaitUntilCompleted];
        [command(other) commitAndWaitUntilCompleted];
    });
    queue.completionQueue = nil;
    queue.submissionQueue = nil;
    CHECK(queue.completionQueue == fallback);
    TestCommand *reset = command(queue);
    [(id<MTLCommandBuffer>)reset addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
        CHECK(!dispatch_get_specific(&key));
    }];
    [reset commitAndWaitUntilCompleted];
    puts("compositor: dispatch target, callbacks, reentrancy, shared target, reset and in-flight changes passed");
}

static void orderedTicketsTest(void) {
    const NSUInteger count = 129, cancelled = 64;
    RNM2VOrder *order = [RNM2VOrder new], *other = [RNM2VOrder new];
    NSMutableArray<RNM2VTicket *> *tickets = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; ++i) [tickets addObject:[order reserve]];
    RNM2VTicket *foreign = [other reserve];
    [order resolve:foreign work:^{ abort(); }];
    [other resolve:foreign work:nil];
    [order resolve:nil work:^{ abort(); }];

    dispatch_queue_t callers = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_semaphore_t drained = dispatch_semaphore_create(0);
    __block NSUInteger position = 0;
    // Hold the first reservation while independent callers resolve the rest.
    dispatch_apply(count - 1, callers, ^(size_t i) {
        NSUInteger index = count - 1 - i;
        if (index == cancelled) [order resolve:tickets[index] work:nil];
        else [order resolve:tickets[index] work:^{ CHECK(position++ == index - (index > cancelled)); }];
        [order resolve:tickets[index] work:^{ abort(); }];
    });
    [order resolve:[order reserve] work:^{
        CHECK(position == count - 1);
        dispatch_semaphore_signal(drained);
    }];
    CHECK(dispatch_semaphore_wait(drained, DISPATCH_TIME_NOW));
    [order resolve:tickets.firstObject work:^{ CHECK(position++ == 0); }];
    [order resolve:tickets.firstObject work:^{ abort(); }];
    CHECK(!dispatch_semaphore_wait(drained, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)));

    enum { lanes = 16 };
    __block struct { BOOL started; unsigned visits[lanes]; } state = {0};
    RNM2VTicket *gate = [order reserve];
    // Each pair's reservations must run in order when resolved in reverse.
    dispatch_apply(lanes, callers, ^(size_t lane) {
        RNM2VTicket *first = [order reserve], *second = [order reserve];
        [order resolve:second work:^{ CHECK(state.started && state.visits[lane]++ == 1); }];
        [order resolve:first work:^{ CHECK(state.started && state.visits[lane]++ == 0); }];
    });
    RNM2VTicket *shared = [order reserve];
    __block unsigned executions = 0;
    dispatch_apply(2, callers, ^(size_t i) {
        (void)i;
        [order resolve:shared work:^{ ++executions; }];
    });
    [order resolve:gate work:^{ state.started = YES; }];
    [order resolve:[order reserve] work:^{
        for (unsigned lane = 0; lane < lanes; ++lane) CHECK(state.visits[lane] == 2);
        CHECK(executions == 1);
        dispatch_semaphore_signal(drained);
    }];
    CHECK(!dispatch_semaphore_wait(drained, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)));
}

static void discardedTicketsTest(void) {
    RNM2VTicket *stale;
    __weak RNM2VTicket *tail;
    @autoreleasepool {
        RNM2VOrder *order = [RNM2VOrder new];
        stale = [order reserve];
        for (unsigned i = 0; i < 4096; ++i) [order reserve];
        RNM2VTicket *last = [order reserve];
        tail = last;
        [order resolve:last work:^{ abort(); }];
    }
    CHECK(!tail && stale);

    RNM2VOrder *replacement = [RNM2VOrder new];
    dispatch_semaphore_t drained = dispatch_semaphore_create(0);
    [replacement resolve:stale work:^{ abort(); }];
    RNM2VTicket *head = [replacement reserve], *next = [replacement reserve];
    [replacement resolve:head work:^{
        [replacement resolve:head work:^{ abort(); }];
        [replacement resolve:next work:^{ dispatch_semaphore_signal(drained); }];
    }];
    CHECK(!dispatch_semaphore_wait(drained, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)));

    RNM2VTicket *completed;
    __weak RNM2VTicket *following;
    @autoreleasepool {
        completed = [replacement reserve];
        RNM2VTicket *ticket = [replacement reserve];
        following = ticket;
        [replacement resolve:ticket work:^{ dispatch_semaphore_signal(drained); }];
        [replacement resolve:completed work:^{}];
        CHECK(!dispatch_semaphore_wait(drained, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)));
    }
    CHECK(completed && !following);
}

static void samplePositionsTest(void) {
    // Exercise Metal's exact-count validation with the production pass encoder.
    // This fixture has no GPU handle, so encoding stops at the Rust boundary.
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.renderTargetWidth = pass.renderTargetHeight = 8;
    const MTLSamplePosition pos[] = {{0.25f, 0.75f}, {0.75f, 0.25f},
                                     {0.25f, 0.25f}, {0.75f, 0.75f}};
    for (NSUInteger count = 0; count <= 4; count += 4) {
        if (count) [pass setSamplePositions:pos count:count];
        id<MTLCommandBuffer> cb = (id)command([RedNaviM2VQueue new]);
        CHECK(![cb renderCommandEncoderWithDescriptor:pass]);
        CHECK([cb.error.localizedDescription isEqualToString:@"command buffer is null"]);
    }
    puts("compositor: default and custom sample positions passed");
}

static CF_RETURNS_RETAINED IOSurfaceRef createTestSurface(void) {
    IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)@{
        (id)kIOSurfaceWidth:@8, (id)kIOSurfaceHeight:@8,
        (id)kIOSurfaceBytesPerElement:@4, (id)kIOSurfaceBytesPerRow:@64,
        (id)kIOSurfacePixelFormat:@(0x42475241)});
    CHECK(surface);
    return surface;
}

static void drawablePresentationsTest(void) {
    RNM2VFrame *empty = [RNM2VFrame new];
    CHECK(![empty publishAfterCompletion] && [empty publishAfterCompletion]);
    CHECK(![empty queueDrawable:(id)[TestDrawable new] selector:@selector(present) time:0]);

    RNM2VFrame *frame = [RNM2VFrame new];
    __weak RNM2VFrame *publishing = frame;
    __weak TestDrawable *held;
    __block unsigned order = 0;
    TestDrawable *next = [TestEqualDrawable new], *last = [TestEqualDrawable new];
    next.onPresent = ^{ CHECK(order++ == 1); };
    last.onPresent = ^{ CHECK(order++ == 2); };
    @autoreleasepool {
        TestDrawable *first = [TestEqualDrawable new];
        first.onPresent = ^{
            CHECK(order++ == 0);
            CHECK([publishing publishAfterCompletion]);
            CHECK(![publishing queueDrawable:(id)[TestDrawable new] selector:@selector(present) time:0]);
        };
        CHECK(![frame queueDrawable:nil selector:@selector(present) time:0]);
        CHECK(![frame queueDrawable:(id)first selector:@selector(description) time:0]);
        CHECK(![frame queueDrawable:(id)[NSObject new] selector:@selector(present) time:0]);
        CHECK(![frame queueDrawable:(id)first selector:@selector(presentAtTime:) time:NAN]);
        CHECK(![frame queueDrawable:(id)first selector:@selector(presentAfterMinimumDuration:) time:-1]);
        CHECK(first != next && [first isEqual:next] && [next isEqual:last]);
        CHECK([frame queueDrawable:(id)first selector:@selector(presentAfterMinimumDuration:) time:.5]);
        CHECK(![frame queueDrawable:(id)first selector:@selector(present) time:0]);
        CHECK([frame queueDrawable:(id)next selector:@selector(presentAtTime:) time:1.25]);
        CHECK([frame queueDrawable:(id)last selector:@selector(present) time:0]);
        CHECK(![frame queueDrawable:(id)next selector:@selector(present) time:0]);
        held = first;
    }
    @autoreleasepool {
        CHECK(held && order == 0);
        CHECK(![frame publishAfterCompletion]);
    }
    CHECK(!held && order == 3 && next.mode == 2 && next.time == 1.25 && last.mode == 1);

    frame = [RNM2VFrame new];
    IOSurfaceRef surface = createTestSurface();
    uint32_t seed = IOSurfaceGetSeed(surface);
    [frame writeSurface:surface store:YES];
    CHECK([frame hasOnlyOutput:surface]);
    TestDrawable *drawable = [TestDrawable new];
    CHECK([frame queueDrawable:(id)drawable selector:@selector(present) time:0]);
    CHECK(![frame hasOnlyOutput:surface]);
    [frame installOutputForSurface:surface mirrored:YES publish:^BOOL(IOSurfaceRef s, uint32_t value) {
        abort();
    }];
    CHECK([frame publishAfterCompletion] && !drawable.mode && IOSurfaceGetSeed(surface) == seed);
    CFRelease(surface);
}

static void deferredFrameTest(void) {
    RedNaviM2VQueue *queue = [RedNaviM2VQueue new];
    IOSurfaceRef surface = createTestSurface();
    uint32_t seed = IOSurfaceGetSeed(surface);

    TestCommand *empty = command(queue);
    CHECK(!empty.frame);
    [empty rnWriteSurface:NULL store:YES];
    [empty rnWriteSurface:surface store:NO];
    CHECK(!empty.frame);
    [empty commitAndWaitUntilCompleted];
    [empty rnWriteSurface:surface store:YES];
    CHECK(!empty.error && !empty.frame && empty.submits == 1);

    TestCommand *failed = command(queue);
    [failed recordFailure:@"declined before first write"];
    [failed rnWriteSurface:surface store:YES];
    [failed commitAndWaitUntilCompleted];
    CHECK(failed.error && !failed.frame && !failed.submits);

    TestCommand *stored = command(queue);
    [stored rnWriteSurface:surface store:YES];
    RNM2VFrame *first = stored.frame;
    CHECK([first hasOnlyOutput:surface]);
    [stored rnWriteSurface:surface store:YES];
    CHECK(stored.frame == first && [first hasOnlyOutput:surface]);
    [stored rnWriteSurface:surface store:NO];
    CHECK(!first.hasSurfaceWrites);
    [stored commitAndWaitUntilCompleted];
    CHECK(!stored.error && IOSurfaceGetSeed(surface) == seed);

    TestDrawable *drawable = [TestDrawable new];
    TestCommand *present = command(queue);
    [(id<MTLCommandBuffer>)present presentDrawable:(id)drawable];
    CHECK(present.frame && !present.frame.hasSurfaceWrites);
    [present commitAndWaitUntilCompleted];
    CHECK(!present.error && drawable.mode == 1 && IOSurfaceGetSeed(surface) == seed);
    CFRelease(surface);
}

static void surfaceWritesTest(void) {
    IOSurfaceRef a = createTestSurface(), b = createTestSurface();
    IOSurfaceRef alias = IOSurfaceLookup(IOSurfaceGetID(a));
    CHECK(alias && IOSurfaceGetID(alias) == IOSurfaceGetID(a));
    uint32_t seedA = IOSurfaceGetSeed(a), seedB = IOSurfaceGetSeed(b);
    RNM2VFrame *frame = [RNM2VFrame new];
    [frame writeSurface:a store:YES];
    [frame writeSurface:b store:NO];
    CHECK([frame hasOnlyOutput:a]);
    [frame writeSurface:alias store:YES];
    CHECK([frame hasOnlyOutput:alias] && [frame hasOnlyOutput:a] == (alias == a));
    [frame writeSurface:a store:NO];
    CHECK(!frame.hasSurfaceWrites);

    [frame writeSurface:a store:YES];
    [frame writeSurface:b store:YES];
    CHECK(frame.hasSurfaceWrites && ![frame hasOnlyOutput:a] && ![frame hasOnlyOutput:b]);
    [frame writeSurface:alias store:NO];
    CHECK([frame hasOnlyOutput:b]);
    __block unsigned calls = 0;
    [frame installOutputForSurface:b mirrored:YES publish:^BOOL(IOSurfaceRef s, uint32_t seed) {
        CHECK(s == b && seed == seedB + 1);
        ++calls;
        return YES;
    }];
    CHECK(![frame publishAfterCompletion] && calls == 1 && !frame.hasSurfaceWrites);
    CHECK(IOSurfaceGetSeed(a) == seedA && IOSurfaceGetSeed(b) == seedB + 1);
    [frame writeSurface:a store:YES];
    CHECK(!frame.hasSurfaceWrites && [frame publishAfterCompletion] && calls == 1);

    frame = [RNM2VFrame new];
    [frame writeSurface:b store:YES];
    [frame writeSurface:a store:YES];
    [frame writeSurface:alias store:YES];
    CHECK(![frame publishAfterCompletion]);
    CHECK(IOSurfaceGetSeed(a) == seedA + 1 && IOSurfaceGetSeed(b) == seedB + 2);
    frame = [RNM2VFrame new];
    [frame writeSurface:a store:YES];
    [frame writeSurface:b store:YES];
    [frame installOutputForSurface:a mirrored:YES publish:^BOOL(IOSurfaceRef s, uint32_t seed) {
        ++calls;
        return YES;
    }];
    CHECK([frame publishAfterCompletion] && calls == 1);
    CHECK(IOSurfaceGetSeed(a) == seedA + 1 && IOSurfaceGetSeed(b) == seedB + 2);

    frame = [RNM2VFrame new];
    [frame writeSurface:a store:YES];
    CFRelease(a);
    CHECK(![frame publishAfterCompletion] && IOSurfaceGetSeed(alias) == seedA + 2);
    CFRelease(alias);
    CFRelease(b);
}

int main(void) {
    @autoreleasepool {
        alarm(12);
        samplePositionsTest();
        handlerRegistrationTest();
        concurrentWaitsTest();
        emptyCompletionOrderTest();
        compositorQueueTest();
        orderedTicketsTest();
        discardedTicketsTest();
        drawablePresentationsTest();
        surfaceWritesTest();
        deferredFrameTest();
        IOSurfaceRef surface = createTestSurface();
        uint32_t seed = IOSurfaceGetSeed(surface);
        RedNaviM2VQueue *queue = [RedNaviM2VQueue new];
        TestCommand *c = command(queue);
        c.fence = dispatch_semaphore_create(0);
        [c rnWriteSurface:surface store:YES];
        [c rnWriteSurface:surface store:YES];
        TestDrawable *d = [TestDrawable new], *t = [TestDrawable new], *min = [TestDrawable new];
        __weak id<MTLCommandBuffer> presenting = (id)c;
        dispatch_semaphore_t entered = dispatch_semaphore_create(0);
        dispatch_semaphore_t resume = dispatch_semaphore_create(0);
        d.onPresent = ^{
            [presenting waitUntilScheduled]; // reentrant on the publication lane
            CHECK(IOSurfaceGetSeed(surface) != seed);
            [presenting waitUntilCompleted];
            CHECK([(TestCommand *)presenting commitAndWaitUntilSubmitted]);
            dispatch_semaphore_signal(entered);
            CHECK(!dispatch_semaphore_wait(resume, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)));
        };
        id<MTLCommandBuffer> cb = (id)c;
        [cb presentDrawable:(id)d];
        [cb presentDrawable:(id)t atTime:1.25];
        [cb presentDrawable:(id)min afterMinimumDuration:0.5];
        __block int sequence = 0;
        dispatch_semaphore_t scheduled = dispatch_semaphore_create(0);
        [cb addScheduledHandler:^(id<MTLCommandBuffer> b) {
            CHECK(sequence++ == 0);
            dispatch_semaphore_signal(scheduled);
        }];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
            [b waitUntilCompleted]; // reentrant: never wait on the callback itself
            CHECK(sequence++ == 1 && d.mode == 1 && b.status == MTLCommandBufferStatusCompleted);
        }];
        dispatch_semaphore_t returned = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [c commitAndWaitUntilScheduled];
            dispatch_semaphore_signal(returned);
        });
        CHECK(!dispatch_semaphore_wait(scheduled, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)));
        CHECK(cb.status == MTLCommandBufferStatusScheduled && !d.mode && IOSurfaceGetSeed(surface) == seed);
        CHECK(dispatch_semaphore_wait(returned, dispatch_time(DISPATCH_TIME_NOW, 20*NSEC_PER_MSEC)));
        dispatch_semaphore_signal(c.fence);
        CHECK(!dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)));
        // The outside waiter still needs the full publication, including presentation.
        CHECK(dispatch_semaphore_wait(returned, dispatch_time(DISPATCH_TIME_NOW, 20*NSEC_PER_MSEC)));
        dispatch_semaphore_signal(resume);
        CHECK(!dispatch_semaphore_wait(returned, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)));
        CHECK(IOSurfaceGetSeed(surface) == seed + 1 && d.mode == 1);
        CHECK([c commitAndWaitUntilSubmitted] == YES);
        uint32_t published = IOSurfaceGetSeed(surface);
        CHECK(published == seed + 1 && d.mode == 1);
        [c commitAndWaitUntilCompleted];
        [cb commit]; [cb waitUntilCompleted];
        CHECK(IOSurfaceGetSeed(surface) == published && sequence == 2 && c.submits == 1 && c.waits == 1);
        CHECK(t.mode == 2 && t.time == 1.25 && min.mode == 3 && min.time == 0.5);

        for (int failure = 0; failure <= 3; failure++) {
            TestCommand *bad = command(queue);
            bad.failAt = failure;
            TestDrawable *unseen = [TestDrawable new];
            [bad rnWriteSurface:surface store:YES];
            [(id<MTLCommandBuffer>)bad presentDrawable:(id)unseen];
            if (!failure) [bad recordFailure:@"encode failed"];
            CHECK([bad commitAndWaitUntilSubmitted] == NO);
            [bad commitAndWaitUntilCompleted];
            CHECK(bad.error && !unseen.mode && IOSurfaceGetSeed(surface) == published);
            CHECK(bad.submits == (failure != 0) && bad.waits == (failure >= 2));
        }
        TestCommand *invalid = command(queue);
        [(id<MTLCommandBuffer>)invalid presentDrawable:(id)min];
        [(id<MTLCommandBuffer>)invalid presentDrawable:(id)min];
        [invalid commitAndWaitUntilCompleted];
        CHECK(invalid.error && !invalid.submits);

        TestCommand *a = command(queue), *b = command(queue);
        id<MTLCommandBuffer> first = (id)a, second = (id)b;
        [first enqueue]; [first enqueue]; [second enqueue];
        CHECK(first.status == MTLCommandBufferStatusEnqueued);
        __block int order = 0;
        [first addCompletedHandler:^(id<MTLCommandBuffer> obj) { CHECK(order++ == 0); }];
        [second addCompletedHandler:^(id<MTLCommandBuffer> obj) { CHECK(order++ == 1); }];
        [second commit]; [first commit]; [second waitUntilCompleted];
        CHECK(order == 2);

        // Verify pipelined submission/retirement overlap: second buffer submits
        // and schedules while the first is still retiring on the GPU, yet
        // completion order and publication remain strictly FIFO.
        TestCommand *p1 = command(queue), *p2 = command(queue);
        p1.fence = dispatch_semaphore_create(0);
        __block int pipeOrder = 0;
        [(id<MTLCommandBuffer>)p1 addCompletedHandler:^(id<MTLCommandBuffer> obj) { (void)obj; CHECK(pipeOrder++ == 0); }];
        [(id<MTLCommandBuffer>)p2 addCompletedHandler:^(id<MTLCommandBuffer> obj) { (void)obj; CHECK(pipeOrder++ == 1); }];
        [(id<MTLCommandBuffer>)p1 commit];
        [(id<MTLCommandBuffer>)p2 commit];
        [(id<MTLCommandBuffer>)p2 waitUntilScheduled];
        CHECK(p1.submits == 1 && p2.submits == 1);
        CHECK(((id<MTLCommandBuffer>)p1).status == MTLCommandBufferStatusScheduled);
        CHECK(((id<MTLCommandBuffer>)p2).status == MTLCommandBufferStatusScheduled);
        CHECK(pipeOrder == 0);
        dispatch_semaphore_signal(p1.fence);
        [(id<MTLCommandBuffer>)p2 waitUntilCompleted];
        CHECK(pipeOrder == 2);
        @autoreleasepool {
            id<MTLCommandBuffer> cancelled = (id)command(queue);
            [cancelled enqueue];
        }
        [command(queue) commitAndWaitUntilCompleted];
        TestCommand *foreign = command(queue);
        [(id<MTLCommandBuffer>)foreign encodeWaitForEvent:(id)[NSObject new] value:3];
        [foreign commitAndWaitUntilCompleted];
        CHECK(foreign.error && !foreign.submits);
        // The frame returns success after running a reentrant presentation.
        // Keep the first error through later failures and retirement.
        TestCommand *reentrant = command(queue);
        __weak TestCommand *duringPresent = reentrant;
        __block NSError *firstError = nil;
        TestDrawable *reporting = [TestDrawable new];
        reporting.onPresent = ^{
            [duringPresent recordFailure:@"failure during presentation"];
            firstError = duringPresent.error;
            [duringPresent recordFailure:@"later failure"];
        };
        [(id<MTLCommandBuffer>)reentrant presentDrawable:(id)reporting];
        [reentrant commitAndWaitUntilCompleted];
        CHECK([firstError.localizedDescription isEqualToString:@"failure during presentation"]);
        CHECK(reentrant.error == firstError && !reentrant.rnCanEncode);
        CHECK(((id<MTLCommandBuffer>)reentrant).status == MTLCommandBufferStatusError);
        TestCommand *thrown = command(queue);
        TestDrawable *broken = [TestDrawable new];
        broken.onPresent = ^{ [NSException raise:@"Test" format:@"presentation failed"]; };
        [(id<MTLCommandBuffer>)thrown presentDrawable:(id)broken];
        [thrown commitAndWaitUntilCompleted];
        CHECK(thrown.error);
        // Exercise repeated retirement and duplicate waits without a device.
        for (unsigned i = 0; i < 512; i++) @autoreleasepool {
            TestCommand *buffer = command(queue);
            TestDrawable *drawable = [TestDrawable new];
            [(id<MTLCommandBuffer>)buffer presentDrawable:(id)drawable];
            CHECK([buffer commitAndWaitUntilSubmitted] == YES);
            [buffer commitAndWaitUntilCompleted];
            CHECK(!buffer.error && buffer.waits == 1 && drawable.mode == 1);
        }
        CFRelease(surface);
        puts("display: real IOSurface seed, GPU fence ordering, three drawable modes, failure suppression, enqueue and callbacks passed");
    }
    return 0;
}
