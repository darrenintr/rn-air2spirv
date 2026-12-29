// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#include <Security/Security.h>
#include <stdbool.h>

static inline bool rn_process_satisfies_requirement(CFStringRef spec) {
    SecRequirementRef requirement = NULL;
    if (!spec || SecRequirementCreateWithString(spec, kSecCSDefaultFlags, &requirement) != errSecSuccess)
        return false;
    SecCodeRef code = NULL;
    bool matches = SecCodeCopySelf(kSecCSDefaultFlags, &code) == errSecSuccess &&
        SecCodeCheckValidity(code, kSecCSDefaultFlags, requirement) == errSecSuccess;
    if (code) CFRelease(code);
    CFRelease(requirement);
    return matches;
}
