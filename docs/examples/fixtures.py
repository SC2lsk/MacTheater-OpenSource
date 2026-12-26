"""Generate regression fixtures inside the fresh test directory passed by smoke.sh."""
from pathlib import Path
import json, sys
from zipfile import ZipFile, ZipInfo, ZIP_STORED
base = Path(__file__).resolve().parent / 'bigfont'
root = Path(sys.argv[1])
for case in ('upgrade','conflict','scope','traversal','symlink','unknown','mismatch','signature','budget','host','native','duplicate'):
    m = json.loads((base/'manifest.json').read_bytes()); css = b'body { color: navy; }'
    extra = []
    if case=='upgrade': m['version']='1.1.0'
    if case=='scope': m['capabilities'].append('nativeCode')
    if case=='traversal': extra.append(('../escape.css',b'bad',0o100644))
    if case=='symlink': extra.append(('link.css',b'another',0o120777))
    if case=='unknown': extra.append(('unused.txt',b'unknown',0o100644))
    if case=='mismatch': m['entry']['scripts']=['scripts/x.js']
    if case=='signature': m['signature']={'fake':'claim'}
    if case=='budget': css=b'a'*262145
    if case=='host': m['minHostVersion']='2.0.0'
    if case=='native': extra.append(('lib.so',b'bin',0o100755))
    if case=='duplicate': extra.append(('STYLES/SITE.CSS',b'dup',0o100644))
    with ZipFile(root/(case+'.mtmod'),'w') as z:
        for path,data,mode in [('manifest.json',json.dumps(m).encode(),0o100644),('styles/site.css',css,0o100644),*extra]:
            i=ZipInfo(path);i.external_attr=mode<<16;i.create_system=3;z.writestr(i,data,compress_type=ZIP_STORED)
