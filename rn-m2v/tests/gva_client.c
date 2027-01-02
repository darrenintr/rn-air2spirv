// SPDX-License-Identifier: BSD-3-Clause
#include "../plugin/gva_client.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
    assert(rn_gva_owner(501, 501, 501, 20, 20));
    assert(!rn_gva_owner(0, 0, 0, 0, 0));
    assert(!rn_gva_owner(501, 502, 501, 20, 20));
    assert(!rn_gva_owner(502, 502, 501, 20, 20));
    assert(!rn_gva_owner(501, 501, 501, 20, 0));
    bool query = false;
    assert(!rn_gva_request());
    assert(!rn_gva_request_frame(RN_VT_IMAGE, "VTCompressionSessionCreate", &query));
    assert(!rn_gva_request_frame("/tmp/VideoToolbox", "VTCopyRenderIDArrayForIORegistryKey", &query));
    assert(!query);
    assert(!rn_gva_request_frame(RN_VT_IMAGE, "VTCopyRenderIDArrayForIORegistryKey", &query));
    assert(query);
    assert(!rn_gva_request_frame(RN_VT_IMAGE, "VTDecompressionSessionCreate", &query));
    assert(!rn_gva_request_frame(RN_VT_IMAGE, "VTCopyVideoEncoderList", &query));
    assert(rn_gva_request_frame(RN_VT_IMAGE, "VTCompressionSessionCreateWithOptions", &query));
    assert(rn_gva_request_frame(RN_VT_IMAGE, "VTCopySupportedPropertyDictionaryForEncoder", &query));
    char file[] = "/tmp/rn-gva.XXXXXXXX";
    int fd = mkstemp(file);
    assert(fd >= 0 && !fchmod(fd, 0600));
    if (getuid() >= 501) assert(rn_gva_opted_in(file, getuid()));
    assert(!rn_gva_opted_in(file, 0));
    assert(!fchmod(fd, 0644) && !rn_gva_opted_in(file, getuid()));
    assert(!fchmod(fd, 0600) && write(fd, "x", 1) == 1 && !rn_gva_opted_in(file, getuid()));
    close(fd);
    assert(!unlink(file) && !rn_gva_opted_in(file, getuid()));
    assert(!setenv("RN_VT_GVA_DISABLE", "1", 1) && !rn_gva_enabled());
    puts("GVA client policy passed");
}
