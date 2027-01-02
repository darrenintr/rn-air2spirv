// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#include <dlfcn.h>
#include <execinfo.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define RN_VT_IMAGE "/System/Library/Frameworks/VideoToolbox.framework/Versions/A/VideoToolbox"
#define RN_VT_SERVICE "/System/Library/Frameworks/VideoToolbox.framework/Versions/A/XPCServices/" \
                      "VTEncoderXPCService.xpc/Contents/MacOS/VTEncoderXPCService"

static inline bool rn_gva_owner(uid_t real, uid_t effective, uid_t owner, gid_t group, gid_t eg) {
    return owner >= 501 && real == owner && effective == owner && group == eg;
}

static inline bool rn_gva_enabled(void) {
    const char *enabled = getenv("RN_VT_ENCODE_ENABLE");
    return !getenv("RN_VIDEO_DISABLE") && !getenv("RN_VT_BRIDGE_DISABLE") &&
           !getenv("RN_VT_GVA_DISABLE") && !getenv("RN_VT_ENCODE_DISABLE") &&
           (!enabled || strcmp(enabled, "0"));
}

static inline bool rn_gva_opted_in(const char *path, uid_t owner) {
    struct stat st;
    return owner >= 501 && !lstat(path, &st) && S_ISREG(st.st_mode) &&
           st.st_uid == owner && (st.st_mode & 07777) == 0600 &&
           st.st_nlink == 1 && st.st_size == 0;
}

// The initial VT device query is synchronous on 25G429. Limit the pilot to
// that query inside an encoder request. A Metal-only or decoder-first load
// must retain the existing desktop policy. No addresses are persisted.
static inline bool rn_gva_request_frame(const char *image, const char *symbol, bool *query) {
    if (!image || strcmp(image, RN_VT_IMAGE) || !symbol) return false;
    if (!strcmp(symbol, "VTCopyRenderIDArrayForIORegistryKey")) *query = true;
    return *query && (!strcmp(symbol, "VTCompressionSessionCreate") ||
                      !strcmp(symbol, "VTCompressionSessionCreateWithOptions") ||
                      !strcmp(symbol, "VTCopySupportedPropertyDictionaryForEncoder"));
}

static inline bool rn_gva_request(void) {
    void *frames[48];
    int n = backtrace(frames, 48);
    bool query = false;
    for (int i = 0; i < n; ++i) {
        Dl_info info = {0};
        if (dladdr(frames[i], &info) && rn_gva_request_frame(info.dli_fname, info.dli_sname, &query))
            return true;
    }
    return false;
}
