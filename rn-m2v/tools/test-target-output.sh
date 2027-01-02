#!/bin/bash
# Software fixtures only. Link to the public transport header and fake its four calls.
set -euo pipefail
root=$(cd "${1:?missing RedNavi checkout}" && pwd)
shift
case "$#:${1:-}" in
    0:) opt=-O0 ;;
    1:--bench) opt=-O2 ;;
    *) echo "usage: $0 RedNavi-checkout [--bench]" >&2; exit 2 ;;
esac
cd "$(dirname "$0")/.."
target=${CARGO_TARGET_DIR:-$PWD/target}
source tools/test-workdir.sh
rn_test_workspace "$target" output-test
cp -c "$target/debug/librn_m2v.dylib" "$work/"
clang "$opt" -fobjc-arc -fobjc-arc-exceptions -Wall -Werror -Wno-deprecated-declarations \
    -DRN_M2V_DCN_TARGETS -Iplugin -I"$root/RedNaviDisplay" \
    tests/target_output.m plugin/{plugin,plugin_ws,commands,display}.m "$work/librn_m2v.dylib" \
    -framework Metal -framework Foundation -framework IOSurface -o "$work/target_output"
"$work/target_output" "$@"
