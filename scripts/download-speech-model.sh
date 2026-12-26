#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
dest="$root/MacTheater/Resources/Speech/ggml-large-v3-turbo-q5_0.bin"
url="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin"
expected="394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"

if [[ -f "$dest" ]]; then
  actual="$(shasum -a 256 "$dest" | awk '{print $1}')"
  if [[ "$actual" == "$expected" ]]; then
    printf '模型已存在且校验通过：%s\n' "$dest"
    exit 0
  fi
  printf '现有模型校验失败，删除后重新下载：%s\n' "$dest" >&2
  rm -f -- "$dest"
fi

tmp="$(mktemp "${TMPDIR:-/tmp}/mactheater-whisper.XXXXXXXX")"
cleanup() { rm -f -- "$tmp"; }
trap cleanup EXIT

curl -fL --retry 3 --connect-timeout 20 -o "$tmp" "$url"
actual="$(shasum -a 256 "$tmp" | awk '{print $1}')"
[[ "$actual" == "$expected" ]] || { printf '模型 SHA-256 不匹配：%s\n' "$actual" >&2; exit 1; }
mv "$tmp" "$dest"
trap - EXIT
printf '模型已下载并校验通过：%s\n' "$dest"
