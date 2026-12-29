// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// Register a codec in ordinary login applications. This does not admit a
// client to the Metal device, and does not replace StarDesk's streaming path.
static inline bool rn_native_encoder_client(const char *name, uid_t real, uid_t effective,
                                            gid_t group, gid_t effectiveGroup) {
    if (!name || !*name || real < 501 || real != effective || group != effectiveGroup) return false;
    const char *const excluded[] = {
        "WindowServer", "loginwindow", "SecurityAgent", "authorizationhost", "authd",
        "Dock", "SystemUIServer", "iconservicesagent", "VTEncoderXPCService",
        "VTDecoderXPCService", "StarDeskServer", "rn_stardesk_encoder_test"
    };
    for (size_t i = 0; i < sizeof(excluded) / sizeof(excluded[0]); ++i)
        if (!strcmp(name, excluded[i])) return false;
    return true;
}

static inline bool rn_native_encoder_enabled(void) {
    const char *enable = getenv("RN_VT_ENCODE_ENABLE");
    return !getenv("RN_VIDEO_DISABLE") && !getenv("RN_VT_NATIVE_DISABLE") &&
        !getenv("RN_VT_ENCODE_DISABLE") && (!enable || strcmp(enable, "0"));
}
