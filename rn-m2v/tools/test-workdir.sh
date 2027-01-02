#!/bin/bash
# Source after cd to the adapter root. Each process owns just its mktemp
# directory. Never glob siblings in a shared Cargo target. The macOS cp -c
# calls share runtime blocks on APFS and fall back to normal copies elsewhere.
rn_test_workspace() {
    local base=$1
    [[ $base == /* ]] || base="$PWD/$base"
    rn_test_dir=$(mktemp -d "$base/$2.XXXXXXXX")
    readonly rn_test_dir
    work=$rn_test_dir
    if [[ ${3:-} == reports && ${RN_M2V_KEEP_TEST_ARTIFACTS:-0} != 1 ]]; then
        work="$rn_test_dir/tmp"
    fi
    readonly work
    trap rn_test_cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [[ $work != "$rn_test_dir" ]]; then mkdir "$work"; fi
}

rn_test_cleanup() {
    if [[ ${RN_M2V_KEEP_TEST_ARTIFACTS:-0} == 1 ]]; then
        printf 'Retained test files: %s\n' "$rn_test_dir" >&2
        return
    fi
    [[ ! -L $rn_test_dir ]] || return 0
    rm -rf -- "${work:?}"
    if [[ $work != "$rn_test_dir" ]]; then
        # Leave the JSON, coverage or scanout reports, even on test failure.
        rmdir "$rn_test_dir" 2>/dev/null || printf 'Test reports: %s\n' "$rn_test_dir" >&2
    fi
}

# Keep the directory only after successful import checks. --build-only
# promises a runnable probe, including its adjacent runtime libraries.
rn_test_finish_build() {
    if [[ $1 == --build-only ]]; then
        trap - EXIT
        exit 0
    fi
}
