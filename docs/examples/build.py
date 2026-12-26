"""Rebuild the example deterministically (Python 3 standard library only)."""
from pathlib import Path
from zipfile import ZipFile, ZipInfo, ZIP_DEFLATED
from hashlib import sha256

base = Path(__file__).resolve().parent
out = base / 'example.bigfont-1.0.0.mtmod'
with ZipFile(out, 'w') as archive:
    for name in ('manifest.json', 'styles/site.css'):
        info = ZipInfo(name)
        info.create_system = 3
        info.external_attr = 0o100644 << 16
        archive.writestr(info, (base / 'bigfont' / name).read_bytes(), compress_type=ZIP_DEFLATED)
print(sha256(out.read_bytes()).hexdigest(), out.name)
