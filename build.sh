#!/usr/bin/env bash
set -euo pipefail

export PATH="${HOME}/.cargo/bin:${PATH}"

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="OmniType"
VERSION="1.1.0"
BUILD_NUMBER="6"
SIGN_IDENTITY="${OMNITYPE_SIGN_IDENTITY:--}"
DIST_DIR="${PROJECT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
MACOS_DIR="${APP_BUNDLE}/Contents/MacOS"
RESOURCES_DIR="${APP_BUNDLE}/Contents/Resources"
BUNDLED_MODELS_DIR="${RESOURCES_DIR}/models"

TINYASR_DIR="${PROJECT_DIR}/Vendor/tinyasr"
TINYASR_INC="${TINYASR_DIR}/include"
BRIDGING_HEADER="${PROJECT_DIR}/Sources/BridgingHeader.h"
MODEL_CACHE_DIR="${HOME}/Library/Application Support/OmniType/models"
HF_MODELS_BASE="https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models"

# Default bundled models: Core (VAD + TinyLID + TinyPar) + English (~38 MB compressed in DMG).
# Extra languages (Bangla, Hindi/Urdu, Arabic, etc.) download on demand into ~/Library/Application Support/OmniType/models/.
BUNDLED_MODEL_FILES=(
  "silero_vad.onnx"
  "tinylid.bin"
  "tinypar.tpar"
  "en-ru-uk.tzf"
)

INSTALL_FLAG=0
DMG_FLAG=0
NATIVE_ONLY=0
BUNDLE_MODELS=1
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL_FLAG=1 ;;
    --dmg) DMG_FLAG=1 ;;
    --native-only) NATIVE_ONLY=1 ;;
    --no-bundle-models) BUNDLE_MODELS=0 ;;
  esac
done

# Ensure tinyasr sparse source is available
if [ ! -f "${TINYASR_DIR}/Cargo.toml" ]; then
  echo "Fetching dkaraush/tinyasr source (sparse, no models)..."
  mkdir -p "${PROJECT_DIR}/Vendor"
  rm -rf "${TINYASR_DIR}"
  git clone --depth 1 --filter=blob:none --no-checkout https://github.com/dkaraush/tinyasr.git "${TINYASR_DIR}"
  (cd "${TINYASR_DIR}" && git sparse-checkout init --cone && git sparse-checkout set src include && git checkout)
fi

build_tinyasr_arch() {
  local rust_target="$1"
  local lib_path="${TINYASR_DIR}/target/${rust_target}/release/libtinyasr.a"
  if [ ! -f "${lib_path}" ]; then
    echo "Building libtinyasr.a for ${rust_target}..."
    (cd "${TINYASR_DIR}" && MACOSX_DEPLOYMENT_TARGET=13.0 cargo build --release --features c-api --target "${rust_target}")
  fi
}

stage_bundled_models() {
  mkdir -p "${MODEL_CACHE_DIR}" "${BUNDLED_MODELS_DIR}"
  for f in "${BUNDLED_MODEL_FILES[@]}"; do
    if [ -s "${MODEL_CACHE_DIR}/${f}" ]; then
      cp "${MODEL_CACHE_DIR}/${f}" "${BUNDLED_MODELS_DIR}/${f}"
    elif [ -s "/Applications/${APP_NAME}.app/Contents/Resources/models/${f}" ]; then
      cp "/Applications/${APP_NAME}.app/Contents/Resources/models/${f}" "${BUNDLED_MODELS_DIR}/${f}"
    else
      echo "Fetching bundled model ${f}.gz from HuggingFace..."
      curl -fL --retry 3 --connect-timeout 15 -o "${MODEL_CACHE_DIR}/${f}.gz.tmp" "${HF_MODELS_BASE}/${f}.gz"
      gunzip -c "${MODEL_CACHE_DIR}/${f}.gz.tmp" > "${MODEL_CACHE_DIR}/${f}.tmp"
      mv "${MODEL_CACHE_DIR}/${f}.tmp" "${MODEL_CACHE_DIR}/${f}"
      rm -f "${MODEL_CACHE_DIR}/${f}.gz.tmp"
      cp "${MODEL_CACHE_DIR}/${f}" "${BUNDLED_MODELS_DIR}/${f}"
    fi
  done
  echo "Bundled offline English + Core models into ${APP_NAME}.app:"
  ls -lh "${BUNDLED_MODELS_DIR}"
}

SOURCES=(
  "${PROJECT_DIR}/Sources/Config.swift"
  "${PROJECT_DIR}/Sources/LocalModelManager.swift"
  "${PROJECT_DIR}/Sources/TinyASREngine.swift"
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

COMMON_FLAGS=(
  -import-objc-header "${BRIDGING_HEADER}"
  -I "${TINYASR_INC}"
  -lz
  -Xlinker -dead_strip
)

rm -rf "${DIST_DIR}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

HOST_ARCH="$(uname -m)"

if [ "${NATIVE_ONLY}" -eq 1 ]; then
  if [ "${HOST_ARCH}" = "arm64" ]; then
    build_tinyasr_arch "aarch64-apple-darwin"
    echo "Compiling ${APP_NAME} v${VERSION} (arm64 native)..."
    /usr/bin/swiftc -O -target arm64-apple-macos13.0 "${FRAMEWORKS[@]}" "${COMMON_FLAGS[@]}" \
      -L "${TINYASR_DIR}/target/aarch64-apple-darwin/release" -ltinyasr \
      "${SOURCES[@]}" -o "${MACOS_DIR}/${APP_NAME}"
  else
    build_tinyasr_arch "x86_64-apple-darwin"
    echo "Compiling ${APP_NAME} v${VERSION} (x86_64 native)..."
    /usr/bin/swiftc -O -target x86_64-apple-macos13.0 "${FRAMEWORKS[@]}" "${COMMON_FLAGS[@]}" \
      -L "${TINYASR_DIR}/target/x86_64-apple-darwin/release" -ltinyasr \
      "${SOURCES[@]}" -o "${MACOS_DIR}/${APP_NAME}"
  fi
else
  build_tinyasr_arch "x86_64-apple-darwin"
  build_tinyasr_arch "aarch64-apple-darwin"

  echo "Compiling ${APP_NAME} v${VERSION} (x86_64)..."
  /usr/bin/swiftc -O -target x86_64-apple-macos13.0 "${FRAMEWORKS[@]}" "${COMMON_FLAGS[@]}" \
    -L "${TINYASR_DIR}/target/x86_64-apple-darwin/release" -ltinyasr \
    "${SOURCES[@]}" -o "${DIST_DIR}/${APP_NAME}-x86_64"

  echo "Compiling ${APP_NAME} v${VERSION} (arm64)..."
  /usr/bin/swiftc -Onone -target arm64-apple-macos13.0 "${FRAMEWORKS[@]}" "${COMMON_FLAGS[@]}" \
    -L "${TINYASR_DIR}/target/aarch64-apple-darwin/release" -ltinyasr \
    "${SOURCES[@]}" -o "${DIST_DIR}/${APP_NAME}-arm64"

  echo "Creating Universal binary (x86_64 + arm64)..."
  lipo -create -output "${MACOS_DIR}/${APP_NAME}" "${DIST_DIR}/${APP_NAME}-x86_64" "${DIST_DIR}/${APP_NAME}-arm64"
  rm -f "${DIST_DIR}/${APP_NAME}-x86_64" "${DIST_DIR}/${APP_NAME}-arm64"
fi

if [ -f "${PROJECT_DIR}/Assets/AppIcon.icns" ]; then
  cp "${PROJECT_DIR}/Assets/AppIcon.icns" "${RESOURCES_DIR}/AppIcon.icns"
fi

if [ "${BUNDLE_MODELS}" -eq 1 ]; then
  stage_bundled_models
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
    <string>${BUILD_NUMBER}</string>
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

if [ "${INSTALL_FLAG}" -eq 1 ]; then
  rm -rf "/Applications/${APP_NAME}.app"
  cp -R "${APP_BUNDLE}" "/Applications/${APP_NAME}.app"
  echo "Installed to /Applications/${APP_NAME}.app"
fi

if [ "${DMG_FLAG}" -eq 1 ]; then
  DMG_STAGE="${DIST_DIR}/dmg-stage"
  DMG_OUT="${DIST_DIR}/${APP_NAME}-v${VERSION}-universal.dmg"
  mkdir -p "${DMG_STAGE}"
  cp -R "${APP_BUNDLE}" "${DMG_STAGE}/"
  ln -s /Applications "${DMG_STAGE}/Applications"
  hdiutil create -volname "${APP_NAME}" -srcfolder "${DMG_STAGE}" -ov -format UDZO "${DMG_OUT}" >/dev/null
  rm -rf "${DMG_STAGE}"
  DMG_SHA256="$(shasum -a 256 "${DMG_OUT}" | awk '{print $1}')"
  RELEASE_NOTES="${OMNITYPE_RELEASE_NOTES:-OmniType v${VERSION} — Offline-first TinyASR (English built-in, 1-click Bangla & 10+ language packs, zero API key needed) + minimal Red/Green capsule HUD.}"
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
du -sh "${APP_BUNDLE}"
