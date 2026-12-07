"""Installed SMS integration; imports do not send, migrate, or start threads."""
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo
import json
import sqlite3

from classera_channels import digest
from classera_manual_sms import ManualSMS, ManualProblem, ManualTransportDB, migrate, register

CAIRO = ZoneInfo('Africa/Cairo')


class Runtime:
    def __init__(self, channels, db, transport, *, allowed, exam_allowed, cfg, clock=None):
        self.channels,self.db,self.transport = channels,db,transport
        self.allowed,self.exam_allowed,self.cfg = allowed,exam_allowed,cfg
        self.clock = clock or (lambda:datetime.now(CAIRO))

    def production(self):
        return self.channels.production() and self.cfg.get('enabled') is True and self.cfg.get('dry_run') is False

    def state(self, phone, klass):
        value = self.channels.detail(phone)
        sub = next((s for s in value['subscriptions'] if s['class_name'] == klass), None)
        if sub is None: raise ManualProblem('subscription_missing',404)
        try: artifact = self.artifact(klass)
        except ManualProblem: artifact = None
        revision = digest([value['identity_revision'],sub,self.clock().date().isoformat(),artifact])
        eligible = (value['activity_status'] == 'allowed' and sub['status'] == 'active'
            and value.get('signup_session') is None and sub['channels']['selected'] == 'sms'
            and sub['sms']['opted_in'] is True and bool(sub['sms']['verified_at'])
            and self.allowed(phone) and self.exam_allowed(klass))
        return revision,eligible,sub

    def validate(self,phone,klass,revision):
        try:
            current,eligible,_ = self.state(phone,klass)
            return current == revision and eligible
        except Exception: return False

    def artifact(self,klass):
        row = self.db.execute('SELECT * FROM orbit_report_channel_artifacts WHERE class_name=? AND forced=0 ORDER BY created_at DESC LIMIT 1',
            (klass,)).fetchone()
        if row is None: raise ManualProblem('report_unavailable',409)
        return dict(row)

    def prepare(self,phone,payload):
        from classera_channel_delivery import sms_body
        day = self.clock().date().isoformat()
        _,eligible,sub = self.state(phone,payload['class_name'])
        if not eligible: raise ManualProblem('recipient_ineligible',409)
        if payload['kind'] == 'report':
            artifact = self.artifact(payload['class_name'])
            # The existing report validator rechecks class/date, current PDF hash,
            # consent, cutoff, preference and exam restrictions at dispatch.
            self.check_report(phone,artifact)
            body = sms_body(artifact,sub.get('ai_enabled') in (True,1),self.cfg['max_segments'],self.transport.segments)
        else: body = payload['text'].strip()
        if self.transport.segments(body)[2] > self.cfg['max_segments']:
            raise ManualProblem('message_too_long')
        return body,day

    def check_report(self,phone,artifact):
        # Manual owner-requested reports use the newest published, non-forced
        # artifact, not the scheduled worker's same-day cutoff. Recheck that it
        # is still newest and that recipient/file safety gates hold.
        from classera_channel_delivery import runtime,SHARED,public_link
        current = self.artifact(artifact['class_name'])
        if any(current.get(key) != artifact.get(key) for key in ('report_date','filename','pdf_hash')):
            raise ManualProblem('report_changed',409)
        live = runtime()
        identity = live.channels.detail(phone)
        sub = next((s for s in identity['subscriptions'] if s['class_name'] == artifact['class_name']), None)
        if (not sub or sub.get('status') != 'active' or identity.get('activity_status') != 'allowed'
            or identity.get('signup_session') is not None or sub.get('channels',{}).get('selected') != 'sms'
            or not sub.get('sms',{}).get('opted_in') or not sub.get('sms',{}).get('verified_at')
            or not self.allowed(phone) or not self.exam_allowed(artifact['class_name'])):
            raise ManualProblem('report_ineligible',409)
        try:
            public_link(artifact['class_name'],artifact['report_date'],artifact['filename'])
            folder = {'12F':'classera-1','12E':'classera-2'}[artifact['class_name']]
            root = (SHARED.parent/folder/'downloads').resolve()
            path = (root/artifact['filename']).resolve()
            if not path.is_relative_to(root) or not path.is_file():
                raise ValueError('missing_report')
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            if digest != artifact['pdf_hash']:
                raise ValueError('changed_report')
        except (KeyError,ValueError,OSError):
            raise ManualProblem('report_unavailable',409) from None

    def service(self):
        def dispatch(db,phone,klass,day,body,reason,validate,manual_kind):
            def checked():
                if day != self.clock().date().isoformat() or not validate(): return False
                if manual_kind == 'report':
                    try:self.check_report(phone.removeprefix('+'),self.artifact(klass))
                    except Exception:return False
                return True
            return self.transport.dispatch(db,phone,klass,day,body,reason,validate=checked)
        return ManualSMS(self.db,production=self.production,validate=self.validate,prepare=self.prepare,dispatch=dispatch)

    def capabilities(self,phone):
        value = self.channels.detail(phone); classes=[]
        for sub in value['subscriptions']:
            if sub['class_name'] not in ('12F','12E'):continue
            revision,eligible,_ = self.state(phone,sub['class_name'])
            classes.append({'class_name':sub['class_name'],'revision':revision,'can_send':bool(eligible and self.production())})
        history = [dict(r) for r in self.db.execute('SELECT request_id,class_name,kind,state AS status,created_at FROM orbit_manual_sms WHERE phone=? ORDER BY created_at DESC LIMIT 100',(phone,))]
        return {'version':1,'phone':phone,'production_approved':bool(self.production()),'classes':classes,'history':history}


def live(db):
    from classera_channel_delivery import runtime
    from classera_access import can_reply
    from exam_break import scheduled_allowed
    import sms_transport
    cfg=json.loads((sms_transport.ROOT/'config.json').read_text())
    return Runtime(runtime().channels,db,sms_transport,allowed=can_reply,exam_allowed=scheduled_allowed,cfg=cfg)


def run_pending(db):
    from orbit_personal_sms import run_pending as run_personal_sms
    run_personal_sms(db)
    runtime=live(db)
    runtime.transport.reconcile(ManualTransportDB(db))
    for row in db.execute("SELECT request_id FROM orbit_manual_sms WHERE state IN ('unknown','accepted')").fetchall():
        attempt=db.execute('SELECT status FROM orbit_manual_sms_attempts WHERE reason=? ORDER BY created_at DESC LIMIT 1',('owner_manual:'+row[0],)).fetchone()
        if attempt and attempt[0] in ('sent','delivered','failed'):
            db.execute('UPDATE orbit_manual_sms SET state=? WHERE request_id=?',(attempt[0],row[0]))
    db.commit()
    return runtime.service().run_one()


def register_live(app,protect,linked,production):
    root=Path(linked().root)
    with sqlite3.connect(root/'sms_state.db') as db:migrate(db)
    def route_runtime():
        from flask import g
        if not hasattr(g,'orbit_manual_sms_db'):
            g.orbit_manual_sms_db=sqlite3.connect(root/'sms_state.db',timeout=5)
            g.orbit_manual_sms_db.row_factory=sqlite3.Row
        return live(g.orbit_manual_sms_db)
    @app.teardown_appcontext
    def close_db(error):
        from flask import g
        db=g.pop('orbit_manual_sms_db',None)
        if db is not None:db.close()
    register(app,protect,lambda:route_runtime().service(),lambda phone:route_runtime().capabilities(phone))
    from flask import request
    def force_all():
        if not request.is_json or request.content_length is None or request.content_length > 4096:
            return {'error':'invalid_request'}, 422
        body=request.get_json(silent=True) or {}
        if body.get('confirmed') is not True or body.get('class_name') not in ('12F','12E'):
            return {'error':'confirmation_required'}, 422
        import uuid
        try: request_id=str(uuid.UUID(body.get('request_id','')))
        except (ValueError,TypeError,AttributeError): return {'error':'invalid_request_id'}, 422
        runtime=route_runtime(); artifact=runtime.artifact(body['class_name'])
        # Build a recipient preview from the canonical directory; do not dispatch here.
        directory=linked(); listing=directory.listing(); queued=[]
        for identity in listing.get('students',[]):
            phone=str(identity.get('phone','')).removeprefix('+')
            for sub in identity.get('subscriptions',[]):
                if sub.get('class_name')!=body['class_name'] or sub.get('channels',{}).get('selected')!='sms': continue
                if not sub.get('sms',{}).get('opted_in') or not sub.get('sms',{}).get('verified_at'): continue
                try:
                    cap=runtime.capabilities(phone); option=next((x for x in cap['classes'] if x['class_name']==body['class_name'] and x['can_send']),None)
                    if not option: continue
                    result=runtime.service().submit(phone, {'request_id':str(uuid.uuid4()),'class_name':body['class_name'],'kind':'report','text':'','expected_revision':option['revision'],'confirmed':True})
                    queued.append({'phone':phone,'request_id':result['request_id'],'status':result['status']})
                except Exception:
                    continue
        return {'version':1,'request_id':request_id,'class_name':body['class_name'],'report_date':artifact['report_date'],'queued':queued,'recipient_count':len(queued)},200
    app.add_url_rule('/api/classera/sms/force-all','classera_sms_force_all',protect(force_all),methods=['POST'])
