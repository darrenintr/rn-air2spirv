// SPDX-License-Identifier: BSD-3-Clause
// Admission without running StarDesk or loading an encoder or Metal device.
#import <Foundation/Foundation.h>
#include "../plugin/stardesk_client.h"
#include <assert.h>

static void checkEnvironment(void) {
    const char *disables[] = {"RN_VIDEO_DISABLE", "RN_VT_BRIDGE_DISABLE", "RN_VT_ENCODE_DISABLE"};
    for (size_t i = 0; i < sizeof(disables) / sizeof(disables[0]); ++i)
        assert(!unsetenv(disables[i]));
    assert(!unsetenv("RN_VT_ENCODE_ENABLE"));
    assert(rn_stardesk_environment_enabled());
    assert(!setenv("RN_VT_ENCODE_ENABLE", "0", 1));
    assert(!rn_stardesk_environment_enabled());
    assert(!setenv("RN_VT_ENCODE_ENABLE", "1", 1));
    assert(rn_stardesk_environment_enabled());
    for (size_t i = 0; i < sizeof(disables) / sizeof(disables[0]); ++i) {
        assert(!setenv(disables[i], "", 1));
        assert(!rn_stardesk_environment_enabled());
        assert(!unsetenv(disables[i]));
    }
    assert(rn_stardesk_environment_enabled());
}

static void checkSwitch(void) {
    char path[] = "/tmp/rn-stardesk-switch.XXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0 && !close(fd));
    assert(!rn_stardesk_switch_clear(path));
    char child[sizeof(path) + sizeof("/child")];
    snprintf(child, sizeof(child), "%s/child", path);
    assert(!rn_stardesk_switch_clear(child));
    assert(!unlink(path) && rn_stardesk_switch_clear(path));
    assert(!symlink(child, path));
    assert(!rn_stardesk_switch_clear(path));
    assert(!unlink(path));
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 1 || argc == 2);
        assert(!rn_stardesk_requirement(NULL, 501, 501, 501));
        assert(!rn_stardesk_requirement("StarDeskServer", 501, 501, 501));
        assert(!rn_stardesk_requirement("/tmp/StarDeskServer", 501, 501, 501));
        assert(!rn_stardesk_requirement("/Applications/StarDesk.app/Contents/MacOS/StarDesk", 501, 501, 501));
        assert(!rn_stardesk_requirement(RN_STARDESK_SERVER "2", 501, 501, 501));
        assert(!rn_stardesk_requirement(RN_STARDESK_SERVER, 0, 0, 0));
        assert(!rn_stardesk_requirement(RN_STARDESK_SERVER, 500, 500, 500));
        assert(!rn_stardesk_requirement(RN_STARDESK_SERVER, 502, 502, 501));
        assert(!rn_stardesk_requirement(RN_STARDESK_SERVER, 501, 502, 501));
        assert(!rn_stardesk_requirement(RN_STARDESK_SERVER, 502, 501, 501));
        CFStringRef spec = rn_stardesk_requirement(RN_STARDESK_SERVER, 501, 501, 501);
        assert(spec && !rn_process_satisfies_requirement(spec));
        SecRequirementRef requirement = NULL;
        assert(SecRequirementCreateWithString(spec, kSecCSDefaultFlags, &requirement) == errSecSuccess);
        if (argc == 2) {
            NSURL *url = [NSURL fileURLWithPath:@(argv[1])];
            SecStaticCodeRef code = NULL;
            assert(SecStaticCodeCreateWithPath((__bridge CFURLRef)url, kSecCSDefaultFlags, &code) == errSecSuccess);
            assert(SecStaticCodeCheckValidity(code, kSecCSDefaultFlags, requirement) == errSecSuccess);
            CFRelease(code);
        }
        CFRelease(requirement);
        checkEnvironment();
        checkSwitch();
        puts("StarDesk encoder admission tests passed");
    }
}
