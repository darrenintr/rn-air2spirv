# Offline simulator pipeline replay

This opt-in macOS diagnostic measures RADV native pipeline creation. It uses a
real compatible GPU device, the specified loader and ICD, and the adapter's
pinned release dependencies. It does not launch Simulator, install a driver,
load an app, or submit draws.

Use a local capture of two render states with the same compiled vertex and
fragment functions. Supply the complete function artifacts from the adapter's
`translations` cache and the two corresponding *native shader* files from
the Mesa `mesa_shader_cache` tree. Keep inputs and output directories outside
version control. Use the same device, ICD, and translator revision that produced
these files. This checks native binary equivalence for the two chosen formats.
It cannot recover the full original Metal descriptors from a cache record.

## Build and run

Use Python 3.9+ and the Rust toolchain that built the adapter. Provide an
existing clean release dependency directory from that checkout. If needed,
prepare one from the repository root with the upstream checkout already staged.

```sh
cargo build --manifest-path rn-m2v/Cargo.toml --locked --offline --release \
    --lib --target-dir "$LOCAL_BUILD"
```

Set `DEPS` to the directory containing the release rlibs, typically
`$LOCAL_BUILD/release/deps` or `$LOCAL_BUILD/release/build` for split builds.
Set `VK_DIR` to the directory containing `libvulkan.1.dylib` and
`libvulkan_radeon.dylib`. Supply trusted local files and an existing writable
`RESULTS` directory. The command compiles the small Rust executable there
with `rustc` and runs each trial in a fresh child process.

```sh
python3 tools/sim-pipeline-replay/replay.py \
    --deps "$DEPS" --vk "$VK_DIR" --output "$RESULTS" \
    --vertex "$VERTEX" --fragment "$FRAGMENT" \
    --expected "$NATIVE_A" "$NATIVE_B" --formats 80 115 --pairs 3
```

The defaults use BGRA8Unorm followed by RGBA16Float, one color attachment,
and default blending. Each trial starts with empty runtime and Mesa cache
directories. The two formats share one device within a trial. A pair compares
default RADV with `RADV_PERFTEST=nircache`. Pairs alternate run order.
Only the child process environment changes. The command fails if either
expected native file differs byte for byte, including the Mesa cache header.
Additional intermediate cache entries are allowed.

Each JSON line gives the state's creation time, `finish_pipeline` wall time
(`finish_us`), its calling thread CPU time (`cpu_us`), front and back library
times, link time and pipeline cache feedback. Hits and misses are pipeline
creation feedback, separate from RADV's internal NIR cache. This test starts
from already translated functions. It measures neither AIR translation nor
foreground animation, boot latency, or end-to-end cold start.

Run the host checks without building or opening a GPU device.

```sh
python3 -B tools/sim-pipeline-replay/test_replay.py
```
