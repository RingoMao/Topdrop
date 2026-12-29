#!/bin/zsh
set -euo pipefail

SCRIPT_DIRECTORY="${0:A:h}"
PROJECT_ROOT="${SCRIPT_DIRECTORY:h}"
source "${SCRIPT_DIRECTORY}/build-support.zsh"
topdrop_select_toolchain

PREVIEW_DIRECTORY="${PROJECT_ROOT}/.build/monitor-previews"
mkdir -p "${PREVIEW_DIRECTORY}/module-cache"
cd "${PROJECT_ROOT}"

CORE_DIRECTORY="${PROJECT_ROOT}/.build/out/Products/Debug"
if [[ -f "${CORE_DIRECTORY}/TopDropCore.o" ]]; then
    CORE_OBJECTS=("${CORE_DIRECTORY}/TopDropCore.o")
else
    CORE_DIRECTORY="${PROJECT_ROOT}/.build/arm64-apple-macosx/debug/Modules"
    CORE_OBJECTS=("${PROJECT_ROOT}"/.build/arm64-apple-macosx/debug/TopDropCore.build/*.swift.o(N))
fi
if [[ ! -e "${CORE_DIRECTORY}/TopDropCore.swiftmodule" || ${#CORE_OBJECTS} -eq 0 ]]; then
    print -u2 "Build TopDropTests before rendering monitor previews."
    exit 1
fi

/usr/bin/xcrun --sdk macosx swiftc \
    -swift-version 6 \
    -target arm64-apple-macosx26.0 \
    -sdk "${SDK_PATH}" \
    -module-cache-path "${PREVIEW_DIRECTORY}/module-cache" \
    -I "${CORE_DIRECTORY}" \
    -parse-as-library \
    Sources/TopDropApp/State/MonitorVolumeModel.swift \
    Sources/TopDropApp/State/AppSettingsModel.swift \
    Sources/TopDropApp/System/AudioOutputObserver.swift \
    Sources/TopDropApp/System/VolumeKeyMonitor.swift \
    Sources/TopDropApp/System/LaunchAtLoginManager.swift \
    Sources/TopDropApp/UI/MonitorVolumeViews.swift \
    Sources/TopDropApp/UI/MenuBarView.swift \
    Sources/TopDropApp/UI/MonochromeGlassStyle.swift \
    Tests/TopDropAppSystemTests/MonitorVolumePreview.swift \
    "${CORE_OBJECTS[@]}" \
    -o "${PREVIEW_DIRECTORY}/MonitorVolumePreview"

"${PREVIEW_DIRECTORY}/MonitorVolumePreview" "$@"
