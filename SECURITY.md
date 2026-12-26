# Security and privacy

Report security issues privately through GitHub Security Advisories when enabled. Never attach credentials, raw audio, a flash dump or unredacted logs to public reports.

The Mac stores service credentials in Keychain. Device NVS and flash backups may be readable with physical access. Keep backups private and revoke credentials before transferring hardware. Updating preserves data. A firmware update is not a factory reset.

Recordings stay local until features that transmit them are enabled. OpenAI, Todoist, custom webhooks, the gateway and notification forwarding have different recipients. Review each destination before authorizing pending uploads. Only install trusted releases.

Run the public index check and a secret scan before pushing. Revoke and replace any exposed credentials immediately. Removing a file does not remove it from Git history.
