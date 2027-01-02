#!/bin/bash
# The default runs CPU checks only. Real offscreen GPU work is opt-in.
set -euo pipefail
cd "$(dirname "$0")/.."
case $#:${1:-} in
    0:|2:--rx7600) ;;
    *) echo "usage: $0 [--rx7600 /path/to/RedNavi]" >&2; exit 2 ;;
esac
out="${RN_CORNER_TEST_DIR:-$PWD/target/corner-aa-tests}"
mkdir -p "$out"
clang -fobjc-arc -O2 -Wall -Wextra -Werror -framework AppKit tests/corner_aa.m -o "$out/host"
"$out/host"
clang++ -std=c++17 -O2 -Wall -Wextra -Werror tests/corner_coverage.cpp -o "$out/coverage"
"$out/coverage"
[[ $# == 2 ]] || exit 0
for enabled in 0 1; do
    features=()
    if [[ $enabled == 1 ]]; then features=(--features corner-aa); fi
    cargo build --offline --locked --lib --release --target-dir "$out" ${features[@]+"${features[@]}"}
    RN_TEST_CORNER_AA=$enabled RN_NATIVE_TEST_RUNTIME="$out/release/librn_m2v.dylib" \
        bash tools/test-native-output.sh "$2" --rx7600
done
