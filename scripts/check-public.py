#!/usr/bin/env python3
"""Check the source index without printing secret values."""
import re
import subprocess
from pathlib import Path

blocked = re.compile(r'(^|/)(\.aws|private|artifacts|managed_components|upstream|\.build|build|\.env[^/]*|sdkconfig|\.DS_Store)(/|$)|\.(key|pem|csr|keystore|jks|p12|bin|zip|log|sqlite)$')
personal = re.compile(rb'/(?:Users|Volumes|home)/[^\s/]+/|-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----|https?://[^/\s"]*diarynchy[^/\s"]*/', re.I)
files = subprocess.check_output(['git', 'ls-files', '-z']).decode().split('\0')
bad = []
for name in filter(None, files):
    path = Path(name)
    if blocked.search(name) or path.is_symlink() or personal.search(path.read_bytes()):
        bad.append(name)
if bad:
    raise SystemExit('Review before publishing: ' + ', '.join(bad))
print(f'{len(files)-1} indexed files checked')
