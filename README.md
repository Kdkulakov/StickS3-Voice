# StickS3 Voice

Record voice notes on an M5Stack StickS3 and import them into a Mac library over USB. Add your own services for transcription, summaries, voice tasks or webhook delivery. Recording and USB import work without an online account.

## Quick start

1. Open **Releases** on this repository. Download the macOS archive for Apple Silicon (arm64) or Intel (x86_64). If there is no release yet, [build from source](docs/build.md).
2. Extract **StickS3 Voice.app** and move it to Applications on macOS 14 or newer.
3. Connect one **M5Stack StickS3** with a USB data cable. Open the app and follow Setup Assistant. The first installation replaces the current firmware. Keep the verified device backup private.
4. Pair over USB, confirming with **A**. Use **B** to select Diary and **A** to start and stop recording. Reconnect to import audio.

Read the [installation guide](docs/installation.md) before flashing. StickS3 Voice does not run on StickC or StickC Plus.

## Features

| Tile | Use |
| --- | --- |
| Diary | Record notes and optionally generate transcripts and summaries |
| TinyAI | Ask a voice question over Wi-Fi and listen to the reply |
| Todoist | Dictate a task for your Inbox |
| Diarynchy | Post voice recordings to a user-configured HTTPS webhook |
| Timer / Cherry | Run a countdown or 25/5 focus sessions |
| SOS | Open a chosen YouTube video on the paired Mac over USB |
| Mac / Intercom | Launch apps, control media or send live microphone audio via Bluetooth |
| Projector / BTShoot | Control compatible projectors or a phone camera |
| Info | View battery, weather, pending recordings and free space |

## Guides

- [Installation and pairing](docs/installation.md)
- [Settings, services and controls](docs/configuration.md)
- [Firmware updates and recovery](docs/firmware.md)
- [Build and release instructions](docs/build.md)
- [Troubleshooting](docs/troubleshooting.md)
- [Security and privacy](SECURITY.md) · [Contributing](CONTRIBUTING.md) · [Third-party materials](THIRD_PARTY.md)

The Mac interface follows the preferred system language (Russian or English, with English fallback). No shared API keys, default webhook or hosted gateway are supplied.
