#!/bin/zsh
set -euo pipefail

SCRIPT_DIRECTORY="${0:A:h}"
PROJECT_ROOT="${SCRIPT_DIRECTORY:h}"
source "${SCRIPT_DIRECTORY}/build-support.zsh"
topdrop_select_toolchain

TEST_DIRECTORY="${PROJECT_ROOT}/.build/monitor-app-tests"
mkdir -p "${TEST_DIRECTORY}/module-cache"
cd "${PROJECT_ROOT}"

CORE_DIRECTORY="${PROJECT_ROOT}/.build/out/Products/Debug"
if [[ -f "${CORE_DIRECTORY}/TopDropCore.o" ]]; then
    CORE_OBJECTS=("${CORE_DIRECTORY}/TopDropCore.o")
else
    CORE_DIRECTORY="${PROJECT_ROOT}/.build/arm64-apple-macosx/debug/Modules"
    CORE_OBJECTS=("${PROJECT_ROOT}"/.build/arm64-apple-macosx/debug/TopDropCore.build/*.swift.o(N))
fi
if [[ ! -e "${CORE_DIRECTORY}/TopDropCore.swiftmodule" || ${#CORE_OBJECTS} -eq 0 ]]; then
    print -u2 "Build TopDropTests first (Scripts/run-tests.sh) before running monitor app tests."
    exit 1
fi

/usr/bin/xcrun --sdk macosx swiftc \
    -swift-version 6 \
    -target arm64-apple-macosx26.0 \
    -sdk "${SDK_PATH}" \
    -module-cache-path "${TEST_DIRECTORY}/module-cache" \
    -I "${CORE_DIRECTORY}" \
    -parse-as-library \
    Sources/TopDropApp/State/MonitorVolumeModel.swift \
    Sources/TopDropApp/System/AudioOutputObserver.swift \
    Sources/TopDropApp/System/VolumeKeyMonitor.swift \
    Tests/TopDropAppSystemTests/VolumeKeyMonitorTests.swift \
    Tests/TopDropAppSystemTests/MonitorVolumeModelTests.swift \
    "${CORE_OBJECTS[@]}" \
    -o "${TEST_DIRECTORY}/MonitorAppSystemTests"

"${TEST_DIRECTORY}/MonitorAppSystemTests"
