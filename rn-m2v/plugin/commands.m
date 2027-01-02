#import "objects.h"
#include <stdatomic.h>
#ifdef RN_M2V_FX314
#import "fx314.h"
#endif
#ifdef RN_M2V_DCN_TARGETS
#import "target_output.inc"
#endif

#ifdef RN_M2V_DESKTOP
#import "game_pacing.h"
#if defined(RN_M2V_SIM_UID) && RN_M2V_SIM_UID >= 501
#include "simulator_client.h"
#endif
#include <mach-o/dyld.h>
#include <sys/stat.h>
#import <os/log.h>
#ifdef RN_M2V_DCN_TARGETS
#include <os/lock.h>
#include <time.h>

// Only commands with a real display lease. Record intervals on the same
// monotonic clock across both serial queues. No IDs, addresses or pixels.
typedef struct {
    uint64_t commit, queued, worker, scheduled;
} RNDisplayTimes;
typedef struct {
    uint64_t count, prepare, dispatch, submit, retire, publish, total, peak, over5, over10;
    // Keep the breakdown of the same slow frame. Independent maxima
    // from unrelated submissions cannot explain a missed refresh.
    uint64_t peakPrepare, peakDispatch, peakSubmit, peakWake, peakWait, peakPublish;
} RNDisplaySpan;
static os_unfair_lock rnSpanLock = OS_UNFAIR_LOCK_INIT;
static RNDisplaySpan rnSpan;
static uint64_t rnTime(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW); }

static void rnObserveDisplay(RNDisplayTimes t, uint64_t wake, uint64_t retired, uint64_t published) {
    uint64_t total = published - t.commit;
    os_unfair_lock_lock(&rnSpanLock);
    rnSpan.count++;
    rnSpan.prepare += t.queued - t.commit;
    rnSpan.dispatch += t.worker - t.queued;
    rnSpan.submit += t.scheduled - t.worker;
    rnSpan.retire += retired - t.scheduled;
    rnSpan.publish += published - retired;
    rnSpan.total += total;
    if (total > rnSpan.peak) {
        rnSpan.peak = total;
        rnSpan.peakPrepare = t.queued - t.commit;
        rnSpan.peakDispatch = t.worker - t.queued;
        rnSpan.peakSubmit = t.scheduled - t.worker;
        rnSpan.peakWake = wake - t.scheduled;
        rnSpan.peakWait = retired - wake;
        rnSpan.peakPublish = published - retired;
    }
    rnSpan.over5 += total > 5000000;
    rnSpan.over10 += total > 10000000;
    os_unfair_lock_unlock(&rnSpanLock);
}

static void rnReportDisplay(os_log_t log) {
    os_unfair_lock_lock(&rnSpanLock);
    RNDisplaySpan s = rnSpan;
    rnSpan = (RNDisplaySpan){0};
    os_unfair_lock_unlock(&rnSpanLock);
    if (!s.count) return;
    uint64_t scale = s.count * 1000;
    os_log(log, "rn-m2v display outputs=%{public}llu mean_us prepare=%{public}llu dispatch=%{public}llu submit_to_scheduled=%{public}llu scheduled_to_retired=%{public}llu publish=%{public}llu total=%{public}llu peak_us=%{public}llu over5ms=%{public}llu over10ms=%{public}llu "
           "peak_us_prepare_dispatch_submit_wake_wait_publish=%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu",
           s.count, s.prepare/scale, s.dispatch/scale, s.submit/scale, s.retire/scale,
           s.publish/scale, s.total/scale, s.peak/1000, s.over5, s.over10,
           s.peakPrepare/1000, s.peakDispatch/1000, s.peakSubmit/1000, s.peakWake/1000,
           s.peakWait/1000, s.peakPublish/1000);
}
#endif

// The desktop bundle can also be loaded in a video helper. Match the actual
// system executable once, independently of that client's Metal admission.
// Only the actual system compositor can use the queue-only marker path.
// This is the same executable identity check used for pacing telemetry.
static BOOL rnSystemCompositor(void) {
    static dispatch_once_t once;
    static BOOL matched;
    dispatch_once(&once, ^{
        char executable[PATH_MAX] = {0};
        uint32_t size = sizeof executable;
        struct stat actual, expected;
        if (_NSGetExecutablePath(executable, &size)) return;
        if (!stat(executable, &actual) &&
            !stat("/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer", &expected) &&
            actual.st_dev == expected.st_dev && actual.st_ino == expected.st_ino)
            matched = YES;
    });
    return matched;
}

static _Atomic unsigned long long rnEmptyMarkers;

static void reportPacing(RedNaviM2VQueue *queue, const rn_m2v_command *command) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (rnSystemCompositor())
            log = os_log_create("org.rednavi.m2v", "pacing");
#if defined(RN_M2V_SIM_UID) && RN_M2V_SIM_UID >= 501
        // Only commands from admitted workers reach this point.
        else {
            char executable[PATH_MAX] = {0};
            uint32_t size = sizeof executable;
            if (!_NSGetExecutablePath(executable, &size) &&
                rn_sim_requirement(executable, getuid(), geteuid(), RN_M2V_SIM_UID))
                log = os_log_create("org.rednavi.m2v", "simulator");
        }
#endif
    });
    if (!log || !command) return;
    char summary[768];
    if (rn_m2v_command_desktop_stats([(RedNaviM2VDevice *)queue.device rnHandle], command,
                                     summary, sizeof(summary))) {
        os_log(log, "rn-m2v pacing %{public}s empty_markers=%{public}llu build=metal-91", summary,
               atomic_exchange_explicit(&rnEmptyMarkers,0,memory_order_relaxed));
#ifdef RN_M2V_DCN_TARGETS
#define RN_DCN_READ(x) atomic_load_explicit(&(x),memory_order_relaxed)
        os_log(log, "rn-m2v dcn totals passes=%{public}llu load=%{public}llu direct=%{public}llu candidates=%{public}llu attempts=%{public}llu copies=%{public}llu copy_errors=%{public}llu ready=%{public}llu pool_denied=%{public}llu joined=%{public}llu",
               RN_DCN_READ(rnPasses), RN_DCN_READ(rnLoads), RN_DCN_READ(rnDirectTries),
               RN_DCN_READ(rnCandidates), RN_DCN_READ(rnSnapshotTries), RN_DCN_READ(rnSnapshotCopies),
               RN_DCN_READ(rnCopyRefusals), RN_DCN_READ(rnSnapshotReady), RN_DCN_READ(rnPoolDenied), RN_DCN_READ(rnJoinedCopies));
#undef RN_DCN_READ
        rnReportDisplay(log);
#endif
    }
}
#endif

static _Thread_local char g_err[512];
// A drawable may synchronously wait for its own command on this thread.
// Scope the exception to that exact buffer, never an entire queue.
static _Thread_local const void *rnPublishingCommand;

@implementation RNM2VEvent {
    uint64_t _traceID;
}
- (instancetype)init {
    if ((self = [super init])) _traceID = rn_next_trace_id();
    return self;
}
- (void)dealloc { rn_m2v_event_release(_handle); }
- (uint64_t)globalTraceObjectID { return _traceID; }
@end

static void notifyListener(void *ctx, uint64_t value) {
    @autoreleasepool {
        void (^notify)(uint64_t) = (__bridge id)ctx;
        notify(value);
    }
}
static void dropListener(void *ctx) { @autoreleasepool { (void)CFBridgingRelease(ctx); } }

@implementation RNM2VSharedEvent
- (uint64_t)signaledValue { return rn_m2v_event_value(self.handle); }
- (void)setSignaledValue:(uint64_t)value { rn_m2v_event_signal(self.handle, value); }
- (BOOL)waitUntilSignaledValue:(uint64_t)value timeoutMS:(uint64_t)ms {
    return rn_m2v_event_wait(self.handle, value, ms);
}
- (void)notifyListener:(MTLSharedEventListener *)listener atValue:(uint64_t)value block:(MTLSharedEventNotificationBlock)block {
    if (!listener || !block) return;
    dispatch_queue_t queue = listener.dispatchQueue;
    __weak RNM2VSharedEvent *weakEvent = self;
    void (^notify)(uint64_t) = ^(uint64_t reached) {
        RNM2VSharedEvent *event = weakEvent;
        if (event) dispatch_async(queue, ^{ block(event, reached); });
    };
    if (rn_m2v_event_notify(self.handle, value, (__bridge_retained void *)notify, notifyListener, dropListener))
        NSLog(@"rn-m2v: event listener refused");
}
- (MTLSharedEventHandle *)newSharedEventHandle { return nil; } // no cross-process export
@end

@implementation RNM2VFence {
    uint64_t _traceID;
}
- (instancetype)init {
    if ((self = [super init])) _traceID = rn_next_trace_id();
    return self;
}
- (void)dealloc { rn_m2v_fence_release(_handle); }
- (uint64_t)globalTraceObjectID { return _traceID; }
@end

@implementation RedNaviM2VQueue {
    NSMutableSet<RNM2VResidencySet *> *_residency;
    NSArray<RNM2VResidencySet *> *_residencySnapshot;
    atomic_bool _hasResidency;
    RNM2VCallbacks *_fallback;
    RNM2VCallbacks *_lane;
    uint64_t _traceID;
}
- (instancetype)init {
    if ((self = [super init])) {
        atomic_init(&_hasResidency, false);
        _order = [RNM2VOrder new];
        _fallback = [[RNM2VCallbacks alloc] initWithTarget:nil];
        _lane = _fallback;
        _traceID = rn_next_trace_id();
    }
    return self;
}
- (uint64_t)globalTraceObjectID { return _traceID; }
- (NSUInteger)getGPUPriority { return 2; }
// RenderBox reads both values before preloading resources. RADV uses
// one fixed priority for this queue, including while in the background.
- (NSUInteger)getBackgroundGPUPriority { return [self getGPUPriority]; }
- (void)setStatEnabled:(BOOL)enabled { (void)enabled; }
- (void)setStatLocations:(NSUInteger)locations { (void)locations; }
- (void)setStatOptions:(NSUInteger)options { (void)options; }
- (void)addPerfSampleHandler:(void (^)(id, NSData *, NSUInteger))handler { (void)handler; }
- (int)requestCounters:(NSArray *)counters withIndex:(NSUInteger)index { (void)counters; (void)index; return -1; }
// SkyLight configures the command queue through MTLCommandQueueSPI before
// creating a command buffer. These are dispatch objects, not MTLCommandQueues.
- (void)setCompletionQueue:(dispatch_queue_t)target {
    @synchronized (self) {
        if (_lane.target == target) return;
        _lane = (!target || target == _fallback.target) ? _fallback :
                [[RNM2VCallbacks alloc] initWithTarget:target];
    }
}
- (RNM2VCallbacks *)callbackLane { @synchronized (self) { return _lane; } }
- (BOOL)usesDefaultLane:(RNM2VCallbacks *)lane { return lane == _fallback; }
- (dispatch_queue_t)completionQueue { return self.callbackLane.target; }
- (void)setSubmissionQueue:(dispatch_queue_t)queue { _order.submissionQueue = queue; }
- (dispatch_queue_t)submissionQueue { return _order.submissionQueue; }
// RADV does not expose dynamic per-queue priority changes. Report unsupported
// using the SPI's BOOL return value rather than inventing a successful change.
- (BOOL)setGPUPriority:(NSUInteger)priority { (void)priority; return NO; }
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority { (void)priority; return NO; }
- (BOOL)setGPUPriority:(NSUInteger)priority offset:(uint16_t)offset {
    (void)offset; return [self setGPUPriority:priority];
}
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority offset:(uint16_t)offset {
    (void)offset; return [self setBackgroundGPUPriority:priority];
}
- (void)insertDebugCaptureBoundary {}
- (void)addResidencySet:(id<MTLResidencySet>)set {
    if (![set isKindOfClass:RNM2VResidencySet.class] || set.device!=_device)
        [NSException raise:NSInvalidArgumentException format:@"foreign residency set"];
    @synchronized(self) {
        if (!_residency) _residency=[NSMutableSet set];
        [_residency addObject:(RNM2VResidencySet *)set];
        _residencySnapshot = nil;
        atomic_store_explicit(&_hasResidency, true, memory_order_release);
    }
}
- (void)addResidencySets:(const id<MTLResidencySet> [])sets count:(NSUInteger)n {
    for (NSUInteger i=0;i<n;i++) [self addResidencySet:sets[i]];
}
- (void)removeResidencySet:(id<MTLResidencySet>)set {
    @synchronized(self) {
        [_residency removeObject:(id)set];
        _residencySnapshot = nil;
        atomic_store_explicit(&_hasResidency, _residency.count != 0, memory_order_release);
    }
}
- (void)removeResidencySets:(const id<MTLResidencySet> [])sets count:(NSUInteger)n {
    for (NSUInteger i=0;i<n;i++) [self removeResidencySet:sets[i]];
}
// Only queue membership is cached. The allocations in each set may be
// recommitted between encoders and are read afresh by rnDeclareSet:.
- (NSArray *)rnSets {
    if (!atomic_load_explicit(&_hasResidency, memory_order_acquire)) return nil;
    @synchronized(self) {
        if (!_residencySnapshot) _residencySnapshot = _residency.allObjects;
        return _residencySnapshot;
    }
}
- (void)dealloc { if (_handle) rn_m2v_queue_release(_handle); }
- (id)commandBuffer {
    rn_m2v_command *cmd = NULL;
    if (rn_m2v_command_new(_handle, &cmd, g_err, sizeof(g_err))) return nil;
    RedNaviM2VCommandBuffer *cb = [RedNaviM2VCommandBuffer new];
    cb.handle = cmd;
    cb.queue = self;
    return cb;
}
- (id)commandBufferWithDescriptor:(MTLCommandBufferDescriptor *)descriptor {
    // Always retain resources; per-encoder error details are not available.
    (void)descriptor;
    return [self commandBuffer];
}
- (id)commandBufferWithUnretainedReferences { return [self commandBuffer]; }
@end

@interface RedNaviM2VCommandBuffer ()
@property (atomic, strong, readwrite) NSError *error;
@end

// Most buffers register at most one handler of each kind. Copy a stack
// block immediately, and allocate the overflow array only for a second one.
static void rnAppendHandler(MTLCommandBufferHandler __strong *first,
                            NSMutableArray<MTLCommandBufferHandler> *__strong *rest,
                            MTLCommandBufferHandler handler) {
    if (!*first) {
        *first = [handler copy];
        return;
    }
    if (!*rest) *rest = [NSMutableArray new];
    [*rest addObject:[handler copy]];
}

// Read only for actual resolves. Keep the validated subresource values for
// the ABI instead of fetching the same descriptor properties a second time.
static inline BOOL rnReadResolve(MTLRenderPassAttachmentDescriptor *att, RedNaviM2VTexture *tex,
                                 id device, uint32_t *level, uint32_t *slice, uint32_t *plane) {
    if (![tex isKindOfClass:RedNaviM2VTexture.class] || tex.device != device) return NO;
    const NSUInteger l = att.resolveLevel, s = att.resolveSlice, p = att.resolveDepthPlane;
    if ((l | s | p) > UINT32_MAX) return NO;
    *level = (uint32_t)l;
    *slice = (uint32_t)s;
    *plane = (uint32_t)p;
    return YES;
}

typedef NS_ENUM(uint8_t, RNWaitPoint) { RNWaitScheduled, RNWaitPublished, RNWaitCompleted };

@implementation RedNaviM2VCommandBuffer {
    // Monotonic. Avoid locking and retaining the atomic NSError on every
    // draw/bind. Commit and the first error both close this gate.
    atomic_bool _encodingClosed;
#ifdef RN_M2V_DCN_TARGETS
    RNM2VOutputLease *_displayOutput;
    RedNaviM2VTexture *_snapshotCandidate;
    BOOL _finalPass;
#ifdef RN_M2V_DESKTOP
    RNDisplayTimes _times;
#endif
#endif
    RNM2VTicket *_ticket;
    RNM2VCallbacks *_callbacks;
    MTLCommandBufferHandler _firstScheduled, _firstCompleted;
    NSMutableArray<MTLCommandBufferHandler> *_scheduledHandlers, *_completedHandlers;
    NSMutableDictionary *_userDictionary;
    NSMutableSet *_held;
    NSMutableSet<RNM2VResidencySet *> *_localSets;
    __weak RNM2VEncoder *_current;
    dispatch_group_t _scheduled, _published, _completed;
    MTLCommandBufferStatus _state;
    BOOL _scheduleClosed, _retired, _delivered, _waitsForEvent, _hostHandoff;
    BOOL _localHandoff, _hasEvent, _encodedPass;
    BOOL _hasBlit;
    RedNaviM2VTexture *_localOutput;
    uint64_t _traceID;
}
- (instancetype)init {
    if ((self = [super init])) {
        atomic_init(&_encodingClosed, false);
        _traceID = rn_next_trace_id();
    }
    return self;
}
- (uint64_t)globalTraceObjectID { return _traceID; }
// Frame writes belong to the encoder until commit, just like resource
// declarations. Discarding an output alone needs no tracking object.
- (void)rnWriteSurface:(IOSurfaceRef)surface store:(BOOL)store {
    if (!surface || ![self rnCanEncode]) return;
    if (!_frame && store) _frame = [RNM2VFrame new];
    [_frame writeSurface:surface store:store];
}
- (NSMutableDictionary *)userDictionary {
    @synchronized (self) {
        if (!_userDictionary) _userDictionary = [NSMutableDictionary new];
        return _userDictionary;
    }
}
- (MTLCommandBufferErrorOption)errorOptions { return MTLCommandBufferErrorOptionNone; }
- (id)logs { return nil; }
- (void)rnDeclareSet:(RNM2VResidencySet *)set {
    for (id v in set.rnCommitted) {
        NSUInteger access=MTLResourceUsageRead | MTLResourceUsageWrite;
        if ([v isKindOfClass:RedNaviM2VTexture.class]) {
            MTLTextureUsage u=((RedNaviM2VTexture *)v).usage;
            if (u && !(u & MTLTextureUsageShaderWrite)) access=MTLResourceUsageRead;
        }
        rn_declare(self,v,access);
    }
}
- (void)useResidencySet:(id)set {
    if (_committed) return;
    if (![set isKindOfClass:RNM2VResidencySet.class] || [set device]!=_queue.device) {
        [self recordFailure:@"foreign residency set"]; return;
    }
    if (!_localSets) _localSets=[NSMutableSet set];
    [_localSets addObject:set];
    if (_current) [self rnDeclareSet:set];
}
- (void)useResidencySets:(const id [])sets count:(NSUInteger)n {
    for (NSUInteger i=0;i<n;i++) [self useResidencySet:sets[i]];
}
- (void)rnBegin:(RNM2VEncoder *)enc {
    _encodedPass = YES;
    _current=enc;
    for (RNM2VResidencySet *set in _queue.rnSets) [self rnDeclareSet:set];
    for (RNM2VResidencySet *set in _localSets) [self rnDeclareSet:set];
}
- (void)rnEnd:(RNM2VEncoder *)enc { if (_current==enc) _current=nil; }
- (void)setStatEnabled:(BOOL)enabled { (void)enabled; }
- (void)setStatLocations:(NSUInteger)locations { (void)locations; }
- (void)setStatOptions:(NSUInteger)options { (void)options; }
- (id)parallelRenderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor { (void)descriptor; return nil; }
- (id)resourceStateCommandEncoder { return nil; }
- (id)resourceStateCommandEncoderWithDescriptor:(id)descriptor { (void)descriptor; return nil; }
- (id)accelerationStructureCommandEncoder { return nil; }
- (id)accelerationStructureCommandEncoderWithDescriptor:(id)descriptor { (void)descriptor; return nil; }
- (void)dealloc {
#ifdef RN_M2V_DCN_TARGETS
    [_displayOutput cancel];
#endif
    if (_ticket) [_queue.order resolve:_ticket work:nil];
    if (_handle) rn_m2v_command_release(_handle);
}
- (id<MTLCommandQueue>)commandQueue { return (id)_queue; }
- (id<MTLDevice>)device { return _queue.device; }
- (BOOL)retainedReferences { return YES; }
#ifdef RN_M2V_DCN_TARGETS
- (void)rnCheckTargetReader:(RedNaviM2VTexture *)texture {
    if (_snapshotCandidate && texture.iosurface &&
        IOSurfaceGetID(texture.iosurface) == IOSurfaceGetID(_snapshotCandidate.iosurface))
        _snapshotCandidate = nil;
    if (!_displayOutput || _displayOutput.demoted || !texture.iosurface ||
        IOSurfaceGetID(texture.iosurface) != IOSurfaceGetID((__bridge IOSurfaceRef)_displayOutput.surfaceObject)) return;
    if (_displayOutput.original) _displayOutput.otherReader = YES;
    else if (_finalPass) [self recordFailure:@"exclusive display output was bound for another use"];
}
// A standard Metal pass may be followed by another encoder. Make its pixels
// visible through the original texture before any subsequent GPU work. The
// slot remains leased until this command has actually retired.
- (BOOL)rnMaterializeOutput {
    // Another encoder or an event invalidates the previous final-pass proof.
    _snapshotCandidate = nil;
    RNM2VOutputLease *lease = _displayOutput;
    if (!lease.original || lease.demoted) return YES;
    if (_current || self.error || _committed) return NO;
    if (rn_m2v_blit_begin(_handle,g_err,sizeof(g_err))) {
        [self recordFailure:@(g_err)];
        return NO;
    }
    int failed = rn_m2v_blit_copy_texture(_handle,lease.texture,lease.original.handle,g_err,sizeof(g_err));
    rn_m2v_blit_end(_handle);
    if (failed) { [self recordFailure:@(g_err)]; return NO; }
    lease.demoted = YES;
    return YES;
}

// Late path for a stored compositor pass. Never redirect LOAD to an empty
// rotating slot. The original render, its dependencies and the normal
// IOSurface writeback stay intact. Only the GPU copies to the leased slot.
- (void)rnSnapshotFinalOutput {
    RedNaviM2VTexture *tex = _snapshotCandidate;
    _snapshotCandidate = nil;
    if (!tex || _displayOutput || _current || self.error || _localOutput ||
        ![_frame hasOnlyOutput:tex.iosurface]) return;
    RNM2VTargetPool *pool = objc_getAssociatedObject(_queue.device, &targetKey);
    if (!pool) return;
#ifdef RN_M2V_FX314
    if (RNM2VFXActive(_queue.device)) return;
#endif
    RN_DCN_COUNT(rnSnapshotTries);
    RNM2VOutputLease *lease = [pool acquire:tex device:[(RedNaviM2VDevice *)_queue.device rnHandle] native:YES compare:YES];
    if (!lease) return;
    if (!rn_m2v_command_plan_snapshot(_handle,lease.buffer,tex.handle)) {
        lease.snapshot = YES;
#ifdef RN_M2V_DAMAGE
        if (lease.bins && rn_m2v_command_compare_snapshot(_handle,lease.reference,lease.bins))
            lease.bins = NULL;
#endif
        _displayOutput = lease;
        RN_DCN_COUNT(rnSnapshotCopies);
        RN_DCN_COUNT(rnJoinedCopies);
        return;
    }
    if (rn_m2v_blit_begin(_handle, g_err, sizeof(g_err))) {
        RN_DCN_COUNT(rnCopyRefusals);
        [lease cancel];
        return;
    }
    int failed = rn_m2v_blit_copy_texture_to_buffer(_handle,tex.handle,0,0,0,0,0,
        1920,1080,1,lease.buffer,0,7680,7680*1080,0,g_err,sizeof(g_err));
    rn_m2v_blit_end(_handle);
    // Even a partially encoded copy must keep the slot until retirement.
    // Never publish on failure. Uncertain retirement quarantines the pool.
    lease.demoted = failed != 0;
    lease.snapshot = YES;
    _displayOutput = lease;
    if (failed) RN_DCN_COUNT(rnCopyRefusals);
    else RN_DCN_COUNT(rnSnapshotCopies);
}
#endif
- (void)rnHold:(id)resource {
    if (!resource) return;
#ifdef RN_M2V_DCN_TARGETS
    if (_displayOutput && [resource isKindOfClass:RedNaviM2VTexture.class])
        [self rnCheckTargetReader:resource];
#endif
    @synchronized (self) {
        if (!_held) _held=[NSMutableSet set];
        [_held addObject:resource];
    }
}
- (BOOL)rnCanEncode {
    return !atomic_load_explicit(&_encodingClosed, memory_order_acquire);
}
- (void)rnRecordError:(NSError *)error {
    // Serialize first-error selection with commit. The fast path only reads
    // the gate, so publish the error before closing it.
    @synchronized (self) {
        if (self.error) return;
        self.error = error;
        atomic_store_explicit(&_encodingClosed, true, memory_order_release);
    }
}
- (void)recordFailure:(NSString *)message {
    [self rnRecordError:[NSError errorWithDomain:@"rn-m2v" code:1
        userInfo:@{NSLocalizedDescriptionKey:message ?: @"runtime failure"}]];
}
- (id)computeCommandEncoder {
    return [self computeCommandEncoderWithDispatchType:MTLDispatchTypeSerial];
}
- (id)computeCommandEncoderWithDispatchType:(MTLDispatchType)dispatchType {
#ifdef RN_M2V_DCN_TARGETS
    if (_finalPass) { [self recordFailure:@"compute after final display pass"]; return nil; }
    if (![self rnMaterializeOutput]) return nil;
#endif
    if (![self rnCanEncode]) return nil;
    if (rn_m2v_compute_begin_ex(_handle, (uint32_t)dispatchType, g_err, sizeof(g_err))) {
        [self recordFailure:@(g_err)];
        return nil;
    }
    RedNaviM2VComputeEncoder *enc = [RedNaviM2VComputeEncoder new];
    enc.commands = self;
    enc.dispatchType = dispatchType;
    [self rnBegin:enc];
    return enc;
}
- (id)computeCommandEncoderWithDescriptor:(MTLComputePassDescriptor *)descriptor {
    MTLDispatchType mode = descriptor ? descriptor.dispatchType : MTLDispatchTypeSerial;
    return [self computeCommandEncoderWithDispatchType:mode];
}
#ifdef RN_M2V_DCN_TARGETS
- (id<MTLRenderCommandEncoder>)rnFinalEncoder:(MTLRenderPassDescriptor *)descriptor
                                    contract:(RNM2VOutputContract)contract {
    if (![self rnCanEncode] || _current || _displayOutput) return nil;
    BOOL exclusive = contract.displayOnly && contract.noOtherReaders && contract.unmodifiedOutput;
    return [self rnRender:[descriptor copy] allowTarget:exclusive native:NO];
}
#endif
- (id)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)desc {
#ifdef RN_M2V_DCN_TARGETS
    return [self rnRender:desc allowTarget:YES native:YES];
}
- (id)rnRender:(MTLRenderPassDescriptor *)desc allowTarget:(BOOL)allowTarget native:(BOOL)native {
    if (_finalPass) { [self recordFailure:@"another pass after exclusive display output"]; return nil; }
    if (![self rnMaterializeOutput]) return nil;
#endif
    if (![self rnCanEncode]) return nil;
    if (!desc) { [self recordFailure:@"missing render pass descriptor"]; return nil; }
    id device = _queue.device;
    rn_m2v_render_color_pass colors[8];
    memset(colors, 0, sizeof(colors));
    uint32_t colorCount = 0;
    // The encoder retains the surfaces captured below. Publish only after
    // the runtime accepts the pass, without revisiting mutable descriptors.
    RedNaviM2VRenderEncoder *enc = nil;
    struct ColorWrite { IOSurfaceRef color, resolve; MTLStoreAction store; } writes[8];
    unsigned writeCount = 0;
    MTLRenderPassColorAttachmentDescriptorArray *attachments = desc.colorAttachments;
#ifdef RN_M2V_DCN_TARGETS
    RedNaviM2VTexture *target = nil;
    MTLLoadAction primaryLoad = MTLLoadActionDontCare;
#endif
    for (NSUInteger i = 0; i < 8; i++) {
        MTLRenderPassColorAttachmentDescriptor *att = attachments[i];
        id raw = att.texture;
#ifdef RN_M2V_DCN_TARGETS
        // A resolve-only secondary attachment disqualifies display even
        // when there's no color texture to pass to the runtime for it.
        if (target && (raw || att.resolveTexture)) target = nil;
#endif
        if (!raw) {
#ifdef RN_M2V_DCN_TARGETS
            if (!i) primaryLoad = att.loadAction;  // preserve the native LOAD counter
#endif
            continue;
        }
        RedNaviM2VTexture *tex = (RedNaviM2VTexture *)raw;
        const NSUInteger level = att.level, slice = att.slice, plane = att.depthPlane;
        if (![tex isKindOfClass:RedNaviM2VTexture.class] || tex.device != device ||
            (level | slice | plane) > UINT32_MAX) {
            [self recordFailure:@"unsupported render color attachment"]; return nil;
        }
        RedNaviM2VTexture *resTex = (RedNaviM2VTexture *)att.resolveTexture;
        if (resTex && !rnReadResolve(att,resTex,device,&colors[i].resolve_level,
                                     &colors[i].resolve_slice,&colors[i].resolve_depth_plane)) {
            [self recordFailure:@"unsupported render color resolve attachment"]; return nil;
        }
        MTLLoadAction load = att.loadAction;
        MTLStoreAction store = att.storeAction;
        IOSurfaceRef surface = tex.iosurface;
#ifdef RN_M2V_DCN_TARGETS
        if (i == 0) {
            primaryLoad = load;
            if (!resTex && surface && tex.width == 1920 && tex.height == 1080 &&
                rnTargetActions(load,store,native) && !att.storeActionOptions)
                target = tex;
        }
#endif
        colors[i].texture = rn_hold_texture(self,tex);
        colors[i].level = (uint32_t)level;
        colors[i].slice = (uint32_t)slice;
        colors[i].depth_plane = (uint32_t)plane;
        colors[i].load_action = (uint32_t)load;
        colors[i].store_action = (uint32_t)store;
        MTLClearColor clear = att.clearColor;
        colors[i].clear_r = clear.red;
        colors[i].clear_g = clear.green;
        colors[i].clear_b = clear.blue;
        colors[i].clear_a = clear.alpha;
        if (resTex) colors[i].resolve_texture = rn_hold_texture(self,resTex);
        IOSurfaceRef resolve = colors[i].resolve_texture ? resTex.iosurface : NULL;
        if (colors[i].texture && (surface || resolve)) {
            if (!enc) enc = [RedNaviM2VRenderEncoder new];
            [enc rnSetColorSurface:surface resolveSurface:resolve atIndex:i];
            writes[writeCount++] = (struct ColorWrite){surface, resolve, store};
        }
        colorCount = (uint32_t)(i + 1);
    }
    rn_m2v_render_depth_pass depth = {0};
    BOOL hasDepth = NO;
    MTLRenderPassDepthAttachmentDescriptor *depthAtt = desc.depthAttachment;
    RedNaviM2VTexture *depthTex = (id)depthAtt.texture;
    if (depthTex) {
        const NSUInteger level = depthAtt.level, slice = depthAtt.slice;
        if (![depthTex isKindOfClass:RedNaviM2VTexture.class] || depthTex.device != device ||
            (level | slice) > UINT32_MAX) {
            [self recordFailure:@"unsupported render depth attachment"]; return nil;
        }
        RedNaviM2VTexture *resTex = (id)depthAtt.resolveTexture;
        if (resTex && !rnReadResolve(depthAtt,resTex,device,&depth.resolve_level,
                                     &depth.resolve_slice,&depth.resolve_depth_plane)) {
            [self recordFailure:@"unsupported render depth resolve attachment"]; return nil;
        }
        depth.texture = rn_hold_texture(self,depthTex);
        if (resTex) depth.resolve_texture = rn_hold_texture(self,resTex);
        depth.level = (uint32_t)level;
        depth.slice = (uint32_t)slice;
        depth.load_action = (uint32_t)depthAtt.loadAction;
        depth.store_action = (uint32_t)depthAtt.storeAction;
        depth.clear_depth = depthAtt.clearDepth;
        depth.resolve_filter = (uint32_t)depthAtt.depthResolveFilter;
        hasDepth = YES;
    }
    rn_m2v_render_stencil_pass stencil = {0};
    BOOL hasStencil = NO;
    MTLRenderPassStencilAttachmentDescriptor *stencilAtt = desc.stencilAttachment;
    RedNaviM2VTexture *stencilTex = (id)stencilAtt.texture;
    if (stencilTex) {
        const NSUInteger level = stencilAtt.level, slice = stencilAtt.slice;
        if (![stencilTex isKindOfClass:RedNaviM2VTexture.class] || stencilTex.device != device ||
            (level | slice) > UINT32_MAX) {
            [self recordFailure:@"unsupported render stencil attachment"]; return nil;
        }
        RedNaviM2VTexture *resTex = (id)stencilAtt.resolveTexture;
        if (resTex && !rnReadResolve(stencilAtt,resTex,device,&stencil.resolve_level,
                                     &stencil.resolve_slice,&stencil.resolve_depth_plane)) {
            [self recordFailure:@"unsupported render stencil resolve attachment"]; return nil;
        }
        stencil.texture = rn_hold_texture(self,stencilTex);
        if (resTex) stencil.resolve_texture = rn_hold_texture(self,resTex);
        stencil.level = (uint32_t)level;
        stencil.slice = (uint32_t)slice;
        stencil.load_action = (uint32_t)stencilAtt.loadAction;
        stencil.store_action = (uint32_t)stencilAtt.storeAction;
        stencil.clear_stencil = stencilAtt.clearStencil;
        stencil.resolve_filter = (uint32_t)stencilAtt.stencilResolveFilter;
        hasStencil = YES;
    }
    const NSUInteger width = desc.renderTargetWidth, height = desc.renderTargetHeight;
    const NSUInteger layers = desc.renderTargetArrayLength, samplesPerPixel = desc.defaultRasterSampleCount;
    if ((width | height | layers | samplesPerPixel) > UINT32_MAX) {
        [self recordFailure:@"render pass dimensions exceed ABI width"]; return nil;
    }
    rn_m2v_render_pass_info passInfo = {0};
    passInfo.render_target_width = (uint32_t)width;
    passInfo.render_target_height = (uint32_t)height;
    passInfo.render_target_array_length = (uint32_t)layers;
    passInfo.default_raster_sample_count = (uint32_t)samplesPerPixel;
    RedNaviM2VBuffer *visibility = (id)desc.visibilityResultBuffer;
    if (visibility) {
        if (![visibility isKindOfClass:RedNaviM2VBuffer.class] || visibility.device != device) {
            [self recordFailure:@"foreign visibility result buffer"]; return nil;
        }
        passInfo.visibility_result_buffer = rn_hold_buffer(self,visibility);
    }
    if (!colorCount && !hasDepth && !hasStencil && (!passInfo.render_target_width || !passInfo.render_target_height)) {
        [self recordFailure:@"unsupported render attachments"]; return nil;
    }
    MTLSamplePosition samples[8];
    // Metal validates a nonzero count against the programmed count, even
    // when using the default positions. Query first, then fetch exactly that many.
    NSUInteger count = [desc getSamplePositions:NULL count:0];
    if (count > 8) { [self recordFailure:@"too many custom sample positions"]; return nil; }
    if (count && [desc getSamplePositions:samples count:count] != count) {
        [self recordFailure:@"sample positions changed during encoding"]; return nil;
    }
    float xy[8][2];
    for (NSUInteger i=0;i<count;i++) { xy[i][0]=samples[i].x; xy[i][1]=samples[i].y; }
#ifdef RN_M2V_DCN_TARGETS
    if (allowTarget && !_displayOutput && !_current && !_localOutput) {
        RNM2VTargetPool *pool = objc_getAssociatedObject(device,&targetKey);
#ifdef RN_M2V_FX314
        if (pool && RNM2VFXActive(device)) pool = nil;
#endif
        if (pool && native) {
            RN_DCN_COUNT(rnPasses);
            if (primaryLoad == MTLLoadActionLoad) RN_DCN_COUNT(rnLoads);
        }
        BOOL eligible = pool && target && !hasDepth && !hasStencil && !visibility && !count &&
                        !desc.rasterizationRateMap && rnEligibleTarget(target,&colors[0],&passInfo,native);
        // LOAD must keep the original pixels. Only a first full overwrite
        // may redirect to an empty slot. Never retry a failed lease here.
        if (eligible && colors[0].load_action != MTLLoadActionLoad &&
            !_frame.hasSurfaceWrites && !_hasEvent && !_encodedPass &&
            !_localSets.count && !_queue.rnSets.count) {
            if (native) RN_DCN_COUNT(rnDirectTries);
            _displayOutput = [pool acquire:target device:[(RedNaviM2VDevice *)device rnHandle]
                                    native:native compare:NO];
            if (_displayOutput) {
                colors[0].texture = _displayOutput.texture;
                _finalPass = !native;
                if (native && colors[0].load_action == MTLLoadActionDontCare) {
                    colors[0].load_action = MTLLoadActionClear;
                    colors[0].clear_r = colors[0].clear_g = colors[0].clear_b = 0;
                    colors[0].clear_a = 1;
                }
            }
        } else if (eligible && native) {
            _snapshotCandidate = target;
            RN_DCN_COUNT(rnCandidates);
        }
    }
#endif
    if (rn_m2v_render_begin_samples(_handle, colorCount ? colors : NULL, colorCount,
                                    hasDepth ? &depth : NULL, hasStencil ? &stencil : NULL,
                                    &passInfo, xy, (uint32_t)count, g_err, sizeof(g_err))) {
#ifdef RN_M2V_DCN_TARGETS
        if (!_displayOutput.demoted) { [_displayOutput cancel]; _displayOutput = nil; _finalPass = NO; }
#endif
        [self recordFailure:@(g_err)];
        return nil;
    }
    if (!enc) enc = [RedNaviM2VRenderEncoder new];
    enc.commands = self;
    [self rnBegin:enc];
    for (unsigned i = 0; i < writeCount; i++) {
        IOSurfaceRef surface = writes[i].color, resolve = writes[i].resolve;
        MTLStoreAction store = writes[i].store;
        BOOL both = store == MTLStoreActionStoreAndMultisampleResolve || store == MTLStoreActionUnknown;
        if (surface) [self rnWriteSurface:surface store:both || store == MTLStoreActionStore];
        if (resolve) [self rnWriteSurface:resolve store:both || store == MTLStoreActionMultisampleResolve];
    }
    return enc;
}
- (id)blitCommandEncoder {
#ifdef RN_M2V_DCN_TARGETS
    if (_finalPass) { [self recordFailure:@"blit after final display pass"]; return nil; }
    if (![self rnMaterializeOutput]) return nil;
#endif
    if (![self rnCanEncode]) return nil;
    if (rn_m2v_blit_begin(_handle, g_err, sizeof(g_err))) { [self recordFailure:@(g_err)]; return nil; }
    // Blit encoders do not go through rnBegin:. Even an apparently empty
    // blit can carry resource synchronization or a fence.
    _hasBlit = YES;
    RedNaviM2VBlitEncoder *enc = [RedNaviM2VBlitEncoder new];
    enc.commands = self;
    return enc;
}
- (id)blitCommandEncoderWithDescriptor:(MTLBlitPassDescriptor *)descriptor {
    (void)descriptor;
    return [self blitCommandEncoder];
}
// Synchronize only where the submit lane can relinquish an uncommitted
// marker. Ordinary Metal clients retain their original timestamp path.
- (CFTimeInterval)rnClock:(double (*)(const rn_m2v_command *))readClock {
#if defined(RN_M2V_DCN_TARGETS) && (defined(RN_M2V_DESKTOP) || defined(RN_TEST_QUEUE_MARKERS))
#ifdef RN_M2V_DESKTOP
    if (rnSystemCompositor())
#endif
    {
        @synchronized (self) { return _handle ? readClock(_handle) : 0.0; }
    }
#endif
    return _handle ? readClock(_handle) : 0.0;
}
- (CFTimeInterval)GPUStartTime { return [self rnClock:rn_m2v_command_gpu_start_time]; }
- (CFTimeInterval)GPUEndTime { return [self rnClock:rn_m2v_command_gpu_end_time]; }
- (CFTimeInterval)kernelStartTime { return [self rnClock:rn_m2v_command_kernel_start_time]; }
- (CFTimeInterval)kernelEndTime { return [self rnClock:rn_m2v_command_kernel_end_time]; }

- (void)pushDebugGroup:(NSString *)name { (void)name; }
- (void)popDebugGroup {}
- (void)rnEncodeEvent:(RNM2VEvent *)event value:(uint64_t)value signal:(BOOL)signal {
    _hasEvent = YES;
    if (_committed || self.error) return;
    if (![event isKindOfClass:RNM2VEvent.class] || event.device != _queue.device) {
        [self recordFailure:@"foreign event"]; return;
    }
#ifdef RN_M2V_DCN_TARGETS
    if (![self rnMaterializeOutput]) return;
#endif
    if (!signal) _waitsForEvent = YES;
    if (rn_m2v_command_event(_handle, event.handle, value, signal, g_err, sizeof(g_err)))
        [self recordFailure:@(g_err)];
}
- (void)encodeSignalEvent:(id<MTLEvent>)event value:(uint64_t)value {
    [self rnEncodeEvent:(id)event value:value signal:YES];
}
- (void)encodeWaitForEvent:(id<MTLEvent>)event value:(uint64_t)value {
    [self rnEncodeEvent:(id)event value:value signal:NO];
}
- (void)enqueue {
    @synchronized (self) {
        if (_committed || _ticket) return;
        _ticket = [_queue.order reserve];
        _state = MTLCommandBufferStatusEnqueued;
    }
}
- (MTLCommandBufferStatus)status {
    @synchronized (self) { return self.error ? MTLCommandBufferStatusError : _state; }
}
- (void)addScheduledHandler:(MTLCommandBufferHandler)handler {
    if (!handler) return;
    @synchronized (self) {
        if (!_scheduleClosed) rnAppendHandler(&_firstScheduled, &_scheduledHandlers, handler);
        else if (_state >= MTLCommandBufferStatusScheduled) [_callbacks notify:^{ handler((id)self); }];
    }
}
- (void)addCompletedHandler:(MTLCommandBufferHandler)handler {
    if (!handler) return;
    @synchronized (self) {
        if (!_retired) {
            rnAppendHandler(&_firstCompleted, &_completedHandlers, handler);
            return;
        }
    }
    // Preserve immediate delivery for already-completed buffers on the
    // default lane; an explicit compositor target must still be respected.
    if ([_queue usesDefaultLane:_callbacks] || [_callbacks insideCallback]) handler((id)self);
    else [_callbacks notify:^{ handler((id)self); }];
}
- (void)rnQueueDrawable:(id<MTLDrawable>)drawable selector:(SEL)sel time:(CFTimeInterval)time {
    @synchronized (self) {
        if (_committed || self.error) return;
        if (!_frame) _frame = [RNM2VFrame new];
        if (![_frame queueDrawable:drawable selector:sel time:time]) {
            [self recordFailure:@"invalid, duplicate or unsupported drawable presentation"];
            return;
        }
    }
#ifdef RN_M2V_DESKTOP
    rn_player_present(drawable, _queue.device, sel);
#endif
}
- (void)presentDrawable:(id<MTLDrawable>)drawable {
    [self rnQueueDrawable:drawable selector:@selector(present) time:0];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)time {
    [self rnQueueDrawable:drawable selector:@selector(presentAtTime:) time:time];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable afterMinimumDuration:(CFTimeInterval)duration {
    [self rnQueueDrawable:drawable selector:@selector(presentAfterMinimumDuration:) time:duration];
}

// Keep the three upstream boundaries distinct. A failed scheduling wait still
// needs retirement before imported resources can be released.
- (BOOL)rnSubmit {
#ifdef RN_M2V_FX314
    if (!RNM2VFXSubmit(self)) return NO;
#endif
    if (!rn_m2v_command_commit_async(_handle, g_err, sizeof(g_err))) return YES;
    [self recordFailure:@(g_err)];
    return NO;
}
- (BOOL)rnAwaitSchedule {
    if (!rn_m2v_command_wait_scheduled(_handle, g_err, sizeof(g_err))) return YES;
    [self recordFailure:@(g_err)];
    return NO;
}
- (void)rnAwaitRetirement {
    if (rn_m2v_command_wait(_handle, g_err, sizeof(g_err))) [self recordFailure:@(g_err)];
}
// A request is not a grant. At commit both the Objective-C frame and the
// runtime must identify exactly the same sole output and no other writer.
- (void)rnKeepOutputOnQueue:(id<MTLTexture>)texture {
    @synchronized (self) {
        if (_committed) return;
        RedNaviM2VTexture *tex = (id)texture;
        _localOutput = [tex isKindOfClass:RedNaviM2VTexture.class] && tex.device == _queue.device &&
                       !tex.parentTexture && !tex.iosurfacePlane && tex.iosurface ? tex : nil;
    }
}
- (BOOL)rnOutputUsage:(rn_m2v_output_usage *)usage {
    return self.status == MTLCommandBufferStatusCompleted &&
           !rn_m2v_command_surface_usage(_handle, usage);
}
- (BOOL)rnAdmitLocalOutput {
#ifdef RN_M2V_FX314
    return NO;
#else
    return _localOutput && !self.error && !_current && !_hasEvent &&
           [_frame hasOnlyOutput:_localOutput.iosurface] &&
           !rn_m2v_command_keep_local(_handle, _localOutput.handle);
#endif
}
- (void)rnFinishDelivery {
    @synchronized (self) { _delivered = YES; }
    if (_completed) dispatch_group_leave(_completed);
}
- (void)rnRetireSubmitted:(BOOL)submitted {
#if defined(RN_M2V_DESKTOP) && defined(RN_M2V_DCN_TARGETS)
    // Queue delay can overlap GPU execution. Measure the remaining host
    // wait separately, without introducing a new wait or reading a fence.
    const uint64_t wake = _times.queued ? rnTime() : 0;
#endif
    if (submitted) [self rnAwaitRetirement];
#if defined(RN_M2V_DESKTOP) && defined(RN_M2V_DCN_TARGETS)
    uint64_t retired = _times.queued ? rnTime() : 0;
#endif
#ifdef RN_M2V_DCN_TARGETS
    if (_displayOutput) {
        _displayOutput.submitted = submitted && self.error != nil;
        if (self.error || _displayOutput.demoted) [_displayOutput cancel];
        else {
            RNM2VOutputLease *lease = _displayOutput;
            [_frame installOutputForSurface:(__bridge IOSurfaceRef)lease.surfaceObject mirrored:lease.snapshot
                                   publish:^BOOL(IOSurfaceRef s, uint32_t seed) {
                return [lease publish:s seed:seed];
            }];
        }
    }
#endif
    if (self.error || _localHandoff) [_frame discard];
    else {
        const void *previous = rnPublishingCommand;
        @try {
            rnPublishingCommand = (__bridge const void *)self;
            // A drawable can reenter us while presenting. A successful return
            // must not clear an error recorded by that callback.
            NSError *publication = [_frame publishAfterCompletionForCommand:_handle];
            if (publication) [self rnRecordError:publication];
        }
        @catch (NSException *exception) { [self recordFailure:exception.reason ?: @"drawable presentation failed"]; }
        @finally { rnPublishingCommand = previous; }
    }
#ifdef RN_M2V_DCN_TARGETS
    if (_displayOutput) { [_displayOutput cancel]; _displayOutput = nil; }
#endif
    MTLCommandBufferHandler first;
    NSArray *handlers;
    // Publish coherent pixels before releasing the encoder's potentially
    // large resource set. Destruction can take locks or run user code.
    __attribute__((objc_precise_lifetime)) NSSet *resources;
    @synchronized (self) {
        if (!self.error) _state = MTLCommandBufferStatusCompleted;
        _retired = YES;
        resources = _held;
        _held = nil;
        first = _firstCompleted;
        _firstCompleted = nil;
        handlers = _completedHandlers;
        _completedHandlers = nil;
    }
    if (_published) dispatch_group_leave(_published);
#if defined(RN_M2V_DESKTOP) && defined(RN_M2V_DCN_TARGETS)
    if (retired && !self.error) rnObserveDisplay(_times,wake,retired,rnTime());
#endif
    resources = nil;
    if (!first && ![_callbacks requiresOrderedDelivery]) {
        [self rnFinishDelivery];
    } else {
        [_callbacks notify:^{
            if (first) first((id)self);
            for (MTLCommandBufferHandler handler in handlers) handler((id)self);
            [self rnFinishDelivery];
        }];
    }
#ifdef RN_M2V_DESKTOP
    if (submitted && !self.error) reportPacing(_queue, _handle);
#endif
}
- (void)rnExecute {
#if defined(RN_M2V_DESKTOP) && defined(RN_M2V_DCN_TARGETS)
    if (_times.queued) _times.worker = rnTime();
#endif
    // Keep the normal ticket, scheduled handlers and serial retirement
    // lane. A marker waits behind older GPU completions, but has no GPU
    // timestamps of its own. Drop the uncommitted runtime reservation
    // even when the caller retains the completed MTLCommandBuffer.
    BOOL marker = NO;
#if defined(RN_M2V_DCN_TARGETS) && (defined(RN_M2V_DESKTOP) || defined(RN_TEST_QUEUE_MARKERS))
    if (!_encodedPass && !_hasBlit && !_hasEvent && !_current && !_frame &&
        !_displayOutput && !_snapshotCandidate && !_localOutput && !_held &&
        !_localSets && !_queue.rnSets.count && _handle && !self.error
#ifdef RN_M2V_DESKTOP
        && rnSystemCompositor()
#endif
#ifdef RN_M2V_FX314
        && !RNM2VFXActive(_queue.device)
#endif
        ) {
        rn_m2v_command *unused;
        @synchronized (self) {
            unused = _handle;
            _handle = NULL;
        }
        rn_m2v_command_release(unused);
#ifdef RN_M2V_DESKTOP
        atomic_fetch_add_explicit(&rnEmptyMarkers,1,memory_order_relaxed);
#endif
        marker = YES;
    }
#endif
    BOOL submitted = !marker && !self.error && [self rnSubmit];
    BOOL scheduled = marker || (submitted && [self rnAwaitSchedule]);
#if defined(RN_M2V_DESKTOP) && defined(RN_M2V_DCN_TARGETS)
    if (_times.queued) _times.scheduled = rnTime();
#endif
    @synchronized (self) {
        if (scheduled) {
            _state = MTLCommandBufferStatusScheduled;
            MTLCommandBufferHandler first = _firstScheduled;
            NSArray *handlers = _scheduledHandlers;
            if (first) [_callbacks notify:^{
                first((id)self);
                for (MTLCommandBufferHandler handler in handlers) handler((id)self);
            }];
        }
        // Close registration on a failed submit or schedule as well.
        _scheduleClosed = YES;
        _firstScheduled = nil;
        _scheduledHandlers = nil;
    }
    if (_scheduled) dispatch_group_leave(_scheduled);
    // Retire on a separate serial queue in exact submission order so the next
    // command buffer on this queue can submit while the GPU retires this one.
    [_queue.order retire:^{ [self rnRetireSubmitted:submitted]; }];
}
- (void)commit {
    @synchronized (self) {
        if (_committed) return;
#if defined(RN_M2V_DESKTOP) && defined(RN_M2V_DCN_TARGETS)
        if (_displayOutput || _snapshotCandidate) _times.commit = rnTime();
#endif
        // A malformed host-side buffer without a queue must still terminate.
        if (!_queue) { _queue = [RedNaviM2VQueue new]; [self recordFailure:@"missing queue"]; }
        if (!_ticket) _ticket = [_queue.order reserve];
        _callbacks = _queue.callbackLane;
        // Snapshot before retirement consumes the frame. A queue waiting for
        // an explicit event may need this very caller to signal it.
#ifdef RN_M2V_DCN_TARGETS
        if (_displayOutput && !_displayOutput.demoted && !self.error) {
            BOOL sole = !_current && !_hasEvent && !_localOutput &&
                        [_frame hasOnlyOutput:(__bridge IOSurfaceRef)_displayOutput.surfaceObject];
            if (_displayOutput.original) {
                if (!sole || _displayOutput.otherReader ||
                    rn_m2v_command_export_target(_handle,_displayOutput.buffer,_displayOutput.original.handle)) {
                    if (![self rnMaterializeOutput]) [self recordFailure:@"could not restore display attachment"];
                }
            } else if (!sole) {
                [self recordFailure:@"exclusive display pass acquired another consumer or lost its store"];
            }
        }
        if (_snapshotCandidate) [self rnSnapshotFinalOutput];
#endif
        _localHandoff = [self rnAdmitLocalOutput];
        _hostHandoff = _frame.hasSurfaceWrites && !_waitsForEvent && !_localHandoff;
        atomic_store_explicit(&_encodingClosed, true, memory_order_release);
        _committed = YES;
        _state = MTLCommandBufferStatusCommitted;
#if defined(RN_M2V_DESKTOP) && defined(RN_M2V_DCN_TARGETS)
        if (_displayOutput && !_displayOutput.demoted) _times.queued = rnTime();
#endif
        [_queue.order resolve:_ticket work:^{ [self rnExecute]; }];
        _ticket = nil;
    }
}
// A waiter either observes the closed phase or installs its gate before
// that phase closes. No waiter can create a new group after closure.
- (void)rnWaitForPoint:(RNWaitPoint)point {
    dispatch_group_t group;
    @synchronized (self) {
        if (!_committed) { [self recordFailure:@"wait before commit"]; return; }
        // A CPU reader needs published pixels. A drawable may reenter on
        // the retirement lane, where publication is still in progress.
        if (point == RNWaitScheduled && _hostHandoff && ![_queue.order insideRetirement])
            point = RNWaitPublished;
        // A completion handler cannot wait for itself or its own serial lane.
        if (point == RNWaitCompleted && [_callbacks insideCallback])
            point = RNWaitPublished;
        dispatch_group_t __strong *slot;
        switch (point) {
        case RNWaitScheduled:
            if (_scheduleClosed) return;
            slot = &_scheduled;
            break;
        case RNWaitPublished:
            if (_retired) return;
            slot = &_published;
            break;
        case RNWaitCompleted:
            if (_delivered) return;
            slot = &_completed;
            break;
        }
        if (!*slot) {
            *slot = dispatch_group_create();
            dispatch_group_enter(*slot);
        }
        group = *slot;
    }
    // GPU retirement and all surface unlocks precede drawable presentation.
    // This callback must return before _published or _completed can be left.
    if (rnPublishingCommand == (__bridge const void *)self) return;
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
}
- (void)waitUntilScheduled { [self rnWaitForPoint:RNWaitScheduled]; }
- (void)waitUntilCompleted { [self rnWaitForPoint:RNWaitCompleted]; }
// CoreDisplay can consume an IOSurface as soon as this SPI returns.
- (BOOL)commitAndWaitUntilSubmitted {
    [self commit];
    [self rnWaitForPoint:_localHandoff ? RNWaitScheduled : RNWaitPublished];
    return self.error == nil;
}
- (void)commitAndWaitUntilScheduled { [self commit]; [self waitUntilScheduled]; }
- (void)commitAndWaitUntilCompleted { [self commit]; [self waitUntilCompleted]; }
- (void)commitAndHold { [self commit]; }
@end
