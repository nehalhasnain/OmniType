#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="OmniType"
VERSION="1.0.5"
SIGN_IDENTITY="${OMNITYPE_SIGN_IDENTITY:--}"
DIST_DIR="${PROJECT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
MACOS_DIR="${APP_BUNDLE}/Contents/MacOS"
RESOURCES_DIR="${APP_BUNDLE}/Contents/Resources"

SOURCES=(
  "${PROJECT_DIR}/Sources/Config.swift"
  "${PROJECT_DIR}/Sources/AudioRecorder.swift"
  "${PROJECT_DIR}/Sources/TranscriptionClient.swift"
  "${PROJECT_DIR}/Sources/HotkeyManager.swift"
  "${PROJECT_DIR}/Sources/FloatingHUD.swift"
  "${PROJECT_DIR}/Sources/PasteHelper.swift"
  "${PROJECT_DIR}/Sources/UpdateManager.swift"
  "${PROJECT_DIR}/Sources/AppDelegate.swift"
  "${PROJECT_DIR}/Sources/main.swift"
)

FRAMEWORKS=(
  -framework Cocoa
  -framework AVFoundation
  -framework Carbon
  -framework CoreGraphics
)

rm -rf "${DIST_DIR}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

echo "Compiling ${APP_NAME} v${VERSION} (x86_64)..."
/usr/bin/swiftc -O -target x86_64-apple-macos13.0 "${FRAMEWORKS[@]}" "${SOURCES[@]}" -o "${DIST_DIR}/${APP_NAME}-x86_64"

echo "Compiling ${APP_NAME} v${VERSION} (arm64)..."
/usr/bin/swiftc -Onone -target arm64-apple-macos13.0 "${FRAMEWORKS[@]}" "${SOURCES[@]}" -o "${DIST_DIR}/${APP_NAME}-arm64"

echo "Creating Universal binary (x86_64 + arm64)..."
lipo -create -output "${MACOS_DIR}/${APP_NAME}" "${DIST_DIR}/${APP_NAME}-x86_64" "${DIST_DIR}/${APP_NAME}-arm64"
rm -f "${DIST_DIR}/${APP_NAME}-x86_64" "${DIST_DIR}/${APP_NAME}-arm64"

if [ -f "${PROJECT_DIR}/Assets/AppIcon.icns" ]; then
  cp "${PROJECT_DIR}/Assets/AppIcon.icns" "${RESOURCES_DIR}/AppIcon.icns"
fi

cat > "${APP_BUNDLE}/Contents/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.nehalhasnain.omnitype</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>5</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>OmniType records your voice while you hold your dictation key to transcribe and paste text.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>OmniType pastes transcribed text into your active application.</string>
</dict>
</plist>
PLIST

if [[ "${SIGN_IDENTITY}" == "-" ]]; then
  codesign --force --deep --sign - "${APP_BUNDLE}"
else
  echo "Signing with certificate: ${SIGN_IDENTITY}"
  codesign --force --deep --options runtime --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"
fi

if [[ "${1:-}" == "--install" ]]; then
  rm -rf "/Applications/${APP_NAME}.app"
  cp -R "${APP_BUNDLE}" "/Applications/${APP_NAME}.app"
  echo "Installed to /Applications/${APP_NAME}.app"
fi

if [[ "${1:-}" == "--dmg" || "${2:-}" == "--dmg" ]]; then
  DMG_STAGE="${DIST_DIR}/dmg-stage"
  DMG_OUT="${DIST_DIR}/${APP_NAME}-v${VERSION}-universal.dmg"
  mkdir -p "${DMG_STAGE}"
  cp -R "${APP_BUNDLE}" "${DMG_STAGE}/"
  ln -s /Applications "${DMG_STAGE}/Applications"
  hdiutil create -volname "${APP_NAME}" -srcfolder "${DMG_STAGE}" -ov -format UDZO "${DMG_OUT}" >/dev/null
  rm -rf "${DMG_STAGE}"
  DMG_SHA256="$(shasum -a 256 "${DMG_OUT}" | awk '{print $1}')"
  RELEASE_NOTES="${OMNITYPE_RELEASE_NOTES:-OmniType v${VERSION} — Universal macOS build (Intel + Apple Silicon).}"
  python3 -c '
import json, sys
data = {
    "version": sys.argv[1],
    "tag": "v" + sys.argv[1],
    "dmg_url": f"https://github.com/nehalhasnain/OmniType/releases/download/v{sys.argv[1]}/{sys.argv[2]}-v{sys.argv[1]}-universal.dmg",
    "sha256": sys.argv[3],
    "release_url": f"https://github.com/nehalhasnain/OmniType/releases/tag/v{sys.argv[1]}",
    "notes": sys.argv[4],
}
with open(sys.argv[5], "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
' "${VERSION}" "${APP_NAME}" "${DMG_SHA256}" "${RELEASE_NOTES}" "${DIST_DIR}/update.json"
  echo "Created Universal DMG: ${DMG_OUT}"
  echo "Created Update Manifest: ${DIST_DIR}/update.json (sha256=${DMG_SHA256})"
  ls -lh "${DMG_OUT}" "${DIST_DIR}/update.json"
fi

echo "Done:"
lipo -info "${MACOS_DIR}/${APP_NAME}"
ls -lh "${MACOS_DIR}/${APP_NAME}"
