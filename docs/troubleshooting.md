# Troubleshooting

| Symptom | Action |
| --- | --- |
| No USB device | Try a data cable, disconnect other ESP boards and close serial monitors. Use download mode for first install. |
| Pair unavailable | Return to the device menu. If already paired to a different Mac, clear the old pairing on the device before pairing again. |
| No release | Check your internet connection, GitHub API rate limits and the [public release](https://github.com/Kdkulakov/StickS3-Voice/releases/latest). Both the firmware archive and manifest are required. |
| Wrong layout or checksum | Stop. Check the board, release source and archive. Never bypass the check. |
| Interrupted flash | Keep your backup. Re-enter download mode and follow [recovery](firmware.md). |
| Webhook queue grows | Save both URL and token, update legacy firmware and check HTTPS trust. Use Test. Check for a previous delivery before retrying an ambiguous request. |
| Wi-Fi offline | Connect over USB, open Device settings and return StickS3 to its main menu. Firmware 1.0.1 reports the Wi-Fi stage automatically. No API call is needed to check Wi-Fi. |
| No saved network visible | Check the exact network name and make sure the router broadcasts it on 2.4 GHz. StickS3 retries automatically, with up to five minutes between scans. |
| Authentication failed | Check the router security mode and use Replace password to update the saved password. Save the change. |
| Bluetooth pairing fails after updating | Install firmware 1.0.1, reopen the Mac app and check the Mac tab before clearing any pairings. This version restores the previous Bluetooth control handles. |
| Mac remote or banners unavailable | Check Bluetooth, Accessibility, notification settings and Focus. |
| Keychain prompt | Verify the app identity before allowing access. Rebuilt apps can trigger another prompt. |
| Unsupported SDK | Confirm the selected Xcode SDK or ESP-IDF 5.5.3, as applicable. |

When reporting problems, include versions, board model and the failing step. Redact tokens, URLs, private paths and network names.
