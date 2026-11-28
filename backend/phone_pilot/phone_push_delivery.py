"""Durable per-subscription receipts. Endpoints are hashed, never logged."""
import hashlib
import time


def init(c):
    c.execute('''CREATE TABLE IF NOT EXISTS phone_push_receipts(
        event_key TEXT NOT NULL, target TEXT NOT NULL, state TEXT NOT NULL,
        at REAL NOT NULL, code INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY(event_key,target))''')


def deliver(connect,event_key,subscription,payload,sender,now=None):
    now=time.time() if now is None else now
    endpoint=subscription.get('endpoint')
    if not isinstance(endpoint,str) or not endpoint:raise ValueError('Missing push endpoint')
    target=hashlib.sha256(endpoint.encode()).hexdigest()
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        receipt=c.execute('SELECT state,at FROM phone_push_receipts WHERE event_key=? AND target=?',(event_key,target)).fetchone()
        if receipt:
            state,at=receipt[0],receipt[1]
            if state=='accepted':return 208,'already_accepted'
            if state=='unknown':return 0,'uncertain_delivery'
            if state=='sending':
                if now-at<120:return 0,'in_progress'
                # A process may have died after the push service accepted it. Do not replay it.
                c.execute("UPDATE phone_push_receipts SET state='unknown' WHERE event_key=? AND target=?",(event_key,target))
                return 0,'uncertain_delivery'
        c.execute("INSERT INTO phone_push_receipts VALUES (?,?,'sending',?,0) ON CONFLICT(event_key,target) DO UPDATE SET state='sending',at=excluded.at",(event_key,target,now))
    try:
        status,diagnostic=sender(subscription,payload)
        code=int(status or 0)
    except Exception:
        code,diagnostic=0,'transport_error'
    state='accepted' if 200<=code<300 else 'unknown' if code==0 else 'failed'
    with connect() as c:
        c.execute('UPDATE phone_push_receipts SET state=?,code=?,at=? WHERE event_key=? AND target=?',(state,code,now,event_key,target))
        c.execute('DELETE FROM phone_push_receipts WHERE at<?',(now-7*86400,))
    return code,'uncertain_delivery' if state=='unknown' else diagnostic
