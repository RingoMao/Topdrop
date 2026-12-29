#!/bin/zsh
set -euo pipefail
SCRIPT_DIRECTORY="${0:A:h}"
source "${SCRIPT_DIRECTORY}/build-support.zsh"
topdrop_select_toolchain
TEST_ROOT="$(/usr/bin/mktemp -d /private/tmp/topdrop-ddc-tests.XXXXXX)"
cleanup() {
    [[ "${TEST_ROOT}" == /private/tmp/topdrop-ddc-tests.* && ! -L "${TEST_ROOT}" ]] && /bin/rm -rf -- "${TEST_ROOT}"
}
trap cleanup EXIT
/usr/bin/xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="${TEST_ROOT}/modules" \
    "${SCRIPT_DIRECTORY}/TestMonitorDDC.m" -framework Foundation -framework CoreGraphics \
    -framework IOKit -framework CoreDisplay -o "${TEST_ROOT}/tests"
"${TEST_ROOT}/tests"

# All these commands reject input before display discovery or any hardware I/O.
expect_error() {
    local expected="$1"
    shift
    local response
    if response="$("${TEST_ROOT}/tests" --helper "$@")"; then
        print -u2 -- "Expected monitor helper failure: $*"
        return 1
    fi
    [[ "${response}" == "{\"error\":\"${expected}\"}" ]]
}
expect_error invalidArguments
expect_error invalidArguments list extra
expect_error invalidArguments brightness
expect_error invalidDisplayIdentity readVolume 1
expect_error invalidVolume setVolume 00000000-0000-0000-0000-000000000000 -1
expect_error invalidVolume setVolume 00000000-0000-0000-0000-000000000000 70000
expect_error invalidVolume setVolume 00000000-0000-0000-0000-000000000000 1x
expect_error invalidVolume setVolume 00000000-0000-0000-0000-000000000000 ''
expect_error invalidArguments powerOff
expect_error invalidArguments powerOff 00000000-0000-0000-0000-000000000000 extra
expect_error invalidDisplayIdentity readPower 1
expect_error invalidDisplayIdentity powerOff 1
print "12 DDC argument and JSON error checks passed without hardware I/O."
