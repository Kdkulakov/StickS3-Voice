#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/macos
app="$PWD/StickS3 Voice.app"
stage="$PWD/.build/macos/app-build"
if ! mkdir "$stage"; then
  printf '%s\n' "Cannot create the app staging directory: $stage" >&2
  exit 1
fi
bundle="$stage/StickS3 Voice.app"
previous="$stage/previous.app"
cleanup() {
  if [ -e "$previous" ] && [ ! -e "$app" ]; then
    mv "$previous" "$app" || return
  fi
  rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

./scripts/prepare-opus.sh
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/macos/modules"
target="${STICKS3_MAC_ARCH:-$(uname -m)}-apple-macosx14.0"
cmake -S firmware/components/opus/upstream -B .build/macos/opus \
  "-DCMAKE_C_FLAGS=-ffile-prefix-map=\"$PWD\"=." \
  -DCMAKE_OSX_SYSROOT="$(xcrun --sdk macosx --show-sdk-path)" -DCMAKE_BUILD_TYPE=Release -DOPUS_BUILD_TESTING=OFF -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DCMAKE_OSX_ARCHITECTURES="${target%%-*}"
cmake --build .build/macos/opus --parallel
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
./scripts/prepare-esptool.sh "${target%%-*}" "$bundle/Contents/Helpers"
cp firmware/components/opus/upstream/COPYING "$bundle/Contents/Resources/Opus-LICENSE.txt"
cp macos/webhook-test.ogg docs/esptool-LICENSE.txt THIRD_PARTY.md "$bundle/Contents/Resources/"
cp firmware/main/openai_probe.wav "$bundle/Contents/Resources/"
cp macos/Info.plist "$bundle/Contents/Info.plist"
repo="${STICKS3_REPOSITORY:-${GITHUB_REPOSITORY:-}}"
plutil -insert FirmwareRepository -string "$repo" "$bundle/Contents/Info.plist"
if [ -n "${GITHUB_REF_NAME:-}" ] && [ "${GITHUB_REF_TYPE:-}" = tag ]; then
  plutil -replace CFBundleShortVersionString -string "${GITHUB_REF_NAME#v}" "$bundle/Contents/Info.plist"
fi
cp macos/AppIcon.icns "$bundle/Contents/Resources/"
xcrun swiftc -O -swift-version 5 -target "$target" \
  -Xfrontend -disable-sandbox -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
  -import-objc-header macos/OpusBridge.h -I firmware/components/opus/upstream/include \
  macos/*.swift .build/macos/opus/libopus.a -o "$bundle/Contents/MacOS/StickS3 Voice"
codesign --force --sign - "$bundle"
codesign --verify --deep --strict "$bundle"
if [ -e "$app" ]; then
  mv "$app" "$previous"
fi
mv "$bundle" "$app"
printf '%s\n' "$app"
