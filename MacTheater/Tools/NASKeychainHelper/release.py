#!/usr/bin/env python3
"""Stage and verify a stable, non-ad-hoc release identity. No install; no root; no Keychain imports."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess as sp
import sys

IDENT = 'org.mactheater.cinema'
CS = '/usr/bin/codesign'

def run(*args, allow=False):
    p=sp.run(args,stdout=sp.PIPE,stderr=sp.PIPE,timeout=120)
    if not allow and p.returncode:
        raise ValueError(f'{args[0]} exited {p.returncode}: '+p.stderr.decode(errors='replace').strip())
    return p

def digest(path):
    with path.open('rb') as f: return hashlib.sha256(f.read()).hexdigest()

def requirement(team, ident=IDENT):
    if not re.fullmatch(r'[A-Z0-9]{10}',team) or not re.fullmatch(r'[A-Za-z0-9.-]+',ident): raise ValueError('invalid team or identifier')
    # Apple Developer ID CA + Developer ID Application cert + exact team + exact identifier.
    return (f'anchor apple generic and identifier "{ident}" and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
            f'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "{team}"')

def check_identity(identity):
    if not re.fullmatch('[A-Fa-f0-9]{40}',identity): raise ValueError('give the exact 40-hex signing identity fingerprint, not a name or "-"')
    text=run('/usr/bin/security','find-identity','-v','-p','codesigning').stdout.decode()
    if not re.search(r'^\s*\d+\)\s+'+identity.upper()+r'\s+"Developer ID Application:', text, flags=re.M):
        raise ValueError('specified Developer ID Application identity is unavailable; not signing or falling back to ad-hoc')

def check_entitlements(blob):
    attrs = plistlib.loads(blob) if blob.strip() else {}
    if attrs: raise ValueError('this CLI release expects no extra entitlements; debugging, loader or sandbox exceptions are not allowed')

def verify(binary,team,ident=IDENT):
    req=requirement(team,ident)
    run(CS,'--verify','--strict','--all-architectures','-R='+req,str(binary))
    diagnostic=run(CS,'-dvvv',str(binary)).stderr.decode(errors='replace')
    if not re.search(r'^CodeDirectory .*flags=0x[0-9a-f]+\([^\n)]*\bruntime\b',diagnostic,re.M): raise ValueError('missing hardened runtime')
    check_entitlements(run(CS,'-d','--entitlements',':-',str(binary)).stdout)
    r=run(CS,'-d','-r-',str(binary));text=(r.stdout+r.stderr).decode(errors='replace');m=re.search(r'^designated => (.+)$',text,re.M)
    if not m:raise ValueError('cannot read designated requirement')
    dr=m.group(1).strip()
    # Compile both through the system parser: a substring/regex check could accept an `or true`.
    # This deliberately requires the specific policy and structure that stage() produced.
    canonical=lambda expression: run('/usr/bin/csreq','-r='+expression,'-t').stdout.strip()
    if canonical(dr) != canonical(req):raise ValueError('designated requirement differs from approved release policy')
    return {'sha256':digest(binary),'identifier':ident,'team':team,'designatedRequirement':dr}

def stage(source,directory,identity,team,ident=IDENT):
    req=requirement(team,ident);check_identity(identity)
    if source.is_symlink() or not source.is_file():raise ValueError('use a regular input file')
    # Never sign the original or overwrite an already staged candidate.
    directory.mkdir(mode=0o700,parents=False,exist_ok=False);dest=directory/'MacTheater';shutil.copyfile(source,dest);dest.chmod(0o700)
    run(CS,'--force','--sign',identity,'--identifier',ident,'--options','runtime','--timestamp','-r=designated => '+req,str(dest))
    report=verify(dest,team,ident);report['inputSHA256']=digest(source)
    return dest,report

def pair(old,new,team,ident=IDENT):
    a,b=verify(old,team,ident),verify(new,team,ident)
    if a['sha256']==b['sha256']: raise ValueError('test two distinct release binaries, not the same file twice')
    if a['designatedRequirement']!=b['designatedRequirement']:raise ValueError('designated requirements differ')
    for obj,path in ((a,new),(b,old)):
        run(CS,'--verify','--strict','--all-architectures','-R='+obj['designatedRequirement'],str(path))
    return {'previous':a,'candidate':b,'mutualDR':True}

def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--team',required=True);sub=p.add_subparsers(dest='mode',required=True)
    s=sub.add_parser('stage');s.add_argument('--identity',required=True);s.add_argument('input',type=Path);s.add_argument('new_directory',type=Path)
    v=sub.add_parser('verify');v.add_argument('binary',type=Path)
    c=sub.add_parser('compare');c.add_argument('old',type=Path);c.add_argument('new',type=Path)
    a=p.parse_args()
    if not os.getuid():raise ValueError('run as the logged-in release engineer, never as root')
    if a.mode=='stage': dest,result=stage(a.input,a.new_directory,a.identity,a.team);result['staged']=str(dest)
    elif a.mode=='verify':result=verify(a.binary,a.team)
    else:result=pair(a.old,a.new,a.team)
    print(json.dumps(result,indent=2))
if __name__=='__main__':
    try: main()
    except (OSError, ValueError, sp.SubprocessError) as e: sys.exit(str(e))
