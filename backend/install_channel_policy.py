"""Source-only plans; deployment requires reviewed hashes and owner approval."""
import ast


def patch_channels(source):
    tree=ast.parse(source)
    cls=next((n for n in tree.body if isinstance(n,ast.ClassDef) and n.name=='Channels'),None)
    found=[] if cls is None else [n for n in cls.body if isinstance(n,ast.FunctionDef) and n.name=='selection']
    if len(found)!=1 or 'orbit_channel_policy' in source:raise RuntimeError('channel_selection_changed')
    fn=found[0]
    if [a.arg for a in fn.args.args]!=['self','c','phone','klass']:raise RuntimeError('channel_selection_changed')
    replacement='''    def selection(self,c,phone,klass):
        row=c.execute('SELECT channel,revision FROM orbit_report_channels WHERE phone=? AND class_name=?',(phone,klass)).fetchone()
        if row:return row['channel'],row['revision']
        policy=c.execute('SELECT channel FROM orbit_channel_policy WHERE id=1').fetchone()
        return (policy['channel'] if policy else 'whatsapp'),0
'''
    migrations=[n for n in cls.body if isinstance(n,ast.FunctionDef) and n.name=='migrate']
    if len(migrations)!=1:raise RuntimeError('channel_migration_changed')
    migration=migrations[0]
    addition="        with self.connect() as c:\n            c.executescript(\"CREATE TABLE IF NOT EXISTS orbit_channel_policy(id INTEGER PRIMARY KEY CHECK(id=1),channel TEXT NOT NULL CHECK(channel IN ('whatsapp','sms')),revision INTEGER NOT NULL);INSERT OR IGNORE INTO orbit_channel_policy VALUES(1,'whatsapp',0);\")\n"
    lines=source.splitlines(keepends=True)
    for start,end,text in sorted([(fn.lineno-1,fn.end_lineno,replacement),(migration.end_lineno,migration.end_lineno,addition)],reverse=True):
        lines[start:end]=[text]
    result=''.join(lines);compile(result,'<channel-policy-selection>','exec');return result


def patch_api(source):
    if 'classera_channel_policy' in source:raise RuntimeError('policy_already_installed')
    tree=ast.parse(source);found=[n for n in tree.body if isinstance(n,ast.FunctionDef) and n.name=='register']
    if len(found)!=1 or [a.arg for a in found[0].args.args]!=['app','owner_token','directory']:raise RuntimeError('api_layout_changed')
    fn=found[0];names={n.id for n in ast.walk(fn) if isinstance(n,ast.Name)}
    if not {'endpoint','linked','production_approved'}<=names:raise RuntimeError('wrapper_changed')
    lines=source.splitlines(keepends=True)
    lines[fn.end_lineno:fn.end_lineno]=['    from classera_channel_policy import register as register_channel_policy\n    register_channel_policy(app,endpoint,linked,production_approved)\n    from orbit_personal_sms import register as register_personal_sms\n    register_personal_sms(app,endpoint,linked)\n']
    result=''.join(lines);compile(result,'<channel-policy-registration>','exec');return result


def patch_sms_body(source):
    tree=ast.parse(source);found=[n for n in tree.body if isinstance(n,ast.FunctionDef) and n.name=='sms_body']
    if len(found)!=1:raise RuntimeError('sms_formatter_changed')
    fn=found[0]
    branches=[n for n in fn.body if isinstance(n,ast.If) and isinstance(n.test,ast.Name) and n.test.id=='include_ai']
    if not branches and not any(isinstance(n,ast.Constant) and n.value=='summary' for n in ast.walk(fn)):
        return source
    if len(branches)!=1:raise RuntimeError('sms_formatter_changed')
    branch=branches[0];lines=source.splitlines(keepends=True);lines[branch.lineno-1:branch.end_lineno]=[]
    result=''.join(lines);compile(result,'<link-only-sms>','exec');return result


def patch_tracker(source):
    if "name:['name']" in source:raise RuntimeError('tracker_name_already_present')
    anchors=[("['permission','line','delete_line','check','schedule']","['permission','name','line','delete_line','check','schedule']"),
             ("{permission:['enabled'],line:","{permission:['enabled'],name:['name'],line:"),
             ('return {version:1,phone,allowed:',"return {version:1,phone,name:typeof row.name==='string'?row.name:null,allowed:")]
    for old,new in anchors:
        if source.count(old)!=1:raise RuntimeError('tracker_layout_changed')
        source=source.replace(old,new,1)
    anchor="  const s=this.requests.read();if(body.revision!==this.revision(s,phone))throw new TrackerError('Settings changed. Refresh first.',409);"
    if source.count(anchor)!=1:raise RuntimeError('tracker_permission_changed')
    addition='''  if(body.action==='name'){
   if(typeof body.name!=='string'||body.name.trim().length>120||/[\\u0000-\\u001f\\u007f]/.test(body.name))throw new TrackerError('Invalid name');
   ledger[body.request_id]={hash,result:'unknown'};this.saveLedger(ledger);
   s.users??={};s.users[phone]={...(s.users[phone]||{}),name:body.name.trim()};this.requests.save(s);
   ledger[body.request_id].result='saved';this.saveLedger(ledger);
   return {...this.view(phone),operation:'saved'};
  }
'''
    return source.replace(anchor,anchor+'\n'+addition,1)


def patch_manual_worker(source):
    tree=ast.parse(source);found=[n for n in tree.body if isinstance(n,ast.FunctionDef) and n.name=='run_pending']
    if len(found)!=1 or 'orbit_personal_sms' in source:raise RuntimeError('manual_worker_changed')
    fn=found[0];lines=source.splitlines(keepends=True)
    lines[fn.body[0].lineno-1:fn.body[0].lineno-1]=['    from orbit_personal_sms import run_pending as run_personal_sms\n    run_personal_sms(db)\n']
    result=''.join(lines);compile(result,'<personal-sms-worker>','exec');return result
