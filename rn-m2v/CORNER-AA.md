# Experimental rounded edge filter for Navi 33

The default build omits this pass. It keeps the desktop at 1× and does not
request a display mode change. It handles the compositor's 1920×1080 opaque
BGRA8 native and final snapshot slots only, with a 7680-byte pitch. CPU
fallback, other sizes, exclusive hostless output and public Metal work keep
their previous behavior. A switch between filtered and unfiltered outputs
could be visible. Physical output and motion still require live qualification.

The integer kernel looks for two continuous fills, then checks the tangent
and shoulders. Shallow arcs receive more weight along the tangent. The
kernel bypasses the outer six pixels, nonopaque samples in the filter
footprint and existing coverage on uniform two-colour curves. A uniform
rim with intermediate shades gets a maximum correction of 3 per channel.
Shaded edges use a limit of 16 when partial coverage is found, 26 for
contrasting rims and 40 for hard steps. All limits are in BGRA8 code values.

To protect text, the kernel checks for narrow strokes, inconsistent fill
gradients, saturated boundaries and the colour ramp between the two fills.
This is a heuristic on the completed frame. It has no window geometry or
glyph information. Text, images, games and video may still trigger it.
A smooth rim can lose contrast and detail absent at 1× cannot be recovered.

A final snapshot can read the device mirror in place when its texture has
a unique BGRA8 root at offset zero with the exact slot layout. Both the
unfiltered IOSurface and the filtered slot are complete in the original
submission before publication. This avoids the texture-to-slot and
slot-to-scratch blits.

The optional delta kernel compares each packed BGRA word with a private
reference for that imported root. A full export primes the reference after
a confirmed publication. Later submissions require the same live nonzero
seed as the last confirmed writer and an up-to-date reference. Each changed
word goes to the reference and host. Unchanged words need no host store.
The kernel never reads the host image. Sparse scissor exports keep priority.
A public blit, alias, pending writer, failed generation or external change
disables this optimization. A write through any other route retires the
reference until another full export primes it. References share the
compositor mirror budget and have an additional 32 MiB process limit.
A failed allocation or missing pipeline preserves ordinary synchronization.

A flat horizontal or vertical triple forces one gradient to zero. Each
lane checks these exact packed source values before computing luma. The
filtered snapshot replaces every word in the new slot without reading its
previous contents. The reference for measuring changes is still a separate
immutable display image. The delta export to the unfiltered host image is
unchanged. Passes without comparison cover 32 × 4 pixels per workgroup.
Comparisons keep the original 16 × 8 groups and 16,200 change counts.

The correctness run also moves a 959 × 539 rectangle across workgroup
boundaries and the bottom right edge. Check every host image and filtered
slot against the scalar result. The timed modes still have three workloads.

Direct CLEAR already renders into the slot. It keeps the original scratch
copy and changed-pixel kernel. A new alias or an unavailable full kernel
also selects the original path. A six-slot pool still reserves 47.46 MiB
of private scratch buffers for these cases. If the pipeline or scratch allocation
is unavailable the slot remains unfiltered. A failed encoded pass follows
the normal command failure path. No GPU work moves to the completion callback.

Run from the external adapter directory. The first command uses a Mac host
without opening a display service. The second also runs baseline and enabled
readbacks on the RX 7600, using the simulated DCN endpoint.

```sh
bash tools/test-corner-aa.sh
bash tools/test-corner-aa.sh --rx7600 /path/to/RedNavi
```

For a separate unsigned candidate, set RN_M2V_CORNER_AA=1 and
RN_M2V_DCN_TARGETS=1 when invoking tools/build-display.sh with --vcn-root.
The desktop Info.plist then contains RNMetalCornerAA. The side bundle stays
unchanged. The feature requires the Xcode Metal compiler. When comparing
runtimes, use the same integrated FX and video options on both builds.

The CPU test renders 144 AppKit text tiles at 1×. Each has 18 rows from
9 through 26 pt, with three weights, both font smoothing settings, four
ink choices and six backgrounds including tinted gradients. Each tile must
remain byte-identical. The routine GPU fixture checks geometric patterns.
The local DisplayCheck replay additionally exercises the text tiles and
the supplied Dock crop on the staged desktop runtime.

The coverage test compares six radii and eight subpixel positions with 16×16
box integration. It reports fully aliased and already antialiased inputs
separately. The aggregate RMS error on hard edges must fall by more than
20% for solids and 18% for rims. Prefiltered solids must retain their
original error and prefiltered rims must stay below 2.5 levels RMS at each
radius. These bounds describe synthetic geometry only.
The fixture tests direct CLEAR and late LOAD, rotation, host coherence and a
full-frame GPU readback. Its timed section measures 48 synchronous LOAD
commands through retirement, including CPU work, without a display flip.


For an explicit path check, set RN_TEST_CORNER_PATH=1 for the enabled GPU
fixture. It waits one pacing interval to compare completed corner_aa_cmds
with aa_linear. The latter counts filtered snapshots that read the mirror
directly. aa_prime counts full exports seeding a raw reference and aa_delta
counts conditional exports. sync_requested remains the logical upper bound.
These counters cannot establish displayed FPS or physical bus traffic.
After the timed frames, every slot is reused with a flat frame including
nonopaque sentinels to check full replacement and unchanged host pixels.
