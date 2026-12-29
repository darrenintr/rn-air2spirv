#import "display.h"
#include <math.h>
#include <stdatomic.h>

static NSError *publicationError(NSString *message, NSInteger code) {
    return [NSError errorWithDomain:@"rn-m2v.display" code:code
                           userInfo:@{NSLocalizedDescriptionKey:message}];
}

typedef NS_ENUM(uint8_t, RNM2VPresentationMode) {
    RNM2VPresentNow,
    RNM2VPresentAtTime,
    RNM2VPresentAfterDuration,
};

static void presentDrawable(id<MTLDrawable> drawable, RNM2VPresentationMode mode, CFTimeInterval time) {
    switch (mode) {
    case RNM2VPresentNow: [drawable present]; break;
    case RNM2VPresentAtTime: [drawable presentAtTime:time]; break;
    case RNM2VPresentAfterDuration: [drawable presentAfterMinimumDuration:time]; break;
    }
}

@implementation RNM2VFrame {
    // Keep a sole output strongly held inline. Only multiple distinct
    // IOSurface IDs need the dictionary.
    id _singleWrite;
    NSMutableDictionary<NSNumber *, id> *_writes;
    // Most presenting commands have one drawable. Keep it and its timing
    // inline, and allocate the collections only for additional drawables.
    id<MTLDrawable> _firstDrawable;
    CFTimeInterval _firstTime;
    NSMutableArray<dispatch_block_t> *_presentations;
    NSHashTable *_drawables;
    id _output;
    BOOL (^_publishOutput)(IOSurfaceRef, uint32_t);
    IOSurfaceID _singleID;
    RNM2VPresentationMode _firstMode;
    BOOL _consumed, _mirrored;
}

- (BOOL)hasSurfaceWrites { return _singleWrite || _writes; }

- (void)writeSurface:(IOSurfaceRef)surface store:(BOOL)store {
    if (!surface || _consumed) return;
    if (!_writes && _singleWrite == (__bridge id)surface) {
        if (!store) _singleWrite = nil;
        return;
    }
    // Hold the underlying IOSurface, not the encoder, descriptor or a borrowed
    // texture pointer. Different texture views may refer to the same surface.
    IOSurfaceID key = IOSurfaceGetID(surface);
    if (!_writes) {
        if (!_singleWrite || key == _singleID) {
            _singleID = key;
            _singleWrite = store ? (__bridge id)surface : nil;
            return;
        }
        if (!store) return;
        _writes = [NSMutableDictionary new];
        _writes[@(_singleID)] = _singleWrite;
        _singleWrite = nil;
    }
    if (store) {
        _writes[@(key)] = (__bridge id)surface;
    } else {
        [_writes removeObjectForKey:@(key)];
        if (_writes.count == 1) {
            NSNumber *last = _writes.keyEnumerator.nextObject;
            _singleID = last.unsignedIntValue;
            _singleWrite = _writes[last];
            _writes = nil;
        }
    }
}

- (BOOL)queueDrawable:(id<MTLDrawable>)drawable selector:(SEL)selector time:(CFTimeInterval)time {
    if (_consumed || !drawable || !isfinite(time) || time < 0 ||
        ![drawable respondsToSelector:selector] || drawable == _firstDrawable) return NO;
    RNM2VPresentationMode mode;
    if (selector == @selector(present)) mode = RNM2VPresentNow;
    else if (selector == @selector(presentAtTime:)) mode = RNM2VPresentAtTime;
    else if (selector == @selector(presentAfterMinimumDuration:)) mode = RNM2VPresentAfterDuration;
    else return NO;
    if (!_firstDrawable) {
        _firstDrawable = drawable;
        _firstMode = mode;
        _firstTime = time;
        return YES;
    }
    if ([_drawables containsObject:drawable]) return NO;
    if (!_presentations) {
        _presentations = [NSMutableArray new];
        _drawables = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    }
    dispatch_block_t present = ^{ presentDrawable(drawable, mode, time); };
    [_drawables addObject:drawable];
    [_presentations addObject:present];
    return YES;
}

- (BOOL)hasOnlyOutput:(IOSurfaceRef)surface {
    return !_consumed && surface && !_firstDrawable && !_output && _singleWrite == (__bridge id)surface;
}

- (void)installOutputForSurface:(IOSurfaceRef)surface mirrored:(BOOL)mirrored publish:(BOOL (^)(IOSurfaceRef, uint32_t))publish {
    _output = (__bridge id)surface;
    _mirrored = mirrored;
    _publishOutput = [publish copy];
}

- (void)discard {
    _output = nil;
    _mirrored = NO;
    _publishOutput = nil;
    _consumed = YES;
    _singleWrite = nil;
    _writes = nil;
    _firstDrawable = nil;
    _presentations = nil;
    _drawables = nil;
}

- (NSError *)publishAfterCompletion {
    return [self publishAfterCompletionForCommand:NULL];
}

- (NSError *)publishAfterCompletionForCommand:(const rn_m2v_command *)command {
    if (_consumed) return publicationError(@"frame already retired", 1);
    if (!_singleWrite && !_writes && !_firstDrawable && !_output && !_publishOutput) {
        _mirrored = NO;
        _consumed = YES;
        return nil;
    }
    id output = _output;
    BOOL mirrored = _mirrored;
    BOOL (^publish)(IOSurfaceRef, uint32_t) = _publishOutput;
    __attribute__((objc_precise_lifetime)) id single = _singleWrite;
    IOSurfaceID singleID = _singleID;
    NSDictionary *writes = _writes;
    __attribute__((objc_precise_lifetime)) id<MTLDrawable> drawable = _firstDrawable;
    RNM2VPresentationMode mode = _firstMode;
    CFTimeInterval time = _firstTime;
    NSArray *presentations = _presentations;
    [self discard];
    if (output && (!publish || single != output || drawable))
        return publicationError(@"exclusive output has another consumer or lost its store", 2);
    // The upstream runtime has already copied a non-linear image back into
    // the imported pages. Publish a write unlock *after* the fence, never at
    // import, encode, or wait. No user-space DCN mapping or plane selection.
    NSEnumerator *more = writes.objectEnumerator;
    for (id object = single ?: more.nextObject; object; object = more.nextObject) {
        IOSurfaceRef surface = (__bridge IOSurfaceRef)object;
        // A write lock already returns the incremented seed on Tahoe.
        const uint32_t before = IOSurfaceGetSeed(surface);
        uint32_t after = 0;
        IOReturn rc = IOSurfaceLock(surface, 0, NULL);
        if (rc != kIOReturnSuccess) return publicationError(@"IOSurface publication lock failed", rc);
        rc = IOSurfaceUnlock(surface, 0, &after);
        if (rc != kIOReturnSuccess) return publicationError(@"IOSurface publication unlock failed", rc);
        if (output) {
            if (!publish(surface, after)) return publicationError(@"display handoff and full recovery failed", 3);
            // Snapshots also completed the normal host export. Advance its
            // seed exactly once so the following LOAD sees this generation.
            if (!mirrored) continue;
        }
        if (command) rn_m2v_command_surface_published(command, single ? singleID : IOSurfaceGetID(surface), before, after);
    }
    if (drawable) presentDrawable(drawable, mode, time);
    for (dispatch_block_t present in presentations) present();
    return nil;
}
@end

@interface RNM2VTicket : NSObject {
@public
    // Set before reservation returns. The token never retains its order.
    NSObject *identity;
    dispatch_block_t pending;
    BOOL resolved;
    RNM2VTicket *next;
}
@end
@implementation RNM2VTicket
@end

@implementation RNM2VCallbacks {
    dispatch_queue_t _delivery, _target;
    // Sticky even after a callback returns. A client can enqueue work
    // directly on any target it has already obtained.
    atomic_bool _active;
    char _key;
}
- (instancetype)initWithTarget:(dispatch_queue_t)target {
    if ((self = [super init])) {
        atomic_init(&_active, target != nil);
        // Never retarget a running queue. A serial child also preserves handler
        // order when the compositor supplies a concurrent target.
        _delivery = dispatch_queue_create_with_target("org.rednavi.m2v.callbacks",
                                                       DISPATCH_QUEUE_SERIAL, target);
        _target = target ?: _delivery;
        // Use a distinct key per lane: multiple Metal queues may share a target.
        // The target itself may synchronously wait for our frame publication.
        dispatch_queue_set_specific(_target, &_key, &_key, NULL);
        if (_target != _delivery) dispatch_queue_set_specific(_delivery, &_key, &_key, NULL);
    }
    return self;
}
- (void)dealloc {
    if (_target) dispatch_queue_set_specific(_target, &_key, NULL, NULL);
}
- (dispatch_queue_t)target {
    atomic_store_explicit(&_active, true, memory_order_release);
    return _target;
}
- (void)notify:(dispatch_block_t)callback {
    if (!atomic_load_explicit(&_active, memory_order_relaxed))
        atomic_store_explicit(&_active, true, memory_order_release);
    dispatch_async(_delivery, ^{ @autoreleasepool { callback(); } });
}
- (BOOL)requiresOrderedDelivery {
    return atomic_load_explicit(&_active, memory_order_acquire);
}
- (BOOL)insideCallback {
    if (!atomic_load_explicit(&_active, memory_order_acquire)) return NO;
    return dispatch_get_specific(&_key) == &_key ||
           (_target == dispatch_get_main_queue() && [NSThread isMainThread]);
}
@end

@implementation RNM2VOrder {
    NSObject *_identity;
    RNM2VTicket *_head, *_tail;
    dispatch_queue_t _worker;
    dispatch_queue_t _retireWorker;
}
- (instancetype)init {
    if ((self = [super init])) {
        _identity = [NSObject new];
        _worker = dispatch_queue_create("org.rednavi.m2v.ordered-frames", DISPATCH_QUEUE_SERIAL);
        _retireWorker = dispatch_queue_create("org.rednavi.m2v.retire-frames", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_retireWorker, (__bridge void *)self, (__bridge void *)self, NULL);
    }
    return self;
}
- (void)dealloc {
    // Iteratively unlink even when a caller retains an outstanding ticket.
    RNM2VTicket *head = _head;
    _head = nil;
    _tail = nil;
    while (head) {
        RNM2VTicket *next = head->next;
        head->next = nil;
        head->pending = nil;
        head = next;
    }
}
- (RNM2VTicket *)reserve {
    RNM2VTicket *ticket = [RNM2VTicket new];
    ticket->identity = _identity;
    @synchronized (self) {
        if (_tail) _tail->next = ticket;
        else _head = ticket;
        _tail = ticket;
    }
    return ticket;
}
- (void)resolve:(RNM2VTicket *)ticket work:(dispatch_block_t)work {
    if (!ticket || ticket->identity != _identity) return;
    @synchronized (self) {
        if (ticket->resolved) return;
        ticket->resolved = YES;
        dispatch_block_t accepted = work ?: ^{}; // Cancellation still unblocks later buffers.
        dispatch_block_t next = ^{ @autoreleasepool { accepted(); } };
        if (ticket != _head) {
            ticket->pending = next;
            return;
        }
        do {
            RNM2VTicket *head = _head;
            _head = head->next;
            head->next = nil;
            head->pending = nil;
            if (!_head) _tail = nil;
            // Submission is a scheduling hint. Inherit explicit QoS but do not
            // block GPU progress behind a caller waiting on its own serial queue.
            dispatch_queue_t hint = self.submissionQueue;
            int relative = 0;
            qos_class_t qos = hint ? dispatch_queue_get_qos_class(hint, &relative) : QOS_CLASS_UNSPECIFIED;
            dispatch_block_t run = next;
            if (qos != QOS_CLASS_UNSPECIFIED)
                run = dispatch_block_create_with_qos_class(0, qos, relative, run);
            dispatch_async(_worker, run);
            next = _head ? _head->pending : nil;
        } while (next);
    }
}
- (BOOL)insideRetirement {
    return dispatch_get_specific((__bridge void *)self) == (__bridge void *)self;
}
- (void)retire:(dispatch_block_t)work {
    if (!work) return;
    dispatch_async(_retireWorker, ^{ @autoreleasepool { work(); } });
}
@end
