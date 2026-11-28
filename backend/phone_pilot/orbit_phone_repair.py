#!/usr/bin/env python3
"""Orbit Phone 0.6.1 backend repair. Run on Ubuntu as the normal service owner."""
import argparse
import ast
import base64
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import zlib

PACKAGE = json.loads(zlib.decompress(base64.b64decode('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')))
FILES=('jarvis_phone_alerts.py','phone_notifications.py','phone_push_delivery.py','school_notify_web/sw.js')


def digest(text):return hashlib.sha256(text.replace('\r\n','\n').encode()).hexdigest()


def plan(root):
    namespace={}
    exec(compile(PACKAGE['patch_backend.py'],'orbit_patch','exec'),namespace)
    before={}
    for name in FILES:
        path=root/name
        before[name]=path.read_text(encoding='utf-8') if path.exists() else None
    if before['jarvis_phone_alerts.py'] is None or before['phone_notifications.py'] is None or before['school_notify_web/sw.js'] is None:
        raise ValueError('Existing Orbit backend files were not found. Run on Ubuntu as the service owner.')
    if all(before[name] is not None and digest(before[name])==PACKAGE['after_hashes'][name] for name in FILES):
        return None
    for name in FILES:
        expected=PACKAGE['before'].get(name)
        if expected is None:
            if before[name] is not None and digest(before[name])!=PACKAGE['after_hashes'][name]:
                raise ValueError('An unrelated file already exists: '+name)
        elif before[name] is None or digest(before[name])!=expected:
            raise ValueError('Source changed since review: '+name+'. No files changed. Request a refreshed repair file.')
    desired={'jarvis_phone_alerts.py':namespace['broker'](before['jarvis_phone_alerts.py']),
             'phone_notifications.py':namespace['routing'](before['phone_notifications.py']),
             'phone_push_delivery.py':PACKAGE['phone_push_delivery.py'],
             'school_notify_web/sw.js':PACKAGE['sw.js']}
    if any(digest(desired[name])!=PACKAGE['after_hashes'][name] for name in FILES):
        raise ValueError('Patch output verification failed')
    for name in FILES:
        if name.endswith('.py'):ast.parse(desired[name],filename=name)
    return before,desired


def run_tests():
    with tempfile.TemporaryDirectory(prefix='orbit-repair-checks-') as directory:
        for name in ('phone_push_delivery.py','test_push_delivery.py'):
            Path(directory,name).write_text(PACKAGE[name],encoding='utf-8')
        result=subprocess.run([sys.executable,'-m','unittest','test_push_delivery','-q'],cwd=directory,capture_output=True,text=True)
        if result.returncode:raise ValueError('Isolated delivery tests failed. No files changed.')
    print('8 isolated delivery tests passed. No live push or SMS was sent.')


def restart():
    commands=(['systemctl','--user','restart','jarvis-phone-alerts.service','jarvis-phone-alert-delivery.service'],['pm2','restart','school-api'])
    for command in commands:
        result=subprocess.run(command,capture_output=True)
        if result.returncode:raise RuntimeError(command[0]+' service reload failed (exit '+str(result.returncode)+')')
    for unit in ('jarvis-phone-alerts.service','jarvis-phone-alert-delivery.service'):
        result=subprocess.run(['systemctl','--user','is-active',unit],capture_output=True,text=True)
        if result.returncode or result.stdout.strip()!='active':raise RuntimeError('Alert service is not active: '+unit)
    result=subprocess.run(['pm2','jlist'],capture_output=True,text=True)
    if result.returncode:raise RuntimeError('Could not verify the API process')
    processes=json.loads(result.stdout)
    if not any(p.get('name')=='school-api' and p.get('pm2_env',{}).get('status')=='online' for p in processes):
        raise RuntimeError('The school-api process is not online')


def atomic_write(path,data,mode):
    temporary=path.with_name(path.name+'.orbit-repair-new')
    try:
        with temporary.open('wb') as stream:stream.write(data);stream.flush();os.fsync(stream.fileno())
        temporary.chmod(mode);temporary.replace(path)
    finally:
        if temporary.exists():temporary.unlink()


def restore(root,backup,manifest,check_current=True):
    for name in FILES:
        path=root/name;entry=manifest[name]
        if check_current and (not path.exists() or digest(path.read_text(encoding='utf-8'))!=entry['installed']):
            raise ValueError('A deployed file changed after this repair: '+name+'. Refusing to overwrite it.')
    for name in FILES:
        path=root/name;entry=manifest[name]
        if entry['existed']:atomic_write(path,(backup/name).read_bytes(),entry['mode'])
        elif path.exists():path.unlink()


def apply(root,changes,reload_services=restart):
    before,desired=changes
    database=root.parent/'jarvis-phone-integration/phone-alerts.db'
    if not database.is_file():raise ValueError('Existing phone-alert database was not found. No files changed.')
    backup=root.parent/('orbit-phone-repair-backup-'+str(time.time_ns()))
    backup.mkdir(mode=0o700)
    manifest={}
    for name in FILES:
        path=root/name
        manifest[name]={'existed':path.exists(),'mode':path.stat().st_mode & 0o777 if path.exists() else 0o600,'installed':digest(desired[name])}
        if path.exists():
            destination=backup/name;destination.parent.mkdir(parents=True,exist_ok=True)
            shutil.copy2(path,destination)
    with closing(sqlite3.connect(database,timeout=10)) as source:
        with closing(sqlite3.connect(backup/'phone-alerts.db')) as destination:source.backup(destination)
    (backup/'phone-alerts.db').chmod(0o600)
    (backup/'manifest.json').write_text(json.dumps(manifest),encoding='utf-8')
    # This check is outside rollback: do not overwrite a concurrent editor on drift.
    for name in FILES:
        path=root/name
        current=path.read_text(encoding='utf-8') if path.exists() else None
        if current!=before[name]:raise ValueError('Source changed during backup: '+name+'. No source files changed.')
    try:
        for name in FILES:atomic_write(root/name,desired[name].encode(),manifest[name]['mode'])
        namespace={};exec(compile(desired['phone_push_delivery.py'],'phone_push_delivery','exec'),namespace)
        with closing(sqlite3.connect(database,timeout=10)) as c:
            with c:namespace['init'](c)
        reload_services()
    except Exception:
        restore(root,backup,manifest,check_current=False)
        try:reload_services()
        except Exception:print('Previous source restored; service reload still needs attention.')
        raise
    return backup


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--apply',action='store_true',help='Back up and deploy the reviewed backend repair')
    parser.add_argument('--check',action='store_true',help='Check compatibility and run tests without changing the backend')
    parser.add_argument('--root',type=Path,default=Path.home()/'school-bot',help='Existing school-bot directory')
    parser.add_argument('--rollback',type=Path,help='Restore a backup created by this repair')
    args=parser.parse_args();root=args.root.resolve()
    if args.rollback:
        backup=args.rollback.resolve()
        if backup.parent!=root.parent or not backup.name.startswith('orbit-phone-repair-backup-'):
            raise ValueError('Use a backup directory created alongside this backend by this repair.')
        manifest=json.loads((backup/'manifest.json').read_text(encoding='utf-8'))
        restore(root,backup,manifest);restart()
        print('Previous source restored. Existing message history was preserved.');return
    changes=plan(root)
    if changes is None:print('This backend repair is already installed. No files changed.');return
    run_tests()
    if not args.apply:
        print('Compatible. No backend files changed. Run this file with --apply to deploy.');return
    for executable in ('systemctl','pm2'):
        if not shutil.which(executable):raise ValueError(executable+' was not found. Run as the normal Ubuntu service owner, without sudo.')
    backup=apply(root,changes)
    print('Orbit duplicate-alert protection deployed. Services are active.')
    print('Backup: '+str(backup))
    print('Rollback: python3 '+str(Path(__file__).resolve())+' --root '+str(root)+' --rollback '+str(backup))
    print('Open Orbit on the iPhone once to update its notification worker.')
    print('Install the separate Orbit Phone 0.6.1 APK on Samsung for the SMS format controls.')
    print('No phone controls, pairing keys, forwarding choices, or SMS messages were changed by this deployer.')


if __name__=='__main__':
    try:main()
    except Exception as error:
        print('Repair stopped: '+str(error),file=sys.stderr);sys.exit(1)
