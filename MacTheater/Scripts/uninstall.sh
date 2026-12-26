#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# T04：只卸载本任务的启动项和程序，不删除任何配置/S0/快照，也不冒充已还原系统。
set -euo pipefail
case "$#:${1:-}" in 0:) dry=0;; 1:--dry-run) dry=1;; *) echo '用法：uninstall.sh [--dry-run]' >&2; exit 2;; esac
exec /usr/bin/python3 -IB - "$dry" <<'PY'
import json,os,subprocess,sys,tempfile
from pathlib import Path
home=Path(os.environ['HOME']); support=home/'Library/Application Support/MacTheater'; agents=home/'Library/LaunchAgents'
launchctl=os.environ.get('MT_LAUNCHCTL','/bin/launchctl'); domain='gui/'+str(os.getuid()); dry=sys.argv[1]=='1'
def uninstall():
    # 不递归清理，不用 S0 作删除目标，不卸载其它命名空间的 job。
    jobs=['com.mactheater.'+name for name in ('ui','svc-ops','svc-library','svc-nas','hdmi-lid')]
    plists=[agents/(job+'.plist') for job in jobs]
    files=plists+[support/'bin/MacTheater',support/'bin/restart-ui.sh',support/'installed-version']
    session=support/'session.state'
    for f in files+[session]:
        if not home.is_absolute() or home==Path('/'): raise ValueError('HOME 路径无效')
        for p in (f,*f.parents):
            if p==home:break
            if p.is_symlink():raise ValueError('安装文件或目录是符号链接')
    owned=any(p.exists() for p in files)
    if owned and not dry:
        # 先把看门狗切到不拉起，再依次 bootout。失败留下证据，仍可重跑。
        if support.is_dir() and (not session.exists() or session.read_text().strip()!='removed'):
            with tempfile.NamedTemporaryFile('w',dir=support,prefix='.mt-session-',delete=False) as f:
                f.write('removed\n'); tmp=Path(f.name)
            try: os.replace(tmp,session)
            finally: tmp.unlink(missing_ok=True)
        for job,path in zip(jobs,plists):
            r=subprocess.run([launchctl,'print',domain+'/'+job],capture_output=True,timeout=15)
            if r.returncode==0:
                subprocess.run([launchctl,'bootout',domain+'/'+job],check=True,capture_output=True,timeout=15)
            elif r.returncode not in (3,113): raise RuntimeError(f'无法确认 {job} 注册状态：{r.returncode}')
            path.unlink(missing_ok=True)
        for path in files[len(plists):]: path.unlink(missing_ok=True)
    return {'ok':True,'dryRun':dry,'installationFound':owned,'scope':'T04-agent-and-binary-only',
            'systemRestored':False,'baselinePreserved':True,'userDataPreserved':True}
try: print(json.dumps(uninstall()))
except (ValueError,RuntimeError,OSError,subprocess.SubprocessError) as e:
    print('卸载骨架失败：'+str(e),file=sys.stderr); print('{"ok":false}');sys.exit(1)
PY
