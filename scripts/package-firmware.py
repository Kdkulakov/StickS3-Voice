#!/usr/bin/env python3
"""Pack only the three explicitly allowed ESP-IDF flash regions."""
import hashlib
import json
import re
import sys
import zipfile
from pathlib import Path

version = sys.argv[1]
if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version):
    raise SystemExit('Use a numeric version like 1.2.3')
build = Path('firmware/build')
if json.loads((build/'project_description.json').read_text())['project_version'] != version:
    raise SystemExit('Rebuild firmware with -DPROJECT_VER=' + version)
out = Path('dist')
out.mkdir(exist_ok=True)
images = []
with zipfile.ZipFile(out/'StickS3-Firmware.zip', 'w') as bundle:
    for file, offset, limit in [('bootloader/bootloader.bin', 0, 0x8000),
                                ('partition_table/partition-table.bin', 0x8000, 0x9000),
                                ('sticks3_voice.bin', 0x10000, 0x400000)]:
        data = (build/file).read_bytes()
        if not data or offset + len(data) > limit:
            raise SystemExit('Image outside allowed partition')
        name = Path(file).name
        bundle.writestr(name, data)
        images.append(dict(name=name, offset=offset, size=len(data), sha256=hashlib.sha256(data).hexdigest()))
manifest = dict(model='StickS3', chip='esp32s3', layout=1, version=version, images=images,
                archiveSHA256=hashlib.sha256((out/'StickS3-Firmware.zip').read_bytes()).hexdigest())
(out/'firmware-manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
