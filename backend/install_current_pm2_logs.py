"""Pure source plan: resolve log access from current server-owned PM2 metadata.

Existing owner authentication, root/path checks, redaction and tail bounds remain
in process_logs/LogsAdapter. This module never restarts or contacts a service.
"""
import ast


def patched(source):
    tree = ast.parse(source)
    matches = [n for n in tree.body if isinstance(n, ast.FunctionDef)
               and n.name == 'build_logs_adapter']
    if len(matches) != 1 or matches[0].args.args:
        raise RuntimeError('unexpected_log_factory')
    old = matches[0]
    calls = {ast.unparse(n.func) for n in ast.walk(old) if isinstance(n, ast.Call)}
    if not {'pm2_raw', 'process_logs'} <= calls:
        raise RuntimeError('unexpected_log_factory')
    replacement = '''def build_logs_adapter():
    from orbit_runtime_readers import process_logs
    processes = pm2_raw()
    names = {p.get('name') for p in processes
             if isinstance(p, dict) and isinstance(p.get('name'), str)}
    return process_logs(processes, names)
'''
    lines = source.splitlines(keepends=True)
    result = ''.join(lines[:old.lineno - 1]) + replacement + ''.join(lines[old.end_lineno:])
    compile(result, '<reviewed-pm2-plan>', 'exec')
    return result
