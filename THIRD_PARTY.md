# Third-party materials

* The macOS helper is [esptool 5.4.0](https://github.com/espressif/esptool/tree/v5.4.0), distributed as a separate executable from the official binaries. See the [GPL v2 license](https://github.com/espressif/esptool/blob/v5.4.0/LICENSE) and [corresponding sources](https://github.com/espressif/esptool/archive/refs/tags/v5.4.0.tar.gz).
* IBM Plex Sans SemiBold display glyphs use the SIL Open Font License in firmware/fonts/OFL-IBM-Plex.txt.
* Audio uses [Opus 1.5.2](https://github.com/xiph/opus/blob/v1.5.2/COPYING) and [libfvad 1.0](https://github.com/dpirch/libfvad/blob/v1.0/LICENSE) under BSD licenses.
* Test audio is synthesized using eSpeak (-v en-us -s 145), saying “Stick S three. Voice test.” FFmpeg converts it to mono 16 kHz PCM, WAV and Ogg Opus.
* ESP-IDF, M5Unified, M5GFX, LittleFS, cJSON and the WebSocket client are resolved at build time. See the component manifests and lock files for versions.
