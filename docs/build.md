# Build from source

Run commands from the project root. For a release use a clean checkout, including the checked-in dependency locks. Do not copy local build directories or credentials. Builds fetch dependencies over HTTPS.

## macOS

Use macOS 14+, full Xcode with the macOS SDK, CMake and curl. Select the Xcode developer directory with DEVELOPER_DIR if needed.

```sh
./scripts/build-macos.sh
./scripts/test-macos.sh
```

The script builds Opus and the native SwiftUI app, checks the pinned esptool archive and signs **StickS3 Voice.app** ad hoc. STICKS3_MAC_ARCH selects arm64 or x86_64. Run tests with the native architecture. All builds fetch firmware from the latest stable release of [Kdkulakov/StickS3-Voice](https://github.com/Kdkulakov/StickS3-Voice/releases/latest).

## StickS3 firmware

Install ESP-IDF 5.5.3 with ESP32-S3 support. Activate the ESP-IDF shell. The scripts use zsh and curl. Opus and libfvad sources are downloaded automatically.

```sh
./scripts/build-firmware.sh -DPROJECT_VER=1.0.0 build
./scripts/test-firmware.sh
python3 scripts/package-firmware.py 1.0.0
python3 tests/firmware-release.py
```

StickS3 output is in firmware/build. Release files are in dist. Use [backup and recovery](firmware.md) before replacing firmware. To flash from source use `./scripts/build-firmware.sh -p PORT flash`. The Mac updater supports StickS3 only.

## Releases

Push a semantic tag such as v1.0.0 after the source checks pass. GitHub Actions creates a draft with both Mac architectures, the StickS3 firmware archive, a StickS3 manifest and SHA256SUMS. Inspect the assets, check licensing and signatures, test USB installation and upgrade on a spare device, and add release notes before publishing as the latest stable release. Drafts and prereleases do not appear in the app.

The manifest contains the board, chip, numeric version, layout revision, archive hash and each image name, offset, size and SHA-256. An intentional partition change requires a reviewed app update and data migration procedure.
