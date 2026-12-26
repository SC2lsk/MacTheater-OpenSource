#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
out="$root/release/MacTheater-1.5.1-source.zip"
stage="$(mktemp -d "${TMPDIR:-/tmp}/mactheater-source.XXXXXXXX")"
cleanup() { rm -rf -- "$stage"; }
trap cleanup EXIT

mkdir -p "$stage/MacTheater-1.5.1"
rsync -a \
  --exclude '.build/' \
  --exclude '.swiftpm/' \
  --exclude 'DerivedData/' \
  --exclude '__pycache__/' \
  --exclude '.DS_Store' \
  --exclude 'build/' \
  --exclude 'release/' \
  --exclude '.git/' \
  --exclude '.tools/' \
  --exclude '.cache/' \
  --exclude '.ocr-*' \
  --exclude 'MacTheater/Resources/Speech/ggml-large-v3-turbo-q5_0.bin' \
  "$root/" "$stage/MacTheater-1.5.1/"

mkdir -p "$root/release"
rm -f -- "$out"
(cd "$stage" && ditto -c -k --sequesterRsrc --keepParent MacTheater-1.5.1 "$out")
shasum -a 256 "$out"
printf '源码包已生成：%s\n' "$out"
