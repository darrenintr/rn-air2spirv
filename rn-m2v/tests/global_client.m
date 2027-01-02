// Desktop applications and sandboxed helpers. No system files or device calls.
#import "../plugin/global_client.h"
#include <assert.h>

static bool allowed(NSString *file, const char *name, bool on) {
    return rn_global_list(file.stringByDeletingLastPathComponent.fileSystemRepresentation,
                          file.fileSystemRepresentation, name, on, (RNVideoDecision){0}, NULL, 0);
}

static void writeText(NSString *file, NSString *text) {
    assert([text writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        NSString *root = @(argv[1]);
        NSString *file = [root stringByAppendingPathComponent:@"rednavi-deny"];
        const char *ordinary = "Unlisted Application";
        const char *helper = "Discord Helper";
        assert(rn_ordinary_client(ordinary, 501, 501, 20, 20, false));
        assert(rn_ordinary_client(helper, 502, 502, 20, 20, false));
        assert(!rn_ordinary_client(ordinary, 0, 0, 0, 0, false));
        assert(!rn_ordinary_client(helper, 501, 0, 20, 20, false));
        assert(!rn_ordinary_client(helper, 501, 501, 20, 0, false));
        assert(!rn_ordinary_client(helper, 501, 501, 20, 20, true));
        for (NSString *name in @[@"WindowServer", @"loginwindow", @"efilogin-helper", @"Installer Progress",
                                 @"SecurityAgent", @"VTDecoderXPCService", @"VTEncoderXPCService", @"simctl",
                                 @"SimMetalHost", @"SimRenderServer", @"iconservicesagent", @"手机投屏",
                                 @"StarDeskServer", @"avconferenced", @"rn_m2v_plugin_test"])
            assert(!rn_ordinary_client(name.UTF8String, 501, 501, 20, 20, false));

        // Match the exact bytes and file metadata emitted by video_policy.py.
        static const RNExclusion denied[] = {RN_GLOBAL_DENY_DIGESTS};
        static const RNExclusion negative[] = {RN_GLOBAL_ON_DIGESTS};
        struct stat dir, st;
        assert(!lstat(root.fileSystemRepresentation, &dir));
        assert(!lstat(file.fileSystemRepresentation, &st));
        RNVideoDecision decision = RN_GLOBAL_DENY;
        size_t count = sizeof denied / sizeof *denied;
        assert(count == 2 && sizeof negative / sizeof *negative == 1);
        assert(!rn_snapshot_allows(helper, decision, &dir, &st, denied, count));
        assert(!rn_snapshot_allows("測試程式", decision, &dir, &st, denied, count));
        assert(rn_snapshot_allows(ordinary, decision, &dir, &st, denied, count));
        assert(!allowed(file, helper, false) && !allowed(file, "測試程式", false));
        assert(allowed(file, ordinary, false) && allowed(file, "Discord", false));
        NSString *on = [root stringByAppendingPathComponent:@"rednavi-on"];
        struct stat onst;
        assert(!lstat(on.fileSystemRepresentation, &onst));
        assert(!rn_snapshot_allows(helper, (RNVideoDecision)RN_GLOBAL_ON, &dir, &onst, negative, 1));
        assert(rn_snapshot_allows(ordinary, (RNVideoDecision)RN_GLOBAL_ON, &dir, &onst, negative, 1));
        assert(!allowed(on, helper, true) && allowed(on, ordinary, true));
        writeText(file, @"Unlisted Application\n");
        assert(!lstat(file.fileSystemRepresentation, &st));
        assert(!rn_snapshot_allows(ordinary, decision, &dir, &st, denied, count));
        assert(!allowed(file, ordinary, false) && allowed(file, helper, false));
        writeText(file, @" # comment\r\n * # all\n");
        assert(!allowed(file, ordinary, false) && allowed(file, ordinary, true));
        writeText(file, @"!*\n");
        assert(!allowed(file, ordinary, true));
        writeText(file, @"!\n");
        assert(!allowed(file, ordinary, true));
        writeText(file, [@"a" stringByPaddingToLength:32769 withString:@"a" startingAtIndex:0]);
        assert(!allowed(file, ordinary, false));
        assert([[NSData dataWithBytes:"x\0z" length:3] writeToFile:file atomically:YES]);
        assert(!unlink(file.fileSystemRepresentation));
        assert(allowed(file, helper, false));
        assert(!symlink(on.fileSystemRepresentation, file.fileSystemRepresentation));
        assert(!allowed(file, ordinary, false));
        puts("Global Metal and VCN client, live exclusions and sandbox snapshot tests passed");
    }
}
