#!/bin/bash
# Compile ONLY, never connect or install. Destination must be a new path.
set -euo pipefail
cd "$(dirname "$0")"
out=${1:?usage: build.sh /absolute/new/mt-samba-catalog}
[[ "$out" = /* && ! -e "$out" && ${out##*/} = mt-samba-catalog ]]
keg=$(cd /opt/homebrew/opt/samba && pwd -P)
[[ "$keg" = /opt/homebrew/Cellar/samba/* ]]
header=$(python3 - "$keg" <<'PY'
import pathlib,sys
h=list((pathlib.Path(sys.argv[1])/'include').rglob('libsmbclient.h')); assert len(h)==1; print(h[0].parent)
PY
)
/usr/bin/clang -std=c11 -D_DARWIN_C_SOURCE -Wall -Wextra -Werror -Os -I"$header" catalog.c -L"$keg/lib" -lsmbclient -o "$out"
/usr/bin/codesign --force --sign - "$out"
/usr/bin/otool -L "$out"; /usr/bin/shasum -a 256 "$out"
