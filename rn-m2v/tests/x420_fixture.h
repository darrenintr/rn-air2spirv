#pragma once
#import "../plugin/x420.h"

// Synthetic input with the two active origins inside separate padded regions.
static inline IOSurfaceRef rn_x420_fixture(void) {
    NSArray *planes = @[
        @{(id)kIOSurfacePlaneWidth:@5632, (id)kIOSurfacePlaneHeight:@3524,
          (id)kIOSurfacePlaneBytesPerElement:@2, (id)kIOSurfacePlaneBytesPerRow:@11584,
          (id)kIOSurfacePlaneBase:@64, (id)kIOSurfacePlaneOffset:@822720,
          (id)kIOSurfacePlaneSize:@42513344},
        @{(id)kIOSurfacePlaneWidth:@2816, (id)kIOSurfacePlaneHeight:@1762,
          (id)kIOSurfacePlaneBytesPerElement:@4, (id)kIOSurfacePlaneBytesPerRow:@11584,
          (id)kIOSurfacePlaneBase:@42513408, (id)kIOSurfacePlaneOffset:@42919040,
          (id)kIOSurfacePlaneSize:@21245120}
    ];
    return IOSurfaceCreate((__bridge CFDictionaryRef)@{
        (id)kIOSurfaceWidth:@5632, (id)kIOSurfaceHeight:@3524,
        (id)kIOSurfacePixelFormat:@(0x78343230), (id)kIOSurfaceAllocSize:@63770368,
        (id)kIOSurfacePlaneInfo:planes
    });
}

// UHD layout with a leading border and row padding on both planes.
static inline IOSurfaceRef rn_x420_uhd_fixture(void) {
    NSArray *planes = @[
        @{(id)kIOSurfacePlaneWidth:@3840, (id)kIOSurfacePlaneHeight:@2160,
          (id)kIOSurfacePlaneBytesPerElement:@2, (id)kIOSurfacePlaneBytesPerRow:@8000,
          (id)kIOSurfacePlaneBase:@64, (id)kIOSurfacePlaneOffset:@568256,
          (id)kIOSurfacePlaneSize:@18416064},
        @{(id)kIOSurfacePlaneWidth:@1920, (id)kIOSurfacePlaneHeight:@1080,
          (id)kIOSurfacePlaneBytesPerElement:@4, (id)kIOSurfacePlaneBytesPerRow:@8000,
          (id)kIOSurfacePlaneBase:@18416128, (id)kIOSurfacePlaneOffset:@18696320,
          (id)kIOSurfacePlaneSize:@9200064}
    ];
    return IOSurfaceCreate((__bridge CFDictionaryRef)@{
        (id)kIOSurfaceWidth:@3840, (id)kIOSurfaceHeight:@2160,
        (id)kIOSurfacePixelFormat:@(0x78343230), (id)kIOSurfaceAllocSize:@27622144,
        (id)kIOSurfacePlaneInfo:planes
    });
}
