// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#include "signed_client.h"
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define RN_STARDESK_SERVER "/Applications/StarDesk.app/Contents/Helpers/StarDeskServer"

static inline CFStringRef rn_stardesk_requirement(const char *path, uid_t uid, uid_t euid, uid_t owner) {
    if (owner < 501 || uid != owner || euid != owner || !path || strcmp(path, RN_STARDESK_SERVER)) return NULL;
    return CFSTR("anchor apple generic and identifier \"com.stardesk.server\" "
                 "and certificate leaf[subject.OU] = \"M4X72S4D46\"");
}

static inline bool rn_stardesk_environment_enabled(void) {
    const char *enabled = getenv("RN_VT_ENCODE_ENABLE");
    return !getenv("RN_VIDEO_DISABLE") && !getenv("RN_VT_BRIDGE_DISABLE") &&
        !getenv("RN_VT_ENCODE_DISABLE") && (!enabled || strcmp(enabled, "0"));
}

static inline bool rn_stardesk_switch_clear(const char *path) {
    struct stat st;
    return lstat(path, &st) && errno == ENOENT;
}
