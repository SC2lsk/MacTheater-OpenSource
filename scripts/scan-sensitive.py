#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Scan the release tree for accidental personal paths and credentials."""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
PATTERNS = [
    re.compile(rb"/Users/(?!example(?:/|\b)|tester(?:/|\b)|someone(?:/|\b)|demo(?:/|\b)|alice(?:/|\b)|\xe4\xbd\xa0(?:/|\b))[^/\s]+"),
    re.compile(rb"nas1\.local"),
    re.compile(rb"ANIMATE-HDD"),
    re.compile(rb"192\.168\.0\.3"),
    re.compile(rb"192\.168\.0\.110"),
    re.compile(rb"-----BEGIN [A-Z ]*PRIVATE KEY-----\r?\n[A-Za-z0-9+/=]{40,}"),
    re.compile(rb"sk-[A-Za-z0-9]{20,}"),
]
SKIP_PARTS = {".git", ".build", ".swiftpm", "DerivedData", "__pycache__", ".ocr-cache", ".tools", ".cache"}
SKIP_SUFFIXES = {".dmg", ".bin"}

hits = []
for path in ROOT.rglob("*"):
    if not path.is_file() or any(part in SKIP_PARTS for part in path.relative_to(ROOT).parts):
        continue
    if path.resolve() == Path(__file__).resolve():
        continue
    # GnuTLS ships a public RSA selftest key as a string constant; it is not a user credential.
    if path.name == "libgnutls.30.dylib":
        continue
    if path.suffix in SKIP_SUFFIXES:
        continue
    data = path.read_bytes()
    for pattern in PATTERNS:
        if pattern.search(data):
            hits.append((path.relative_to(ROOT), pattern.pattern.decode("ascii", "ignore")))
            break

for path, pattern in hits:
    print(f"FAIL {path}: {pattern}")
if hits:
    print(f"敏感信息扫描失败：{len(hits)} 个文件")
    sys.exit(1)
print("敏感信息扫描通过")
