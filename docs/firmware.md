# Firmware and recovery

Settings → Firmware retrieves the latest published stable GitHub release. The repository is embedded during CI builds. For a local build enter the trusted owner/repo. Only install releases from a source you trust. Checksums detect corrupt downloads and do not authenticate the publisher.

## USB installation

Connect exactly one StickS3. Finish recording, return to the device menu and close other serial apps. Check the release and confirm the model physically. Several ESP32-S3 boards share the USB identifiers. The app checks ESP32-S3 and 8 MiB flash. It cannot identify the enclosure.

- **First install** reads and verifies the full 8 MiB image. Backups and SHA-256 sidecars are in `~/Library/Application Support/StickS3 Voice/Backups/`. They include credentials and audio. Keep both files private. An incompatible partition layout requires erasing the new Diary and NVS areas before writing bootloader, partition table and app.
- **Update** compares the partition table and writes only the app region at 0x10000. NVS at 0x9000 and Diary at 0x400000 are preserved. This is a single-slot layout. Keep USB connected through verification and restart.
- **Restore backup** replaces all flash, including current settings and recordings. Select an app-created .bin with its original name and adjacent .sha256. The device identifier must match. Reconnect after restoration.

If interrupted, hold Power until green flashes, release, then retry installation or restore a known-good backup. Never upload backups to GitHub.

## Manual procedure

Install esptool 5.x and replace PORT with the serial port. Enter download mode first. Use a new private directory for every backup.

```sh
umask 077
esptool --chip esp32s3 --port PORT read-flash 0 0x800000 backup.bin
esptool --chip esp32s3 --port PORT verify-flash 0 backup.bin
```

For a first migration from stock firmware only, after successful backup verification, initialize the two data regions with `esptool --chip esp32s3 --port PORT erase-region 0x400000 0x400000` and `esptool --chip esp32s3 --port PORT erase-region 0x9000 0x6000`. Skip both erases when updating StickS3 Voice.

From an extracted and verified StickS3-Firmware.zip, run the first command for initial installation or the second for an update with matching layout.

```sh
esptool --chip esp32s3 --port PORT write-flash 0 bootloader.bin 0x8000 partition-table.bin 0x10000 sticks3_voice.bin
esptool --chip esp32s3 --port PORT write-flash 0x10000 sticks3_voice.bin
```

To restore the same device from a manual backup, use `esptool --chip esp32s3 --port PORT write-flash 0 backup.bin` and verify again.
