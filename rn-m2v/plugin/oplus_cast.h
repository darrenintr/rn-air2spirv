// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#include "signed_client.h"
#include <string.h>
#include <unistd.h>

#define RN_OPLUS_CAST_EXECUTABLE "/Applications/O+Connect.app/Contents/Resources/app_process/" \
                                "手机投屏.app/Contents/MacOS/手机投屏"

// O+Connect delegates mirroring to a separately signed AppKit executable.
// The Electron parent, its GPU helpers and a same-named copy are not clients.
static inline CFStringRef rn_oplus_cast_requirement(const char *path, uid_t uid, uid_t euid, uid_t owner) {
    if (owner < 501 || uid != owner || euid != owner || !path || strcmp(path, RN_OPLUS_CAST_EXECUTABLE))
        return NULL;
    return CFSTR("anchor apple generic and identifier \"com.oplus.Window\" "
                 "and certificate leaf[subject.OU] = \"4UW83339V3\" "
                 "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists");
}
