// Replay QuartzCore's library setup against a real plugin, without initializing
// the accelerator. Library parsing only requires the upstream CPU translator.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "library:%d: %s\n", __LINE__, #x); return 1; } } while (0)

static BOOL checkProtocol(Class cls, Protocol *protocol) {
    unsigned count = 0;
    struct objc_method_description *methods = protocol_copyMethodDescriptionList(protocol, YES, YES, &count);
    BOOL ok = count > 0;
    for (unsigned i = 0; i < count; i++) {
        Method m = class_getInstanceMethod(cls, methods[i].name);
        if (!m || strcmp(method_getTypeEncoding(m), methods[i].types)) {
            fprintf(stderr, "%s %s: expected %s, got %s\n", class_getName(cls), sel_getName(methods[i].name),
                    methods[i].types, m ? method_getTypeEncoding(m) : "missing");
            ok = NO;
        }
    }
    free(methods);
    return ok;
}

@protocol RNSimulatorLibrary <NSObject>
@property (atomic, copy) NSString *overrideTriple;
@end

// Verify the two ABI entries used by the simulator XPC bridge before invoking
// them. Missing selectors abort the guest compositor, even with no apps open.
static int checkSimulatorLibrary(id<RNSimulatorLibrary> library) {
    Method setter = class_getInstanceMethod([library class], @selector(setOverrideTriple:));
    Method getter = class_getInstanceMethod([library class], @selector(overrideTriple));
    CHECK(setter && !strcmp(method_getTypeEncoding(setter), "v24@0:8@16"));
    CHECK(getter && !strcmp(method_getTypeEncoding(getter), "@16@0:8"));
    CHECK(!library.overrideTriple);
    NSString *triple = @"air64-apple-ios26.0.0-simulator";
    NSMutableString *input = [triple mutableCopy];
    library.overrideTriple = input;
    [input appendString:@" mutated"];
    CHECK([library.overrideTriple isEqual:triple]);
    return 0;
}

@protocol RNLabelAccess <NSObject>
@property (atomic, copy) NSString *label;
@end

static int checkLabels(void) {
    for (NSString *name in @[@"RedNaviM2VLibrary", @"RedNaviM2VFunction", @"RedNaviM2VTexture",
            @"RedNaviM2VBuffer", @"RedNaviM2VHeap", @"RedNaviM2VSampler", @"RedNaviM2VComputeState",
            @"RedNaviM2VRenderState", @"RedNaviM2VDepthStencilState", @"RedNaviM2VQueue",
            @"RedNaviM2VCommandBuffer", @"RNM2VEvent", @"RNM2VSharedEvent",
            @"RedNaviM2VComputeEncoder", @"RedNaviM2VRenderEncoder", @"RedNaviM2VBlitEncoder"]) {
        id<RNLabelAccess> obj = [NSClassFromString(name) new];
        CHECK(obj && [obj respondsToSelector:@selector(setLabel:)] && [obj respondsToSelector:@selector(label)]);
        NSMutableString *original = [name mutableCopy];
        obj.label = original;
        [original appendString:@" changed"];
        CHECK([obj.label isEqual:name]);
        obj.label = nil;
        CHECK(!obj.label);
    }
    puts("labels: 16 Metal wrappers copy and clear labels");
    return 0;
}

static int checkLibrary(id<MTLDevice> device, NSString *file, NSString *entry) {
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithURL:[NSURL fileURLWithPath:file] error:&error];
    if (!library) NSLog(@"parse failed: %@", error);
    CHECK(library && !error);
    // 0.0.35 crashed here inside CA::OGL::new_metal_context.
    library.label = @"QuartzCore compositor";
    CHECK([library.label isEqual:@"QuartzCore compositor"] && library.device == device);
    CHECK(checkProtocol([library class], @protocol(MTLLibrary)));
    CHECK([library conformsToProtocol:@protocol(MTLLibrary)]);
    CHECK(library.type == MTLLibraryTypeExecutable && !library.installName);
    CHECK(!checkSimulatorLibrary((id)library));
    id<MTLFunction> function = [library newFunctionWithName:entry];
    CHECK([function respondsToSelector:NSSelectorFromString(@"bindings")]);
    [(id<RNSimulatorLibrary>)library setOverrideTriple:nil];
    CHECK(![(id<RNSimulatorLibrary>)library overrideTriple]);
    CHECK(function && [function.name isEqual:entry] && function.device == device);
    CHECK(checkProtocol([function class], @protocol(MTLFunction)));
    function.label = @"vertex";
    CHECK([function.label isEqual:@"vertex"] && ![function.label isEqual:library.label]);
    CHECK([library.functionNames containsObject:entry]);

    MTLFunctionDescriptor *desc = [MTLFunctionDescriptor functionDescriptor];
    desc.name = entry;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL success = NO;
    [library newFunctionWithDescriptor:desc completionHandler:^(id<MTLFunction> fn, NSError *err) {
        success = [fn.name isEqual:entry] && !err;
        dispatch_semaphore_signal(done);
    }];
    desc.name = @"missing_after_snapshot";
    CHECK(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC)) && success);
    [library newFunctionWithName:@"missing" constantValues:[MTLFunctionConstantValues new]
             completionHandler:^(id<MTLFunction> fn, NSError *err) {
        success = !fn && err.code == MTLLibraryErrorFunctionNotFound && [err.domain isEqual:MTLLibraryErrorDomain];
        dispatch_semaphore_signal(done);
    }];
    CHECK(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC)) && success);
    printf("library: %s parse, labels, function lookup, callbacks and ABI passed\n", entry.UTF8String);
    return 0;
}

@protocol RNStitchingInput <NSObject>
@property (nonatomic, readonly) dispatch_data_t stitchData;
@end

@protocol RNFunctionBindings <NSObject>
@property (nonatomic, copy) NSString *functionName;
@property (nonatomic, readonly) NSArray<id<MTLBinding>> *bindings;
@property (nonatomic, readonly) NSArray<id<MTLBinding>> *arguments;
@end

static int checkFunctionBindings(id<MTLDevice> device) {
    NSString *file = @"/System/Library/Frameworks/CoreDisplay.framework/Versions/A/Resources/default.metallib";
    id<MTLLibrary> library = [device newLibraryWithFile:file error:NULL];
    __weak id weakFunction;
    @autoreleasepool {
        id<RNFunctionBindings> fn = (id)[library newFunctionWithName:@"ViewportToNDC"];
        CHECK(fn);
        weakFunction = fn;
        NSArray<id<MTLBinding>> *expected = [library reflectionForFunctionWithName:@"ViewportToNDC"].bindings;
        CHECK(expected.count);
        NSMutableArray *replies = [NSMutableArray array];
        dispatch_apply(4, dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^(size_t i) {
            @autoreleasepool {
                NSArray *reply = i % 2 ? fn.arguments : fn.bindings;
                if (reply) @synchronized (replies) { [replies addObject:reply]; }
            }
        });
        CHECK(replies.count == 4);
        NSArray *next = fn.bindings;
        for (NSArray<id<MTLBinding>> *reply in replies) {
            CHECK(reply != next && reply.count == expected.count);
            for (NSUInteger i = 0; i < expected.count; ++i) {
                id<MTLBinding> a = reply[i], b = expected[i];
                CHECK(a != next[i] && [a.name isEqual:b.name] && a.index == b.index &&
                      a.type == b.type && a.access == b.access && a.used == b.used);
            }
        }
        // Exercise the adapter's internal entry setter and a failed query.
        fn.functionName = @"missing";
        CHECK(!fn.bindings && !fn.arguments);
        fn.functionName = @"ColorFill";
        CHECK(fn.bindings.count == [library reflectionForFunctionWithName:@"ColorFill"].bindings.count);
        fn.functionName = @"ViewportToNDC";
        CHECK(fn.arguments.count == expected.count);
    }
    CHECK(!weakFunction);
    puts("library: concurrent bindings, independent results, query recovery and function release passed");
    return 0;
}

// Supply an AIR file exporting a visible function to check the bytes that
// must survive until a later stitching request.
static int checkLibrarySnapshot(id<MTLDevice> device, NSString *visible) {
    NSString *source = visible ?: @"/System/Library/Frameworks/CoreDisplay.framework/Versions/A/Resources/default.metallib";
    NSData *original = [NSData dataWithContentsOfFile:source];
    CHECK(original.length > 8);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    CHECK([fm createDirectoryAtPath:dir withIntermediateDirectories:NO attributes:nil error:NULL]);
    @try {
        NSString *file = [dir stringByAppendingPathComponent:@"input.metallib"];
        NSString *link = [dir stringByAppendingPathComponent:@"linked.metallib"];
        NSString *missing = nil;
        NSError *error = nil;
        CHECK(![device newLibraryWithFile:missing error:&error] && error);
        CHECK(![device newLibraryWithFile:file error:NULL]);
        NSString *embeddedNUL = [NSString stringWithFormat:@"%@%Cextra", source, (unichar)0];
        CHECK(![device newLibraryWithFile:embeddedNUL error:NULL]);
        unichar invalid = 0xd800;
        NSString *illFormed = [source stringByAppendingString:[NSString stringWithCharacters:&invalid length:1]];
        CHECK(![device newLibraryWithFile:illFormed error:NULL]);
        CHECK([original writeToFile:file atomically:NO]);
        CHECK([fm createSymbolicLinkAtPath:link withDestinationPath:file error:NULL]);
        id<MTLLibrary> library;
        @autoreleasepool {
            error = nil;
            // A lexical system prefix is insufficient to trust this file.
            NSString *alias = [@"/System/Library/../.." stringByAppendingString:link];
            library = [device newLibraryWithFile:alias error:&error];
            CHECK(library && !error);
        }
        CHECK([[NSData data] writeToFile:file atomically:NO]);
        CHECK(![device newLibraryWithFile:link error:&error] && error);
        CHECK([[original subdataWithRange:NSMakeRange(0, 8)] writeToFile:file atomically:NO]);
        error = nil;
        CHECK(![device newLibraryWithFile:link error:&error] && error);
        CHECK([fm removeItemAtPath:file error:NULL]);
        CHECK(library.functionNames.count > 0);
        dispatch_data_t data = [(id<RNStitchingInput>)library stitchData];
        if (visible) {
            CHECK(data);
            const void *bytes = NULL;
            size_t length = 0;
            __attribute__((objc_precise_lifetime)) dispatch_data_t mapped = dispatch_data_create_map(data, &bytes, &length);
            CHECK(mapped && length == original.length && !memcmp(bytes, original.bytes, length));
        } else {
            CHECK(!data && [library newFunctionWithName:@"ViewportToNDC"]);
        }
    } @finally {
        [fm removeItemAtPath:dir error:NULL];
    }
    puts("library: file snapshot, symlink, missing, empty and truncated inputs passed");
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        alarm(45);
        CHECK(argc == 2 || argc == 3);
        NSBundle *bundle = [NSBundle bundleWithPath:@(argv[1])];
        CHECK([bundle loadAndReturnError:NULL]);
        id<MTLDevice> device = [NSClassFromString(@"RedNaviM2VDevice") new];
        CHECK(device);
        @try {
            CHECK(!checkFunctionBindings(device));
            CHECK(!checkLibrarySnapshot(device, nil));
            if (argc == 3) CHECK(!checkLibrarySnapshot(device, @(argv[2])));
            CHECK(!checkLibrary(device, @"/System/Library/Frameworks/QuartzCore.framework/Resources/default.metallib", @"fixed_vert_lph_spc"));
            CHECK(!checkLibrary(device, @"/System/Library/Frameworks/CoreDisplay.framework/Versions/A/Resources/default.metallib", @"ViewportToNDC"));
            CHECK(!checkLibrary(device, @"/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/SkyLightShaders.air64.metallib", @"UberCompositeFragment"));
            NSError *mpsErr = nil;
            id<MTLLibrary> mpsImg = [device newLibraryWithURL:[NSURL fileURLWithPath:@"/System/Library/Frameworks/MetalPerformanceShaders.framework/Versions/A/Frameworks/MPSImage.framework/Versions/A/Resources/default.metallib"] error:&mpsErr];
            CHECK(mpsImg && !mpsErr && mpsImg.functionNames.count > 1000);
            CHECK(!checkLabels());
        } @catch (NSException *e) {
            fprintf(stderr, "%s: %s\n", e.name.UTF8String, e.reason.UTF8String);
            return 2;
        }
    }
    return 0;
}
