#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""从 1.5.1 正式基线 .app 生成完全不依赖 /opt/homebrew、/usr/local 的自包含安装包。

做四件事（幂等，可重复运行；原 .app 只读，绝不改写）：

1. 从基线 .app 的主程序、mt-samba-catalog、whisper-cli 出发，用 otool -L 递归求
   非系统 dylib 闭包（正确处理 @rpath 与 @loader_path，含 Samba 的 lib/private）；
   另收集 Vulkan loader 运行期 dlopen 的 MoltenVK ICD（otool 看不到）。
2. 把闭包 dylib 平铺复制到 Contents/Frameworks/，用 install_name_tool 把
   所有库 id 与依赖改成 @loader_path 相对引用，删除指向 /opt/homebrew、
   /usr/local、Xcode 与 @loader_path 外部目录的 LC_RPATH；把 ICD manifest 放进
   Contents/Resources/vulkan/icd.d 并加 LSEnvironment.VK_LOADER_SEARCH_ONLY_IN_BUNDLE=1。
3. 逐个重新 ad-hoc 签名（每个 Mach-O + 外层 .app）；同步主程序内嵌的
   mt-samba-catalog SHA-256 pin（helper 被改写/重签后哈希会变），并做
   otool / pin / codesign 自检。
4. 生成含 /Applications 快捷方式的压缩 DMG（UDZO）、SHA256SUMS，并重新挂载 DMG
   对挂载内的 app 做 codesign --verify --deep --strict 与逐文件哈希比对。

DMG 首选用标准 `hdiutil create -srcfolder`；若沙箱禁止 newfs 建盘，则回退
`hdiutil makehybrid -hfs` → 清除 FinderInfo → `hdiutil convert -format UDZO`。

用法：
    python3 Scripts/standalone_package.py build
    python3 Scripts/standalone_package.py build --source "/path/MacTheater 1.5.1.app" \
        --output "/path/独立安装包" --map-out /tmp/rewrite-map.tsv

默认源：build/base/MacTheater 1.5.1.app
默认输出：build/standalone/

注意（Gatekeeper）：本机无 Developer ID（security find-identity 0 valid），只能做
ad-hoc 签名，无法 notarize。脚本不会伪造签名，也不会绕过 Gatekeeper。
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
VERSION_DIR = SCRIPT_DIR.parents[1]  # 开源仓库根目录

SYSTEM_PREFIXES = ("/usr/lib/", "/System/Library/", "/Library/Apple/")
FORBIDDEN_REF_MARKERS = ("/opt/homebrew", "/usr/local")
APP_BUNDLE_ID = "com.mactheater.cinema"
SUPPORTED_MIN_OS = "14.0"
SAMBA_PIN_MARKER = b"MT_SAMBA_CATALOG_SHA256="

# Vulkan loader 会按这些目录扫描 ICD manifest；本机（Homebrew）唯一命中是 MoltenVK。
# libvulkan 通过 dlsym/dlopen 加载 manifest 里的 library_path，otool -L 看不到，
# 必须单独收集为「运行期 dlopen 依赖」。
VULKAN_ICD_DIRS = (
    "/opt/homebrew/etc/xdg/vulkan/icd.d",
    "/etc/xdg/vulkan/icd.d",
    "/opt/homebrew/etc/vulkan/icd.d",
    "/etc/vulkan/icd.d",
    "/opt/homebrew/share/vulkan/icd.d",
    "/usr/local/etc/vulkan/icd.d",
    "/usr/local/share/vulkan/icd.d",
    "/usr/share/vulkan/icd.d",
)
VULKAN_BUNDLE_ENV = "VK_LOADER_SEARCH_ONLY_IN_BUNDLE"


class PackagingError(RuntimeError):
    """可预期的打包/自检失败。"""


def log(message: str) -> None:
    print(f"[standalone] {message}", flush=True)


def run(argv, *, cwd=None, env=None, check=True):
    """运行外部命令；失败时带 stdout/stderr 抛出。"""
    argv = [str(x) for x in argv]
    proc = subprocess.run(
        argv,
        cwd=str(cwd) if cwd else None,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if check and proc.returncode != 0:
        raise PackagingError(
            "命令失败（exit %d）：%s\n--- stdout ---\n%s\n--- stderr ---\n%s"
            % (proc.returncode, " ".join(argv), proc.stdout, proc.stderr)
        )
    return proc


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def total_bytes(root: Path) -> int:
    return sum(p.stat().st_size for p in Path(root).rglob("*") if p.is_file())


def file_kind(path: Path) -> str:
    return run(["/usr/bin/file", "-b", str(path)]).stdout.strip()


def architectures(path: Path) -> list:
    return run(["/usr/bin/lipo", "-archs", str(path)]).stdout.split()


# ---------------------------------------------------------------------------
# Mach-O 依赖闭包
# ---------------------------------------------------------------------------


def discover_macho_roots(app: Path) -> list:
    """app 内 Frameworks 之外的全部 Mach-O（基线包只有 3 个：主程序、helper、whisper-cli）。"""
    app = Path(app)
    framework_dir = app / "Contents" / "Frameworks"
    roots = []
    for path in sorted((app / "Contents").rglob("*")):
        if not path.is_file() or path.is_symlink():
            continue
        if framework_dir in path.parents:
            continue
        if "Mach-O" in file_kind(path):
            roots.append(path)
    return roots


def otool_deps(path: Path) -> list:
    """otool -L 的依赖行（不含首行路径头）。对 dylib，第一条即其 LC_ID_DYLIB。"""
    lines = run(["/usr/bin/otool", "-L", str(path)]).stdout.splitlines()
    deps = []
    for line in lines[1:]:
        line = line.strip()
        if not line:
            continue
        deps.append(line.split(" (compatibility version", 1)[0].strip())
    return deps


def otool_rpaths(path: Path) -> list:
    lines = run(["/usr/bin/otool", "-l", str(path)]).stdout.splitlines()
    rpaths = []
    in_rpath = False
    for line in lines:
        stripped = line.strip()
        if stripped == "cmd LC_RPATH":
            in_rpath = True
            continue
        if in_rpath and stripped.startswith("path "):
            rpaths.append(stripped[len("path "):].split(" (offset", 1)[0])
            in_rpath = False
    return rpaths


def is_system_dep(dep: str) -> bool:
    return dep.startswith(SYSTEM_PREFIXES)


def is_system_rpath(rpath: str) -> bool:
    return rpath.startswith(SYSTEM_PREFIXES)


def resolve_dependency(dep: str, owner: Path, rpaths: list, executable_dir: Path) -> Path:
    """把一条 otool -L 依赖解析为磁盘上的真实文件（解析 symlink）；解析不到则报错。"""
    if dep.startswith("/"):
        candidates = [Path(dep)]
    elif dep.startswith("@loader_path/"):
        candidates = [owner.parent / dep[len("@loader_path/"):]]
    elif dep.startswith("@executable_path/"):
        candidates = [executable_dir / dep[len("@executable_path/"):]]
    elif dep.startswith("@rpath/"):
        tail = dep[len("@rpath/"):]
        candidates = []
        for rpath in rpaths:
            if rpath.startswith("@loader_path"):
                base = str(owner.parent) + rpath[len("@loader_path"):]
            elif rpath.startswith("@executable_path"):
                base = str(executable_dir) + rpath[len("@executable_path"):]
            else:
                base = rpath
            candidates.append(Path(base) / tail)
    else:
        raise PackagingError(f"无法识别的依赖写法：{dep}（来自 {owner}）")
    for candidate in candidates:
        if candidate.exists():
            return candidate.resolve()
    raise PackagingError(
        "依赖未解析：%s（来自 %s）；候选：%s"
        % (dep, owner, ", ".join(str(c) for c in candidates))
    )


def discover_vulkan_icd_manifests() -> list:
    """收集 libvulkan 运行期 dlopen 的 ICD（当前机器是 MoltenVK）。

    返回 [{manifest, library, name, data}]。只接受能解析到真实 library 文件的 manifest，
    同名 manifest 若指向不同库则报错（避免静默丢失/覆盖）。
    """
    found = []
    by_name = {}
    for directory in VULKAN_ICD_DIRS:
        base = Path(directory)
        if not base.is_dir():
            continue
        for manifest in sorted(base.glob("*.json")):
            try:
                data = json.loads(manifest.read_text(encoding="utf-8"))
            except (OSError, ValueError) as exc:
                log(f"    跳过无法解析的 Vulkan ICD manifest {manifest}：{exc}")
                continue
            icd = data.get("ICD") if isinstance(data, dict) else None
            if not isinstance(icd, dict):
                continue
            library_path = icd.get("library_path")
            if not isinstance(library_path, str) or not library_path:
                continue
            library = Path(library_path)
            if not library.is_absolute():
                library = manifest.parent / library
            try:
                library = library.resolve(strict=True)
            except FileNotFoundError:
                log(f"    跳过 library 不存在的 Vulkan ICD manifest {manifest} → {library}")
                continue
            if not library.is_file():
                continue
            previous = by_name.get(manifest.name)
            if previous is not None:
                if previous["library"] == library:
                    continue
                raise PackagingError(
                    f"Vulkan ICD manifest 同名冲突：{manifest.name} → {previous['library']} vs {library}"
                )
            by_name[manifest.name] = {
                "manifest": manifest,
                "library": library,
                "name": manifest.name,
                "data": data,
            }
            found.append(by_name[manifest.name])
    return found


def collect_dependencies(app: Path, extra_libraries=()) -> dict:
    """返回 key=真实路径 -> {path, deps, rpaths, root, rel}。

    从 app 内所有 Mach-O 根出发；非系统依赖递归追踪（含 @rpath → 实际目录）。
    extra_libraries 是 otool -L 看不到的运行期 dlopen 库（如 MoltenVK）。
    基线 app 的 3 个根最终得到 139 个 otool 闭包 dylib + 1 个 Vulkan ICD 库。
    """
    app = Path(app).resolve()
    executable_dir = app / "Contents" / "MacOS"
    roots = discover_macho_roots(app)
    if not roots:
        raise PackagingError(f"未找到任何 Mach-O：{app}")
    entries = {}
    for root in roots:
        real = root.resolve()
        entries[str(real)] = {
            "path": real,
            "deps": otool_deps(real),
            "rpaths": otool_rpaths(real),
            "root": True,
            "rel": real.relative_to(app).as_posix(),
        }
    queue = deque(entries)
    # otool -L 看不到的 dlopen 库（Vulkan ICD）作为额外根加入。
    for extra in extra_libraries:
        real = Path(extra).resolve(strict=True)
        key = str(real)
        if key not in entries:
            entries[key] = {
                "path": real,
                "deps": otool_deps(real),
                "rpaths": otool_rpaths(real),
                "root": False,
                "rel": None,
                "dlopen_root": True,
            }
            queue.append(key)
        else:
            entries[key]["dlopen_root"] = True
    while queue:
        key = queue.popleft()
        entry = entries[key]
        # otool -L 对 dylib 的首条是它自己的 LC_ID_DYLIB，不是依赖。
        deps = entry["deps"] if entry["root"] else entry["deps"][1:]
        for dep in deps:
            if is_system_dep(dep):
                continue
            target = resolve_dependency(dep, entry["path"], entry["rpaths"], executable_dir)
            target_key = str(target)
            if target_key not in entries:
                entries[target_key] = {
                    "path": target,
                    "deps": otool_deps(target),
                    "rpaths": otool_rpaths(target),
                    "root": False,
                    "rel": None,
                }
                queue.append(target_key)
    return entries


def closure_destination_names(entries: dict) -> dict:
    """外部闭包的落盘文件名：取真实文件 basename；同名冲突则拒绝（目前 0 冲突）。"""
    names = {}
    for key, entry in entries.items():
        if entry["root"]:
            continue
        name = entry["path"].name
        if name in names and names[name] != key:
            raise PackagingError(f"闭包 basename 冲突：{name} ({names[name]} vs {key})")
        names[name] = key
    return names


def closure_summary(entries: dict) -> dict:
    externals = [e for e in entries.values() if not e["root"]]
    dlopen = [e for e in externals if e.get("dlopen_root")]
    otool = [e for e in externals if not e.get("dlopen_root")]
    return {
        "roots": [e["rel"] for e in entries.values() if e["root"]],
        "count": len(externals),
        "bytes": sum(e["path"].stat().st_size for e in externals),
        "names": sorted(e["path"].name for e in externals),
        "otool_count": len(otool),
        "otool_bytes": sum(e["path"].stat().st_size for e in otool),
        "dlopen_count": len(dlopen),
        "dlopen_names": sorted(e["path"].name for e in dlopen),
    }


def install_vulkan_icd_manifests(stage_app: Path, icds: list, entries: dict) -> list:
    """把 Vulkan ICD manifest 复制进 Contents/Resources/vulkan/icd.d 并改成 bundle 相对 library_path。

    Vulkan Loader 会在 app bundle 的 Contents/Resources/ 下寻找 vulkan/icd.d；
    新机上不再需要 /opt/homebrew 的 ICD。配合 Info.plist 的
    LSEnvironment.VK_LOADER_SEARCH_ONLY_IN_BUNDLE=1，LaunchServices 启动时只认 bundle 内 ICD。
    """
    framework_dir = stage_app / "Contents" / "Frameworks"
    icd_dir = stage_app / "Contents" / "Resources" / "vulkan" / "icd.d"
    installed = []
    if not icds:
        return installed
    icd_dir.mkdir(parents=True, exist_ok=True)
    for item in icds:
        key = str(item["library"])
        if key not in entries:
            raise PackagingError(f"Vulkan ICD library 未进入闭包：{item['library']}")
        library_name = entries[key]["path"].name
        data = json.loads(item["manifest"].read_text(encoding="utf-8"))
        relative = os.path.relpath(str(framework_dir / library_name), str(icd_dir))
        relative = relative.replace(os.sep, "/")
        data["ICD"]["library_path"] = relative
        target = icd_dir / item["name"]
        target.write_text(json.dumps(data, ensure_ascii=False, indent=4) + "\n", encoding="utf-8")
        installed.append(
            {
                "manifest": target,
                "name": item["name"],
                "library": library_name,
                "library_path": relative,
                "source_manifest": str(item["manifest"]),
            }
        )
    return installed


def add_ls_environment(stage_app: Path) -> None:
    """Info.plist 增加 LSEnvironment.VK_LOADER_SEARCH_ONLY_IN_BUNDLE=1。

    LaunchServices 启动不继承终端环境变量；LSEnvironment 是 LaunchServices 自己读取的
    Info.plist 键（本机实测生效）。这样 Finder 双击启动（以及 app 自己拉起的子进程）
    都能让 Vulkan loader 只用 bundle 内 MoltenVK，不会命中系统安装的同名 ICD。
    """
    info_path = stage_app / "Contents" / "Info.plist"
    info = plistlib.loads(info_path.read_bytes())
    environment = dict(info.get("LSEnvironment") or {})
    environment[VULKAN_BUNDLE_ENV] = "1"
    info["LSEnvironment"] = environment
    info_path.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_XML, sort_keys=False))


# ---------------------------------------------------------------------------
# 构建步骤
# ---------------------------------------------------------------------------


def default_source_app() -> Path:
    candidates = sorted(
        p
        for p in (VERSION_DIR / "build" / "base").glob("MacTheater *.app")
        if p.is_dir() and "独立安装包" not in p.as_posix()
    )
    if len(candidates) == 1:
        return candidates[0]
    for candidate in candidates:
        if candidate.name == "MacTheater 1.5.1.app":
            return candidate
    raise PackagingError(f"无法唯一定位基线 app（候选：{candidates}）；请用 --source 指定。")


def validate_source(source: Path) -> dict:
    info_path = source / "Contents" / "Info.plist"
    info = plistlib.loads(info_path.read_bytes())
    version = info.get("CFBundleShortVersionString")
    bundle_id = info.get("CFBundleIdentifier")
    min_os = info.get("LSMinimumSystemVersion")
    executable = source / "Contents" / "MacOS" / info.get("CFBundleExecutable", "MacTheater")
    if not executable.is_file():
        raise PackagingError(f"主程序不存在：{executable}")
    if bundle_id != APP_BUNDLE_ID:
        raise PackagingError(f"bundle id 不是 {APP_BUNDLE_ID}：{bundle_id}")
    if min_os != SUPPORTED_MIN_OS:
        log(f"注意：LSMinimumSystemVersion={min_os!r}（期望 {SUPPORTED_MIN_OS}）")
    archs = architectures(executable)
    if archs != ["arm64"]:
        raise PackagingError(f"主程序架构不是单一 arm64：{archs}")
    if (source / "Contents" / "Frameworks").exists():
        raise PackagingError("源 app 已带 Contents/Frameworks，疑似不是原始基线；拒绝重复打包。")
    helper = source / "Contents" / "MacOS" / "mt-samba-catalog"
    whisper = source / "Contents" / "Resources" / "Speech" / "whisper-cli"
    for path in (helper, whisper):
        if not path.is_file():
            raise PackagingError(f"缺少基线工具：{path}")
    return {
        "version": version,
        "bundle_id": bundle_id,
        "min_os": min_os,
        "arch": "arm64",
        "executable": executable.name,
        "app_name": source.name,
    }


def rewrite_plan(stage_app: Path, entries: dict) -> list:
    """生成每个 Mach-O 的 install_name_tool 变更计划（先算完，再统一执行）。"""
    framework_dir = stage_app / "Contents" / "Frameworks"
    executable_dir = stage_app / "Contents" / "MacOS"
    plans = []
    for key in sorted(entries, key=lambda k: entries[k]["path"].name):
        entry = entries[key]
        is_lib = not entry["root"]
        target = (framework_dir / entry["path"].name) if is_lib else entry["path"]
        changes = {}
        # 对 dylib，otool -L 首条是自身 LC_ID_DYLIB；它由 -id 改写，不能当依赖 -change。
        deps = entry["deps"][1:] if is_lib else entry["deps"]
        for dep in deps:
            if is_system_dep(dep):
                continue
            resolved = resolve_dependency(dep, entry["path"], entry["rpaths"], executable_dir)
            if str(resolved) not in entries:
                raise PackagingError(f"依赖不在已收集的闭包中：{dep} → {resolved}")
            dest_name = resolved.name
            if is_lib:
                new_ref = f"@loader_path/{dest_name}"
            else:
                rel_to_frameworks = os.path.relpath(str(framework_dir), str(target.parent))
                new_ref = f"@loader_path/{rel_to_frameworks}/{dest_name}"
            if new_ref != dep:
                changes[dep] = new_ref
        removed_rpaths = []
        for rpath in entry["rpaths"]:
            if not is_system_rpath(rpath) and rpath not in removed_rpaths:
                removed_rpaths.append(rpath)
        old_id = None
        new_id = None
        if is_lib:
            old_id = entry["deps"][0] if entry["deps"] else None
            new_id = f"@loader_path/{entry['path'].name}"
        plans.append(
            {
                "key": key,
                "is_lib": is_lib,
                "target": target,
                "source_path": entry["path"],
                "old_id": old_id,
                "new_id": new_id,
                "changes": list(changes.items()),
                "removed_rpaths": removed_rpaths,
            }
        )
    return plans


def apply_rewrite_plan(plans: list) -> dict:
    counts = {"id": 0, "change": 0, "rpath": 0}
    for plan in plans:
        args = []
        if plan["is_lib"]:
            args += ["-id", plan["new_id"]]
            counts["id"] += 1
        for old, new in plan["changes"]:
            args += ["-change", old, new]
            counts["change"] += 1
        for rpath in plan["removed_rpaths"]:
            args += ["-delete_rpath", rpath]
            counts["rpath"] += 1
        if not args:
            continue
        run(["/usr/bin/install_name_tool"] + args + [str(plan["target"])])
    return counts


def write_rewrite_map(plans: list, path: Path, stage_app: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(
            "kind\tapp_path\tsource_path\told_id\tnew_id\tchanged_deps\tremoved_rpaths\n"
        )
        for plan in plans:
            if plan["is_lib"]:
                app_rel = Path("Contents") / "Frameworks" / plan["target"].name
            else:
                app_rel = plan["target"].relative_to(stage_app)
            handle.write(
                "%s\t%s\t%s\t%s\t%s\t%d\t%d\n"
                % (
                    "dylib" if plan["is_lib"] else "macho",
                    app_rel.as_posix(),
                    plan["source_path"],
                    plan["old_id"] or "",
                    plan["new_id"] or "",
                    len(plan["changes"]),
                    len(plan["removed_rpaths"]),
                )
            )


def audit_standalone_app(app: Path, expected_frameworks=None) -> dict:
    """防回归自检：全部 Mach-O 只能引用系统库或 bundle 内 @loader_path 文件。

    - 无 /opt/homebrew、/usr/local；无 @rpath/@executable_path 依赖；
    - 每个非系统依赖解析到 Contents/Frameworks 内真实文件；
    - Frameworks 内每个 dylib 的 LC_ID_DYLIB 为 @loader_path/<自身文件名>；
    - 剩余 LC_RPATH 只能是系统路径；
    - 全部 arm64；Frameworks 数量与预期闭包一致（如给出）。
    """
    app = Path(app).resolve()
    framework_dir = app / "Contents" / "Frameworks"
    problems = []
    machos = []
    reference_count = 0
    framework_files = []
    if framework_dir.is_dir():
        framework_files = sorted(p for p in framework_dir.iterdir())
    if expected_frameworks is not None:
        got = {p.name for p in framework_files if p.is_file()}
        if got != set(expected_frameworks):
            extra = sorted(got - set(expected_frameworks))
            missing = sorted(set(expected_frameworks) - got)
            problems.append(
                f"Frameworks 文件集合不符：缺 {missing[:10]}（共 {len(missing)}），"
                f"多 {extra[:10]}（共 {len(extra)}）"
            )
    for path in sorted(app.rglob("*")):
        if not path.is_file():
            continue
        if path.is_symlink():
            problems.append(f"app 内不应有 symlink：{path.relative_to(app)}")
            continue
        kind = file_kind(path)
        if "Mach-O" not in kind:
            continue
        machos.append(path)
        rel = path.relative_to(app).as_posix()
        archs = architectures(path)
        if archs != ["arm64"]:
            problems.append(f"{rel}: 架构不是 arm64：{archs}")
        deps = otool_deps(path)
        is_lib = framework_dir in path.parents
        if is_lib:
            if not deps or deps[0] != f"@loader_path/{path.name}":
                problems.append(
                    f"{rel}: LC_ID_DYLIB 不是 @loader_path/{path.name}：{deps[:1]}"
                )
            for dep in deps[1:]:
                if is_system_dep(dep):
                    continue
                reference_count += 1
                if any(marker in dep for marker in FORBIDDEN_REF_MARKERS):
                    problems.append(f"{rel}: 残留外部依赖 {dep}")
                    continue
                if not dep.startswith("@loader_path/"):
                    problems.append(f"{rel}: 非系统依赖不是 @loader_path 相对引用：{dep}")
                    continue
                target = (path.parent / dep[len("@loader_path/"):]).resolve()
                try:
                    target.relative_to(framework_dir.resolve())
                except ValueError:
                    problems.append(f"{rel}: 依赖不在 Frameworks 内：{dep} → {target}")
                    continue
                if not target.is_file():
                    problems.append(f"{rel}: 依赖文件不存在：{dep} → {target}")
            # dylib 自己的 id 也算一次引用检查，不计入 reference_count。
        else:
            for dep in deps:
                if is_system_dep(dep):
                    continue
                reference_count += 1
                if any(marker in dep for marker in FORBIDDEN_REF_MARKERS):
                    problems.append(f"{rel}: 残留外部依赖 {dep}")
                    continue
                if not dep.startswith("@loader_path/"):
                    problems.append(f"{rel}: 非系统依赖不是 @loader_path 相对引用：{dep}")
                    continue
                target = (path.parent / dep[len("@loader_path/"):]).resolve()
                try:
                    target.relative_to(framework_dir.resolve())
                except ValueError:
                    problems.append(f"{rel}: 依赖不在 Frameworks 内：{dep} → {target}")
                    continue
                if not target.is_file():
                    problems.append(f"{rel}: 依赖文件不存在：{dep} → {target}")
        for rpath in otool_rpaths(path):
            if any(marker in rpath for marker in FORBIDDEN_REF_MARKERS):
                problems.append(f"{rel}: 残留 LC_RPATH {rpath}")
            elif not is_system_rpath(rpath):
                problems.append(f"{rel}: 非系统 LC_RPATH 未清除：{rpath}")

    # Vulkan ICD manifest（运行期 dlopen）：必须随 bundle 发布，library_path 指向 Frameworks 内。
    framework_names = {p.name for p in framework_files if p.is_file()}
    manifest_dir = app / "Contents" / "Resources" / "vulkan" / "icd.d"
    manifest_paths = sorted(manifest_dir.glob("*.json")) if manifest_dir.is_dir() else []
    needs_vulkan = any(
        name.startswith("libvulkan.") for name in (expected_frameworks or framework_names)
    )
    if needs_vulkan and not manifest_paths:
        problems.append("缺少 Vulkan ICD manifest：Contents/Resources/vulkan/icd.d/*.json")
    manifest_info = []
    for manifest in manifest_paths:
        rel_manifest = manifest.relative_to(app).as_posix()
        try:
            data = json.loads(manifest.read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            problems.append(f"{rel_manifest}: JSON 无法解析：{exc}")
            continue
        icd = data.get("ICD") if isinstance(data, dict) else None
        library_path = icd.get("library_path") if isinstance(icd, dict) else None
        if not isinstance(library_path, str) or not library_path:
            problems.append(f"{rel_manifest}: 缺少 ICD.library_path")
            continue
        if os.path.isabs(library_path) or any(m in library_path for m in FORBIDDEN_REF_MARKERS):
            problems.append(f"{rel_manifest}: library_path 不是 bundle 相对路径：{library_path}")
            continue
        target = (manifest.parent / library_path).resolve()
        try:
            target.relative_to(framework_dir.resolve())
        except ValueError:
            problems.append(f"{rel_manifest}: library_path 指向 Frameworks 之外：{library_path}")
            continue
        if not target.is_file() or target.name not in framework_names:
            problems.append(f"{rel_manifest}: library_path 目标不存在：{library_path}")
            continue
        manifest_info.append({"manifest": rel_manifest, "library": target.name})

    try:
        info = plistlib.loads((app / "Contents" / "Info.plist").read_bytes())
        ls_environment = info.get("LSEnvironment") or {}
        if ls_environment.get(VULKAN_BUNDLE_ENV) != "1":
            problems.append(
                f"Info.plist 缺少 LSEnvironment.{VULKAN_BUNDLE_ENV}=1（Finder 启动时无法限制 Vulkan ICD）"
            )
    except Exception as exc:  # noqa: BLE001 - 自检收集问题而不中断
        problems.append(f"Info.plist 无法读取：{exc}")

    if problems:
        raise PackagingError(
            "独立包自检失败：\n  - " + "\n  - ".join(problems[:40])
            + (f"\n  ... 共 {len(problems)} 项" if len(problems) > 40 else "")
        )
    return {
        "macho_count": len(machos),
        "framework_count": len([p for p in framework_files if p.is_file()]),
        "framework_bytes": sum(p.stat().st_size for p in framework_files if p.is_file()),
        "reference_count": reference_count,
        "macho_paths": [p.relative_to(app).as_posix() for p in machos],
        "vulkan_manifest_count": len(manifest_info),
        "vulkan_manifests": manifest_info,
    }


def codesign_macho_files(app: Path) -> list:
    files = []
    for path in sorted(app.rglob("*")):
        if path.is_file() and not path.is_symlink() and "Mach-O" in file_kind(path):
            files.append(path)
    return files


def sign_all(app: Path) -> None:
    """逐个 ad-hoc 重签全部 Mach-O，再签外层 app；不用 --deep 签名（--deep 只用于验证）。"""
    machos = codesign_macho_files(app)
    log(f"ad-hoc 重签 {len(machos)} 个 Mach-O 文件，然后签外层 .app")
    failures = []

    def sign_one(path):
        proc = run(
            ["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", str(path)],
            check=False,
        )
        return path, proc

    with ThreadPoolExecutor(max_workers=min(8, (os.cpu_count() or 4))) as pool:
        for path, proc in pool.map(sign_one, machos):
            if proc.returncode != 0:
                failures.append(f"{path}: {proc.stderr.strip()}")
    if failures:
        raise PackagingError("重签失败：\n" + "\n".join(failures[:20]))
    run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", str(app)])


def verify_codesign(app: Path) -> str:
    proc = run(
        ["/usr/bin/codesign", "--verify", "--deep", "--strict", "--verbose=4", str(app)],
        check=False,
    )
    output = (proc.stdout + proc.stderr).strip()
    if proc.returncode != 0:
        raise PackagingError(f"codesign --verify --deep --strict 失败：\n{output}")
    return output


def sync_samba_catalog_pin(app: Path) -> dict:
    """把主程序内嵌的 helper SHA-256 pin 同步为打包后（已改写+重签）的 mt-samba-catalog。

    M05SambaCatalog 在启动 helper 前先核对 SambaCatalogPin，再 sha256(helper)。
    install_name_tool 与重签都会改变 helper 字节；只改写动态库而不同步 pin 会让
    每次 NAS 连接在 helper 启动前就以 `catalogTool` 失败（1.5.1 自包含包首版实测）。
    本函数必须在 helper 已最终签名后调用，改完 main 后重签 main 与外层 app。
    """
    app = Path(app)
    main = app / "Contents" / "MacOS" / "MacTheater"
    helper = app / "Contents" / "MacOS" / "mt-samba-catalog"
    helper_hash = sha256_file(helper)
    data = main.read_bytes()
    pattern = re.compile(re.escape(SAMBA_PIN_MARKER) + rb"([0-9a-f]{64})")
    matches = list(pattern.finditer(data))
    if len(matches) != 1:
        raise PackagingError(
            f"主程序应恰有 1 个 {SAMBA_PIN_MARKER.decode()} pin，实际 {len(matches)} 个"
        )
    old_pin = matches[0].group(1).decode()
    if old_pin != helper_hash:
        start, end = matches[0].span(1)
        main.write_bytes(data[:start] + helper_hash.encode() + data[end:])
        log(f"    同步 mt-samba-catalog pin：{old_pin[:12]}… → {helper_hash[:12]}…")
        for target in (main, app):
            run(
                ["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", str(target)]
            )
    else:
        log(f"    mt-samba-catalog pin 已一致：{helper_hash[:12]}…")
    return {
        "main": str(main),
        "helper": str(helper),
        "helper_sha256": helper_hash,
        "old_pin": old_pin,
        "new_pin": helper_hash,
        "changed": old_pin != helper_hash,
    }


def verify_samba_catalog_pin(app: Path) -> dict:
    """确认 M05 的运行期 helper pin 与实际 helper 字节一致。"""
    app = Path(app)
    main = app / "Contents" / "MacOS" / "MacTheater"
    helper = app / "Contents" / "MacOS" / "mt-samba-catalog"
    helper_hash = sha256_file(helper)
    data = main.read_bytes()
    matches = list(
        re.finditer(re.escape(SAMBA_PIN_MARKER) + rb"([0-9a-f]{64})", data)
    )
    if len(matches) != 1:
        raise PackagingError(
            f"主程序应恰有 1 个 {SAMBA_PIN_MARKER.decode()} pin，实际 {len(matches)} 个"
        )
    pinned = matches[0].group(1).decode()
    if pinned != helper_hash:
        raise PackagingError(
            f"mt-samba-catalog pin 不一致：主程序 {pinned[:16]}…，helper {helper_hash[:16]}…"
        )
    return {"helper_sha256": helper_hash, "pin": pinned}


# ---------------------------------------------------------------------------
# DMG
# ---------------------------------------------------------------------------


def _hdiutil_attach_readonly(image: Path, mountpoint: Path) -> None:
    run(
        [
            "/usr/bin/hdiutil",
            "attach",
            "-readonly",
            "-nobrowse",
            "-mountpoint",
            str(mountpoint),
            str(image),
        ]
    )


def _hdiutil_detach(mountpoint: Path) -> None:
    run(["/usr/bin/hdiutil", "detach", str(mountpoint)], check=False)
    for _ in range(20):
        if not os.path.ismount(str(mountpoint)):
            return
        time.sleep(0.25)
        run(["/usr/bin/hdiutil", "detach", str(mountpoint)], check=False)
    if os.path.ismount(str(mountpoint)):
        raise PackagingError(f"hdiutil detach 后仍处于挂载状态：{mountpoint}")


def create_dmg(stage_app: Path, work: Path, dmg_name: str, version: str) -> dict:
    """生成带 /Applications 快捷方式的 UDZO DMG；返回生成方法。

    首选标准 `hdiutil create -srcfolder`。在受限沙箱里 newfs 无法创建设备节点时
    （Operation not permitted），回退为 `hdiutil makehybrid -hfs` → 可写挂载并清除
    makehybrid 自动附加的 com.apple.FinderInfo xattr（否则 codesign --verify 会报
    "resource fork, Finder information, or similar detritus not allowed"）→
    `hdiutil convert -format UDZO`。两条路线的最终产物都是带 HFS+ 文件系统的
    UDIF 压缩 DMG、可只读挂载。
    """
    dmg_root = work / "dmg-root"
    dmg_root.mkdir(parents=True, exist_ok=False)
    os.symlink("/Applications", dmg_root / "Applications")
    run(["/usr/bin/ditto", str(stage_app), str(dmg_root / stage_app.name)])
    dmg_path = work / dmg_name
    volume_name = f"MacTheater {version}"
    method = "hdiutil-create"
    standard = run(
        [
            "/usr/bin/hdiutil",
            "create",
            "-volname",
            volume_name,
            "-srcfolder",
            str(dmg_root),
            "-ov",
            "-format",
            "UDZO",
            "-imagekey",
            "zlib-level=9",
            str(dmg_path),
        ],
        check=False,
    )
    if standard.returncode != 0 or not dmg_path.exists():
        log("标准 hdiutil create 在此环境不可用（沙箱拒绝 newfs 建盘）；回退 makehybrid HFS+ → UDZO")
        message = (standard.stderr or standard.stdout).strip().splitlines()
        for line in message[-4:]:
            log(f"  hdiutil create: {line}")
        if dmg_path.exists():
            dmg_path.unlink()
        method = "makehybrid-hfs-clean-xattr+convert-UDZO"
        raw = work / "dmg-raw-hfs.dmg"
        run(
            [
                "/usr/bin/hdiutil",
                "makehybrid",
                "-hfs",
                "-hfs-volume-name",
                volume_name,
                "-o",
                str(raw),
                str(dmg_root),
            ]
        )
        rw_mount = work / "dmg-rw-mount"
        rw_mount.mkdir()
        try:
            run(
                [
                    "/usr/bin/hdiutil",
                    "attach",
                    "-nobrowse",
                    "-mountpoint",
                    str(rw_mount),
                    str(raw),
                ]
            )
            mounted_app = rw_mount / stage_app.name
            # makehybrid 会在 HFS+ 目录项里给每个文件加 FinderInfo；不清掉会导致
            # 挂载后的 app 无法通过 codesign --verify --deep --strict。
            run(["/usr/bin/xattr", "-cr", str(mounted_app)])
            leftover = run(["/usr/bin/xattr", "-lr", str(mounted_app)], check=False)
            if "com.apple.FinderInfo" in leftover.stdout:
                raise PackagingError("清除 FinderInfo 后仍在挂载树中发现该 xattr")
        finally:
            _hdiutil_detach(rw_mount)
        run(
            [
                "/usr/bin/hdiutil",
                "convert",
                "-format",
                "UDZO",
                "-imagekey",
                "zlib-level=9",
                "-o",
                str(dmg_path),
                str(raw),
            ]
        )
        if raw.exists():
            raw.unlink()
    shutil.rmtree(dmg_root, ignore_errors=True)
    if not dmg_path.exists() or dmg_path.stat().st_size < 1024:
        raise PackagingError(f"DMG 未生成或过小：{dmg_path}")
    return {"path": dmg_path, "method": method, "bytes": dmg_path.stat().st_size}


def tree_manifest(root: Path) -> dict:
    """相对路径 -> SHA256（只含普通文件）。"""
    root = Path(root).resolve()
    return {
        p.relative_to(root).as_posix(): sha256_file(p)
        for p in sorted(root.rglob("*"))
        if p.is_file()
    }


def verify_dmg(dmg_path: Path, app_name: str, work: Path) -> dict:
    """重新挂载 DMG（只读）：验证快捷方式、app 签名、逐文件哈希，并复制到临时 Applications。"""
    mount = work / "dmg-verify-mount"
    mount.mkdir()
    copied_apps = work / "dmg-verify-applications"
    detail = {}
    try:
        _hdiutil_attach_readonly(dmg_path, mount)
        entries = sorted(p.name for p in mount.iterdir())
        if entries != sorted([app_name, "Applications"]):
            raise PackagingError(f"DMG 根目录内容不符：{entries}")
        link = mount / "Applications"
        if not link.is_symlink() or os.readlink(link) != "/Applications":
            raise PackagingError("DMG 内 Applications 不是指向 /Applications 的 symlink")
        mounted_app = mount / app_name
        if not mounted_app.is_dir():
            raise PackagingError("DMG 内缺少 app")
        detail["codesign_on_mount"] = verify_codesign(mounted_app)
        detail["applications_symlink_target"] = os.readlink(link)

        # 逐文件比对挂载内 app 与暂存 app 的 SHA256。
        mounted_manifest = tree_manifest(mounted_app)
        staged_manifest = tree_manifest(work / app_name)
        if mounted_manifest != staged_manifest:
            only_m = sorted(set(mounted_manifest) - set(staged_manifest))[:10]
            only_s = sorted(set(staged_manifest) - set(mounted_manifest))[:10]
            diff = [k for k in mounted_manifest if k in staged_manifest and mounted_manifest[k] != staged_manifest[k]][:10]
            raise PackagingError(
                f"DMG 内 app 与暂存 app 哈希不一致：only_mount={only_m} only_stage={only_s} diff={diff}"
            )
        detail["tree_files"] = len(mounted_manifest)
        detail["tree_bytes"] = sum((mounted_app / k).stat().st_size for k in mounted_manifest)

        # 「复制到临时 Applications 路径」后复验签名。
        copied_apps.mkdir()
        copied_app = copied_apps / app_name
        run(["/usr/bin/ditto", str(mounted_app), str(copied_app)])
        detail["codesign_after_copy"] = verify_codesign(copied_app)
        detail["copied_manifest_equal"] = tree_manifest(copied_app) == staged_manifest
        if not detail["copied_manifest_equal"]:
            raise PackagingError("从 DMG 复制到临时 Applications 后文件哈希不一致")
        detail["copied_app"] = str(copied_app)
    finally:
        _hdiutil_detach(mount)
        shutil.rmtree(mount, ignore_errors=True)
    return detail


# ---------------------------------------------------------------------------
# SHA256SUMS 与最终落盘
# ---------------------------------------------------------------------------


def write_sha256sums(work: Path, app_name: str, dmg_name: str) -> list:
    app = work / app_name
    dmg = work / dmg_name
    lines = [f"{sha256_file(dmg)}  {dmg_name}"]
    files = [p for p in app.rglob("*") if p.is_file() and not p.is_symlink()]
    for path in sorted(files, key=lambda p: p.relative_to(app).as_posix()):
        lines.append(f"{sha256_file(path)}  {app_name}/{path.relative_to(app).as_posix()}")
    (work / "SHA256SUMS").write_text("\n".join(lines) + "\n", encoding="utf-8")
    return lines


def finalize_outputs(work: Path, output: Path, names: list) -> None:
    """把 staging 产物换入正式目录；旧产物先移到 staging 备份，成功则随 staging 删除。"""
    backup = work / "replaced-outputs"
    backup.mkdir(exist_ok=True)
    moved, backed = [], []
    try:
        for name in names:
            target = output / name
            if target.exists() or target.is_symlink():
                os.rename(target, backup / name)
                backed.append(name)
        for name in names:
            os.rename(work / name, output / name)
            moved.append(name)
    except BaseException:
        for name in reversed(moved):
            try:
                os.rename(output / name, work / name)
            except OSError:
                pass
        for name in reversed(backed):
            try:
                os.rename(backup / name, output / name)
            except OSError:
                pass
        raise


def cmd_build(args) -> int:
    started = time.time()
    source = Path(args.source).resolve() if args.source else default_source_app().resolve()
    output = Path(args.output).resolve() if args.output else (VERSION_DIR / "build" / "standalone")
    if not source.is_dir():
        raise PackagingError(f"基线 app 不存在：{source}")
    meta = validate_source(source)
    app_name = source.name
    dmg_name = f"MacTheater-{meta['version']}-{meta['arch']}.dmg"
    output.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix=".standalone-build-", dir=str(output)))
    log(f"基线（只读）：{source}")
    log(f"输出目录：{output}")
    log(f"工作目录：{work}")
    log(f"版本 {meta['version']} · {meta['arch']} · minOS {meta['min_os']} · app={app_name!r} · dmg={dmg_name!r}")
    log(f"基线 .app 文件总量：{total_bytes(source):,} bytes")
    succeeded = False
    try:
        stage_app = work / app_name
        log("1/7 ditto 基线 app 到 staging（源不动）")
        run(["/usr/bin/ditto", str(source), str(stage_app)])

        log("2/7 计算非系统 dylib 闭包（otool -L + Vulkan ICD dlopen 依赖）")
        icds = discover_vulkan_icd_manifests()
        for item in icds:
            log(f"    发现运行期 dlopen 依赖：{item['name']} → {item['library']}")
        entries = collect_dependencies(
            stage_app, extra_libraries=[item["library"] for item in icds]
        )
        summary = closure_summary(entries)
        names = closure_destination_names(entries)
        if summary["count"] == 0:
            raise PackagingError("闭包为 0：这个包不需要自包含改造？拒绝继续以免误打包。")
        if summary["count"] != len(names):
            raise PackagingError("闭包文件数与唯一目标名数量不一致")
        log(
            f"    闭包：{summary['count']} 个非系统 dylib（otool {summary['otool_count']} + "
            f"dlopen {summary['dlopen_count']}），{summary['bytes']:,} bytes "
            f"({summary['bytes'] / 1048576:.2f} MiB)；Mach-O 根 = {summary['roots']}"
        )
        log(
            f"    其中 otool 闭包 {summary['otool_bytes']:,} bytes；"
            f"dlopen 补充 {summary['dlopen_names']}"
        )
        closure_names = set(names)

        framework_dir = stage_app / "Contents" / "Frameworks"
        framework_dir.mkdir(parents=True, exist_ok=False)
        for name in sorted(names):
            src = entries[names[name]]["path"]
            dst = framework_dir / name
            shutil.copyfile(src, dst)
            os.chmod(dst, 0o755)
            if dst.stat().st_size != src.stat().st_size:
                raise PackagingError(f"复制后大小不符：{name}")
        log(f"3/7 复制 {len(names)} 个 dylib 到 Contents/Frameworks（{total_bytes(framework_dir):,} bytes）")

        if icds:
            installed_icds = install_vulkan_icd_manifests(stage_app, icds, entries)
            for item in installed_icds:
                log(
                    f"    Vulkan ICD manifest：{item['manifest'].relative_to(stage_app)} → "
                    f"{item['library_path']}"
                )
        add_ls_environment(stage_app)
        log(
            f"    Info.plist 增加 LSEnvironment.{VULKAN_BUNDLE_ENV}=1"
            "（Finder/LaunchServices 启动时把 Vulkan ICD 限定到 bundle）"
        )

        log("4/7 install_name_tool：id/依赖 → @loader_path 相对引用，清理外部 LC_RPATH")
        plans = rewrite_plan(stage_app, entries)
        counts = apply_rewrite_plan(plans)
        log(
            f"    改写：{counts['id']} 个 LC_ID_DYLIB、{counts['change']} 条依赖引用、"
            f"{counts['rpath']} 条 LC_RPATH"
        )
        if args.map_out:
            write_rewrite_map(plans, Path(args.map_out), stage_app)
            log(f"    改写映射：{args.map_out}")
        audit = audit_standalone_app(stage_app, expected_frameworks=closure_names)
        log(
            f"    自检通过：{audit['macho_count']} 个 Mach-O / {audit['framework_count']} 个 Frameworks / "
            f"{audit['reference_count']} 条非系统依赖均解析到 bundle 内 / "
            f"{audit['vulkan_manifest_count']} 个 Vulkan ICD manifest"
        )

        log("5/7 ad-hoc 重签")
        sign_all(stage_app)
        # helper 经 install_name_tool 改写并重签后字节变了；主程序内嵌 pin 必须同步，
        # 否则 M05SambaCatalog 会在启动 helper 前拒绝（表现为“本机 SMB 目录工具未正常完成”）。
        sync_samba_catalog_pin(stage_app)
        verify_samba_catalog_pin(stage_app)
        verify_text = verify_codesign(stage_app)
        for line in verify_text.splitlines()[-2:]:
            log(f"    codesign: {line}")
        info_proc = run(
            ["/usr/bin/codesign", "-dv", "--verbose=2", str(stage_app)], check=False
        )
        info_text = (info_proc.stdout + info_proc.stderr)
        if "Signature=adhoc" not in info_text:
            raise PackagingError("签名结果不是 adhoc，请检查 codesign 输出")
        log("    codesign -dv: Signature=adhoc")
        if any(marker in info_text for marker in FORBIDDEN_REF_MARKERS):
            log("    注意：codesign -dv 输出含 /opt/homebrew 或 /usr/local 文本，请人工复核")

        log("6/7 生成 DMG（/Applications 快捷方式）并重新挂载校验")
        dmg_info = create_dmg(stage_app, work, dmg_name, meta["version"])
        log(f"    路线：{dmg_info['method']}；{dmg_info['bytes']:,} bytes")
        dmg_check = verify_dmg(dmg_info["path"], app_name, work)
        log(
            f"    DMG 挂载校验通过：根 = [{app_name}, Applications→/Applications]；"
            f"{dmg_check['tree_files']} 个文件逐字节哈希一致；"
            f"挂载签名与复制到临时 Applications 后签名均 valid"
        )

        log("7/7 生成 SHA256SUMS 并换入正式输出目录")
        lines = write_sha256sums(work, app_name, dmg_name)
        checksum = run(
            ["/usr/bin/shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=work, check=False
        )
        if checksum.returncode != 0 or ": OK" not in checksum.stdout:
            raise PackagingError(f"SHA256SUMS 自检失败：\n{checksum.stdout}\n{checksum.stderr}")
        ok_lines = [line for line in checksum.stdout.splitlines() if line.endswith(": OK")]
        log(f"    SHA256SUMS {len(ok_lines)}/{len(lines)} 条 OK")
        finalize_outputs(work, output, [app_name, dmg_name, "SHA256SUMS"])
        # 换入后，在正式目录再跑一次 shasum -c，确保相对路径确实可用。
        final_check = run(
            ["/usr/bin/shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=output, check=False
        )
        if final_check.returncode != 0:
            raise PackagingError(
                f"正式输出目录 SHA256SUMS 复验失败：\n{final_check.stdout}\n{final_check.stderr}"
            )
        log("最终输出：")
        for name in [app_name, dmg_name, "SHA256SUMS"]:
            p = output / name
            if p.is_file():
                log(f"    {name}  ({p.stat().st_size:,} bytes)")
            else:
                log(f"    {name}/  ({total_bytes(p):,} bytes)")
        final_dmg = output / dmg_name
        final_main = output / app_name / "Contents" / "MacOS" / "MacTheater"
        log(f"DMG SHA-256    : {sha256_file(final_dmg)}")
        log(f"主程序 SHA-256 : {sha256_file(final_main)}")
        log(f"完成，用时 {time.time() - started:.1f}s")
        succeeded = True
        return 0
    finally:
        if args.keep_work:
            log(f"保留工作目录（--keep-work）：{work}")
        elif succeeded:
            shutil.rmtree(work, ignore_errors=True)
        else:
            log(f"失败；保留工作目录供排查：{work}")


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(
        description="MacTheater 1.5.1 独立安装包构建器（自包含 Frameworks + ad-hoc 重签 + DMG）"
    )
    sub = parser.add_subparsers(dest="command", required=True)
    build = sub.add_parser("build", help="从基线 app 构建独立安装包")
    build.add_argument("--source", help="基线 .app（默认 build/base/MacTheater 1.5.1.app）")
    build.add_argument("--output", help="输出目录（默认 build/standalone）")
    build.add_argument("--map-out", help="把逐文件 install_name_tool 改写映射写到该 TSV")
    build.add_argument("--keep-work", action="store_true", help="保留 staging 工作目录")
    args = parser.parse_args(argv)
    try:
        if args.command == "build":
            return cmd_build(args)
        return 2
    except PackagingError as exc:
        print(f"[standalone] ERROR: {exc}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("[standalone] interrupted", file=sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main())
