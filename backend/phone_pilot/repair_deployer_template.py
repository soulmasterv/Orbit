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

PACKAGE = json.loads(zlib.decompress(base64.b64decode('__ORBIT_PAYLOAD__')))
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
