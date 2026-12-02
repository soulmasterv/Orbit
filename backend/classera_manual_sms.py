"""Durable owner-confirmed manual SMS queue. No provider calls on reads/saves.

Integration supplies canonical identity/report validation and the existing locked
transport. Manual attempts have their own table, so they cannot consume a daily
report's UNIQUE(phone,class_id,report_date) reservation.
"""
import hashlib
import json
import re
import time
import uuid


class ManualProblem(Exception):
    def __init__(self, code, status=422):
        self.code, self.status = code, status


def migrate(db):
    db.execute('''CREATE TABLE IF NOT EXISTS orbit_manual_sms(
        request_id TEXT PRIMARY KEY, payload_hash TEXT NOT NULL,
        phone TEXT NOT NULL, class_name TEXT NOT NULL, kind TEXT NOT NULL,
        body TEXT NOT NULL, report_date TEXT NOT NULL, revision TEXT NOT NULL,
        state TEXT NOT NULL, result TEXT, created_at INTEGER NOT NULL)''')
    db.execute('''CREATE TABLE IF NOT EXISTS orbit_manual_sms_attempts(
        id TEXT PRIMARY KEY,phone TEXT NOT NULL,class_id TEXT NOT NULL,
        report_date TEXT NOT NULL,status TEXT NOT NULL,created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,body TEXT,reason TEXT,encoding TEXT,
        segments INTEGER,test INTEGER DEFAULT 0)''')
    db.commit()


class ManualTransportDB:
    """Route only attempt SQL; locks, events, configuration and guards are unchanged."""
    def __init__(self, db): self.db = db
    def execute(self, sql, parameters=()):
        return self.db.execute(re.sub(r'\battempts\b', 'orbit_manual_sms_attempts', sql), parameters)
    def __getattr__(self, name): return getattr(self.db, name)


class ManualSMS:
    def __init__(self, db, *, production, validate, prepare, dispatch, clock=time.time):
        self.db, self.production = db, production
        self.validate, self.prepare, self.dispatch, self.clock = validate, prepare, dispatch, clock

    def submit(self, phone, payload):
        keys = {'request_id', 'class_name', 'kind', 'text', 'expected_revision', 'confirmed'}
        if not isinstance(payload, dict) or set(payload) != keys:
            raise ManualProblem('invalid_request')
        try: identifier = str(uuid.UUID(payload['request_id']))
        except (ValueError, TypeError, AttributeError): raise ManualProblem('invalid_request_id')
        if identifier != payload['request_id'] or not re.fullmatch(r'[1-9][0-9]{7,14}', phone):
            raise ManualProblem('invalid_recipient')
        if payload['confirmed'] is not True or payload['class_name'] not in ('12F', '12E') or payload['kind'] not in ('text', 'report'):
            raise ManualProblem('confirmation_required')
        if not isinstance(payload['text'], str) or len(payload['text']) > 1000:
            raise ManualProblem('invalid_text')
        if payload['kind'] == 'text' and not payload['text'].strip(): raise ManualProblem('empty_text')
        if payload['kind'] == 'report' and payload['text']: raise ManualProblem('unexpected_text')
        digest = hashlib.sha256(json.dumps([phone, payload], sort_keys=True).encode()).hexdigest()
        self.db.execute('BEGIN IMMEDIATE')
        try:
            row = self.db.execute('SELECT payload_hash,state,result FROM orbit_manual_sms WHERE request_id=?', (identifier,)).fetchone()
            if row:
                if row[0] != digest: raise ManualProblem('request_id_conflict', 409)
                result = {'request_id': identifier, 'status': row[1]}
            else:
                if not self.production(): raise ManualProblem('sms_production_disabled', 503)
                if not self.validate(phone, payload['class_name'], payload['expected_revision']):
                    raise ManualProblem('recipient_changed_or_ineligible', 409)
                body, day = self.prepare(phone, payload)
                self.db.execute('INSERT INTO orbit_manual_sms VALUES(?,?,?,?,?,?,?,?,?,?,?)',
                    (identifier,digest,phone,payload['class_name'],payload['kind'],body,day,payload['expected_revision'],'queued',None,int(self.clock())))
                result = {'request_id': identifier, 'status': 'queued'}
            self.db.commit()
            return result
        except Exception:
            self.db.rollback(); raise

    def run_one(self):
        self.db.execute('BEGIN IMMEDIATE')
        row = self.db.execute("SELECT request_id,phone,class_name,body,report_date,revision,kind FROM orbit_manual_sms WHERE state='queued' ORDER BY created_at LIMIT 1").fetchone()
        if not row: self.db.commit(); return None
        identifier,phone,klass,body,day,revision,kind = row
        if not self.production() or not self.validate(phone,klass,revision):
            self.db.execute("UPDATE orbit_manual_sms SET state='rejected' WHERE request_id=?", (identifier,)); self.db.commit()
            return {'request_id':identifier,'status':'rejected'}
        # Commit before dispatch. A crash or ambiguous outcome remains unknown;
        # the worker never picks this operation again.
        self.db.execute("UPDATE orbit_manual_sms SET state='unknown' WHERE request_id=?", (identifier,)); self.db.commit()
        try:
            result = self.dispatch(ManualTransportDB(self.db), '+'+phone, klass, day, body,
                'owner_manual:'+identifier, validate=lambda:self.production() and self.validate(phone,klass,revision), manual_kind=kind)
            status = result.get('status', 'unknown')
            if status == 'queued': status = 'accepted'
            if status not in ('accepted','sent','delivered','failed','unknown'): status = 'unknown'
        except Exception:
            self.db.rollback(); status = 'unknown'
        self.db.execute('UPDATE orbit_manual_sms SET state=?,result=? WHERE request_id=?', (status,json.dumps({'status':status}),identifier)); self.db.commit()
        return {'request_id':identifier,'status':status}


def register(app, protect, factory, capabilities):
    """Reuse the installed bearer/cross-site wrapper; never accept a file path."""
    from flask import request
    from sms_directory import DirectoryProblem

    def route(phone):
        try:
            if request.method == 'GET':
                if not re.fullmatch(r'[1-9][0-9]{7,14}', phone):
                    raise ManualProblem('invalid_recipient')
                return capabilities(phone)
            if not request.is_json or request.content_length is None or request.content_length > 8192:
                raise ManualProblem('invalid_request')
            return factory().submit(phone, request.get_json(silent=True))
        except ManualProblem as error:
            raise DirectoryProblem(error.code, error.status) from None

    app.add_url_rule('/api/classera/sms/subscribers/<phone>/manual',
        'classera_manual_sms', protect(route), methods=['GET','POST'])
