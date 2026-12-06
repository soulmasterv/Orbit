import ast
import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

BASE = Path('/home/local/ios-swift-app')
SMS = Path('/home/local/classera/shared/sms')
SERVER = BASE / 'server_control.py'
WORKER = SMS / 'fallback_worker.py'
STAGE = Path(sys.argv[1])

def fail(message):
    raise RuntimeError(message)

def atomic_write(path, data, mode=None):
    temp = path.with_name('.' + path.name + '.orbit-new')
    temp.write_bytes(data)
    if mode is not None:
        os.chmod(temp, mode)
    os.replace(temp, path)

def owner_token(source):
    tree = ast.parse(source)
    assignment = next((n for n in tree.body if isinstance(n, ast.Assign)
                       and any(isinstance(t, ast.Name) and t.id == 'TOKEN_FILE' for t in n.targets)), None)
    if assignment is None:
        return None
    value = assignment.value
    if isinstance(value, ast.Constant) and isinstance(value.value, str):
        path = Path(value.value)
    elif (isinstance(value, ast.Call) and len(value.args) == 1 and not value.keywords
          and isinstance(value.args[0], ast.Constant) and isinstance(value.args[0].value, str)
          and isinstance(value.func, ast.Attribute) and value.func.attr == 'expanduser'):
        path = Path(os.path.expanduser(value.args[0].value))
    else:
        return None
    if not path.is_absolute():
        path = BASE / path
    return path.read_text().strip() if path.is_file() else None

def get(url, token=None):
    headers = {'Authorization': 'Bearer ' + token} if token else {}
    request = urllib.request.Request(url, headers=headers, method='GET')
    try:
        with urllib.request.build_opener(urllib.request.HTTPRedirectHandler()).open(request, timeout=12) as response:
            return response.status, json.loads(response.read(2 * 1024 * 1024))
    except urllib.error.HTTPError as error:
        return error.code, None

def main():
    os.umask(0o077)
    original_server = SERVER.read_bytes()
    original_worker = WORKER.read_bytes()
    if 'orbit_personal_sms' in original_server.decode() or 'classera_channel_policy' in original_server.decode():
        fail('sms_route_already_installed')
    if not (SMS / 'sms_transport.py').is_file() or not (SMS / 'sms_directory.py').is_file():
        fail('existing_sms_transport_missing')
    config_path = SMS / 'config.json'
    config_before = json.loads(config_path.read_text()) if config_path.is_file() else {}
    production_before = bool(config_before.get('enabled') is True and config_before.get('dry_run') is False)
    downloads = (STAGE / 'orbit_downloads.py').read_bytes()
    personal = (STAGE / 'orbit_personal_sms.py').read_bytes()
    policy = (STAGE / 'classera_channel_policy.py').read_bytes()
    manual = (STAGE / 'classera_manual_sms.py').read_bytes()
    runtime = (STAGE / 'classera_manual_runtime.py').read_bytes()
    for name, data in [('orbit_downloads.py', downloads), ('orbit_personal_sms.py', personal),
                       ('classera_channel_policy.py', policy), ('classera_manual_sms.py', manual),
                       ('classera_manual_runtime.py', runtime)]:
        compile(data, name, 'exec')
    worker = original_worker.decode()
    marker = 'def run(db,cfg):'
    if worker.count(marker) != 1:
        fail('sms_worker_layout_changed')
    hook = '\n    from classera_manual_runtime import run_pending as run_manual_sms\n    run_manual_sms(db)'
    if 'from classera_manual_runtime import run_pending as run_manual_sms' in worker:
        worker_updated = original_worker
    else:
        worker_updated = worker.replace(marker, marker + hook, 1).encode()
    compile(worker_updated, str(WORKER), 'exec')
    server = original_server.decode()
    marker = 'register_orbit_downloads(app, SERVER_TOKEN)'
    if server.count(marker) != 1:
        fail('server_download_registration_changed')
    registration = '''\n# Orbit SMS owner routes reuse the existing canonical directory and SMS transport.\n+sys.path.append("/home/local/classera/shared/sms")\n+from classera_students import Directory as OrbitCanonicalDirectory\n+from sms_directory import SmsDirectory as OrbitSmsDirectory\n+from sms_transport import production_approved as orbit_sms_production\n+def orbit_sms_directory():\n+    return OrbitSmsDirectory("/home/local/classera/shared/sms", OrbitCanonicalDirectory())\n+from classera_channel_policy import register as register_classera_channel_policy\n+register_classera_channel_policy(app, require_auth, orbit_sms_directory, orbit_sms_production)\n+from orbit_personal_sms import register as register_orbit_personal_sms\n+register_orbit_personal_sms(app, require_auth, orbit_sms_directory)\n+'''.replace('+', '')
    server_updated = server.replace(marker, marker + registration, 1).encode()
    compile(server_updated, str(SERVER), 'exec')
    stamp = time.strftime('%Y%m%dT%H%M%SZ', time.gmtime())
    backup = BASE / '.orbit-backups' / ('sms-backend-' + stamp)
    backup.mkdir(parents=True, mode=0o700)
    for path in [SERVER, WORKER, BASE / 'orbit_downloads.py']:
        if path.exists():
            shutil.copy2(path, backup / path.name)
            os.chmod(backup / path.name, 0o600)
    atomic_write(BASE / 'orbit_downloads.py', downloads, 0o644)
    for name, data in [('orbit_personal_sms.py', personal), ('classera_channel_policy.py', policy),
                       ('classera_manual_sms.py', manual), ('classera_manual_runtime.py', runtime)]:
        atomic_write(SMS / name, data, 0o644)
    atomic_write(SERVER, server_updated, stat.S_IMODE(SERVER.stat().st_mode))
    atomic_write(WORKER, worker_updated, stat.S_IMODE(WORKER.stat().st_mode))
    restarted = []
    try:
        for service in ['ios-server-control', 'classera-sms-fallback']:
            result = subprocess.run(['pm2', 'restart', service], capture_output=True, text=True, timeout=30)
            if result.returncode:
                fail('restart_failed_' + service)
            restarted.append(service)
        time.sleep(2)
        token = owner_token(server_updated.decode())
        if not token:
            fail('owner_token_unavailable_for_verification')
        unauth_downloads, _ = get('http://127.0.0.1:5090/api/downloads')
        auth_downloads, downloads_value = get('http://127.0.0.1:5090/api/downloads', token)
        unauth_sms, _ = get('http://127.0.0.1:5090/api/jarvis-phone/sms')
        auth_sms, sms_value = get('http://127.0.0.1:5090/api/jarvis-phone/sms', token)
        if unauth_downloads != 401 or auth_downloads != 200:
            fail('downloads_verification_failed')
        names = {item.get('name') for item in (downloads_value or {}).get('items', [])}
        if not {'12E', '12F'} <= names:
            fail('class_roots_missing')
        if unauth_sms != 401 or auth_sms != 200 or not isinstance(sms_value, dict) or sms_value.get('version') != 1:
            fail('personal_sms_verification_failed')
        if bool(sms_value.get('production_enabled')) != production_before:
            fail('sms_production_state_changed')
        print(json.dumps({'installed': True, 'backup': str(backup), 'restarted': restarted,
                          'downloads_unauth': unauth_downloads, 'downloads_auth': auth_downloads,
                          'class_roots': sorted(names & {'12E', '12F'}), 'sms_unauth': unauth_sms,
                          'sms_auth': auth_sms, 'sms_production_enabled': sms_value.get('production_enabled'),
                          'messages_sent': 0, 'subscriptions_changed': 0}))
    except Exception:
        for path, data in [(SERVER, original_server), (WORKER, original_worker)]:
            atomic_write(path, data, stat.S_IMODE(path.stat().st_mode))
        for service in reversed(restarted):
            subprocess.run(['pm2', 'restart', service], capture_output=True, timeout=30)
        raise

if __name__ == '__main__':
    main()
