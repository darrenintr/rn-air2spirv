#!/bin/bash
# Run with an explicit CPU Vulkan driver. Nothing is registered or installed.
set -euo pipefail
cd "$(dirname "$0")/.."
loader=${1:?pass the absolute Vulkan loader path and the Lavapipe ICD path}
icd=${2:?missing Lavapipe ICD path}
[[ $loader == /* && -f $loader && $icd == /*/libvulkan_lvp.dylib && -f $icd ]] ||
    { echo "Expected an absolute loader path and libvulkan_lvp.dylib" >&2; exit 2; }
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}"
python3 -I tools/upstream.py check
cargo build --locked --offline --lib
source tools/test-workdir.sh
rn_test_workspace "$CARGO_TARGET_DIR" host-pressure
cp -c "$CARGO_TARGET_DIR/debug/librn_m2v.dylib" "$work/"
clang -std=c11 -O2 -Wall -Wextra -Werror -Iplugin tests/host_pressure.c \
    "$work/librn_m2v.dylib" -o "$work/pressure"
unset VK_LAYER_PATH VK_INSTANCE_LAYERS RN_VK_DIR RN_VK_ICD
export VK_DRIVER_FILES="$work/no-driver.json" VK_ICD_FILENAMES="$work/no-driver.json"
export VK_LOADER_LAYERS_DISABLE='~implicit~' LP_NUM_THREADS=1 MESA_SHADER_CACHE_DIR="$work/cache"
export RN_PRESSURE_LOADER="$loader" RN_PRESSURE_LVP="$icd"
cargo test --offline --locked --lib pressure_reclaims_only_idle_imports -- --ignored
"$work/pressure" "$loader" "$icd"
