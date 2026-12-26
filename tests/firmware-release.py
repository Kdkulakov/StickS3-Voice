"""Offline acceptance check for a packaged StickS3 release."""
import hashlib
import json
import sys
import zipfile
from pathlib import Path

root = Path(sys.argv[1] if len(sys.argv) > 1 else 'dist')
manifest = json.loads((root / 'firmware-manifest.json').read_text())
archive = root / 'StickS3-Firmware.zip'
assert manifest['model'] == 'StickS3' and manifest['chip'] == 'esp32s3' and manifest['layout'] == 1
assert hashlib.sha256(archive.read_bytes()).hexdigest() == manifest['archiveSHA256']
expected = [('bootloader.bin', 0, 0x8000), ('partition-table.bin', 0x8000, 0x1000),
            ('sticks3_voice.bin', 0x10000, 0x3f0000)]
with zipfile.ZipFile(archive) as bundle:
    assert bundle.namelist() == [name for name, _, _ in expected]
    assert len(manifest['images']) == len(expected)
    for item, (name, offset, capacity) in zip(manifest['images'], expected):
        data = bundle.read(name)
        assert (item['name'], item['offset']) == (name, offset)
        assert 0 < len(data) == item['size'] <= capacity
        assert hashlib.sha256(data).hexdigest() == item['sha256']
        assert b'/Users/' not in data and b'/Volumes/' not in data
        if name == 'partition-table.bin':
            assert item['sha256'] in Path('macos/Firmware.swift').read_text()
        if name == 'sticks3_voice.bin':
            assert data[48:80].split(b'\0')[0].decode() == manifest['version']
print('Release archive, flash regions, partition compatibility and version verified.')
