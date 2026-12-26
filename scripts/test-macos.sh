#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/macos/modules"
work=$(mktemp -d "$PWD/.build/tests.XXXXXX")
trap 'rm -rf "$work"' EXIT
openssl req -x509 -nodes -newkey rsa:2048 -subj /CN=test.invalid -days 1 -keyout "$work/test.key" -out "$work/test.pem" 2>/dev/null
sources=()
for f in macos/*.swift; do
  if [ "$f" != macos/App.swift ] && [ "$f" != macos/Setup.swift ]; then sources+=("$f"); fi
done
for f in tests/*.swift; do sed 's/@main//g' "$f" > "$work/${f##*/}"; done
cat > "$work/Runner.swift" <<'SWIFT'
@main struct Runner {
    @MainActor static func main() async throws {
        try await FirmwareTests.main()
        WiFiDeletionTests.main()
        try await KeychainMigrationTest.main()
        try GatewaySettingsTest.main()
        try NoteDeletion.main()
        try await DiarynchyFlow.main()
        try await TodoistTests.main()
        try await RunProbeTests.main()
        try await USBMediaTests.main()
        try MacRemoteChecks.main()
    }
}
SWIFT
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" -Xfrontend -disable-sandbox \
  -import-objc-header macos/OpusBridge.h -I firmware/components/opus/upstream/include \
  "${sources[@]}" "$work"/*.swift .build/macos/opus/libopus.a -o "$work/tests"
"$work/tests" "$work/test.pem"
