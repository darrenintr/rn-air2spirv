// Desktop clients are selected before class registration and device creation.
// Device methods are the typed implementations of RedNaviM2VDevice, not a second
// Metal frontend. Their only access to device state is through -rnHandle.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import "rn_m2v.h"
#ifdef RN_M2V_FX314
#import "fx314.h"
#endif
#ifdef RN_M2V_DCN_TARGETS
#import "target_output.h"
#endif

#include <dlfcn.h>
#include <unistd.h>
#include <os/log.h>
#ifdef RN_M2V_DESKTOP
#include "game_client.h"
#ifdef RN_M2V_GAME_APPS
#include "rn_game_app.h"
#include "rn_game_controls.h"
#endif
#import <IOKit/IOKitLib.h>
#include <mach-o/dyld.h>
#include <sys/stat.h>
#endif

int rn_probe_admitted(void) {
    const char *name = getprogname();
    return name && (!strcmp(name, "rn_m2v_plugin_test") || !strcmp(name, "rn_m2v_ws_probe") ||
                    !strcmp(name, "rn_m2v_ws_compositor"));
}

#ifdef RN_M2V_DESKTOP
static BOOL systemCompositor(void) {
    char executable[PATH_MAX];
    uint32_t size = sizeof executable;
    struct stat actual, expected;
    if (_NSGetExecutablePath(executable, &size) || stat(executable, &actual) ||
        stat("/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer", &expected) ||
        actual.st_dev != expected.st_dev || actual.st_ino != expected.st_ino) return NO;
    // Respect the existing kill switch. File errors other than absence also deny.
    if (!lstat("/Users/Shared/rednavi-off", &actual) || errno != ENOENT) return NO;
    return YES;
}

static BOOL excluded(NSString *path, NSString *entry) {
    if (access(path.fileSystemRepresentation, F_OK)) return errno != ENOENT;
    NSString *list = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (!list) return YES;
    for (NSString *line in [list componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *value = [[line componentsSeparatedByString:@"#"].firstObject stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([value isEqualToString:entry]) return YES;
    }
    return NO;
}

#include "global_client.h"
#include <crt_externs.h>

static const char *clientExecutable(void) {
    static char path[PATH_MAX];
    static const char *name;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        uint32_t size = sizeof path;
        if (_NSGetExecutablePath(path, &size)) return;
        const char *sep = strrchr(path, '/');
        name = sep ? sep + 1 : path;
    });
    return name;
}

static RNAppOptions appOptions(void) {
    static RNAppOptions options;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        options = rn_app_options(*_NSGetArgc(), *_NSGetArgv());
    });
    return options;
}

static BOOL gateTwo(io_service_t port) {
    if (!port || !IOObjectConformsTo(port, "RedNaviAccel2")) return NO;
    id gate = CFBridgingRelease(IORegistryEntryCreateCFProperty(port, CFSTR("RedNaviMetalGate"), NULL, 0));
    return [gate isKindOfClass:NSNumber.class] && [gate isEqualToNumber:@2];
}

// Class discovery and direct decoder registration have no supplied port.
// Revalidate the actual port again when Metal creates the device.
static BOOL currentGateTwo(void) {
    io_service_t port = IOServiceGetMatchingService(0, IOServiceMatching("RedNaviAccel2"));
    if (!port) return NO;
    BOOL allowed = gateTwo(port);
    IOObjectRelease(port);
    return allowed;
}

static BOOL nativePlayer(void);

static BOOL ordinaryApp(void) {
    const char *name = clientExecutable();
    if (!rn_ordinary_client(name, getuid(), geteuid(), getgid(), getegid(), issetugid()) ||
        !appOptions().metal) return NO;
    if (!strcmp(name, "RobloxPlayer")) return nativePlayer();
#ifdef RN_M2V_GAME_APPS
    if (rn_native_game_name() && !rn_game_clear("/Users/Shared/rednavi-games-off")) return NO;
#endif
    if (rn_chrome_helper(name)) {
        struct stat st;
        if (!appOptions().gpu || !lstat("/Users/Shared/rednavi-chrome-off", &st) || errno != ENOENT)
            return NO;
    }
    return YES;
}

#ifdef RN_M2V_VCN
static void videoDiagnostic(const char *stage) {
    if (getenv("RN_M2V_DIAGNOSTICS")) fprintf(stderr, "rn-m2v video: %s\n", stage);
}

// Dedicated services also require their signed group decision. A change
// invalidates that decision even if the generic policy still allows them.
static inline BOOL __attribute__((unused)) unchangedPolicy(const char *path, RNVideoDecision v) {
    struct stat dir, st;
    if (lstat(path, &st)) return errno == ENOENT && !v.ino;
    return !lstat("/Users/Shared", &dir) && rn_policy_matches(v, &dir, &st);
}

#if defined(RN_M2V_GVA_UID) && RN_M2V_GVA_UID >= 501
#include "gva_client.h"
#include "rn_vt_accelerator.h"
#include "native_encoder_client.h"
#include <libproc.h>

// Never admit an unrelated binary by the service's basename. Verify the
// running executable on the read-only system volume, as well as the signed
// build's user and control-file snapshot. No VT registration in the service.
static BOOL gvaService(void) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    struct stat st;
    return proc_pidpath(getpid(), path, sizeof(path)) > 0 && !strcmp(path, RN_VT_SERVICE) &&
           !lstat(path, &st) && S_ISREG(st.st_mode) && !st.st_uid && !(st.st_mode & 022);
}

static BOOL gvaControls(void) {
    if (!rn_gva_owner(getuid(), geteuid(), RN_M2V_GVA_UID, getgid(), getegid()) ||
        issetugid() || !rn_gva_enabled()) return NO;
    const char *stops[] = {"/Users/Shared/rednavi-off", "/Users/Shared/rednavi-vt-encoder-off",
                           "/Users/Shared/rednavi-gva-off"};
    struct stat st;
    for (unsigned i = 0; i < sizeof(stops)/sizeof(*stops); ++i)
        if (!lstat(stops[i], &st) || errno != ENOENT) return NO;
    return unchangedPolicy("/Users/Shared/rednavi-deny", (RNVideoDecision)RN_GVA_DENY) &&
           unchangedPolicy("/Users/Shared/rednavi-on", (RNVideoDecision)RN_GVA_ON);
}

// Metal caches its device list for the life of the process. Decide at
// initial discovery, then recheck live controls before device creation.
static BOOL gvaClient(void) {
    static dispatch_once_t once;
    static BOOL service, client;
    dispatch_once(&once, ^{
        const char *name = clientExecutable();
        if (!name) return;
        if (!strcmp(name, "VTEncoderXPCService")) {
            service = gvaService();
            if (!service || !gvaControls())
                os_log(OS_LOG_DEFAULT, "rn-m2v: GVA service inactive, identity %d", (int)service);
            return;
        }
        if (!rn_native_encoder_client(name, getuid(), geteuid(), getgid(), getegid()) ||
            !rn_gva_opted_in("/Users/Shared/rednavi-gva-encode-on", RN_M2V_GVA_UID) ||
            !gvaControls() || !rn_gva_request()) return;
        NSString *app = [NSString stringWithUTF8String:name];
        client = app && !excluded(@"/Users/Shared/rednavi-deny", app) &&
                 !excluded(@"/Users/Shared/rednavi-on", [@"!" stringByAppendingString:app]);
    });
    if (!(service || client) || !gvaControls() ||
        !rn_gva_opted_in("/Users/Shared/rednavi-gva-service-on", RN_M2V_GVA_UID)) return NO;
    return service || rn_gva_opted_in("/Users/Shared/rednavi-gva-encode-on", RN_M2V_GVA_UID);
}

static BOOL gvaAccelerator(unsigned port) {
    id enabled = CFBridgingRelease(IORegistryEntryCreateCFProperty(port, CFSTR("RedNaviVAEncodeTest"), NULL, 0));
    id bundle = CFBridgingRelease(IORegistryEntryCreateCFProperty(port, CFSTR("IODVDBundleName"), NULL, 0));
    return [enabled isEqual:@YES] && [bundle isEqual:@"RedNaviVADriver"];
}

// MTLIOAccelDevice defaults to BuiltIn on this PCIe desktop. VT exports
// the accelerator's registry ID for a slotted device. Restrict the slot
// correction to the paired RX 7600 during an admitted GVA session.
static char gvaSlotKey;
static BOOL gvaSlot(unsigned port, uint64_t identifier) {
    if (!gvaAccelerator(port) || !identifier || rn_vt_paired_accelerator(true) != identifier) return NO;
    io_registry_entry_t pci = IO_OBJECT_NULL;
    if (IORegistryEntryGetParentEntry(port, kIOServicePlane, &pci) != KERN_SUCCESS) return NO;
    id builtIn = CFBridgingRelease(IORegistryEntryCreateCFProperty(pci, CFSTR("built-in"), NULL, 0));
    id tunnel = CFBridgingRelease(IORegistryEntryCreateCFProperty(pci, CFSTR("IOPCITunnelled"), NULL, 0));
    IOObjectRelease(pci);
    return [builtIn isKindOfClass:NSData.class] && [(NSData *)builtIn length] == 1 &&
           *(const uint8_t *)[(NSData *)builtIn bytes] == 0 && (!tunnel || [tunnel isEqual:@NO]);
}

static MTLDeviceLocation gvaLocation(id obj, SEL cmd) {
    Class base = objc_getClass("MTLIOAccelDevice");
    MTLDeviceLocation (*inherited)(id, SEL) = (void *)class_getMethodImplementation(base, cmd);
    MTLDeviceLocation location = inherited(obj, cmd);
    if (location == MTLDeviceLocationBuiltIn && objc_getAssociatedObject(obj, &gvaSlotKey))
        return MTLDeviceLocationSlot;
    return location;
}
#endif

static BOOL videoAllowed(void) {
    if (!ordinaryApp() || !appOptions().decoder || !rn_global_controls(clientExecutable()) ||
        getenv("RN_VIDEO_DISABLE") || getenv("RN_VT_BRIDGE_DISABLE")) return NO;
    const char *flag = getenv("RN_VT_DECODER_REGISTER");
    if (flag && !strcmp(flag, "0")) return NO;
    struct stat st;
    return lstat("/Users/Shared/rednavi-vt-decoder-off", &st) && errno == ENOENT;
}

#if defined(RN_M2V_ICON_UID) && RN_M2V_ICON_UID >= 501
// A signed build may opt in exactly one login user's icon renderer. The
// system instance, Dock itself and arbitrary programs with the same name
// stay outside this path. No display targets or video decoder registration.
static BOOL userIconRenderer(void) {
    if (getuid() != RN_M2V_ICON_UID || geteuid() != RN_M2V_ICON_UID ||
        strcmp(clientExecutable(), "iconservicesagent")) return NO;
    static const char expected[] = "/System/Library/CoreServices/iconservicesagent";
    char path[PATH_MAX];
    uint32_t size = sizeof path;
    struct stat st;
    if (_NSGetExecutablePath(path, &size) || strcmp(path, expected) ||
        lstat(expected, &st) || !S_ISREG(st.st_mode) || st.st_uid != 0 || (st.st_mode & 022))
        return NO;
    if (!lstat("/Users/Shared/rednavi-off", &st) || errno != ENOENT ||
        !lstat("/Users/Shared/rednavi-icons-off", &st) || errno != ENOENT) return NO;
    return unchangedPolicy("/Users/Shared/rednavi-deny", (RNVideoDecision)RN_ICON_DENY) &&
           unchangedPolicy("/Users/Shared/rednavi-on", (RNVideoDecision)RN_ICON_ON);
}
#endif

#if defined(RN_M2V_SIM_UID) && RN_M2V_SIM_UID >= 501
#include "simulator_client.h"
// Recheck disable switches and the signed control-file snapshot on each
// device admission. Only the identity of the running image is immutable.
static BOOL simulatorIdentity(BOOL *isDiscovery, BOOL *isHost) {
    static BOOL verified, discovery, host;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char path[PATH_MAX];
        uint32_t size = sizeof path;
        if (!_NSGetExecutablePath(path, &size)) {
            discovery = !strcmp(path, RN_SIM_DISCOVERY);
            host = !strcmp(path, RN_SIM_METAL_HOST);
            verified = rn_process_satisfies_requirement(rn_sim_requirement(path, getuid(), geteuid(), RN_M2V_SIM_UID));
        }
    });
    if (isDiscovery) *isDiscovery = discovery;
    if (isHost) *isHost = host;
    return verified && getuid() == RN_M2V_SIM_UID && geteuid() == RN_M2V_SIM_UID;
}

// This is an immutable capability of an already admitted device. It never
// grants device access or alters admission when a live switch changes.
BOOL rn_sim_metal_host(void) {
    BOOL host;
    return simulatorIdentity(NULL, &host) && host;
}

static BOOL simulatorWorker(void) {
    BOOL discovery;
    if (!simulatorIdentity(&discovery, NULL)) return NO;
    struct stat st;
    if (!lstat("/Users/Shared/rednavi-off", &st) || errno != ENOENT ||
        !lstat("/Users/Shared/rednavi-simulator-off", &st) || errno != ENOENT) return NO;
    if (discovery && !rn_sim_discovery_opted_in("/Users/Shared/rednavi-simulator-metal-on", RN_M2V_SIM_UID))
        return NO;
    return unchangedPolicy("/Users/Shared/rednavi-deny", (RNVideoDecision)RN_SIM_DENY) &&
           unchangedPolicy("/Users/Shared/rednavi-on", (RNVideoDecision)RN_SIM_ON);
}
#endif

#if defined(RN_M2V_OPLUS_UID) && RN_M2V_OPLUS_UID >= 501
#include "oplus_cast.h"

// Odmf checks MTLCopyAllDevices during view construction, before any frame
// or decoder exists. Admit the cast process at initial device discovery.
static BOOL oplusCastMetal(void) {
    static dispatch_once_t once;
    static BOOL signedCast;
    dispatch_once(&once, ^{
        char path[PATH_MAX];
        uint32_t size = sizeof path;
        if (_NSGetExecutablePath(path, &size)) return;
        CFStringRef spec = rn_oplus_cast_requirement(path, getuid(), geteuid(), RN_M2V_OPLUS_UID);
        if (spec) signedCast = rn_process_satisfies_requirement(spec);
    });
    if (!signedCast || getuid() != RN_M2V_OPLUS_UID || geteuid() != RN_M2V_OPLUS_UID ||
        getgid() != getegid() || issetugid() || getenv("RN_VIDEO_DISABLE")) return NO;
    struct stat st;
    if (!lstat("/Users/Shared/rednavi-off", &st) || errno != ENOENT ||
        !lstat("/Users/Shared/rednavi-oplus-cast-off", &st) || errno != ENOENT) return NO;
    return unchangedPolicy("/Users/Shared/rednavi-deny", (RNVideoDecision)RN_OPLUS_DENY) &&
           unchangedPolicy("/Users/Shared/rednavi-on", (RNVideoDecision)RN_OPLUS_ON);
}
#endif

#if defined(RN_M2V_STARDESK_UID) && RN_M2V_STARDESK_UID >= 501
#include "stardesk_client.h"

// A real stream may need CVMetalTextureCache before the first VT session.
// Startup capability tests can encode synthetic buffers without this step.
static BOOL starDeskClient(void) {
    uid_t uid = getuid(), euid = geteuid();
    if (uid != RN_M2V_STARDESK_UID || euid != RN_M2V_STARDESK_UID) return NO;
    char path[PATH_MAX];
    uint32_t size = sizeof path;
    if (_NSGetExecutablePath(path, &size)) return NO;
    CFStringRef requirement = rn_stardesk_requirement(path, uid, euid, RN_M2V_STARDESK_UID);
    if (!requirement || getenv("RN_VIDEO_DISABLE") ||
        !rn_stardesk_switch_clear("/Users/Shared/rednavi-off") ||
        !rn_stardesk_switch_clear("/Users/Shared/rednavi-stardesk-off") ||
        !unchangedPolicy("/Users/Shared/rednavi-deny", (RNVideoDecision)RN_STARDESK_DENY) ||
        !unchangedPolicy("/Users/Shared/rednavi-on", (RNVideoDecision)RN_STARDESK_ON)) return NO;
    static dispatch_once_t once;
    static BOOL verified;
    dispatch_once(&once, ^{ verified = rn_process_satisfies_requirement(requirement); });
    return verified;
}

static BOOL starDeskMetal(void) {
    return starDeskClient() && rn_stardesk_switch_clear("/Users/Shared/rednavi-stardesk-metal-off");
}

void rn_m2v_note_stream_surface(unsigned long width, unsigned long height, unsigned long format) {
    if (starDeskMetal())
        os_log(OS_LOG_DEFAULT, "rn-m2v: StarDesk first Metal surface %lux%lu fmt=%lu", width, height, format);
}

static void registerStarDeskEncoder(void) {
    if (!starDeskClient() || !rn_stardesk_environment_enabled() ||
        !rn_stardesk_switch_clear("/Users/Shared/rednavi-vt-encoder-off")) return;

    Dl_info image = {0};
    if (!dladdr((const void *)registerStarDeskEncoder, &image) || !image.dli_fname || image.dli_fname[0] != '/') {
        os_log_error(OS_LOG_DEFAULT, "rn-m2v: could not locate the StarDesk encoder module directory");
        return;
    }
    NSString *dir = [@(image.dli_fname) stringByDeletingLastPathComponent];
    NSString *module = [dir stringByAppendingPathComponent:@"librn_venc.dylib"];
    // The process-local encoder factory remains registered for this process.
    void *lib = dlopen(module.fileSystemRepresentation, RTLD_LOCAL | RTLD_NOW | RTLD_FIRST);
    if (!lib) {
        os_log_error(OS_LOG_DEFAULT, "rn-m2v: StarDesk encoder module unavailable: %{public}s", dlerror());
        return;
    }
    OSStatus (*start)(void) = dlsym(lib, "RedNaviVTRegisterEncoders");
    if (!start) {
        os_log_error(OS_LOG_DEFAULT, "rn-m2v: StarDesk encoder registration entry point unavailable");
        return;
    }
    OSStatus result = start();
    if (result)
        os_log_error(OS_LOG_DEFAULT, "rn-m2v: StarDesk encoder registration failed (%d)", (int)result);
    else
        os_log(OS_LOG_DEFAULT, "rn-m2v: StarDesk encoder registered");
}
#endif

#if defined(RN_M2V_NATIVE_ENCODERS)
#include "native_encoder_client.h"

#if defined(RN_M2V_SIDECAR_UID) && RN_M2V_SIDECAR_UID >= 501
// avconferenced cannot read the shared control lists. As with the other
// sandboxed clients, use a signed decision scoped to this specific service.
// Any policy change or failed metadata check invalidates the decision.
static BOOL sidecarEncoderAllowed(const char *path, uid_t real, uid_t effective) {
    struct stat exe;
    if (real != RN_M2V_SIDECAR_UID || effective != real ||
        !path || strcmp(path, "/usr/libexec/avconferenced") ||
        lstat(path, &exe) || !S_ISREG(exe.st_mode) || exe.st_uid || (exe.st_mode & 022))
        return NO;
    return unchangedPolicy("/Users/Shared/rednavi-deny", (RNVideoDecision)RN_SIDECAR_DENY) &&
           unchangedPolicy("/Users/Shared/rednavi-on", (RNVideoDecision)RN_SIDECAR_ON);
}
#endif

static BOOL nativeEncoderAllowed(void) {
    const char *name = clientExecutable();
    if (!rn_native_encoder_client(name, getuid(), geteuid(), getgid(), getegid()) ||
        !rn_native_encoder_enabled() || issetugid()) return NO;
    struct stat st;
    const char *const stops[] = {"/Users/Shared/rednavi-off", "/Users/Shared/rednavi-vt-encoder-off",
                                 "/Users/Shared/rednavi-vt-native-off"};
    for (size_t i = 0; i < sizeof(stops) / sizeof(stops[0]); ++i)
        if (!lstat(stops[i], &st) || errno != ENOENT) return NO;
#if defined(RN_M2V_SIDECAR_UID) && RN_M2V_SIDECAR_UID >= 501
    if (!strcmp(name, "avconferenced")) {
        char path[PATH_MAX];
        uint32_t size = sizeof(path);
        BOOL allowed = !_NSGetExecutablePath(path, &size) &&
                       sidecarEncoderAllowed(path, getuid(), geteuid());
        if (!allowed)
            os_log_error(OS_LOG_DEFAULT, "rn-m2v: conference encoder inactive, identity or controls changed");
        return allowed;
    }
#endif
    NSString *client = [NSString stringWithUTF8String:name];
    return client && !excluded(@"/Users/Shared/rednavi-deny", client) &&
        !excluded(@"/Users/Shared/rednavi-on", [@"!" stringByAppendingString:client]);
}

// The loader owns an ObjC bundle, while VideoToolbox keeps the factory for
// the rest of this process. Pin the provider and resolve its own entry only.
static void registerNativeEncoders(NSString *resources) {
    NSString *provider = [resources stringByAppendingPathComponent:
        @"RedNaviVCNEncoder.bundle/Contents/MacOS/RedNaviVCNEncoder"];
    void *lib = dlopen(provider.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST);
    OSStatus (*start)(void) = lib ? dlsym(lib, "RedNaviVTRegisterEncoders") : NULL;
    OSStatus result = start ? start() : -12908;
#if defined(RN_M2V_SIDECAR_UID) && RN_M2V_SIDECAR_UID >= 501
    if (!strcmp(clientExecutable(), "avconferenced"))
        os_log(OS_LOG_DEFAULT, "rn-m2v: conference encoder registration %{public}d, provider loaded %{public}d",
               (int)result, (int)(lib != NULL));
#endif
    if (getenv("RN_M2V_DIAGNOSTICS"))
        fprintf(stderr, "rn-m2v native encoder registration %d\n", (int)result);
}

// An observer installed during NSBundle loading can miss that very load.
// Only publish factories when the client already links VideoToolbox. Do
// not enumerate codecs, create a session or wait on another queue here.
// The native provider has its own nonblocking recursion guard.
static void prepareNativeEncoders(void) {
    if (!dlsym(RTLD_DEFAULT, "VTRegisterVideoEncoderWithInfo") || !nativeEncoderAllowed()) return;
    Dl_info image = {0};
    if (!dladdr((const void *)prepareNativeEncoders, &image) || !image.dli_fname || image.dli_fname[0] != '/') return;
    NSString *mac = @(image.dli_fname).stringByDeletingLastPathComponent;
    NSString *resources = [mac.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Resources"];
    registerNativeEncoders(resources);
}
#endif

// The standalone VT test can register the decoders explicitly without a
// Metal device. The module owns process-lifetime VideoToolbox callbacks.
__attribute__((visibility("default"))) uint32_t RedNaviVTRegisterDecoders(void) {
    @autoreleasepool {
        if (!videoAllowed() || !currentGateTwo()) return 0;
    }
    static dispatch_once_t once;
    static uint32_t mask;
    dispatch_once(&once, ^{
        Dl_info image = {0};
        if (!dladdr((const void *)clientExecutable, &image) || !image.dli_fname || image.dli_fname[0] != '/') return;
        videoDiagnostic("opening decoder module");
        NSString *dir = [@(image.dli_fname) stringByDeletingLastPathComponent];
        NSString *module = [dir stringByAppendingPathComponent:@"librn_vcn.dylib"];
        void *lib = dlopen(module.fileSystemRepresentation, RTLD_LOCAL | RTLD_NOW | RTLD_FIRST);
        if (!lib) {
            os_log_error(OS_LOG_DEFAULT, "rn-m2v: VCN module unavailable: %{public}s", dlerror());
            return;
        }
        uint32_t (*start)(void) = dlsym(lib, "RedNaviVTRegisterDecoders");
        if (start && start != RedNaviVTRegisterDecoders) mask = start();
        videoDiagnostic(mask ? "hardware decoders registered" : "decoder unavailable");
        os_log(OS_LOG_DEFAULT, "rn-m2v: VideoToolbox registered VCN mask 0x%x", mask);
    });
    return mask;
}

static void scheduleVideoRegistration(void) {
    if (!videoAllowed()) return;
    // VT enumerates Metal drivers during its own registry initialization.
    // Never enter VT from this loader callback or wait for that queue here.
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool { (void)RedNaviVTRegisterDecoders(); }
        });
    });
}
#endif // RN_M2V_VCN
#endif // RN_M2V_DESKTOP

#ifdef RN_M2V_DESKTOP
static BOOL nativePlayer(void) {
    static dispatch_once_t once;
    static BOOL signedPlayer;
    dispatch_once(&once, ^{
        char path[PATH_MAX];
        uint32_t size = sizeof path;
        if (!_NSGetExecutablePath(path, &size) && rn_player_path(path, geteuid()))
            signedPlayer = rn_signed_player();
    });
    if (!signedPlayer || !geteuid()) return NO;
    struct stat st;
    if (!lstat("/Users/Shared/rednavi-off", &st) || errno != ENOENT) return NO;
    return !excluded(@"/Users/Shared/rednavi-deny", @"RobloxPlayer") &&
           !excluded(@"/Users/Shared/rednavi-on", @"!RobloxPlayer");
}

// Preferences are per user and read once, outside the render loop. A
// preference never authorizes a process to open the device.
unsigned rn_player_options(void) {
    static dispatch_once_t once;
    static unsigned options;
    dispatch_once(&once, ^{
        if (!nativePlayer()) return;
#ifdef RN_M2V_FX314
        if (RNM2VFXClient()) return;
#endif
        const char *hud = getenv("MTL_HUD_ENABLED");
        if (hud && *hud && strcmp(hud, "0")) return;
        CFStringRef panel = CFSTR("org.rednavi.RedNaviPanel");
        if (CFPreferencesGetAppBooleanValue(CFSTR("RobloxImmediatePresent"), panel, NULL))
            options |= RNPlayerImmediate;
        if (CFPreferencesGetAppBooleanValue(CFSTR("RobloxPacingLog"), panel, NULL))
            options |= RNPlayerMeasure;
    });
    return options;
}

static BOOL desktopClient(void) {
    if (systemCompositor()) {
        return !excluded(@"/Users/Shared/rednavi-deny", @"WindowServer") &&
               !excluded(@"/Users/Shared/rednavi-on", @"!WindowServer");
    }
#if defined(RN_M2V_VCN) && defined(RN_M2V_STARDESK_UID) && RN_M2V_STARDESK_UID >= 501
    if (starDeskMetal()) return YES;
#endif
#if defined(RN_M2V_VCN) && defined(RN_M2V_ICON_UID) && RN_M2V_ICON_UID >= 501
    if (userIconRenderer()) return YES;
#endif
#if defined(RN_M2V_VCN) && defined(RN_M2V_SIM_UID) && RN_M2V_SIM_UID >= 501
    if (simulatorWorker()) return YES;
#endif
#if defined(RN_M2V_VCN) && defined(RN_M2V_OPLUS_UID) && RN_M2V_OPLUS_UID >= 501
    if (oplusCastMetal()) return YES;
#endif
    if (nativePlayer()) return YES;
#ifdef RN_M2V_GAME_APPS
    // Shared with Vulkan discovery. The signed game identity is immutable,
    // but the disable switches are rechecked for each device. This path
    // grants no compositor targets or player-specific timing preferences.
    NSString *game = rn_native_game_name();
    if (game) return rn_game_user_allows(game);
#endif
#ifdef RN_M2V_FX314
    if (RNM2VFXClient()) return YES;
#endif
    return NO;
}

static BOOL admittedClient(unsigned port) {
    if (!rn_global_controls(clientExecutable())) return NO;
    if (ordinaryApp() || desktopClient()) return YES;
#if defined(RN_M2V_VCN) && defined(RN_M2V_GVA_UID) && RN_M2V_GVA_UID >= 501
    if (gvaClient()) return !port || gvaAccelerator(port);
#endif
    return NO;
}
#endif

int rn_device_admitted(unsigned port) {
#ifdef RN_M2V_DESKTOP
    @autoreleasepool {
        return gateTwo(port) && admittedClient(port);
    }
#else
    (void)port;
    return rn_probe_admitted();
#endif
}

// Metal asks the dynamically registered class for its bundle, so calling
// +[NSBundle bundleForClass:] here would re-enter the same selector.
static NSBundle *deviceBundle(id cls, SEL cmd) {
    (void)cls; (void)cmd;
    Dl_info image = {0};
    if (!dladdr((const void *)deviceBundle, &image) || !image.dli_fname) return nil;
    NSString *path = [NSString stringWithUTF8String:image.dli_fname];
    return [NSBundle bundleWithPath:path.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent];
}

// RedNavi's macOS feature-profile ABI. _MTLDevice uses this during super init,
// before the per-device runtime handle exists.
static unsigned long long featureProfile(id obj, SEL cmd) {
    (void)obj; (void)cmd;
    return 10002ull;
}

@interface RedNaviM2VDevice : NSObject
- (instancetype)initWithAcceleratorPort:(unsigned)port;
- (rn_m2v_device *)rnHandle;
@end

static char ownerKey;
#ifdef RN_M2V_DESKTOP
static char registryKey;
static uint64_t registryID(id obj, SEL cmd) {
    (void)cmd;
    return [objc_getAssociatedObject(obj, &registryKey) unsignedLongLongValue];
}
#endif
static rn_m2v_device *handle(id obj, SEL sel) {
    (void)sel;
    return [(RedNaviM2VDevice *)objc_getAssociatedObject(obj, &ownerKey) rnHandle];
}

// Use an Objective-C method, not an untyped block IMP: init consumes its receiver
// and returns a retained object under ARC. Install with the SDK's method encoding.
@interface RNProbeInit : NSObject
@end
@implementation RNProbeInit
- (instancetype)initWithAcceleratorPort:(unsigned)port {
    // The framework calls -dealloc when an initializer returns nil. Its
    // superclass must first construct the dispatch objects that it releases.
    // No adapter, runtime or decoder is opened before the service check.
    Class base = objc_getClass("MTLIOAccelDevice");
    SEL init = @selector(initWithAcceleratorPort:);
    IMP imp = class_getMethodImplementation(base, init);
    typedef id __attribute__((ns_returns_retained)) (*SuperInit)(__attribute__((ns_consumed)) id, SEL, unsigned);
    self = ((SuperInit)imp)(self, init, port);
    if (!self) return nil;
    if (!rn_device_admitted(port)) {
        os_log_error(OS_LOG_DEFAULT, "rn-m2v: accelerator service or driver gate rejected");
        return nil;
    }
#ifdef RN_M2V_DESKTOP
    uint64_t identifier = 0;
    if (IORegistryEntryGetRegistryEntryID(port, &identifier) != KERN_SUCCESS || !identifier) return nil;
    objc_setAssociatedObject(self, &registryKey, @(identifier), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
#if defined(RN_M2V_VCN) && defined(RN_M2V_GVA_UID) && RN_M2V_GVA_UID >= 501
    if (!desktopClient() && gvaClient() && gvaSlot(port, identifier))
        objc_setAssociatedObject(self, &gvaSlotKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
#endif
#ifdef RN_M2V_VCN
    // Decoder registration has its own device and can proceed independently
    // of the graphics runtime once the actual service has passed admission.
    scheduleVideoRegistration();
#endif
#endif
    RedNaviM2VDevice *owner = [[RedNaviM2VDevice alloc] initWithAcceleratorPort:port];
    if (!owner) {
        os_log_error(OS_LOG_DEFAULT, "rn-m2v: runtime device creation failed");
        return nil;
    }
#if defined(RN_M2V_DESKTOP) && defined(RN_M2V_VCN)
#if defined(RN_M2V_OPLUS_UID) && RN_M2V_OPLUS_UID >= 501
    if (oplusCastMetal())
        os_log(OS_LOG_DEFAULT, "rn-m2v: O+Connect cast Metal device ready 0x%{public}llx",
               (unsigned long long)identifier);
#endif
#if defined(RN_M2V_GVA_UID) && RN_M2V_GVA_UID >= 501
    if (!desktopClient() && gvaClient())
        os_log(OS_LOG_DEFAULT, "rn-m2v: GVA Metal device ready 0x%llx", (unsigned long long)identifier);
#endif
#if defined(RN_M2V_SIM_UID) && RN_M2V_SIM_UID >= 501
    if (simulatorWorker()) os_log(OS_LOG_DEFAULT, "rn-m2v: Simulator worker ready");
#endif
#if defined(RN_M2V_ICON_UID) && RN_M2V_ICON_UID >= 501
    if (userIconRenderer()) os_log(OS_LOG_DEFAULT, "rn-m2v: user icon renderer ready");
#endif
#endif
#ifdef RN_M2V_DESKTOP
    if (systemCompositor()) {
        rn_m2v_compositor_mirrors([owner rnHandle]);
#ifdef RN_M2V_DCN_TARGETS
        RNM2VEnableTargets(self);
#endif
    }
#else
    const char *name = getprogname();
    if (name && !strcmp(name, "rn_m2v_ws_compositor"))
        rn_m2v_compositor_mirrors([owner rnHandle]);
#endif
    objc_setAssociatedObject(self, &ownerKey, owner, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
#if defined(RN_M2V_DESKTOP) && defined(RN_M2V_VCN) && defined(RN_M2V_STARDESK_UID) && RN_M2V_STARDESK_UID >= 501
    if (starDeskMetal()) os_log(OS_LOG_DEFAULT, "rn-m2v: StarDesk Metal device ready");
#endif
#ifdef RN_M2V_FX314
    if (RNM2VFXClient() && !RNM2VFXAttach(self, owner)) return nil;
#endif
    return self;
}
@end

__attribute__((constructor)) static void register_device(void) {
#ifdef RN_M2V_DESKTOP
    @autoreleasepool {
#if defined(RN_M2V_VCN) && defined(RN_M2V_STARDESK_UID) && RN_M2V_STARDESK_UID >= 501
        // Resolve the process-local encoder before the client probes VT.
        registerStarDeskEncoder();
#endif
#if defined(RN_M2V_VCN) && defined(RN_M2V_NATIVE_ENCODERS)
        prepareNativeEncoders();
#endif
        if (!admittedClient(0) || !currentGateTwo()) return;
    }
#else
    if (!rn_probe_admitted()) return;
#endif
    Class base = objc_getClass("MTLIOAccelDevice");
    SEL init = @selector(initWithAcceleratorPort:);
    if (!base || !class_getInstanceMethod(base, init)) return;
    Class probe = objc_allocateClassPair(base, "RedNaviMTLDevice", 0);
    if (!probe) return;
    class_addMethod(object_getClass(probe), sel_registerName("bundleForClass"), (IMP)deviceBundle, "@16@0:8");
    class_addMethod(probe, sel_registerName("featureProfile"), (IMP)featureProfile, "Q16@0:8");
#ifdef RN_M2V_DESKTOP
    class_addMethod(probe, @selector(registryID), (IMP)registryID, "Q16@0:8");
#if defined(RN_M2V_VCN) && defined(RN_M2V_GVA_UID) && RN_M2V_GVA_UID >= 501
    Method location = class_getInstanceMethod(base, @selector(location));
    if (location && !desktopClient() && gvaClient())
        class_addMethod(probe, @selector(location), (IMP)gvaLocation, method_getTypeEncoding(location));
#endif
#endif
    class_addProtocol(probe, @protocol(MTLDevice));
    Protocol *spi = objc_getProtocol("MTLDeviceSPI");
    if (spi) class_addProtocol(probe, spi);
    Method initializer = class_getInstanceMethod([RNProbeInit class], init);
    class_addMethod(probe, init, method_getImplementation(initializer), method_getTypeEncoding(initializer));
    Method getter = class_getInstanceMethod([RedNaviM2VDevice class], @selector(rnHandle));
    class_addMethod(probe, @selector(rnHandle), (IMP)handle, method_getTypeEncoding(getter));
    unsigned count = 0;
    Method *methods = class_copyMethodList([RedNaviM2VDevice class], &count);
    for (unsigned i = 0; i < count; i++) {
        SEL sel = method_getName(methods[i]);
        // Do not copy ivar accessors, ARC destruction or lifecycle methods.
        const char *name = sel_getName(sel);
        if (sel == init || sel == @selector(rnHandle) || !strcmp(name, "dealloc") || name[0] == '.') continue;
        class_addMethod(probe, sel, method_getImplementation(methods[i]), method_getTypeEncoding(methods[i]));
    }
    free(methods);
    objc_registerClassPair(probe);
}

#ifdef RN_M2V_DESKTOP
BOOL rn_m2v_chromium_gpu(void) { return appOptions().gpu; }
#ifdef RN_M2V_VCN
// Retain the Chrome-only diagnostic for older clients.
BOOL rn_m2v_chrome_client(void) {
    return rn_chrome_gpu(clientExecutable(), *_NSGetArgc(), *_NSGetArgv()) && videoAllowed();
}
#endif
#endif
