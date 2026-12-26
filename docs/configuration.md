# Configuration and controls

In the main menu B cycles through tiles and A opens a tile. In Diary, Diarynchy and Todoist, A starts or finishes a recording and B opens deletion confirmation. Check the Mac copy before deleting recordings.

## Settings on Mac

To change Wi-Fi, connect the paired StickS3 over USB and open **Device**. Add or delete networks, then click **Save to StickS3**. A new row with both fields empty is ignored. To delete a saved network, use its trash button. Clearing only its name is invalid.

The saved count comes from the device. The app checks the returned names and password presence before reporting success. This confirms storage. Check the connection indicator separately to confirm the board joined the network.

| Section | What to set |
| --- | --- |
| Device | Up to eight unique 2.4 GHz Wi-Fi networks. Leave the password blank only for an open network. Pick a weather city for Open-Meteo on Info. Adjust brightness, alerts, status sounds and TinyAI volume. Battery power limits the speaker. |
| Firmware | Click Flash firmware to device and connect one StickS3 over USB. To restore a backup, use the StickS3 Voice menu. |
| Server | Optional. For an existing compatible gateway, enter the host, PEM CA certificate and separate tokens for Mac and StickS3. Leave blank for direct processing. |
| OpenAI | Supply your own project key for transcription, summaries and extracting tasks on the Mac. Tests send sample audio. Direct TinyAI on StickS3 uses its own key under Device. Requests may incur charges. |
| Todoist | Enter your personal API token. Dictate one actionable task per recording. Direct Mac processing also requires OpenAI. |
| Diarynchy | Provide an HTTPS destination and bearer token. See below. |
| Cherry | Create Shortcuts named **Cherry Focus On** and **Cherry Focus Off** to enable and disable Do Not Disturb. Optionally set a YouTube track or playlist. Allow media keys to pause playback during breaks. Enable login launch for background control. |
| SOS | Save a YouTube video URL. Press A on SOS with a paired USB connection to open the video in the default browser. B returns to the menu. SOS does not contact emergency services. |
| Mac | Open the Mac tile, find S3 Mac via Bluetooth and confirm its PIN. Assign up to three launcher apps. Accessibility enables media control and optional notification forwarding. Banner source and title are visible on the device. |

## Webhook protocol

To record your thoughts in the Diarynchy AI journal, sign in at [diarynchy.com](https://diarynchy.com) and open **Developers** in your account. In **Settings → Diarynchy** on your Mac, paste the full webhook URL from that tab (on `app.diarynchy.com` or `api.diarynchy.com`) first, then paste your token and click **Save**.

Use a URL such as `https://example.org/voice` with your own receiver. Use HTTPS, a trusted certificate and an ASCII URL of at most 1024 bytes without embedded credentials or fragments. Supply a separate bearer token (1–256 characters). Editing the destination clears the draft token. The receiver must accept POST with a multipart/form-data field named `file`, filename `voice.ogg`, MIME type `audio/ogg` and an Authorization header using Bearer. Return HTTP 2xx only after storing the recording. Redirects are disabled. Handle possible retries.

**Test** sends a real synthetic recording to the entered address after confirmation. **Save** authorizes sending pending and future recordings. The Mac stores the pair in Keychain and syncs it to the paired board over USB. Old token-only settings are inactive until both fields are entered. Update legacy firmware before using new credentials. Until updated, old firmware may still contact its previous endpoint independently.

**Disconnect** clears the Mac configuration. Connect StickS3 and wait for confirmation to clear the device too. In-flight deliveries may finish. Revoke credentials at the receiver if a device is lost.

## Other controls

- Timer starts at five minutes. Before starting, press B to add a minute. A toggles pause. Hold B to exit.
- For Intercom, hold A to transmit live audio over Bluetooth. **The Mac output temporarily rises to 100%.** Keep headphones off and check the output device first.
- Use Projector for compatible HY300/HY320 infrared controls. Point the end opposite USB-C at the receiver. B selects and A sends. For a Bluetooth keyboard pair S3 Projector. Use arrows, Enter, Esc and Home.
- Pair BTShoot with your phone, open its camera and use A as the remote shutter.
