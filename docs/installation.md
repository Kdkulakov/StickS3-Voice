# Installation

## Before you start

Use an M5Stack StickS3 with 8 MiB flash, a USB data cable and macOS 14 or later. Disconnect other ESP development boards and close serial monitors. Internet access is required to fetch firmware.

Check **About This Mac** for your processor. Choose the arm64 archive for Apple silicon and x86_64 for Intel. Verify the downloaded archive against SHA256SUMS using `shasum -a 256 filename.zip`. Extract the app into Applications. Builds are ad hoc signed and may be blocked by Gatekeeper. If the publisher cannot be verified, inspect and [build the source](build.md) yourself.

## Setup Assistant

1. Open StickS3 Voice. The assistant appears once on a fresh profile. You can close it, skip optional steps with Next or reopen it from the app menu.
2. On the Firmware screen, click **Flash firmware to device** and connect one StickS3 over USB. If already connected, the download starts immediately. For a new board, hold Power until the green light flashes and release.
3. The app downloads and verifies the latest stable release, backs up the device and writes the firmware. Confirm the board model if it is unrecognized. Read the [firmware instructions](firmware.md) before first use. Keep USB connected until verification and restart finish.
4. Press Pair on the Mac and confirm with A on StickS3 within 20 seconds.
5. Open Settings → Device. Save a 2.4 GHz network if you plan to use online features. Adjust the screen, volume and weather city.
6. Configure only the [services](configuration.md) you want. Record a short Diary entry and check playback in the Mac library.
