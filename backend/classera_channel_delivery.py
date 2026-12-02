"""Exclusive daily-report routing. No network or phone action on import or reads.

Integrators keep the existing exam/phone locks and the original SMS transport.
Test with injected services; never invoke run_sms against production as a test.
"""
from datetime import datetime,date,time as walltime
from pathlib import Path
from zoneinfo import ZoneInfo
from contextlib import contextmanager
import hashlib,re,sqlite3,sys,time,uuid
from classera_channels import ChannelProblem,digest

CAIRO=ZoneInfo('Africa/Cairo')
SHARED=Path('/home/local/classera/shared')

def canonical(phone):
    value=str(phone).removeprefix('+')
    if not re.fullmatch('[1-9][0-9]{7,14}',value):raise ChannelProblem('invalid_phone')
    return value

def public_link(klass,day,filename):
    if klass not in ('12F','12E') or Path(filename).name!=filename:raise ValueError('invalid_report')
    match=re.search(r'(\d{1,2}[_-]\d{1,2}(?:[_-](?:\d{4}|\d{2}))?)\.pdf$',filename,re.I)
    if not match:raise ValueError('invalid_report_filename')
    parts=list(map(int,re.split('[_-]',match[1])));d,m=parts[:2]
    y=parts[2] if len(parts)==3 else date.fromisoformat(day).year;y=2000+y if y<100 else y
    if date(y,m,d).isoformat()!=day:raise ValueError('report_date_mismatch')
    return 'www.labbing.space/'+klass+'/'+match[1]+'.pdf'

def sms_body(artifact,include_ai,max_parts,segments):
    link=public_link(artifact['class_name'],artifact['report_date'],artifact['filename'])
    body='Classera '+artifact['class_name']+' | '+artifact['report_date']+'\n'+link
    if segments(body)[-1]>max_parts:raise ValueError('message_too_long')
    if include_ai:
        for line in artifact['summary'].splitlines():
            text=re.sub('[*#`]+','',line).strip()
            if not text:continue
            candidate=body+'\n'+text
            if segments(candidate)[-1]<=max_parts:body=candidate
    return body

class RoutingDirectory:
    """Read canonical membership without importing the dashboard/Flask into senders."""
    def __init__(self,path):self.path=Path(path)
    @contextmanager
    def connect(self):
        c=sqlite3.connect(self.path.resolve().as_uri()+'?mode=rw',uri=True,timeout=5);c.row_factory=sqlite3.Row
        try:
            yield c;c.commit()
        except Exception:c.rollback();raise
        finally:c.close()
    def record(self,c,phone):
        rows=[dict(r) for r in c.execute('SELECT * FROM subscribers WHERE phone=?',(phone,))]
        activity=c.execute('SELECT activity_status FROM orbit_student_controls WHERE phone=?',(phone,)).fetchone()
        signup=c.execute('SELECT 1 FROM signup_sessions WHERE phone=?',(phone,)).fetchone()
        return {'phone':phone,'name':rows[0]['name'] if rows else '', 'activity_status':activity[0] if activity else 'allowed',
                'signup_session':bool(signup) if signup else None,'subscriptions':rows}

class RoutingSMS:
    def __init__(self,root,directory):self.root=Path(root);self.directory=directory
    def record(self,c,identity,details=False):
        result={**identity,'identity_revision':digest(identity),'subscriptions':[]}
        for original in identity['subscriptions']:
            # The established SMS transport normalizes to +countrycode. Accept
            # a sole canonical legacy row too, but fail closed on ambiguity.
            rows=c.execute('SELECT opted_in,verified_at,evidence FROM preferences WHERE phone IN (?,?) AND class_id=?',(identity['phone'],'+'+identity['phone'],original['class_name'])).fetchall()
            pref=rows[0] if len(rows)==1 else None
            sms={'opted_in':bool(pref['opted_in']) if pref else False,'verified_at':pref['verified_at'] if pref else None,'evidence':pref['evidence'] if pref else None}
            sms['revision']=digest(sms)
            result['subscriptions'].append({**original,'can_opt_in':original['status']=='active' and identity['activity_status']=='allowed' and identity['signup_session'] is None,'sms':sms})
        return result

class Runtime:
    def __init__(self,channels,monitor,shared=SHARED,clock=lambda:datetime.now(CAIRO)):
        self.channels,self.monitor,self.shared,self.clock=channels,monitor,Path(shared),clock
    def run_record(self):
        identifier=self.monitor._CONTEXT.get()
        if not identifier:raise RuntimeError('report_context_unavailable')
        with self.monitor.Store().connect(True) as c:
            row=c.execute('SELECT * FROM orbit_report_runs WHERE id=?',(identifier,)).fetchone()
        if not row:raise RuntimeError('report_context_unavailable')
        result=dict(row);result['class_name']=self.monitor.klass(row['class_id'],row['report'])
        return result
    def publish(self,summary,pdf_path):
        row=self.run_record();klass=row['class_name'];day=row['report_date']
        if klass not in ('12F','12E') or not day:raise RuntimeError('invalid_report_context')
        expected=self.shared.parent/({'12F':'classera-1','12E':'classera-2'}[klass])/'downloads'
        path=Path(pdf_path).resolve()
        if not path.is_relative_to(expected.resolve()) or path.suffix.lower()!='.pdf' or not path.is_file():raise RuntimeError('invalid_report_file')
        public_link(klass,day,path.name)
        if summary is None:summary=''
        if not isinstance(summary,str) or len(summary.encode())>64000:raise RuntimeError('invalid_report_summary')
        digest=hashlib.sha256()
        with path.open('rb') as stream:
            prefix=stream.read(5)
            if prefix!=b'%PDF-':raise RuntimeError('invalid_report_file')
            digest.update(prefix)
            while block:=stream.read(1024*1024):digest.update(block)
        values=(row['id'],row['report'],klass,day,summary,digest.hexdigest(),path.name,not bool(row['expected_known']),int(self.clock().timestamp()))
        with self.channels.connect() as c:c.execute('INSERT INTO orbit_report_channel_artifacts VALUES(?,?,?,?,?,?,?,?,?)',values)
    def prior_attempt(self,phone,klass,day,force=False):
        if force:return False # Only an existing, server-confirmed force run uses this scope.
        with self.monitor.Store().connect(True) as c:
            if c.execute('SELECT 1 FROM orbit_delivery_attempts WHERE phone IN (?,?) AND class_id IN (?,?) AND report_date=? LIMIT 1',(phone,'+'+phone,klass,{'12F':'classera-1','12E':'classera-2'}[klass],day)).fetchone():return True
        with self.channels.connect(True) as c:
            return bool(c.execute('SELECT 1 FROM attempts WHERE phone IN (?,?) AND class_id=? AND report_date=? AND test=0 LIMIT 1',(phone,'+'+phone,klass,day)).fetchone())
    def whatsapp_allowed(self,phone):
        phone=canonical(phone);row=self.run_record();klass=row['class_name'];forced=not bool(row['expected_known'])
        try:
            self.channels.claim(phone,klass,row['report_date'],'whatsapp',
                validate=lambda:forced or row['report_date']==self.clock().date().isoformat(),
                previous_attempt=lambda:self.prior_attempt(phone,klass,row['report_date'],forced),
                force_operation=row['id'] if forced else None)
            return True
        except ChannelProblem:return False
    def candidates(self):
        day=self.clock().date().isoformat()
        with self.channels.connect(True) as c:artifacts=[dict(r) for r in c.execute('SELECT * FROM orbit_report_channel_artifacts WHERE report_date=? AND forced=0 ORDER BY created_at DESC,run_id DESC',(day,))]
        found=set();result=[]
        with self.monitor.Store().connect(True) as c:
            for a in artifacts:
                targets=c.execute('SELECT phone FROM orbit_report_targets WHERE report=? AND class_id IN (?,?) AND report_date=?',(a['report'],a['class_name'],{'12F':'classera-1','12E':'classera-2'}[a['class_name']],day)).fetchall()
                for target in targets:
                    phone=canonical(target['phone']);key=(phone,a['class_name'],day)
                    if key in found:continue
                    found.add(key);result.append((phone,a))
        return result
    def eligible_sms(self,phone,a,cfg,can_reply,scheduled_allowed,db,preference):
        now=self.clock()
        if a['forced'] or a['report_date']!=now.date().isoformat() or now.time().replace(tzinfo=None)>=walltime.fromisoformat(cfg['cutoff']):return False
        if a['created_at']>now.timestamp() or a['created_at']<datetime.combine(now.date(),walltime(),CAIRO).timestamp():return False
        record=self.channels.detail(phone)
        sub=next((s for s in record['subscriptions'] if s['class_name']==a['class_name']),None)
        if not sub or sub['status']!='active' or record['activity_status']!='allowed' or record.get('signup_session') is not None:return False
        if sub['channels']['selected']!='sms' or not sub['sms']['opted_in'] or not sub['sms']['verified_at']:return False
        if not preference(db,'+'+phone,a['class_name']) or not can_reply(phone) or not scheduled_allowed(a['class_name'],a['report']):return False
        # Recheck the generated artifact has not changed before any dispatch.
        path=self.shared.parent/({'12F':'classera-1','12E':'classera-2'}[a['class_name']])/'downloads'/a['filename']
        expected=path.parent.resolve();resolved=path.resolve()
        if not resolved.is_relative_to(expected) or not resolved.is_file():return False
        with resolved.open('rb') as f:
            digest=hashlib.file_digest(f,'sha256').hexdigest()
        return digest==a['pdf_hash']

def runtime(monitor=None):
    sms=SHARED/'sms'
    if str(sms) not in sys.path:sys.path.insert(0,str(sms))
    from classera_channels import Channels
    from sms_transport import production_approved
    if monitor is None:import orbit_classera_monitor as monitor
    return Runtime(Channels(RoutingSMS(sms,RoutingDirectory(SHARED/'subscribers.sqlite3')),production_approved),monitor)

def begin_report(monitor,*args,summary,pdf_path,**kwargs):
    monitor.begin_report(*args,**kwargs)
    runtime(monitor).publish(summary,pdf_path)

def whatsapp_allowed(phone,monitor):return runtime(monitor).whatsapp_allowed(phone)

def run_sms(worker,db,cfg,*,dispatch,reconcile,can_reply,scheduled_allowed,delivery_lock,service=None):
    """Called only by the existing scheduled worker, never by GET or a save."""
    service=service or runtime();counts={};reconcile(db)
    for phone,a in service.candidates():
        klass=a['class_name'];day=a['report_date']
        validate=lambda:service.eligible_sms(phone,a,cfg,can_reply,scheduled_allowed,db,worker['preference'])
        with delivery_lock(klass):
            if not validate():continue
            if service.prior_attempt(phone,klass,day):continue
            identity=service.channels.detail(phone)
            sub=next(s for s in identity['subscriptions'] if s['class_name']==klass)
            body=sms_body(a,sub.get('ai_enabled') in (True,1),cfg['max_segments'],worker['segments'])
            encoding,parts=worker['segments'](body)
            if not cfg['enabled'] or cfg['dry_run'] or not service.channels.production():
                identifier=hashlib.sha256((phone+klass+day+a['pdf_hash']+'selected_sms_dry_run').encode()).hexdigest()
                db.execute('INSERT OR IGNORE INTO dry_runs VALUES(?,?,?,?,?,?,?,?)',(identifier,int(time.time()),day,klass,hashlib.sha256(phone.encode()).hexdigest(),'selected_sms_dry_run',encoding,parts));db.commit()
                counts['dry_run']=counts.get('dry_run',0)+1;continue
            def checked():
                if not validate():return False
                try:
                    # SMS transport already reserves/checks its own durable attempt.
                    # Check earlier WhatsApp attempts here; a shared claim covers races.
                    def previous_whatsapp():
                        with service.monitor.Store().connect(True) as c:
                            return bool(c.execute('SELECT 1 FROM orbit_delivery_attempts WHERE phone IN (?,?) AND class_id IN (?,?) AND report_date=? LIMIT 1',(phone,'+'+phone,klass,{'12F':'classera-1','12E':'classera-2'}[klass],day)).fetchone())
                    service.channels.claim(phone,klass,day,'sms',validate=validate,previous_attempt=previous_whatsapp,connection=db)
                    return True
                except ChannelProblem:return False
            result=dispatch(db,'+'+phone,klass,day,body,'selected_sms',validate=checked)
            status=result.get('status','unknown');counts[status]=counts.get(status,0)+1
    return counts
