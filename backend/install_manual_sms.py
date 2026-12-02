"""Pure, fail-closed integration plans. Deployment is separately approved."""
import ast


def patch_api(source):
    tree=ast.parse(source)
    functions=[n for n in tree.body if isinstance(n,ast.FunctionDef) and n.name=='register']
    if len(functions)!=1 or [a.arg for a in functions[0].args.args]!=['app','owner_token','directory']:
        raise RuntimeError('api_layout_changed')
    if 'classera_manual_runtime' in source:raise RuntimeError('already_installed')
    fn=functions[0]
    names={n.id for n in ast.walk(fn) if isinstance(n,ast.Name)}
    if not {'endpoint','linked','production_approved'} <= names:raise RuntimeError('api_wrapper_changed')
    lines=source.splitlines(keepends=True)
    lines[fn.end_lineno:fn.end_lineno]=['    from classera_manual_runtime import register_live as register_manual_sms\n    register_manual_sms(app, endpoint, linked, production_approved)\n']
    result=''.join(lines);compile(result,'<manual-api-plan>','exec');return result


def patch_worker(source):
    tree=ast.parse(source)
    functions=[n for n in tree.body if isinstance(n,ast.FunctionDef) and n.name=='run']
    if len(functions)!=1 or [a.arg for a in functions[0].args.args]!=['db','cfg']:raise RuntimeError('worker_layout_changed')
    fn=functions[0]
    if 'classera_manual_runtime' in source:raise RuntimeError('already_installed')
    if not any(isinstance(n,ast.Call) and ast.unparse(n.func)=='run_sms' for n in ast.walk(fn)):
        raise RuntimeError('worker_dispatch_changed')
    lines=source.splitlines(keepends=True)
    lines[fn.body[0].lineno-1:fn.body[0].lineno-1]=['    try:\n        from classera_manual_runtime import run_pending as run_manual_sms\n        run_manual_sms(db)\n    except Exception:\n        db.rollback()\n        print("Manual SMS processing unavailable", flush=True)\n']
    result=''.join(lines);compile(result,'<manual-worker-plan>','exec');return result
