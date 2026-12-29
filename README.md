# rn-air2spirv

This fork contains three separately built libraries. Choose the directory that matches your driver.

| Driver | Source | Runtime |
| --- | --- | --- |
| [RedNavi for RX 7600](https://github.com/darrenintr/RedNavi_navi33) with the external Metal adapter | [rn-m2v](rn-m2v/README.md) | `librn_m2v.dylib` |
| Upstream RedNavi with the runtime plug-in | [rn-m2rt](rn-m2rt/) | `librn_m2rt.dylib` |
| Legacy AIR plug-in | [root Cargo package](Cargo.toml) | `librn_air2spirv.dylib` |

## RX 7600 desktop adapter

The 0.0.73 adapter pins [metal2vulkan at dd023e0](https://github.com/steelbrain/metal2vulkan/commit/dd023e0effed020921639f3ac2a0729971b63fd1).
The [driver build guide](https://github.com/darrenintr/RedNavi_navi33/blob/main/docs/architecture/metal2vulkan.md) explains how to select this directory with `RN_M2V_DIR`.
Use a sibling checkout of steelbrain/metal2vulkan and cached Cargo dependencies.

```sh
python3 -I rn-m2v/tools/upstream.py prepare --source ../metal2vulkan
bash rn-m2v/tools/check.sh
```

The separate `test-m2v-p0` driver target can exercise live display hardware. See the driver's bench prerequisites before using it.

## Upstream rn-m2rt

The part of the [RedNavi](https://github.com/Helemen7/RedNavi) Metal plug-in that turns Metal into Vulkan. `rn-m2rt/` is a C interface over [metal2vulkan](https://github.com/steelbrain/metal2vulkan)
and its runtime by Anees Iqbal (steelbrain): Metal libraries in, Vulkan work on RADV out. The plug-in's Objective-C classes (`RedNaviMTL/rt/` in the RedNavi repository) call it.

metal2vulkan is a dependency, unmodified, taken from the newest commit of its `master`; `rn-m2rt/Cargo.lock` holds which one, so that everybody builds the same. Every day the workflow
[`metal2vulkan`](.github/workflows/metal2vulkan.yml) looks for newer commits, builds this library with them and keeps one pull request (`bot/metal2vulkan`) up to date. A machine without the card cannot say
whether the pictures are still right, so that pull request is merged after `scripts/test_metal2vulkan.sh` of the RedNavi repository has passed. By hand: `scripts/update_metal2vulkan.sh [COMMIT]`, then
`scripts/check_build.sh`.

### Build

```sh
cd rn-m2rt
cargo build --release          # target/release/librn_m2rt.dylib
```

No LLVM and no external tools are needed. `rn-m2rt/include/rn_m2rt.h` is the interface. In the RedNavi repository, `make mtl-rt RN_M2RT=<path of rn-m2rt>` builds the plug-in with it.

### Status

Run on one card, an RX 7800 XT on macOS 26.7.3 with RADV: the window server, applications, OpenGL games, Geekbench and MPSGraph. What works and what is missing is in RedNavi's `docs/RUNTIME_PLUGIN.md`;
what was found in metal2vulkan on the way is in [docs/upstream](docs/upstream/2026-12-26-findings.md).

### Licence

GNU Lesser General Public License v3.0 or later (`LICENSE`, `COPYING`). metal2vulkan is `GPL-2.0-or-later OR LGPL-3.0-or-later` and is taken under the LGPL option.

The upstream Helemen7/RedNavi repository (GPL-3.0-only) includes none of this code: the plug-in links the library dynamically, and it can be replaced by a modified build.

### Credits

- **Anees Iqbal** (steelbrain): metal2vulkan and its runtime, which do the work.
- **Helemen7**: `rn-m2rt/`.

## Legacy AIR translator

The AIR to SPIR-V translator of the RedNavi Metal plug-in, as a component of its own.

`RedNaviMTL/rn_air.h` in the RedNavi repository is the interface: the plug-in hands over one
Metal function at a time (AIR bitcode, stage, function constants, threadgroup lengths) and gets
back a SPIR-V module plus a plain description of what the module binds. This repository builds
`librn_air2spirv.dylib`, the shared library that answers it; the plug-in `dlopen`s it at run time
from the `vk` directory of its bundle.

### AIR translator dependencies

The root package builds the AIR C ABI for the in-tree driver. It uses the
vendored translator and AIR crates in `m2v/` from
[steelbrain/metal2vulkan at eee796c](https://github.com/steelbrain/metal2vulkan/commit/eee796c7836d80d63d551f73b00f5ff60a18fbc2),
with local compatibility changes. Run `cargo test --locked --offline` with
cached dependencies. Tests using an external fixture, Xcode or a live ICD
require separate setup. Set `RN_AIR_VK_ICD` explicitly for the live checks.

### Layout

- `src/lib.rs` — the shell: the C interface of `rn_air.h`, driving the translator crate.
- `translator/` — the historical translator, the `metal2vulkan` crate (LGPL-3.0-or-later): NullMoth's
  `translator/` directory of `nvidia-macos-driver`, based on metal2vulkan by Anees Iqbal
  (<https://github.com/steelbrain/metal2vulkan>), with the RedNavi changes:
  - `fc_air_specialize`: the predicate of a function constant is read from the static initializer;
  - the translator works without its external tools (`METAL2VULKAN_NO_VALIDATE`);
  - `native/inline.rs`: an inlining budget that resumes after the last replacement (carried over
    uncommitted from the source tree of 2026-11-16; builds and translates correctly, kept for now).

`COPYING` and `LICENSE` of `translator/` are the licence texts that travel with the library.

### Build

```
cargo build --release
codesign -s - -f target/release/librn_air2spirv.dylib
```

The plug-in checks the Mach-O UUID of the library it loads (`translator_matches_abi` in
`RedNaviMTL/rn_air.c`), and the RedNavi `Makefile` checks the SHA-256 of the signed file
(`RN_AIR_ADHOC_HASH` / `RN_AIR_ALLOWED_HASH`). A self-built library needs both updated before it
can ship in the bundle.

### Verified

2026-11-22, first build from this tree: `tools/air_batch` of the RedNavi repository over the
x86_64 slice of `QuartzCore.framework/Resources/default.metallib` translated the first 60
functions as 22 vertex, 37 fragment and 1 kernel with zero failures — the same result the
paired upstream build records in `docs/M6_AIR_TRANSLATOR_LICENCE.md`.

`rn_air_translate_stage_tg` was added the same day: all 18 kernels of that library translate
through it, three report a `RN_AIR_THREADGROUP_BUFFER` binding whose `dim` is the byte length
passed in `rn_air_tg`. `rn_air_stage_for_prewarm` and `rn_air_translate` are plug-in-side
wrappers in `RedNaviMTL/rn_air.c` and need no export here.
