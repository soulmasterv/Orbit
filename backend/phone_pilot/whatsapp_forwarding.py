"""Authenticated, encrypted SMS handoff to the owner's fixed WhatsApp recipient."""
import base64
import hashlib
import json
import uuid
from cryptography.fernet import Fernet


def cipher(secret):
    return Fernet(base64.urlsafe_b64encode(hashlib.sha256(b'orbit-forward-v1\0'+secret.encode()).digest()))


def init(c):
    c.execute('''CREATE TABLE IF NOT EXISTS orbit_whatsapp_forwards(
        id TEXT PRIMARY KEY,payload BLOB NOT NULL,created REAL NOT NULL,expires REAL NOT NULL,
        status TEXT NOT NULL,attempted REAL,next_attempt REAL NOT NULL DEFAULT 0)''')
    c.execute('CREATE TABLE IF NOT EXISTS orbit_whatsapp_settings(id INTEGER PRIMARY KEY,active INTEGER NOT NULL)')


def accept(c,uploads,secret,now,active=None):
    if not isinstance(uploads,list) or len(uploads)>1:raise ValueError('Invalid forwarding handoff')
    if active is not None:
        if type(active) is not bool:raise ValueError('Invalid forwarding state')
        c.execute('INSERT INTO orbit_whatsapp_settings VALUES (1,?) ON CONFLICT(id) DO UPDATE SET active=excluded.active',(int(active),))
        if not active:c.execute("UPDATE orbit_whatsapp_forwards SET status='cancelled',payload=X'' WHERE status='queued'")
    rejected=[]
    for item in uploads:
        ident=''
        try:
            if not isinstance(item,dict):raise ValueError()
            ident=str(uuid.UUID(item.get('id','')))
            if active is False:rejected.append({'id':ident,'status':'cancelled'});continue
            existing=c.execute('SELECT status FROM orbit_whatsapp_forwards WHERE id=?',(ident,)).fetchone()
            if existing:continue
            sender,body=item.get('sender'),item.get('body')
            if not isinstance(sender,str) or len(sender)>80 or any(ord(ch)<32 for ch in sender):raise ValueError()
            if not isinstance(body,str) or not body or len(body.encode())>6000:raise ValueError()
            at=item.get('at')
            if type(at) not in (int,float) or not now-600<=at<=now+300:raise ValueError()
            if c.execute("SELECT count(*) FROM orbit_whatsapp_forwards WHERE status IN ('queued','sending')").fetchone()[0]>=50:
                rejected.append({'id':ident,'status':'busy'});continue
            encrypted=cipher(secret).encrypt(json.dumps({'sender':sender,'body':body},ensure_ascii=False).encode())
            c.execute("INSERT INTO orbit_whatsapp_forwards VALUES (?,?,?,?,'queued',NULL,0)",(ident,encrypted,now,now+600))
        except (ValueError,TypeError,AttributeError):
            if ident:rejected.append({'id':ident,'status':'invalid'})
    return rejected


def results(c,now):
    c.execute("UPDATE orbit_whatsapp_forwards SET status='expired',payload=X'' WHERE expires<=? AND status='queued'",(now,))
    c.execute("UPDATE orbit_whatsapp_forwards SET status='unknown',payload=X'' WHERE status='sending' AND attempted<?",(now-60,))
    c.execute('DELETE FROM orbit_whatsapp_forwards WHERE created<?',(now-86400,))
    return [dict(id=row[0],status=row[1]) for row in c.execute('SELECT id,status FROM orbit_whatsapp_forwards ORDER BY created DESC,rowid DESC LIMIT 40')]


def process(connect,secret,recipient,send,now):
    # The adapter checks this against its fixed recipient before any socket send.
    expected='20'+recipient[1:] if recipient.startswith('0') else recipient.lstrip('+')
    with connect() as c:
        results(c,now)
        state=c.execute('SELECT active FROM orbit_whatsapp_settings WHERE id=1').fetchone()
        if state and not state[0]:return
        row=c.execute("SELECT id,payload FROM orbit_whatsapp_forwards WHERE status='queued' AND next_attempt<=? ORDER BY created LIMIT 1",(now,)).fetchone()
        if not row:return
        ident,payload=row[0],row[1]
        if not c.execute("UPDATE orbit_whatsapp_forwards SET status='sending',attempted=? WHERE id=? AND status='queued'",(now,ident)).rowcount:return
    try:
        message=json.loads(cipher(secret).decrypt(payload))
        result=send('/forward-sms',dict(message,id=ident,expectedRecipient=expected))
        status=result.get('status') if isinstance(result,dict) else 'unknown'
        if status=='unavailable':status='queued'
        elif status not in ('accepted','unknown'):status='failed'
    except Exception:status='unknown'
    with connect() as c:
        c.execute('UPDATE orbit_whatsapp_forwards SET status=?,payload=?,next_attempt=? WHERE id=?',
                  (status,payload if status=='queued' else b'',now+15,ident))
