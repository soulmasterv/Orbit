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
        row = self.db.execute('SELECT * FROM orbit_report_channel_artifacts WHERE class_name=? AND report_date=? AND forced=0 ORDER BY created_at DESC LIMIT 1',
            (klass,self.clock().date().isoformat())).fetchone()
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
        from classera_channel_delivery import runtime
        from fallback_worker import preference
        if not runtime().eligible_sms(phone,artifact,self.cfg,self.allowed,self.exam_allowed,self.db,preference):
            raise ManualProblem('report_ineligible',409)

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
