// Offscreen fixture. Pass the Vulkan loader and a CPU ICD explicitly.
#include "rn_m2v.h"
#include <pthread.h>
#include <stdatomic.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "line %d: %s (%s)\n", __LINE__, #expr, err); exit(1); } } while (0)
#define MIB (1024u * 1024u)
enum { N = 4096 };
static _Thread_local char err[512];
static rn_m2v_buffer *create(rn_m2v_device *d, size_t n) {
    rn_m2v_buffer *b = NULL;
    CHECK(!rn_m2v_buffer_new(d, n, &b, err, sizeof(err)) && b);
    return b;
}
static uint64_t quiet(rn_m2v_device *d) {
    CHECK(rn_m2v_wait_idle(d));
    for (int i = 0; i < 80; i++) {
        usleep(50000);
        if (rn_m2v_allocated_bytes(d) <= 32 * MIB) break;
    }
    return rn_m2v_allocated_bytes(d);
}
static void verify(rn_m2v_buffer *b, size_t n, unsigned char v) {
    const unsigned char *p = rn_m2v_buffer_contents(b);
    CHECK(p);
    for (size_t i = 0; i < n; i++) CHECK(p[i] == v);
}

static void *mixed(void *arg) {
    rn_m2v_device *d = arg;
    const size_t lens[] = {1, 255, 256, 257, 1024, 32768, 32769, 65535, 256 * 1024};
    enum { K = sizeof(lens)/sizeof(*lens) };
    for (unsigned round = 0; round < 32; round++) {
        rn_m2v_buffer *b[K];
        for (int i = 0; i < K; i++) {
            b[i] = create(d, lens[i]);
            verify(b[i], lens[i], 0);
            CHECK((rn_m2v_buffer_gpu_address(b[i]) & 255) == 0);
            memset(rn_m2v_buffer_contents(b[i]), 1 + round + i, lens[i]);
        }
        for (int i = K - 1; i >= 0; i--) {
            verify(b[i], lens[i], 1 + round + i);
            rn_m2v_buffer_release(b[i]);
        }
    }
    return NULL;
}

static rn_m2v_texture_desc bgra(unsigned width, unsigned height) {
    return (rn_m2v_texture_desc){ .texture_type=2, .pixel_format=80, .width=width, .height=height,
        .depth=1, .mipmap_level_count=1, .sample_count=1, .array_length=1, .usage=5 };
}
static void aliases(rn_m2v_device *d) {
    rn_m2v_queue *q = NULL;
    CHECK(!rn_m2v_queue_new(d, &q, err, sizeof(err)));
    rn_m2v_buffer *pad = create(d, 1);
    rn_m2v_buffer *src = create(d, 1024), *dst = create(d, 1024);
    memset(rn_m2v_buffer_contents(src), 0x73, 1024);
    rn_m2v_command *cmd = NULL;
    CHECK(!rn_m2v_command_new(q, &cmd, err, sizeof(err)));
    CHECK(!rn_m2v_blit_begin(cmd, err, sizeof(err)));
    CHECK(!rn_m2v_blit_copy_buffer_to_buffer(cmd, src, 0, dst, 0, 1024, err, sizeof(err)));
    rn_m2v_blit_end(cmd);
    rn_m2v_buffer_release(src);
    rn_m2v_buffer *late = create(d, 1024);
    memset(rn_m2v_buffer_contents(late), 0x2a, 1024);
    CHECK(!rn_m2v_command_commit(cmd, err, sizeof(err)));
    rn_m2v_command_release(cmd);
    verify(dst, 1024, 0x73);
    verify(late, 1024, 0x2a);
    verify(pad, 1, 0);
    rn_m2v_texture *t = NULL;
    rn_m2v_texture_desc desc = bgra(64, 4);
    CHECK(!rn_m2v_buffer_new_texture(d, dst, &desc, 0, 256, 0, &t, err, sizeof(err)));
    rn_m2v_buffer_release(dst);
    rn_m2v_buffer_release(pad);
    rn_m2v_buffer_release(late);
    rn_m2v_buffer *another = create(d, 1024);
    unsigned char readback[1024] = {0};
    CHECK(!rn_m2v_texture_get_bytes(t, readback, sizeof(readback), 256, 0, 0, 64, 4, err, sizeof(err)));
    for (int i = 0; i < 1024; i++) CHECK(readback[i] == 0x73);
    rn_m2v_texture_release(t);
    verify(another, 1024, 0);
    rn_m2v_buffer_release(another);
    rn_m2v_queue_release(q);
    puts("offset blit and texture outliving the buffer passed");
}

static atomic_uint released;
static void release_pages(void *p) {
    free(p);
    atomic_fetch_add(&released, 1);
}
static void *pages(size_t n) {
    void *p = NULL;
    CHECK(!posix_memalign(&p, 65536, n));
    memset(p, 0, n);
    return p;
}
static void imports(rn_m2v_device *d) {
    const unsigned len = 65536;
    for (unsigned i = 0; i < 128; i++) {
        void *p = pages(len);
        rn_m2v_buffer *b = NULL;
        CHECK(!rn_m2v_buffer_from_host_owned(d, p, len, p, release_pages, &b, err, sizeof(err)));
        CHECK(rn_m2v_buffer_contents(b) == p);
        rn_m2v_buffer_release(b);
        rn_m2v_texture *t = NULL;
        rn_m2v_texture_desc desc = bgra(128,128);
        p = pages(len);
        CHECK(!rn_m2v_texture_import_surface(d, 0, p, len, &desc, 0, 512, p, release_pages,
            NULL, &t, err, sizeof(err)));
        rn_m2v_texture_release(t);
        p = pages(len);
        CHECK(rn_m2v_buffer_from_host_owned(d, (char *)p + 1, len - 1, p, release_pages, &b, err, sizeof(err)) && !b);
        err[0] = 0;
    }
    quiet(d);
    for (int i = 0; i < 100 && atomic_load(&released) != 384; ++i) usleep(10000);
    printf("import callbacks=%u/384\n", atomic_load(&released));
    CHECK(atomic_load(&released) == 384);
}

static int other_owners(void *p) { (void)p; return 0; }
static void failed_bindings(rn_m2v_device *d) {
    unsigned start = atomic_load(&released);
    uint64_t before = quiet(d);
    enum { count = 12, len = 8 * MIB };
    for (unsigned i = 0; i < count; ++i) {
        void *p = pages(len);
        rn_m2v_texture_desc desc = bgra(1920,1080);
        rn_m2v_texture *t = NULL;
        // Valid host allocation, but no space for the image at this offset.
        CHECK(rn_m2v_texture_import_surface(d, 500+i, p, len, &desc, len, 7680, p,
            release_pages, other_owners, &t, err, sizeof(err)) && !t);
        if (!i) printf("rejected bind: %s\n", err);
        err[0] = 0;
    }
    uint64_t after = quiet(d);
    for (int i = 0; i < 100 && atomic_load(&released) != start + count; ++i) usleep(10000);
    printf("failed binds: before=%" PRIu64 " after=%" PRIu64 " released=%u/%u\n",
        before, after, atomic_load(&released)-start, count);
    CHECK(atomic_load(&released) == start + count);
    CHECK(after <= before + 32 * MIB);
}

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    rn_m2v_device *d = NULL;
    CHECK(!rn_m2v_open(argv[1], argv[2], NULL, &d, err, sizeof(err)));
    rn_m2v_buffer *live[N];
    uint64_t baseline = rn_m2v_allocated_bytes(d);
    uint64_t high = baseline;
    for (unsigned round = 0; round < 4; round++) {
        for (unsigned i = 0; i < N; i++) {
            live[i] = create(d, 1024);
            unsigned char *p = rn_m2v_buffer_contents(live[i]);
            CHECK(p && p[0] == 0 && p[1023] == 0);
            memset(p, (i % 251) + 1, 1024);
        }
        uint64_t now = rn_m2v_allocated_bytes(d);
        if (now > high) high = now;
        for (unsigned i = 0; i < N; i++) {
            unsigned char *p = rn_m2v_buffer_contents(live[i]);
            CHECK(p[0] == (i % 251) + 1 && p[1023] == p[0]);
            rn_m2v_buffer_release(live[i]);
        }
        uint64_t idle = quiet(d);
        printf("round=%u baseline=%" PRIu64 " live=%" PRIu64 " idle=%" PRIu64 " requested=%u\n", round, baseline, now, idle, N*1024);
        fflush(stdout);
        CHECK(idle <= baseline);
    }
    aliases(d);
    pthread_t threads[4];
    for (int i = 0; i < 4; i++) CHECK(!pthread_create(&threads[i], NULL, mixed, d));
    for (int i = 0; i < 4; i++) CHECK(!pthread_join(threads[i], NULL));
    puts("four concurrent allocation workers passed");
    imports(d);
    failed_bindings(d);
    CHECK(quiet(d) <= baseline);
    rn_m2v_close(d);
    CHECK(high <= baseline + 48 * MIB);
    return 0;
}
