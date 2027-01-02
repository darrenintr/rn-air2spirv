// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#import <Foundation/Foundation.h>
#include "video_client.h"
#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

#ifndef RN_GLOBAL_DENY
#define RN_GLOBAL_DENY {0}
#define RN_GLOBAL_ON {0}
#define RN_GLOBAL_DENY_DIGESTS
#define RN_GLOBAL_ON_DIGESTS
#endif

typedef unsigned char RNExclusion[CC_SHA256_DIGEST_LENGTH];

// Only an unchanged file can use the signed fallback. A wildcard was
// already folded into decision.allow when the profile was generated.
static inline bool rn_snapshot_allows(const char *name, RNVideoDecision decision,
                                      const struct stat *dir, const struct stat *file,
                                      const RNExclusion *entries, size_t count) {
    if (!rn_policy_matches(decision, dir, file)) return false;
    RNExclusion digest;
    CC_SHA256(name, (CC_LONG)strlen(name), digest);
    for (size_t i = 0; i < count; ++i)
        if (!memcmp(entries[i], digest, sizeof digest)) return false;
    return true;
}

// A readable live file takes precedence. Sandboxed GPU helpers may only
// stat it, so never treat a permission error as an empty exclusion list.
static inline bool rn_global_list(const char *directory, const char *path, const char *name,
                                  bool negativeOnly, RNVideoDecision decision,
                                  const RNExclusion *entries, size_t count) {
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    struct stat st, dir;
    if (fd < 0) {
        if (errno == ENOENT) return true;
        if (errno != EACCES && errno != EPERM) return false;
        if (lstat(path, &st)) return errno == ENOENT && !decision.ino;
        return !lstat(directory, &dir) && rn_snapshot_allows(name, decision, &dir, &st, entries, count);
    }
    bool valid = !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_size >= 0 && st.st_size <= 32768;
    NSMutableData *data = valid ? [NSMutableData dataWithLength:(NSUInteger)st.st_size + 1] : nil;
    valid = data && read(fd, data.mutableBytes, data.length) == st.st_size;
    // Reject a concurrent replacement or in-place edit, including a
    // same-length rewrite. A subsequent admission can read the new file.
    struct stat live;
    valid = valid && !lstat(path, &live) && st.st_dev == live.st_dev && st.st_ino == live.st_ino &&
        st.st_size == live.st_size && st.st_mtimespec.tv_sec == live.st_mtimespec.tv_sec &&
        st.st_mtimespec.tv_nsec == live.st_mtimespec.tv_nsec &&
        st.st_ctimespec.tv_sec == live.st_ctimespec.tv_sec && st.st_ctimespec.tv_nsec == live.st_ctimespec.tv_nsec;
    close(fd);
    if (!valid || memchr(data.bytes, 0, st.st_size)) return false;
    NSString *list = [[NSString alloc] initWithBytes:data.bytes length:st.st_size encoding:NSUTF8StringEncoding];
    if (!list) return false;
    for (NSString *line in [list componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *entry = [[line componentsSeparatedByString:@"#"].firstObject
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!entry.length) continue;
        if ([entry lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 127) return false;
        if ([entry hasPrefix:@"!"]) {
            while ([entry hasPrefix:@"!"]) entry = [entry substringFromIndex:1];
            entry = [entry stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (!entry.length) return false;
        } else if (negativeOnly) continue;
        if ([entry isEqualToString:@"*"] || !strcmp(entry.UTF8String, name)) return false;
    }
    return true;
}

static inline bool rn_global_controls(const char *name) {
    static const RNExclusion deny[] = {{0}, RN_GLOBAL_DENY_DIGESTS};
    static const RNExclusion on[] = {{0}, RN_GLOBAL_ON_DIGESTS};
    struct stat st;
    return name && *name && lstat("/Users/Shared/rednavi-off", &st) && errno == ENOENT &&
        rn_global_list("/Users/Shared", "/Users/Shared/rednavi-deny", name, false,
                       (RNVideoDecision)RN_GLOBAL_DENY, deny + 1, sizeof deny / sizeof *deny - 1) &&
        rn_global_list("/Users/Shared", "/Users/Shared/rednavi-on", name, true,
                       (RNVideoDecision)RN_GLOBAL_ON, on + 1, sizeof on / sizeof *on - 1);
}

// Services with dedicated controls must never fall through to general
// application admission after an identity, opt-in or exclusion check fails.
static inline bool rn_ordinary_client(const char *name, uid_t real, uid_t effective,
                                      gid_t group, gid_t eg, bool privileged) {
    if (!name || !*name || real < 501 || real != effective || group != eg || privileged) return false;
    const char *const reserved[] = {
        "WindowServer", "loginwindow", "SecurityAgent", "efilogin-helper", "Installer Progress",
        "authorizationhost", "authd", "simctl", "VTEncoderXPCService", "VTDecoderXPCService",
        "iconservicesagent", "SimMetalHost", "SimRenderServer", "com.apple.CoreSimulator.CoreSimulatorService",
        "StarDeskServer", "手机投屏", "avconferenced", "rn_m2v_plugin_test", "rn_m2v_ws_probe",
        "rn_m2v_ws_compositor"
    };
    for (size_t i = 0; i < sizeof reserved / sizeof *reserved; ++i)
        if (!strcmp(name, reserved[i])) return false;
    return true;
}
