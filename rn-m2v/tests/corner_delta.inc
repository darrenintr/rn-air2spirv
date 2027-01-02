// Use a full scissor except for the explicit sparse repair. Damage tracking cannot predict what a
// triangle will actually cover. Exercise the conditional GPU export with
// genuine LOAD/STORE draws, rotating slots and external host mutations.
static void deltaDraw(id<MTLRenderCommandEncoder> enc, id<MTLRenderPipelineState> pso,
                      unsigned x, unsigned y, unsigned w, unsigned h, unsigned value, BOOL clip) {
    const float v[]={-1,-1,3,-1,-1,3}, uv[]={0,1,2,1,0,-1};
    const float mvp[]={1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1};
    const float fill[]={((value>>16)&255)/255.f,((value>>8)&255)/255.f,
                        (value&255)/255.f,(value>>24)/255.f};
    [enc setRenderPipelineState:pso];
    [enc setViewport:(MTLViewport){x,y,w,h,0,1}];
    [enc setScissorRect:clip ? (MTLScissorRect){x,y,w,h} : (MTLScissorRect){0,0,1920,1080}];
    [enc setVertexBytes:v length:sizeof(v) atIndex:0];
    [enc setVertexBytes:uv length:sizeof(uv) atIndex:1];
    [enc setVertexBytes:mvp length:sizeof(mvp) atIndex:2];
    [enc setFragmentBytes:fill length:sizeof(fill) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}

static void checkDelta(id<MTLCommandQueue> q, MTLRenderPassDescriptor *pass, uint32_t *pattern,
                       id<MTLRenderPipelineState> pso) {
    const size_t bytes=7680*1080;
    unsigned *expected=malloc(bytes);
    REQUIRE(expected);
    pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
    pass.renderTargetWidth=pass.renderTargetHeight=0;
    const unsigned before=ready;
    const char *bench=getenv("RN_TEST_DELTA_FRAMES");
    unsigned frames=bench?(unsigned)strtoul(bench,NULL,10):18;
    REQUIRE(frames>=12 && frames<=2048);
    const unsigned warm=bench?10:0;
#ifdef RN_M2V_DAMAGE
    unsigned equal=0,tiny=0,single=0;
    unsigned *prior=malloc(bytes);
    REQUIRE(prior);
    if (!bench) frames=38;
#endif
    // The additional correctness case moves across both dispatch layouts
    // and all rotating slots. Keep the timed fixture's original three modes.
    const unsigned modes=bench ? 3 : 4;
    for(unsigned mode=0;mode<modes;mode++) {
        for(unsigned y=0;y<1080;y++) for(unsigned x=0;x<1920;x++)
            pattern[1920*y+x]=cornerFixture(x,y,mode);
        REQUIRE(!IOSurfaceLock(surface,0,NULL));
        memcpy(IOSurfaceGetBaseAddress(surface),pattern,bytes);
        REQUIRE(!IOSurfaceUnlock(surface,0,NULL));
        for(unsigned i=0;i<frames+warm;i++) { @autoreleasepool {
            const BOOL small=mode==1 && ((!bench && i>=4) || getenv("RN_TEST_TINY"));
            // Odd origins and extents exercise partial groups and the final
            // column/row, including edits adjacent to unchanged corner pixels.
            const unsigned w=mode==3 ? 959 : mode==1 ? (small?16:64) : 1920;
            const unsigned h=mode==3 ? 539 : mode==1 ? (small?16:32) : 1080;
            const unsigned x=mode==3 ? (i ? (i*37)%(1921-w) : 1920-w) : mode==1 ? (i*127)%1856 : 0;
            const unsigned y=mode==3 ? (i ? (i*29)%(1081-h) : 1080-h) : mode==1 ? (i*89)%1048 : 0;
            const unsigned value=i&1 ? 0xffff0000u : 0xff00ff00u;
            uint64_t start=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            id<MTLCommandBuffer> cb=[q commandBuffer];
            id<MTLRenderCommandEncoder> enc=[cb renderCommandEncoderWithDescriptor:pass];
            REQUIRE(enc);
            if(mode) deltaDraw(enc,pso,x,y,w,h,value,NO);
            // Repair one pixel through the existing sparse route, then undo
            // it under a full scissor. A stale raw baseline would leave
            // the patched pixel in the host image after the undo.
            if(!bench && !mode && (i==12 || i==13 || i==32 || i==33)) {
                pattern[960]=(i==12 || i==32) ? 0xffffffffu : 0xff07090bu;
                deltaDraw(enc,pso,960,0,1,1,pattern[960],i==12 || i==32);
            }
            if(!bench && mode==1 && i>=3) {
                deltaDraw(enc,pso,1919,1079,1,1,i&1 ? 0u : 0x77ffffffu,NO);
                deltaDraw(enc,pso,0,0,1,1,value,NO);
            }
            [enc endEncoding];
            // An upload after encoding makes any earlier baseline stale.
            if(!bench && i==8) {
                REQUIRE(!IOSurfaceLock(surface,0,NULL));
                ((uint32_t *)IOSurfaceGetBaseAddress(surface))[960]=pattern[960]=0xff07090bu;
                REQUIRE(!IOSurfaceUnlock(surface,0,NULL));
            }
            finish(cb);
            const uint64_t elapsed=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)-start;
            REQUIRE(ready==before+mode*(frames+warm)+i+1);
            if(!bench && !mode && (i==12 || i==13)) {
                rn_m2v_output_usage usage={0};
                REQUIRE([(id<RNM2VQueueHandoff>)cb rnOutputUsage:&usage]);
                REQUIRE(usage.region_bytes==(i==12 ? 4 : 0));
            }
#ifdef RN_M2V_DAMAGE
            // The first patch can land in the display comparison cooldown.
            // The second patch is followed by a full export with a real
            // reference. Inspect the production counters on that exact draw.
            if (!bench && !mode && i==33 && getenv("RN_TEST_FUSED_TRACE") &&
                getenv("RN_TEST_CORNER_PATH") && !getenv("RN_TEST_NO_DAMAGE")) {
                char trace[768];
                struct timespec delay={12,100000000};
                REQUIRE(!nanosleep(&delay,NULL));
                REQUIRE(rn_m2v_command_desktop_stats(gpu,[(id<RNTestCornerHandle>)cb handle],trace,sizeof(trace)));
                printf("full export proof %s\n",trace);
                fflush(stdout);
                REQUIRE(strstr(trace," aa_delta=0 aa_prime=1 aa_fused=1"));
            }
#endif
            if(bench && i>=warm)
                printf("delta-sample %u %u %llu %.0f\n",mode,i-warm,(unsigned long long)elapsed,
                       (cb.GPUEndTime-cb.GPUStartTime)*1e9);
            if(mode && (mode==1 || !bench || i==frames+warm-1)) {
                for(unsigned j=y;j<y+h;j++) for(unsigned k=x;k<x+w;k++) pattern[1920*j+k]=value;
                if(!bench && mode==1 && i>=3) {
                    pattern[1920*1080-1]=i&1 ? 0 : 0x77ffffffu;
                    pattern[0]=value;
                }
            }
            if(!bench || i==frames+warm-1) {
                REQUIRE(!IOSurfaceLock(surface,kIOSurfaceLockReadOnly,NULL));
                REQUIRE(!memcmp(IOSurfaceGetBaseAddress(surface),pattern,bytes));
                REQUIRE(!IOSurfaceUnlock(surface,kIOSurfaceLockReadOnly,NULL));
                cornerExpected(pattern,expected,1920,1080);
                verifySlot(RN_TEST_CORNER_AA ? expected : pattern);
#ifdef RN_M2V_DAMAGE
                if (!bench && i && measuredTicket==ready) {
                    unsigned diff=0;
                    for (unsigned j=0;j<1920*1080;++j) diff+=expected[j]!=prior[j];
                    REQUIRE(diff==measuredWords);
                    if (!diff) ++equal;
                    else if (diff==1) ++single;
                    else ++tiny;
                }
                memcpy(prior,expected,bytes);
#endif
            }
        }}
        printf("delta coverage mode=%u frames=%u host and slot matched\n",mode,frames+warm);
    }
#ifdef RN_M2V_DAMAGE
    if (!bench && !getenv("RN_TEST_NO_DAMAGE")) {
        printf("exact filtered counts equal=%u single=%u tiny=%u\n",equal,single,tiny);
        fflush(stdout);
        REQUIRE(equal && single && tiny);
    }
    free(prior);
#endif
    free(expected);
}
