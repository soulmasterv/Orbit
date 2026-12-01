"""Fail-closed source planners only. No installation, imports of live senders,
credentials, migrations or restarts occur by importing or calling these planners.
Deployment must separately verify expected hashes and take private backups.
"""
import ast,copy

def one_function(tree,name,args):
    found=[n for n in tree.body if isinstance(n,ast.FunctionDef) and n.name==name]
    if len(found)!=1 or [a.arg for a in found[0].args.args]!=args or found[0].decorator_list:raise RuntimeError('source_layout_changed')
    return found[0]

def patch_sender(source):
    tree=ast.parse(source)
    if any(isinstance(n,ast.Name) and n.id=='orbit_channels' for n in ast.walk(tree)):raise RuntimeError('channels_already_installed')
    fn=one_function(tree,'_notify_all',['report_title','ai_summary','pdf_path'])
    post=one_function(tree,'_post',['payload'])
    begins=[n for n in ast.walk(fn) if isinstance(n,ast.Call) and ast.unparse(n.func)=='orbit_monitor.begin_report']
    loops=[n for n in ast.walk(fn) if isinstance(n,ast.For) and any(isinstance(x,ast.Call) and isinstance(x.func,ast.Name) and x.func.id=='send_template' for x in ast.walk(n))]
    names={n.id for n in ast.walk(fn) if isinstance(n,ast.Name)}
    assigned={n.id for node in ast.walk(fn) if isinstance(node,ast.Assign) for target in node.targets for n in ast.walk(target) if isinstance(n,ast.Name)}
    parameters={a.arg for a in fn.args.args+fn.args.kwonlyargs}
    if len(begins)!=1 or len(loops)!=1 or not isinstance(loops[0].target,ast.Name) or loops[0].target.id!='to' or not {'skipped','force_resend','reserve','get_status'}.issubset(names) or 'skipped' not in assigned or 'force_resend' not in assigned|parameters:raise RuntimeError('sender_guards_changed')
    begin=begins[0]
    if any(k.arg in ('summary','pdf_path') for k in begin.keywords):raise RuntimeError('sender_layout_changed')
    updated=copy.deepcopy(begin);updated.func=ast.Attribute(value=ast.Name(id='orbit_channels',ctx=ast.Load()),attr='begin_report',ctx=ast.Load())
    updated.args.insert(0,ast.Name(id='orbit_monitor',ctx=ast.Load()))
    updated.keywords += [ast.keyword(arg=n,value=ast.Name(id=n if n=='pdf_path' else 'ai_summary',ctx=ast.Load())) for n in ('summary','pdf_path')]
    lines=source.splitlines(keepends=True)
    first=lines[begin.lineno-1][:begin.col_offset];last=lines[begin.end_lineno-1][begin.end_col_offset:]
    edits=[(begin.lineno-1,begin.end_lineno,first+ast.unparse(updated)+last)]
    loop=loops[0];indent=' '*(loop.col_offset+4)
    guard='if not orbit_channels.whatsapp_allowed(to, orbit_monitor):\n    skipped += 1\n    orbit_monitor.record_skip(to)\n    continue\n'
    edits.append((loop.body[0].lineno-1,loop.body[0].lineno-1,''.join(indent+line+'\n' for line in guard.splitlines())))
    edits.append((post.lineno-1,post.lineno-1,'import classera_channel_delivery as orbit_channels\n'))
    for start,end,text in sorted(edits,reverse=True):lines[start:end]=[text]
    changed=''.join(lines);parsed=ast.parse(changed)
    class Undo(ast.NodeTransformer):
        def visit_Import(self,node):
            return None if any(n.name=='classera_channel_delivery' and n.asname=='orbit_channels' for n in node.names) else node
        def visit_If(self,node):
            if isinstance(node.test,ast.UnaryOp) and isinstance(node.test.op,ast.Not) and isinstance(node.test.operand,ast.Call) and ast.unparse(node.test.operand.func)=='orbit_channels.whatsapp_allowed':return None
            return self.generic_visit(node)
        def visit_Call(self,node):
            if ast.unparse(node.func)=='orbit_channels.begin_report':return copy.deepcopy(begin)
            return self.generic_visit(node)
    if ast.dump(Undo().visit(parsed),include_attributes=False)!=ast.dump(tree,include_attributes=False):raise RuntimeError('unexpected_sender_change')
    compile(changed,'<planned-channel-sender>','exec');return changed

def patch_api(source):
    tree=ast.parse(source);fn=one_function(tree,'register',['app','owner_token','directory'])
    if any(isinstance(n,ast.ImportFrom) and n.module=='classera_channels' for n in ast.walk(tree)):raise RuntimeError('channels_already_installed')
    names={n.name for n in fn.body if isinstance(n,ast.FunctionDef)}
    if not {'endpoint','linked'}.issubset(names):raise RuntimeError('api_wrapper_changed')
    addition='''from classera_channels import Channels as _OrbitChannels, register as _register_channels
_OrbitChannels(linked(), production_approved).migrate()
_register_channels(app, endpoint, linked, production_approved)
'''
    lines=source.splitlines(keepends=True);indent=' '*(fn.col_offset+4)
    lines[fn.end_lineno:fn.end_lineno]=[''.join(indent+line+'\n' for line in addition.splitlines())]
    changed=''.join(lines);check=ast.parse(changed);patched=one_function(check,'register',['app','owner_token','directory'])
    patched.body=patched.body[:-3]
    if ast.dump(check,include_attributes=False)!=ast.dump(tree,include_attributes=False):raise RuntimeError('unexpected_api_change')
    compile(changed,'<planned-channel-api>','exec');return changed

def patch_worker(source):
    tree=ast.parse(source);fn=one_function(tree,'run',['db','cfg'])
    imports=[n for n in fn.body if isinstance(n,ast.ImportFrom)]
    required={'exam_break':{'delivery_lock','scheduled_allowed'},'classera_access':{'can_reply'},'sms_transport':{'dispatch','reconcile'}}
    actual={n.module:{a.name for a in n.names} for n in imports}
    if actual!=required:raise RuntimeError('worker_dispatch_guards_changed')
    if any(isinstance(n,ast.ImportFrom) and n.module=='classera_channel_delivery' for n in ast.walk(tree)):raise RuntimeError('channels_already_installed')
    body='''def run(db,cfg):
    from exam_break import delivery_lock, scheduled_allowed
    from classera_access import can_reply
    from sms_transport import dispatch, reconcile
    from classera_channel_delivery import run_sms
    return run_sms(globals(), db, cfg, dispatch=dispatch, reconcile=reconcile,
        can_reply=can_reply, scheduled_allowed=scheduled_allowed, delivery_lock=delivery_lock)
'''
    lines=source.splitlines(keepends=True);lines[fn.lineno-1:fn.end_lineno]=[body]
    changed=''.join(lines);check=ast.parse(changed)
    for index,node in enumerate(check.body):
        if isinstance(node,ast.FunctionDef) and node.name=='run':check.body[index]=copy.deepcopy(fn)
    if ast.dump(check,include_attributes=False)!=ast.dump(tree,include_attributes=False):raise RuntimeError('unexpected_worker_change')
    compile(changed,'<planned-channel-worker>','exec');return changed
