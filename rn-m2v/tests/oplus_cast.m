// SPDX-License-Identifier: BSD-3-Clause
#include "../plugin/oplus_cast.h"
#import <Foundation/Foundation.h>
#include <assert.h>
#include <stdio.h>

int main(int argc, const char **argv) {
    @autoreleasepool {
        assert(argc == 1 || argc == 2);
        const char *paths[] = {NULL, "手机投屏", "/tmp/手机投屏",
            "/Applications/O+Connect.app/Contents/MacOS/O+Connect",
            "/Applications/O+Connect.app/Contents/Frameworks/O+Connect Helper (GPU).app/Contents/MacOS/O+Connect Helper (GPU)",
            RN_OPLUS_CAST_EXECUTABLE " Helper", "/tmp" RN_OPLUS_CAST_EXECUTABLE};
        for (size_t i = 0; i < sizeof(paths)/sizeof(paths[0]); ++i)
            assert(!rn_oplus_cast_requirement(paths[i], 501, 501, 501));
        assert(!rn_oplus_cast_requirement(RN_OPLUS_CAST_EXECUTABLE, 0, 0, 0));
        assert(!rn_oplus_cast_requirement(RN_OPLUS_CAST_EXECUTABLE, 500, 500, 500));
        assert(!rn_oplus_cast_requirement(RN_OPLUS_CAST_EXECUTABLE, 501, 502, 501));
        assert(!rn_oplus_cast_requirement(RN_OPLUS_CAST_EXECUTABLE, 502, 501, 501));
        assert(!rn_oplus_cast_requirement(RN_OPLUS_CAST_EXECUTABLE, 502, 502, 501));
        CFStringRef spec = rn_oplus_cast_requirement(RN_OPLUS_CAST_EXECUTABLE, 501, 501, 501);
        assert(spec && !rn_process_satisfies_requirement(spec));
        SecRequirementRef req = NULL;
        assert(SecRequirementCreateWithString(spec, kSecCSDefaultFlags, &req) == errSecSuccess);
        if (argc == 2) {
            assert(!strcmp(argv[1], RN_OPLUS_CAST_EXECUTABLE));
            for (NSString *path in @[@(argv[1]), @"/Applications/O+Connect.app"]) {
                NSURL *url = [NSURL fileURLWithPath:path];
                SecStaticCodeRef code = NULL;
                assert(SecStaticCodeCreateWithPath((__bridge CFURLRef)url, kSecCSDefaultFlags, &code) == errSecSuccess);
                OSStatus result = SecStaticCodeCheckValidity(code, kSecCSDefaultFlags, req);
                assert([path isEqualToString:@(argv[1])] ? result == errSecSuccess : result == errSecCSReqFailed);
                CFRelease(code);
            }
            puts("Installed O+Connect signature matched the cast helper only");
        }
        CFRelease(req);
        puts("O+Connect cast identity checks passed");
    }
}
