#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# M00：先纯读验证 S0，之后才可创建目录或安装文件。
# 1006.4：安装器不再注册任何 LaunchAgent/登录项，只安装程序本体与默认配置。
# NAS/媒体服务仅在用户打开影院并主动操作时由 UI 以私有管道子进程启动，随 UI 退出。
set -euo pipefail
case "$#:${1:-}" in 0:) dry=0;; 1:--dry-run) dry=1;; *) echo '用法：install.sh [--dry-run]' >&2; exit 2;; esac
scripts="$(cd "$(dirname "$0")" && pwd -P)"
if [[ -e "$scripts/development.py" || -L "$scripts/development.py" ]]; then
    echo '开发树禁止使用正式安装脚本。' >&2; exit 1
fi
support="$HOME/Library/Application Support/MacTheater"
bin="${MT_APP_BINARY:-${scripts%/*}/.build/release/MacTheater}"
s0="${MT_STATE_DIR:-$support/state}/baseline/S0.json"

# 源码 Info.plist 必须是正式通道身份；installed-version 从这里取号，不再写死 1.4.0。
info="$scripts/../Resources/AppIcon/Info.plist"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info" 2>/dev/null || true)"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info" 2>/dev/null || true)"
identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info" 2>/dev/null || true)"
display="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$info" 2>/dev/null || true)"
name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$info" 2>/dev/null || true)"
if [[ -z "$version" || "$build" != "$version" || "$identifier" != "com.mactheater.cinema" ]] \
   || /usr/libexec/PlistBuddy -c 'Print :MTDevelopmentRevision' "$info" >/dev/null 2>&1 \
   || [[ "$display" == *"开发版"* || "$name" == *"开发版"* ]]; then
    echo '安装拒绝：源码 Info.plist 不是正式通道标识或带开发标记。' >&2; exit 1
fi
repo="$(cd "$scripts/.." && pwd -P)"
parent="$(basename "$(dirname "$repo")")"
if [[ "$parent" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$parent" != "$version" ]]; then
    echo "安装拒绝：目录版本 $parent 与 Info.plist 版本 $version 不一致。" >&2; exit 1
fi

# MT_APP_BINARY 可指向任意位置；在运行 verify-s0 之前先拒绝开发包/开发树裸二进制。
reject_development_binary() {
    local path="$1" absolute dir plist id
    [[ -n "$path" ]] || return 0
    if [[ "$path" != /* ]]; then
        absolute="$(cd "$(dirname "$path")" 2>/dev/null && pwd -P || true)/$(basename "$path")"
    else
        absolute="$path"
    fi
    [[ -n "$absolute" && "$absolute" != / ]] || return 0
    dir="$(dirname "$absolute")"
    while [[ "$dir" != "/" && "$dir" != "." ]]; do
        if [[ "$dir" == *.app ]]; then
            plist="$dir/Contents/Info.plist"
            [[ -f "$plist" ]] || return 0
            id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist" 2>/dev/null || true)"
            [[ "$id" == "com.mactheater.cinema" ]] || return 0
            /usr/libexec/PlistBuddy -c 'Print :MTDevelopmentRevision' "$plist" >/dev/null 2>&1 && return 0
            case "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$plist" 2>/dev/null || true)" in *开发版*) return 0;; esac
            break
        fi
        dir="$(dirname "$dir")"
    done
    dir="$(dirname "$absolute")"
    while [[ "$dir" != "/" && "$dir" != "." ]]; do
        if [[ -e "$dir/Scripts/development.py" || -L "$dir/Scripts/development.py" ]]; then return 0; fi
        dir="$(dirname "$dir")"
    done
    return 1
}

if reject_development_binary "$bin"; then
    echo '安装拒绝：待安装二进制指向开发通道产物，或无法证明属于正式通道。' >&2; exit 1
fi

"$scripts/verify-s0" "$bin" "$s0" >/dev/null || { echo '安装拒绝：未通过 S0 门禁。' >&2; exit 1; }
# 如有将来扩展的迁移、权限确认操作，必须始终放在上面门禁之后。
exec /usr/bin/python3 -IB - "$bin" "$dry" "$version" <<'PY'
import filecmp, json, os, plistlib, re, shutil, subprocess, sys, tempfile
from pathlib import Path

binary = Path(sys.argv[1]); dry = sys.argv[2] == '1'
version = sys.argv[3]
home = Path(os.environ['HOME']); library = home / 'Library'; support = library / 'Application Support/MacTheater'
logs = library / 'Logs/MacTheater'; agents = library / 'LaunchAgents'; dest = support / 'bin'
session = support / 'session.state'; installed = dest / 'MacTheater'
launchctl = os.environ.get('MT_LAUNCHCTL', '/bin/launchctl'); domain = f'gui/{os.getuid()}'
# 1006.3 及更早版本由安装器注册的常驻服务；升级时只做移除，不重新注册。
legacy_jobs = ['com.mactheater.ui','com.mactheater.svc-nas','com.mactheater.svc-library','com.mactheater.svc-ops','com.mactheater.hdmi-lid']

def call(*args):
    try: return subprocess.run([launchctl,*args],capture_output=True,timeout=15)
    except (OSError,subprocess.SubprocessError): return None

def fail(message): raise RuntimeError(message)

def assert_path(path):
    # 不通过伪造的安装子目录、文件或 plist 符号链接写到其它位置。
    if not home.is_absolute() or home == Path('/'): fail('HOME 路径无效')
    for p in (path,*path.parents):
        if p == home: break
        if p.is_symlink(): fail('安装目录或目标是符号链接：'+str(p))

def publish(path, data=None, source=None, mode=0o600):
    if path.exists() and ((source is not None and filecmp.cmp(source,path,shallow=False)) or
                          (data is not None and path.read_bytes()==data)) and (path.stat().st_mode & 0o777)==mode:
        return False
    with tempfile.NamedTemporaryFile(dir=path.parent,prefix='.mt-install-', delete=False) as fp:
        tmp=Path(fp.name)
    try:
        if source is not None: shutil.copyfile(source,tmp)
        else: tmp.write_bytes(data)
        tmp.chmod(mode); os.replace(tmp,path)
    finally: tmp.unlink(missing_ok=True)
    return True

def remove_legacy_agents():
    removed=[]
    for job in legacy_jobs:
        path = agents / (job + '.plist')
        if path.is_symlink(): raise RuntimeError('启动项是符号链接：'+str(path))
        # A clean install performs no launchctl call at all.
        if not path.exists(): continue
        active = call('print', domain+'/'+job)
        if active is not None and active.returncode == 0:
            call('bootout', domain+'/'+job)
        path.unlink()
        removed.append(job)
    return removed

def main():
    if not re.fullmatch(r'1\.[0-9]+\.[0-9]+', version): fail('安装版本号无效')
    defaults = {'m04.pool.capacityGb':60,'m04.pool.highWaterPct':80,'m04.pool.lowWaterPct':60,
                'm04.cache.triggerA.prefetchRatio':1.5,'m04.cache.triggerA.peakFactor':1.6,
                'm04.cache.triggerB.rLowSec':10,'m04.cache.extreme.rLowSec':20,'m04.cache.hysteresis.rHigh':2.0,
                'm04.cache.hysteresis.minutes':5,'m04.cache.writeCapGbPerDay':20,'m10.seed.minSeconds':86400,
                'm10.migrate.windows':['04:00'],'m01.power.neverSleep':True,'m01.power.displaySleepMin':10,
                'm11.mem.tightPct':88,'m13.ui.scale':'auto','m13.ui.overscanPct':0}
    paths=[support,dest,logs,support/'pool',support/'db']
    for p in paths: assert_path(p)
    # 旧安装器的看门狗脚本不再使用；只清文件，不触碰用户数据。
    stale_supervisor = dest / 'restart-ui.sh'
    if session.exists():
        state=session.read_text().strip()
        if state not in ('running','standby'): fail('会话状态不允许运行；安装器不会重新激活该会话')
    elif installed.exists() or (support/'installed-version').exists() or any((agents/(j+'.plist')).exists() for j in legacy_jobs):
        fail('既有安装缺少 session.state；拒绝推测会话状态')
    if dry: return {'ok':True,'dryRun':True,'baselineVerified':True,'bootstrapped':[],'launchAgents':'none',
                    'legacyAgents':[j for j in legacy_jobs if (agents/(j+'.plist')).exists()]}
    os.umask(0o077)
    for p in paths: p.mkdir(parents=True,exist_ok=True)
    removed = remove_legacy_agents()
    if stale_supervisor.exists() and not stale_supervisor.is_symlink(): stale_supervisor.unlink()
    # 一次发布，重复安装不改变相同文件的 inode/mtime，不覆盖用户配置。
    changed_binary=publish(installed,source=binary,mode=0o700)
    cfg=support/'config.json'
    if not cfg.exists(): publish(cfg,data=(json.dumps(defaults,sort_keys=True)+'\n').encode())
    if not session.exists():
        with session.open('x') as f: f.write('running\n')
    publish(support/'installed-version',data=(version+'\n').encode())
    return {'ok':True,'dryRun':False,'bootstrapped':[],'launchAgents':'none','legacyAgentsRemoved':removed,
            'restartRequired':False,'backgroundServices':'on-demand-only','changedBinary':changed_binary}
try: print(json.dumps(main(),ensure_ascii=False))
except (ValueError,RuntimeError,OSError,subprocess.SubprocessError) as e:
    print('安装失败：'+str(e),file=sys.stderr); print('{"ok":false}'); sys.exit(1)
PY
