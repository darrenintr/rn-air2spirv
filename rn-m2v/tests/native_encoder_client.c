// SPDX-License-Identifier: BSD-3-Clause
#include "../plugin/native_encoder_client.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
    assert(rn_native_encoder_client("Video client", 501, 501, 20, 20));
    assert(rn_native_encoder_client("Second local user", 502, 502, 20, 20));
    assert(!rn_native_encoder_client(NULL, 501, 501, 20, 20));
    assert(!rn_native_encoder_client("client", 0, 0, 0, 0));
    assert(!rn_native_encoder_client("client", 501, 502, 20, 20));
    assert(!rn_native_encoder_client("client", 501, 501, 20, 0));
    assert(!rn_native_encoder_client("StarDeskServer", 501, 501, 20, 20));
    assert(!rn_native_encoder_client("VTEncoderXPCService", 501, 501, 20, 20));
    assert(!rn_native_encoder_client("WindowServer", 501, 501, 20, 20));
    const char *flags[] = {"RN_VIDEO_DISABLE", "RN_VT_NATIVE_DISABLE", "RN_VT_ENCODE_DISABLE"};
    for (unsigned i = 0; i < 3; ++i) unsetenv(flags[i]);
    unsetenv("RN_VT_ENCODE_ENABLE");
    assert(rn_native_encoder_enabled());
    for (unsigned i = 0; i < 3; ++i) {
        assert(!setenv(flags[i], "1", 1));
        assert(!rn_native_encoder_enabled());
        unsetenv(flags[i]);
    }
    assert(!setenv("RN_VT_ENCODE_ENABLE", "0", 1));
    assert(!rn_native_encoder_enabled());
    puts("Native encoder client policy passed");
}
