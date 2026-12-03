"""One report channel per canonical student/class. No transport calls.
SMS enrollment requires an explicit authenticated review, never mere membership.
"""
from contextlib import contextmanager,nullcontext
from pathlib import Path
import hashlib,hmac,json,re,sqlite3,time,uuid
from datetime import date

CHANNELS=('whatsapp','sms','none')
class ChannelProblem(Exception):
    def __init__(self,code,status=422):self.code,self.status=code,status
def digest(value):return hashlib.sha256(json.dumps(value,sort_keys=True,ensure_ascii=False,separators=(',',':')).encode()).hexdigest()

class Channels:
    def __init__(self,sms,production=lambda:False):
        self.sms=sms;self.directory=sms.directory;self.path=Path(sms.root)/'sms_state.db';self.production=production
    @contextmanager
    def connect(self,readonly=False):
        c=sqlite3.connect(self.path.resolve().as_uri()+('?mode=ro' if readonly else '?mode=rw'),uri=True,timeout=5)
        c.row_factory=sqlite3.Row
        try:
            yield c
            if not readonly:c.commit()
        except Exception:c.rollback();raise
        finally:c.close()
    def migrate(self):
        with self.connect() as c:
            c.executescript('''
            CREATE TABLE IF NOT EXISTS orbit_report_channels(
              phone TEXT NOT NULL,class_name TEXT NOT NULL,
              channel TEXT NOT NULL CHECK(channel IN ('whatsapp','sms','none')),
              revision INTEGER NOT NULL,updated_at INTEGER NOT NULL,
              PRIMARY KEY(phone,class_name));
            CREATE TABLE IF NOT EXISTS orbit_report_channel_operations(
              id TEXT PRIMARY KEY,phone TEXT NOT NULL,class_name TEXT NOT NULL,
              body_hash TEXT NOT NULL,channel TEXT NOT NULL,created_at INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS orbit_report_channel_claims(
              phone TEXT NOT NULL,class_name TEXT NOT NULL,report_date TEXT NOT NULL,
              scope TEXT NOT NULL,
              channel TEXT NOT NULL CHECK(channel IN ('whatsapp','sms')),
              id TEXT NOT NULL UNIQUE,status TEXT NOT NULL,created_at INTEGER NOT NULL,
              PRIMARY KEY(phone,class_name,report_date,scope));
            CREATE TABLE IF NOT EXISTS orbit_report_channel_artifacts(
              run_id TEXT PRIMARY KEY,report TEXT NOT NULL,class_name TEXT NOT NULL,
              report_date TEXT NOT NULL,summary TEXT NOT NULL,pdf_hash TEXT NOT NULL,
              filename TEXT NOT NULL,forced INTEGER NOT NULL,created_at INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS orbit_channel_policy(
              id INTEGER PRIMARY KEY CHECK(id=1),channel TEXT NOT NULL CHECK(channel IN ('whatsapp','sms')),revision INTEGER NOT NULL);
            INSERT OR IGNORE INTO orbit_channel_policy VALUES(1,'whatsapp',0);
            ''')
    @staticmethod
    def phone(value):
        if not isinstance(value,str) or not re.fullmatch('[1-9][0-9]{7,14}',value):raise ChannelProblem('invalid_phone')
        return value
    def selection(self,c,phone,klass):
        row=c.execute('SELECT channel,revision FROM orbit_report_channels WHERE phone=? AND class_name=?',(phone,klass)).fetchone()
        if row:return row['channel'],row['revision']
        policy=c.execute('SELECT channel FROM orbit_channel_policy WHERE id=1').fetchone()
        return (policy['channel'] if policy else 'whatsapp'),0
    def record(self,c,identity,details=False):
        result=self.sms.record(c,identity,details)
        production=bool(self.production());result['production_approved']=production
        for sub in result['subscriptions']:
            identity_sub=next((s for s in identity['subscriptions'] if s['class_name']==sub['class_name']),{})
            if 'ai_enabled' in identity_sub:sub['ai_enabled']=identity_sub['ai_enabled']
            mode,revision=self.selection(c,result['phone'],sub['class_name'])
            pref=sub['sms'];blocks=[]
            if not production:blocks.append('production_disabled')
            if not pref['opted_in']:blocks.append('sms_authorization_missing')
            if not pref['verified_at']:blocks.append('number_unverified')
            if not sub['can_opt_in']:blocks.append('subscription_ineligible')
            sub['channels']={'selected':mode,'revision':digest([result['phone'],sub['class_name'],mode,revision,pref]),
                             'whatsapp_enabled':mode=='whatsapp','sms_enabled':mode=='sms',
                             'sms_ready':not blocks,'sms_blocks':blocks}
        return result
    def detail(self,phone):
        phone=self.phone(phone)
        with self.directory.connect() as canonical:
            canonical.execute('BEGIN');identity=self.directory.record(canonical,phone)
            with self.connect(True) as c:return self.record(c,identity,True)
    def listing(self):
        canonical=self.directory.listing()
        with self.connect(True) as c:
            return {'version':1,'production_approved':bool(self.production()),'exclusive_channels':True,
                    'students':[self.record(c,identity) for identity in canonical['students']],
                    'classes':canonical['classes']}
    def update(self,phone,body):
        phone=self.phone(phone)
        keys={'request_id','class_name','channel','expected_revision','expected_identity_revision','sms_confirmed'}
        if not isinstance(body,dict) or set(body)!=keys:raise ChannelProblem('invalid_request')
        try:
            if str(uuid.UUID(body['request_id']))!=body['request_id']:raise ValueError()
        except (ValueError,TypeError,AttributeError):raise ChannelProblem('invalid_request')
        klass=body['class_name'];mode=body['channel']
        if klass not in ('12F','12E') or mode not in CHANNELS:raise ChannelProblem('invalid_channel')
        if type(body['sms_confirmed']) is not bool or body['sms_confirmed']!=(mode=='sms'):raise ChannelProblem('sms_review_required')
        if not all(isinstance(body[k],str) and re.fullmatch('[a-f0-9]{64}',body[k]) for k in ['expected_revision','expected_identity_revision']):raise ChannelProblem('invalid_revision')
        fingerprint=digest([phone,body])
        with self.directory.connect() as canonical:
            # Reserve the identity snapshot against concurrent membership edits,
            # including when the canonical database uses WAL journaling.
            canonical.execute('BEGIN IMMEDIATE');identity=self.directory.record(canonical,phone)
            with self.connect() as c:
                c.execute('BEGIN IMMEDIATE')
                prior=c.execute('SELECT body_hash FROM orbit_report_channel_operations WHERE id=?',(body['request_id'],)).fetchone()
                if prior:
                    if not hmac.compare_digest(prior['body_hash'],fingerprint):raise ChannelProblem('request_changed',409)
                    return self.record(c,identity,True)
                current=self.record(c,identity)
                if not hmac.compare_digest(current['identity_revision'],body['expected_identity_revision']):raise ChannelProblem('identity_changed',409)
                sub=next((s for s in current['subscriptions'] if s['class_name']==klass),None)
                if not sub:raise ChannelProblem('class_not_assigned',409)
                if not hmac.compare_digest(sub['channels']['revision'],body['expected_revision']):raise ChannelProblem('preference_changed',409)
                if identity.get('signup_session') is not None:raise ChannelProblem('signup_in_progress',409)
                if mode=='sms' and not sub['can_opt_in']:raise ChannelProblem('subscription_ineligible',409)
                now=int(time.time())
                # The native review explicitly attests recipient consent AND number
                # ownership. Membership alone never reaches this write. Preferences,
                # fresh evidence, verification and the channel receipt commit together.
                existing=c.execute('SELECT phone,opted_in,verified_at FROM preferences WHERE phone IN (?,?) AND class_id=?',(phone,'+'+phone,klass)).fetchall()
                if len(existing)>1:raise ChannelProblem('ambiguous_sms_preference',409)
                pref=existing[0] if existing else None
                key=pref['phone'] if pref else '+'+phone
                if mode=='sms' or (pref and pref['opted_in']):
                    evidence=('Orbit owner reviewed recipient SMS consent and number ownership; ' if mode=='sms' else 'Orbit owner moved report delivery away from SMS; ')+body['request_id']
                    verified=(pref['verified_at'] if pref and pref['verified_at'] else now) if mode=='sms' else pref['verified_at']
                    c.execute('''INSERT INTO preferences(phone,class_id,opted_in,verified_at,evidence,updated_at) VALUES(?,?,?,?,?,?)
                      ON CONFLICT(phone,class_id) DO UPDATE SET opted_in=excluded.opted_in,verified_at=excluded.verified_at,evidence=excluded.evidence,updated_at=excluded.updated_at''',(key,klass,mode=='sms',verified,evidence,now))
                    c.execute('INSERT INTO consent_audit(phone,class_id,action,evidence,at) VALUES(?,?,?,?,?)',(key,klass,'opt_in' if mode=='sms' else 'opt_out',evidence,now))
                    check=self.sms.record(c,identity)['subscriptions']
                    saved_pref=next(s['sms'] for s in check if s['class_name']==klass)
                    if saved_pref['opted_in']!=(mode=='sms') or (mode=='sms' and not saved_pref['verified_at']):raise ChannelProblem('sms_preference_contract_changed',409)
                c.execute('''INSERT INTO orbit_report_channels VALUES(?,?,?,1,?)
                  ON CONFLICT(phone,class_name) DO UPDATE SET channel=excluded.channel,
                  revision=orbit_report_channels.revision+1,updated_at=excluded.updated_at''',(phone,klass,mode,now))
                c.execute('INSERT INTO orbit_report_channel_operations VALUES(?,?,?,?,?,?)',(body['request_id'],phone,klass,fingerprint,mode,now))
                return self.record(c,identity,True)

    def claim(self,phone,klass,day,channel,*,validate,previous_attempt,force_operation=None,connection=None):
        """Reserve immediately before transport, inside its existing dispatch lock.

        The transport must supply its unchanged date/exam/consent checks and a
        read-only lookup of earlier attempts in BOTH transports. An uncertain
        reservation is never released for automatic retry. Force scope is only
        for a fresh server-validated, administrator-confirmed force operation;
        it is never accepted by the channel preference endpoint.
        """
        phone=self.phone(phone)
        if klass not in ('12F','12E') or channel not in ('whatsapp','sms'):raise ChannelProblem('invalid_channel')
        try:
            if date.fromisoformat(day).isoformat()!=day:raise ValueError()
        except (ValueError,TypeError):raise ChannelProblem('invalid_report_date')
        scope='scheduled'
        if force_operation is not None:
            try:
                if str(uuid.UUID(force_operation))!=force_operation:raise ValueError()
            except (ValueError,TypeError,AttributeError):raise ChannelProblem('invalid_force_operation')
            scope='force:'+force_operation
        if connection is not None:
            databases=connection.execute('PRAGMA database_list').fetchall()
            if not connection.in_transaction or not any(row[1]=='main' and Path(row[2]).resolve()==self.path.resolve() for row in databases):raise ChannelProblem('dispatch_transaction_missing',409)
        with self.directory.connect() as canonical:
            # SMS already owns its existing state transaction. Reuse that exact
            # connection so the claim and transport attempt commit/rollback together.
            # A read transaction avoids reversing the canonical->SMS lock order.
            canonical.execute('BEGIN IMMEDIATE' if connection is None else 'BEGIN');identity=self.directory.record(canonical,phone)
            with (self.connect() if connection is None else nullcontext(connection)) as c:
                if connection is None:c.execute('BEGIN IMMEDIATE')
                record=self.record(c,identity)
                sub=next((s for s in record['subscriptions'] if s['class_name']==klass),None)
                if not sub or sub['status']!='active' or record['activity_status']!='allowed' or identity.get('signup_session') is not None:
                    raise ChannelProblem('subscription_ineligible',409)
                if sub['channels']['selected']!=channel:raise ChannelProblem('channel_changed',409)
                if channel=='sms' and not sub['channels']['sms_ready']:raise ChannelProblem('sms_blocked',409)
                # Callbacks must return explicit booleans. Missing evidence fails closed.
                if validate() is not True:raise ChannelProblem('dispatch_validation_failed',409)
                if previous_attempt() is not False:raise ChannelProblem('previous_attempt',409)
                if c.execute('SELECT 1 FROM orbit_report_channel_claims WHERE phone=? AND class_name=? AND report_date=? AND scope=?',(phone,klass,day,scope)).fetchone():
                    raise ChannelProblem('already_reserved',409)
                identifier=str(uuid.uuid4())
                c.execute('INSERT INTO orbit_report_channel_claims VALUES(?,?,?,?,?,?,?,?)',(phone,klass,day,scope,channel,identifier,'reserved',int(time.time())))
                return identifier

def register(app,protect,linked,production):
    from flask import request
    from sms_directory import DirectoryProblem
    def service():return Channels(linked(),production)
    def handle(callback):
        # The installed owner wrapper serializes dictionaries and translates
        # DirectoryProblem itself; returning a Flask Response would double-encode.
        try:return callback()
        except ChannelProblem as e:raise DirectoryProblem(e.code,e.status) from None
    app.add_url_rule('/api/classera/sms/subscribers/channels','classera_channel_list',protect(lambda:handle(lambda:service().listing())),methods=['GET'])
    def student(phone):
        if request.method=='GET':return handle(lambda:service().detail(phone))
        if not request.is_json or request.content_length is None or request.content_length>4096:raise DirectoryProblem('invalid_request')
        return handle(lambda:service().update(phone,request.get_json(silent=True)))
    app.add_url_rule('/api/classera/sms/subscribers/<phone>/channels','classera_channel_student',protect(student),methods=['GET','POST'])
