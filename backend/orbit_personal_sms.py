"""Authenticated owner-requested personal SMS over the existing phone transport.
No Classera identity, consent, preference or report reservation is modified.
"""
from datetime import datetime
from zoneinfo import ZoneInfo
from pathlib import Path
import hashlib,json,re,sqlite3,time,uuid


class SMSProblem(Exception):
    def __init__(self,code,status=422):self.code,self.status=code,status


def number(value):
    if not isinstance(value,str) or len(value)>100:raise SMSProblem('invalid_recipient')
    value=re.sub(r'[\s().-]','',value)
    if value.startswith('00'):value='+'+value[2:]
    if re.fullmatch(r'01[0125][0-9]{8}',value):value='+20'+value[1:]
    if not value.startswith('+') and re.fullmatch(r'[1-9][0-9]{7,14}',value):value='+'+value
    if not re.fullmatch(r'\+[1-9][0-9]{7,14}',value):raise SMSProblem('invalid_recipient')
    return value


def migrate(db):
    db.executescript('''CREATE TABLE IF NOT EXISTS orbit_personal_sms(
        id TEXT PRIMARY KEY,body_hash TEXT NOT NULL,phone TEXT NOT NULL,body TEXT NOT NULL,
        status TEXT NOT NULL,created_at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS orbit_personal_sms_attempts(
        id TEXT PRIMARY KEY,phone TEXT NOT NULL,scope TEXT NOT NULL,report_date TEXT NOT NULL,
        status TEXT NOT NULL,created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL,
        body TEXT,reason TEXT,encoding TEXT,segments INTEGER,test INTEGER DEFAULT 0);''')


class TransportDB:
    def __init__(self,db):self.db=db
    def execute(self,sql,args=()):
        sql=re.sub(r'\battempts\b','orbit_personal_sms_attempts',sql)
        sql=re.sub(r'\bclass_id\b','scope',sql)
        return self.db.execute(sql,args)
    def __getattr__(self,name):return getattr(self.db,name)


class PersonalSMS:
    def __init__(self,db,transport,production,max_segments=3,day=None):
        self.db,self.transport,self.production,self.max_segments=db,transport,production,max_segments
        self.day=day or (lambda:datetime.now(ZoneInfo('Africa/Cairo')).date().isoformat())
    def receipt(self,identifier):
        row=self.db.execute('SELECT id,phone,status,created_at,body FROM orbit_personal_sms WHERE id=?',(identifier,)).fetchone()
        if not row:raise SMSProblem('message_not_found',404)
        return dict(zip(['id','phone','status','created_at','text'],row))
    def listing(self):
        rows=self.db.execute('SELECT id,phone,status,created_at,body FROM orbit_personal_sms ORDER BY created_at DESC LIMIT 100').fetchall()
        return {'version':1,'production_enabled':bool(self.production()),'max_segments':self.max_segments,
                'messages':[dict(zip(['id','phone','status','created_at','text'],r)) for r in rows]}
    def submit(self,body):
        if not isinstance(body,dict) or set(body)!={'request_id','phone','text','confirmed'}:raise SMSProblem('invalid_request')
        try:
            identifier=str(uuid.UUID(body['request_id']))
            if identifier!=body['request_id']:raise ValueError()
        except (ValueError,TypeError,AttributeError):raise SMSProblem('invalid_request_id')
        phone=number(body['phone']);text=body['text']
        if (not isinstance(text,str) or not text.strip() or len(text)>1000 or body['confirmed'] is not True
            or any(ord(c)<32 and c not in '\n\r\t' or ord(c)==127 for c in text)):
            raise SMSProblem('invalid_message')
        text=text.strip()
        if self.transport.segments(text)[-1]>self.max_segments:raise SMSProblem('message_too_long')
        fingerprint=hashlib.sha256(json.dumps([phone,text],ensure_ascii=False).encode()).hexdigest()
        self.db.execute('BEGIN IMMEDIATE')
        try:
            existing=self.db.execute('SELECT body_hash FROM orbit_personal_sms WHERE id=?',(identifier,)).fetchone()
            if existing:
                if existing[0]!=fingerprint:raise SMSProblem('request_changed',409)
            else:
                if not self.production():raise SMSProblem('sms_disabled',503)
                if self.db.execute("SELECT count(*) FROM orbit_personal_sms WHERE status='queued'").fetchone()[0]>=100:
                    raise SMSProblem('queue_full',503)
                self.db.execute('INSERT INTO orbit_personal_sms VALUES(?,?,?,?,?,?)',
                    (identifier,fingerprint,phone,text,'queued',int(time.time())))
            self.db.commit();return self.receipt(identifier)
        except Exception:self.db.rollback();raise
    def run_one(self):
        self.db.execute('BEGIN IMMEDIATE')
        row=self.db.execute("SELECT id,phone,body FROM orbit_personal_sms WHERE status='queued' ORDER BY created_at LIMIT 1").fetchone()
        if not row:self.db.commit();return None
        identifier,phone,body=row
        if not self.production():
            self.db.execute("UPDATE orbit_personal_sms SET status='rejected' WHERE id=?",(identifier,));self.db.commit();return self.receipt(identifier)
        self.db.execute("UPDATE orbit_personal_sms SET status='unknown' WHERE id=?",(identifier,));self.db.commit()
        try:
            result=self.transport.dispatch(TransportDB(self.db),phone,'personal',self.day(),body,
                'owner_personal:'+identifier,validate=self.production)
            status=result.get('status','unknown')
            if status=='queued':status='accepted'
            if status not in ('accepted','sent','delivered','failed','unknown'):status='unknown'
        except Exception:self.db.rollback();status='unknown'
        self.db.execute('UPDATE orbit_personal_sms SET status=? WHERE id=?',(status,identifier));self.db.commit()
        return self.receipt(identifier)


def live(db):
    import sms_transport
    cfg=json.loads((sms_transport.ROOT/'config.json').read_text())
    return PersonalSMS(db,sms_transport,lambda:sms_transport.production_approved() and cfg.get('enabled') is True and cfg.get('dry_run') is False,cfg['max_segments'])


def run_pending(db):
    service=live(db);service.transport.reconcile(TransportDB(db))
    for row in db.execute("SELECT id FROM orbit_personal_sms WHERE status IN ('accepted','unknown')").fetchall():
        attempt=db.execute('SELECT status FROM orbit_personal_sms_attempts WHERE reason=? ORDER BY created_at DESC LIMIT 1',('owner_personal:'+row[0],)).fetchone()
        if attempt and attempt[0] in ('sent','delivered','failed'):
            db.execute('UPDATE orbit_personal_sms SET status=? WHERE id=?',(attempt[0],row[0]))
    db.commit();return service.run_one()


def register(app,protect,linked):
    from flask import g,request
    from sms_directory import DirectoryProblem
    root=Path(linked().root)
    db=sqlite3.connect(root/'sms_state.db')
    try:migrate(db)
    finally:db.close()
    def connection():
        if not hasattr(g,'orbit_personal_sms_db'):g.orbit_personal_sms_db=sqlite3.connect(root/'sms_state.db',timeout=5)
        return g.orbit_personal_sms_db
    @app.teardown_appcontext
    def close(error):
        db=g.pop('orbit_personal_sms_db',None)
        if db is not None:db.close()
    def route():
        try:
            if request.method=='GET':return live(connection()).listing()
            if not request.is_json or request.content_length is None or request.content_length>8192:raise SMSProblem('invalid_request')
            return live(connection()).submit(request.get_json(silent=True))
        except SMSProblem as error:raise DirectoryProblem(error.code,error.status) from None
    app.add_url_rule('/api/jarvis-phone/sms','orbit_personal_sms',protect(route),methods=['GET','POST'])
