#pragma once
#include <stdbool.h>
#include <string.h>
#ifdef __APPLE__
#include <stdint.h>
#include <sys/stat.h>

typedef struct {
    uint64_t parent_ino, ino, size, mtime, ctime, allow;
} RNVideoDecision;

// Compare the live device IDs with each other. APFS can assign another
// device number to the same volume on the next boot.
static inline bool rn_policy_matches(RNVideoDecision v, const struct stat *dir, const struct stat *st) {
    return v.allow && v.ino && S_ISDIR(dir->st_mode) && S_ISREG(st->st_mode) &&
        dir->st_dev == st->st_dev && dir->st_ino == v.parent_ino &&
        st->st_ino == v.ino && (uint64_t)st->st_size == v.size &&
        st->st_mtimespec.tv_sec * 1000000000ULL + st->st_mtimespec.tv_nsec == v.mtime &&
        st->st_ctimespec.tv_sec * 1000000000ULL + st->st_ctimespec.tv_nsec == v.ctime;
}
#endif

// The Chromium GPU process has the same role in Chrome, Electron and CEF.
// Its executable name is used for exclusions, never as proof of the role.
typedef struct {
    bool gpu, metal, decoder;
} RNAppOptions;

static inline RNAppOptions rn_app_options(int argc, char *const *argv) {
    RNAppOptions opts = {false, true, true};
    bool typed = false;
    for (int i = 1; argv && i < argc && argv[i]; ++i) {
        if (!strncmp(argv[i], "--type=", 7)) {
            const char *type = argv[i] + 7;
            if (typed || !strcmp(type, "renderer") || !strcmp(type, "utility") ||
                !strcmp(type, "zygote") || !strcmp(type, "broker"))
                return (RNAppOptions){false, false, false};
            // Ordinary command-line tools can use --type for their own data.
            opts.gpu = !strcmp(type, "gpu-process");
            typed = true;
        }
        if (!strcmp(argv[i], "--disable-gpu") || !strcmp(argv[i], "--use-gl=disabled"))
            return (RNAppOptions){false, false, false};
        if (!strcmp(argv[i], "--disable-accelerated-video-decode")) opts.decoder = false;
    }
    return opts;
}

static inline bool rn_chrome_helper(const char *name) {
    return name && (!strcmp(name, "Google Chrome Helper") ||
                    !strcmp(name, "Google Chrome Helper (GPU)") ||
                    !strcmp(name, "Google Chrome Helper (Aperitif GPU)") ||
                    !strcmp(name, "Google Chrome Helper (Aperitif)"));
}

static inline bool rn_chrome_gpu(const char *name, int argc, char *const *argv) {
    RNAppOptions opts = rn_app_options(argc, argv);
    return rn_chrome_helper(name) && opts.gpu && opts.decoder;
}
