#!/bin/bash
# No loader/ICD, system bundle, display user client or install step.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 -I tools/upstream.py check
python3 -I tests/test_workdir.py
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}"
cargo check --offline --locked --all-targets
cargo test --offline --locked --lib --test offline
cargo build --offline --locked --lib
if [[ -z ${SPIRV_VAL:-} ]]; then printf 'SPIRV_VAL unset: external SPIR-V validation skipped\n'; fi
source tools/test-workdir.sh
rn_test_workspace "${RN_M2V_REPORT_DIR:-$CARGO_TARGET_DIR}" host reports
bundle="$work/RedNaviM2VDriver.bundle"
mac="$bundle/Contents/MacOS"
mkdir -p "$mac"
cp plugin/Info.plist "$bundle/Contents/"
cp -c "$CARGO_TARGET_DIR/debug/librn_m2v.dylib" "$mac/"
flags=(-fobjc-arc -fobjc-arc-exceptions -Wall -Werror -Wno-deprecated-declarations -framework Metal -framework Foundation -framework IOSurface)
plugin_flags=("${flags[@]}")
if [[ ${RN_M2V_COVERAGE:-0} == 1 ]]; then
    mkdir "$work/profiles"
    export LLVM_PROFILE_FILE="$work/profiles/%m-%p.profraw"
    plugin_flags+=(-fprofile-instr-generate -fcoverage-mapping)
fi
clang "${plugin_flags[@]}" -bundle plugin/plugin.m plugin/commands.m plugin/display.m plugin/plugin_ws.m "$mac/librn_m2v.dylib" -o "$mac/RedNaviM2VDriver"
otool -L "$mac/RedNaviM2VDriver" | grep -F '@loader_path/librn_m2v.dylib'
python3 -I tests/runtime_entries.py "$mac/librn_m2v.dylib" "$mac/RedNaviM2VDriver" "$rn_test_dir/runtime-entries.json"
imports=$(nm -u "$mac/RedNaviM2VDriver")
if grep -Eq 'IOConnect|IOServiceOpen|rn_bridge_scanout' <<<"$imports"; then
    printf 'Unexpected display access in probe bundle\n' >&2
    exit 1
fi
clang "${flags[@]}" tests/host.m -o "$work/host"
clang "${flags[@]}" tests/advanced.m -o "$work/advanced"
clang "${flags[@]}" tests/library.m -o "$work/library"
# These drivers are compiled for compatibility only, never run here.
clang -fobjc-arc -Wno-deprecated-declarations -fsyntax-only plugin/{test,ws_probe,ws_compositor,deny}.m
"$work/host" "$bundle"
"$work/advanced" "$bundle"
bash tools/reflection-test.sh "$work" "$bundle"
"$work/library" "$bundle"
clang "${flags[@]}" tests/registration.m -o "$work/rn_m2v_ws_probe"
"$work/rn_m2v_ws_probe" "$bundle"
ln -s "$mac/librn_m2v.dylib" "$work/librn_m2v.dylib"
clang "${plugin_flags[@]}" -Iplugin tests/display.m plugin/plugin.m plugin/plugin_ws.m plugin/commands.m plugin/display.m "$mac/librn_m2v.dylib" -o "$work/display"
"$work/display"
clang "${flags[@]}" -O2 -Iplugin -Drn_m2v_render_draw_ex=rn_cost_draw \
    -Drn_m2v_render_set_vertex_bytes=rn_cost_bytes tests/encoder_cost.m \
    plugin/{plugin,plugin_ws,commands,display}.m "$mac/librn_m2v.dylib" -o "$work/encoder_cost"
"$work/encoder_cost" --bench
clang -fobjc-arc -Wall -Werror -Wno-deprecated-declarations -DRN_M2V_DESKTOP -fsyntax-only plugin/plugin_ws.m plugin/commands.m
clang -fobjc-arc -Wall -Wextra -Werror -framework Security -framework Foundation tests/game_client.m -o "$work/game_client"
"$work/game_client"
if [[ -n ${RN_M2V_VIDEO_ROOT:-} && -f $RN_M2V_VIDEO_ROOT/RedNaviMTL/rn_game_app.h ]]; then
    clang -fobjc-arc -Wall -Werror -Wno-deprecated-declarations -DRN_M2V_DESKTOP -DRN_M2V_GAME_APPS \
        -I"$RN_M2V_VIDEO_ROOT/RedNaviMTL" -fsyntax-only plugin/plugin_ws.m
fi
clang -fobjc-arc -Wall -Wextra -Werror -framework Foundation tests/game_pacing.m -o "$work/game_pacing"
"$work/game_pacing"
if [[ ${RN_M2V_KEEP_TEST_ARTIFACTS:-0} == 1 ]]; then
    printf 'CPU-only bundle (no ICD): %s\n' "$bundle"
fi
clang -Wall -Wextra -Werror tests/video_client.c -o "$work/video_client"
"$work/video_client"
clang -fobjc-arc -Wall -Werror -Wno-deprecated-declarations -DRN_M2V_DESKTOP -DRN_M2V_VCN -fsyntax-only plugin/plugin_ws.m
python3 -I tests/video_policy.py
bash tools/test-global-client.sh
clang -Wall -Wextra -Werror tests/native_encoder_client.c -o "$work/native_encoder_client"
"$work/native_encoder_client"
clang -Wall -Wextra -Werror tests/gva_client.c -o "$work/gva_client"
"$work/gva_client"
# Use the production PCI pairing helper for integrated checks. Standalone
# syntax checks only need its declaration and never link or load the driver.
if [[ -n ${RN_M2V_VIDEO_ROOT:-} ]]; then
    video_headers="$RN_M2V_VIDEO_ROOT/RedNaviVideo"
    test -f "$video_headers/rn_vt_accelerator.h"
else
    video_headers="$work/headers"
    mkdir "$video_headers"
    printf '#include <stdbool.h>\n#include <stdint.h>\nuint64_t rn_vt_paired_accelerator(bool);\n' > "$video_headers/rn_vt_accelerator.h"
fi
clang -fobjc-arc -Wall -Werror -Wno-deprecated-declarations -DRN_M2V_DESKTOP -DRN_M2V_VCN -I"$video_headers" \
    -DRN_M2V_GVA_UID=501 '-DRN_GVA_DENY={0}' '-DRN_GVA_ON={0}' -fsyntax-only plugin/plugin_ws.m
clang -fobjc-arc -Wall -Werror -Wno-deprecated-declarations -DRN_M2V_DESKTOP -DRN_M2V_VCN \
    -DRN_M2V_NATIVE_ENCODERS=1 -fsyntax-only plugin/plugin_ws.m
clang -fobjc-arc -Wall -Wextra -Werror -framework Security -framework Foundation tests/oplus_cast.m -o "$work/oplus_cast"
"$work/oplus_cast"
clang -fobjc-arc -Wall -Werror -Wno-deprecated-declarations -DRN_M2V_DESKTOP -DRN_M2V_VCN \
    -DRN_M2V_OPLUS_UID=501 '-DRN_OPLUS_DENY={0}' '-DRN_OPLUS_ON={0}' -fsyntax-only plugin/plugin_ws.m
clang -fobjc-arc -Wall -Wextra -Werror -framework Security -framework Foundation tests/stardesk_client.m -o "$work/stardesk_client"
"$work/stardesk_client"
clang -fobjc-arc -Wall -Werror -Wno-deprecated-declarations -DRN_M2V_DESKTOP -DRN_M2V_VCN \
    -DRN_M2V_STARDESK_UID=501 '-DRN_STARDESK_DENY={0}' '-DRN_STARDESK_ON={0}' -fsyntax-only plugin/plugin_ws.m
clang -fobjc-arc -Wall -Wextra -Werror -framework Security -framework Foundation tests/simulator_client.m -o "$work/simulator_client"
"$work/simulator_client"
clang -fobjc-arc -Wall -Werror -Wno-deprecated-declarations -DRN_M2V_DESKTOP -DRN_M2V_VCN \
    -DRN_M2V_SIM_UID=501 '-DRN_SIM_DENY={0}' '-DRN_SIM_ON={0}' -fsyntax-only plugin/plugin_ws.m plugin/commands.m
mkdir "$work/coverage"
clang "${flags[@]}" tests/metal_coverage.m -o "$work/coverage/rn_m2v_ws_probe"
"$work/coverage/rn_m2v_ws_probe" "$bundle" "$rn_test_dir/metal-coverage.json"
clang "${flags[@]}" tests/encoder_boundaries.m -o "$work/encoders"
"$work/encoders" "$bundle" "$rn_test_dir/metal-coverage.json" "$rn_test_dir/encoder-boundaries.json"
if [[ ${RN_M2V_COVERAGE:-0} == 1 ]]; then
    # The display test compiles the same translation units. Merge their hits
    # with those from the bundle and count only the probe's coverage mapping.
    xcrun llvm-profdata merge -sparse "$work"/profiles/*.profraw -o "$rn_test_dir/host.profdata"
    mapping=("$mac/RedNaviM2VDriver" "-instr-profile=$rn_test_dir/host.profdata")
    xcrun llvm-cov report "${mapping[@]}" | tee "$rn_test_dir/host-coverage.txt"
    xcrun llvm-cov export "${mapping[@]}" > "$rn_test_dir/host-coverage.json"
    xcrun llvm-cov show "${mapping[@]}" -format=html -output-dir="$rn_test_dir/host-coverage"
    printf 'Objective-C host coverage: %s\n' "$rn_test_dir/host-coverage/index.html"
fi
