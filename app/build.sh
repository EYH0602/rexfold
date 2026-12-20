#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${SCRIPT_DIR}/.build"
APP_BUNDLE="${OUT_DIR}/ReGroup.app"

# Default: pinned, checksum-verified copy from GhosttyKit.lock. Override with GHOSTTY_XCFRAMEWORK.
if [[ -n "${GHOSTTY_XCFRAMEWORK:-}" ]]; then
    XCFRAMEWORK="${GHOSTTY_XCFRAMEWORK}"
else
    "${SCRIPT_DIR}/scripts/fetch-ghosttykit.sh"
    XCFRAMEWORK="${OUT_DIR}/vendor/GhosttyKit.xcframework"
fi

if [[ ! -d "${XCFRAMEWORK}" ]]; then
    echo "error: GhosttyKit.xcframework not found at ${XCFRAMEWORK}" >&2
    exit 1
fi

ARCH="$(uname -m)"
if [[ "${ARCH}" == "arm64" ]]; then
    SLICE="${XCFRAMEWORK}/macos-arm64"
else
    SLICE="${XCFRAMEWORK}/macos-${ARCH}"
fi
if [[ ! -d "${SLICE}" ]]; then
    SLICE="$(find "${XCFRAMEWORK}" -maxdepth 1 -type d -name 'macos-*' | head -n 1)"
fi

LIB_PATH="${SLICE}/libghostty.a"
HEADERS_DIR="${SLICE}/Headers"
if [[ -f "${HEADERS_DIR}/module.modulemap" ]]; then
    MODULE_DIR="${HEADERS_DIR}"
    MODULE_NAME="GhosttyKit"
elif [[ -f "${HEADERS_DIR}/libghostty/module.modulemap" ]]; then
    MODULE_DIR="${HEADERS_DIR}/libghostty"
    MODULE_NAME="libghostty"
else
    echo "error: module.modulemap not found under ${HEADERS_DIR}" >&2
    exit 1
fi

if [[ ! -f "${LIB_PATH}" ]]; then
    echo "error: static library not found at ${LIB_PATH}" >&2
    exit 1
fi

rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"

cat > "${APP_BUNDLE}/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>ReGroup</string>
    <key>CFBundleIdentifier</key>
    <string>dev.regroup.app</string>
    <key>CFBundleName</key>
    <string>ReGroup</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

SWIFT_SOURCES=()
while IFS= read -r file; do
    SWIFT_SOURCES+=("${file}")
done < <(find "${SCRIPT_DIR}/ReGroup" -maxdepth 1 -name '*.swift' | sort)

echo "Building ReGroup.app (${#SWIFT_SOURCES[@]} Swift files) against ${SLICE} (module ${MODULE_NAME})..."
xcrun swiftc \
    -parse-as-library \
    -O \
    -swift-version 6 \
    -module-cache-path "${OUT_DIR}/ModuleCache" \
    -D "GHOSTTY_MODULE_${MODULE_NAME}" \
    -I "${MODULE_DIR}" \
    -Xcc -fmodule-map-file="${MODULE_DIR}/module.modulemap" \
    "${SWIFT_SOURCES[@]}" \
    "${LIB_PATH}" \
    -o "${APP_BUNDLE}/Contents/MacOS/ReGroup" \
    -lc++ \
    -framework AppKit \
    -framework Carbon \
    -framework CoreGraphics \
    -framework CoreText \
    -framework CoreVideo \
    -framework IOSurface \
    -framework Metal \
    -framework MetalKit \
    -framework QuartzCore \
    -framework UniformTypeIdentifiers \
    -framework UserNotifications

echo "Built: ${APP_BUNDLE}"
