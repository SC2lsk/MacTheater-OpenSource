#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
dest="$root/MacTheater/Resources/Speech/whisper-cli"
commit="c331e9ca30b539cb5104150cabd654b6d6cd011c"
cache="$root/.cache"
archive="$cache/whisper.cpp-$commit.tar.gz"
cmake_bin="${CMAKE:-cmake}"
work="$(mktemp -d "${TMPDIR:-/tmp}/mactheater-whisper-build.XXXXXXXX")"
cleanup() { rm -rf -- "$work"; }
trap cleanup EXIT

mkdir -p "$cache"
if [[ ! -f "$archive" ]]; then
  curl -fL --retry 3 --connect-timeout 20 \
    -o "$archive.tmp" \
    "https://github.com/ggml-org/whisper.cpp/archive/$commit.tar.gz"
  mv "$archive.tmp" "$archive"
fi
mkdir -p "$work/src"
tar -xzf "$archive" -C "$work/src" --strip-components=1

"$cmake_bin" -S "$work/src" -B "$work/build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF \
  -DGGML_METAL=OFF \
  -DWHISPER_BUILD_TESTS=OFF \
  -DWHISPER_BUILD_EXAMPLES=ON \
  -DCMAKE_C_FLAGS="-ffile-prefix-map=$work/src=." \
  -DCMAKE_CXX_FLAGS="-ffile-prefix-map=$work/src=."
"$cmake_bin" --build "$work/build" --target whisper-cli -j 6

install -m 0755 "$work/build/bin/whisper-cli" "$dest"
/usr/bin/codesign --force --sign - "$dest"
user_home='/Users'"/"
if strings "$dest" | grep -F "$user_home" >/dev/null; then
  echo 'whisper-cli 仍包含个人路径，拒绝发布。' >&2
  exit 1
fi
shasum -a 256 "$dest"
printf 'whisper-cli 已重建：%s\n' "$dest"
