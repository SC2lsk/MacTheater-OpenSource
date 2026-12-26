#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""独立安装包只读审计：基线依赖清单 + 自包含 otool 复验 + ad-hoc 签名 + 哈希。

只读取 .app/.dmg，不修改任何文件。默认审计 1.5.1 正式输出目录：

    python3 Scripts/standalone_verify.py

输出（stdout）可直接重定向为验收证据；有 FAIL 时 exit 1。

检查范围：
  - 基线 1.5.1 .app 的全部非系统 dylib 闭包（otool）及 Vulkan ICD dlopen 依赖；
  - 独立包内 143 个 Mach-O：全部 arm64，无 /opt/homebrew /usr/local 依赖，
    非系统依赖只能是 @loader_path 且必须解析到 Contents/Frameworks 内；
  - 140 个 Frameworks dylib 的 LC_ID_DYLIB、140 个 LC_RPATH 清理情况；
  - 主程序内嵌的 mt-samba-catalog SHA-256 pin 与 helper 实际哈希一致（否则 M05 catalogTool）；
  - Vulkan ICD manifest（library_path → bundle 内 libMoltenVK.dylib）与
    Info.plist LSEnvironment.VK_LOADER_SEARCH_ONLY_IN_BUNDLE=1；
  - 基线资源未改（Info.plist 仅新增 LSEnvironment），版本仍为 1.5.1 / minOS 14.0；
  - codesign --verify --deep --strict、Signature=adhoc、无 Developer ID、spctl 实测；
  - SHA256SUMS 逐项校验与 DMG SHA-256。
"""

from __future__ import annotations

import argparse
import hashlib
import os
import plistlib
import subprocess
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
import standalone_package as sp  # noqa: E402


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def file_map(root: Path) -> dict:
    root = root.resolve()
    return {
        p.relative_to(root).as_posix(): p
        for p in sorted(root.rglob("*"))
        if p.is_file() and not p.is_symlink()
    }


def capture(argv, cwd=None):
    proc = subprocess.run(
        [str(x) for x in argv], cwd=str(cwd) if cwd else None,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        encoding="utf-8", errors="replace",
    )
    return proc.returncode, (proc.stdout + proc.stderr)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="MacTheater 1.5.1 独立安装包只读审计")
    parser.add_argument("--source", help="基线 .app（默认 build/base/MacTheater 1.5.1.app）")
    parser.add_argument("--app", help="独立 .app（默认 build/standalone/MacTheater 1.5.1.app）")
    parser.add_argument("--dmg", help="DMG 路径（默认 build/standalone/MacTheater-1.5.1-arm64.dmg）")
    parser.add_argument("--sums", help="SHA256SUMS 路径（默认 build/standalone）")
    args = parser.parse_args(argv)

    source = Path(args.source).resolve() if args.source else sp.default_source_app().resolve()
    output = sp.VERSION_DIR / "build" / "standalone"
    app = Path(args.app).resolve() if args.app else (output / "MacTheater 1.5.1.app").resolve()
    dmg = Path(args.dmg).resolve() if args.dmg else (output / "MacTheater-1.5.1-arm64.dmg").resolve()
    sums = Path(args.sums).resolve() if args.sums else (output / "SHA256SUMS").resolve()

    failures = []

    def check(condition, good, bad):
        if condition:
            print(f"  [PASS] {good}")
        else:
            print(f"  [FAIL] {bad}")
            failures.append(bad)

    print("=" * 78)
    print("MacTheater 1.5.1 独立安装包 · 只读审计")
    print(f"基线 app : {source}")
    print(f"独立 app : {app}")
    print(f"DMG      : {dmg}")
    print(f"SHA 清单 : {sums}")
    print("=" * 78)

    if not source.is_dir() or not app.is_dir():
        print("缺少基线或独立 app，退出。")
        return 2

    # ------------------------------------------------------------------
    # 1. 基线依赖清单
    # ------------------------------------------------------------------
    icds = sp.discover_vulkan_icd_manifests()
    icd_libraries = [str(item["library"]) for item in icds]
    base_entries = sp.collect_dependencies(source, extra_libraries=icd_libraries)
    base_summary = sp.closure_summary(base_entries)
    by_name = {
        e["path"].name: e for e in base_entries.values() if not e["root"]
    }
    print("\n== 1. 基线依赖清单（原始 1.5.1 .app；只读 otool -L 递归） ==")
    print(
        f"otool -L 非系统闭包: {base_summary['otool_count']} 个 dylib, "
        f"{base_summary['otool_bytes']:,} bytes = {base_summary['otool_bytes'] / 1048576:.2f} MiB"
    )
    print(
        f"Vulkan ICD dlopen 依赖: {base_summary['dlopen_count']} 个 "
        f"({', '.join(base_summary['dlopen_names']) or '-'}), "
        f"{base_summary['bytes'] - base_summary['otool_bytes']:,} bytes = "
        f"{(base_summary['bytes'] - base_summary['otool_bytes']) / 1048576:.2f} MiB"
    )
    print(
        f"合计: {base_summary['count']} 个非系统 dylib, {base_summary['bytes']:,} bytes = "
        f"{base_summary['bytes'] / 1048576:.2f} MiB"
    )
    print("\n基线 .app 三个 Mach-O 根的直接非系统依赖与 LC_RPATH:")
    for entry in sorted(
        (e for e in base_entries.values() if e["root"]), key=lambda e: e["rel"]
    ):
        print(f"  [{entry['rel']}]")
        for dep in entry["deps"]:
            if not sp.is_system_dep(dep):
                print(f"    {dep}")
        for rpath in sp.otool_rpaths(entry["path"]):
            print(f"    LC_RPATH {rpath}")
    print("\n基线闭包清单（文件名 | 字节 | 原始真实路径）:")
    for name in sorted(by_name):
        entry = by_name[name]
        print(f"  {name}\t{entry['path'].stat().st_size}\t{entry['path']}")

    # ------------------------------------------------------------------
    # 2. 独立包自检
    # ------------------------------------------------------------------
    expected_frameworks = set(base_summary["names"])
    print("\n== 2. 独立包结构 / otool 复验 ==")
    try:
        stats = sp.audit_standalone_app(app, expected_frameworks=expected_frameworks)
        print(f"  [PASS] 自包含 otool 审计：{stats['macho_count']} 个 Mach-O（3 根 + "
              f"{stats['framework_count']} Frameworks），{stats['reference_count']} 条非系统依赖全部为 "
              f"@loader_path 并解析到 bundle 内；无 /opt/homebrew、/usr/local、@rpath 残留")
        print(f"  [PASS] Frameworks: {stats['framework_count']} 个 dylib, "
              f"{stats['framework_bytes']:,} bytes = {stats['framework_bytes'] / 1048576:.2f} MiB")
        print(f"  [PASS] Vulkan ICD manifest: {stats['vulkan_manifest_count']} 个 "
              f"({', '.join(m['manifest'] for m in stats['vulkan_manifests'])})")
        print(f"  [PASS] Info.plist LSEnvironment.{sp.VULKAN_BUNDLE_ENV}=1")
    except sp.PackagingError as exc:
        print(f"  [FAIL] {exc}")
        failures.append(str(exc))

    try:
        pin = sp.verify_samba_catalog_pin(app)
        check(
            True,
            f"mt-samba-catalog pin 与 helper 实际 SHA-256 一致（{pin['helper_sha256'][:16]}…）",
            "",
        )
    except sp.PackagingError as exc:
        check(False, "", f"mt-samba-catalog pin 审计失败：{exc}")

    # 关键二进制 otool -L 摘要
    print("\n关键 Mach-O 的 otool -L（非系统依赖）：")
    for rel in ["Contents/MacOS/MacTheater", "Contents/MacOS/mt-samba-catalog",
                "Contents/Resources/Speech/whisper-cli",
                "Contents/Frameworks/libsmbclient.0.8.1.dylib",
                "Contents/Frameworks/libvulkan.1.4.363.dylib",
                "Contents/Frameworks/libMoltenVK.dylib"]:
        path = app / rel
        if not path.exists():
            check(False, "", f"缺少关键文件 {rel}")
            continue
        deps = sp.otool_deps(path)
        external = [d for d in deps if not sp.is_system_dep(d)]
        print(f"  [{rel}] 非系统 {len(external)} 条:")
        for dep in external:
            print(f"    {dep}")

    # ------------------------------------------------------------------
    # 3. 基线资源/Info.plist 对比
    # ------------------------------------------------------------------
    print("\n== 3. 与基线的文件级对比（业务内容/版本未改） ==")
    source_files = file_map(source)
    app_files = file_map(app)
    mutable = {
        "Contents/MacOS/MacTheater",
        "Contents/MacOS/mt-samba-catalog",
        "Contents/Resources/Speech/whisper-cli",
        "Contents/_CodeSignature/CodeResources",
        "Contents/Info.plist",
    }
    unchanged_bad = []
    for rel, path in sorted(source_files.items()):
        if rel in mutable:
            continue
        if rel not in app_files or sha256(path) != sha256(app_files[rel]):
            unchanged_bad.append(rel)
    check(not unchanged_bad, f"基线其余 {len(source_files) - len(mutable)} 个文件（模型/资源/图标等）逐字节未改",
          f"基线非 Mach-O 资源被改：{unchanged_bad}")

    src_info = plistlib.loads((source / "Contents" / "Info.plist").read_bytes())
    app_info = plistlib.loads((app / "Contents" / "Info.plist").read_bytes())
    ls_env = dict(app_info.get("LSEnvironment") or {})
    app_info_without = dict(app_info)
    app_info_without.pop("LSEnvironment", None)
    check(app_info_without == src_info,
          "Info.plist 除新增 LSEnvironment 外与基线完全一致（含 1.5.1 / com.mactheater.cinema / minOS 14.0）",
          "Info.plist 语义与基线不一致（除 LSEnvironment 外）")
    check(ls_env == {sp.VULKAN_BUNDLE_ENV: "1"},
          f"LSEnvironment 仅包含 {sp.VULKAN_BUNDLE_ENV}=1",
          f"LSEnvironment 内容异常：{ls_env}")
    check(
        src_info.get("CFBundleShortVersionString") == "1.5.1"
        and src_info.get("CFBundleVersion") == "1.5.1"
        and src_info.get("CFBundleIdentifier") == "com.mactheater.cinema"
        and src_info.get("LSMinimumSystemVersion") == "14.0",
        "版本/标识/minOS：1.5.1 / 1.5.1 / com.mactheater.cinema / 14.0（未改）",
        "版本/标识/minOS 与 1.5.1 基线不一致",
    )
    expected_new = {f"Contents/Frameworks/{name}" for name in expected_frameworks}
    expected_new.add("Contents/Resources/vulkan/icd.d/MoltenVK_icd.json")
    new_files = set(app_files) - set(source_files)
    check(new_files == expected_new,
          f"新增文件恰为 {len(expected_new)} 个（140 Frameworks + 1 Vulkan ICD manifest）",
          f"新增文件集合不符：多 {sorted(new_files - expected_new)[:5]}，缺 {sorted(expected_new - new_files)[:5]}")
    check(set(source_files) <= set(app_files), "基线文件全部仍存在", "独立包缺少基线文件")
    print(f"  独立包普通文件总数: {len(app_files)}（基线 {len(source_files)} + 新增 {len(new_files)}）")

    # ------------------------------------------------------------------
    # 4. 签名 / Gatekeeper
    # ------------------------------------------------------------------
    print("\n== 4. 签名与 Gatekeeper 状态 ==")
    rc, text = capture(["/usr/bin/codesign", "--verify", "--deep", "--strict", "--verbose=4", app])
    for line in text.strip().splitlines():
        print(f"  codesign-verify: {line}")
    check(rc == 0, "codesign --verify --deep --strict 通过", f"codesign verify 失败（rc={rc}）")

    rc, text = capture(["/usr/bin/codesign", "-dv", "--verbose=4", app])
    for line in text.strip().splitlines():
        if any(key in line for key in ("Identifier=", "Format=", "CodeDirectory", "Signature=",
                                       "TeamIdentifier=", "Authority=", "Sealed Resources")):
            print(f"  codesign-dv: {line}")
    check("Signature=adhoc" in text and "flags=0x2(adhoc)" in text,
          "签名为 adhoc（无 Developer ID / 无 TeamIdentifier）",
          "签名不是预期的 adhoc")

    rc, text = capture(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"])
    print("  security find-identity -v -p codesigning:")
    for line in text.strip().splitlines()[:6]:
        print(f"    {line}")
    check("0 valid identities found" in text,
          "本机无 Developer ID 代码签名身份 → 无法 notarize（如实记录）",
          "意外发现可用代码签名身份；需人工核查是否误用")

    rc, text = capture(["/usr/sbin/spctl", "-a", "-vvv", "-t", "execute", app])
    print("  spctl -a -vvv -t execute（ad-hoc 包预期被拒；本地无 quarantine 仍可启动）:")
    for line in text.strip().splitlines():
        print(f"    {line}")
    print(f"    spctl exit={rc}")
    check("rejected" in text.lower(),
          "spctl 实测 rejected（ad-hoc 无公证；不声称 Gatekeeper 放行下载文件）",
          "spctl 未按预期拒绝；请人工复核 Gatekeeper 状态")

    rc, text = capture(["/usr/bin/xattr", "-l", app])
    xattrs = [line.strip() for line in text.splitlines() if line.strip()]
    print("  app 根 xattr: " + ("; ".join(xattrs) if xattrs else "（无）"))
    check("com.apple.quarantine" not in text,
          "本地交付 .app 无 com.apple.quarantine（Finder 双击不受下载隔离拦截）",
          "app 带 com.apple.quarantine")
    rc, text = capture(["/usr/bin/xattr", "-l", dmg]) if dmg.exists() else (1, "")
    check("com.apple.quarantine" not in text, "本地交付 .dmg 无 com.apple.quarantine",
          "dmg 带 com.apple.quarantine")

    # ------------------------------------------------------------------
    # 5. SHA256SUMS / DMG
    # ------------------------------------------------------------------
    print("\n== 5. SHA256SUMS 与 DMG ==")
    if dmg.exists():
        print(f"  DMG: {dmg.stat().st_size:,} bytes；SHA-256 = {sha256(dmg)}")
    else:
        check(False, "", f"缺少 DMG：{dmg}")

    if sums.is_file():
        rc, text = capture(["/usr/bin/shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=sums.parent)
        lines = text.splitlines()
        bad = [line for line in lines if not line.endswith(": OK")]
        print(f"  shasum -a 256 -c SHA256SUMS: rc={rc}, OK={sum(1 for l in lines if l.endswith(': OK'))}, "
              f"总行 {len(lines)}")
        if bad:
            for line in bad[:10]:
                print(f"    {line}")
        check(rc == 0 and not bad, f"SHA256SUMS {len(lines)}/{len(lines)} 条全部 OK",
              f"SHA256SUMS 校验失败：{bad[:3]}")
        expected_lines = 1 + len(app_files)
        check(len(lines) == expected_lines,
              f"SHA256SUMS 行数 = 1 (DMG) + {len(app_files)} (app 文件) = {expected_lines}",
              f"SHA256SUMS 行数 {len(lines)} 不等于 {expected_lines}")
        sums_lines = sums.read_text(encoding="utf-8").splitlines()
        dmg_entries = [line for line in sums_lines if line.endswith(f"  {dmg.name}")]
        dmg_ok = len(dmg_entries) == 1 and dmg_entries[0].split("  ", 1)[0] == sha256(dmg)
        check(dmg_ok, "SHA256SUMS 的 DMG 条目与实测 DMG SHA-256 一致", "SHA256SUMS 缺 DMG 条目或哈希不符")
    else:
        check(False, "", f"缺少 SHA256SUMS：{sums}")

    print("\n" + "=" * 78)
    if failures:
        print(f"审计结果：FAIL（{len(failures)} 项）")
        for item in failures:
            print(f"  - {item}")
        return 1
    print("审计结果：全部 PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
