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


def service_environment():
    environment=os.environ.copy()
    if hasattr(os,'getuid'):
        runtime=Path('/run/user')/str(os.getuid())
        if (runtime/'bus').is_socket():
            environment['XDG_RUNTIME_DIR']=runtime.as_posix()
            environment['DBUS_SESSION_BUS_ADDRESS']='unix:path='+(runtime/'bus').as_posix()
    return environment


def check_service_bus():
    result=subprocess.run(['systemctl','--user','show','--property=Version','--value'],env=service_environment(),capture_output=True,text=True)
    if result.returncode:
        raise ValueError('Ubuntu user-service bus is unavailable. Run as the logged-in service owner. No files changed. '+result.stderr.strip()[:250])


def restart():
    environment=service_environment()
    commands=(['systemctl','--user','restart','jarvis-phone-alerts.service','jarvis-phone-alert-delivery.service'],['pm2','restart','school-api'])
    for command in commands:
        result=subprocess.run(command,env=environment,capture_output=True)
        if result.returncode:raise RuntimeError(command[0]+' service reload failed (exit '+str(result.returncode)+'): '+result.stderr.decode(errors='replace').strip()[:300])
    for unit in ('jarvis-phone-alerts.service','jarvis-phone-alert-delivery.service'):
        result=subprocess.run(['systemctl','--user','is-active',unit],env=environment,capture_output=True,text=True)
        if result.returncode or result.stdout.strip()!='active':raise RuntimeError('Alert service is not active: '+unit)
    result=subprocess.run(['pm2','jlist'],env=environment,capture_output=True,text=True)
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
    check_service_bus()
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
