from pathlib import Path
import sqlite3
import tempfile
import unittest
import uuid
import whatsapp_forwarding as f


class Closing(sqlite3.Connection):
    def __exit__(self,*args):
        try:return super().__exit__(*args)
        finally:self.close()


class ForwardTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.db=Path(self.temp.name)/'test.db';self.secret='a'*64
        with self.connect() as c:f.init(c)
        self.id=str(uuid.uuid4());self.item={'id':self.id,'sender':'Synthetic provider','body':'Synthetic message 123456','at':100}
        self.sent=[]
    def connect(self):return sqlite3.connect(self.db,factory=Closing)
    def tearDown(self):self.temp.cleanup()
    def accept(self,item=None,now=101):
        with self.connect() as c:return f.accept(c,[item or self.item],self.secret,now)
    def send(self,path,payload):self.sent.append((path,payload));return {'status':'accepted'}
    def process(self,now=102,sender=None):f.process(self.connect,self.secret,'01000000001',sender or self.send,now)
    def status(self):
        with self.connect() as c:return c.execute('SELECT status FROM orbit_whatsapp_forwards WHERE id=?',(self.id,)).fetchone()[0]
    def test_encrypt_at_rest_and_no_contents_in_results(self):
        self.accept()
        with self.connect() as c:
            payload=c.execute('SELECT payload FROM orbit_whatsapp_forwards').fetchone()[0]
            self.assertNotIn(b'Synthetic',payload);self.assertNotIn('body',f.results(c,102)[0])
    def test_fixed_recipient_and_original_text(self):
        self.accept();self.process()
        self.assertEqual(self.sent[0][0],'/forward-sms');self.assertEqual(self.sent[0][1]['expectedRecipient'],'201000000001')
        self.assertEqual(self.sent[0][1]['body'],self.item['body']);self.assertEqual(self.status(),'accepted')
    def test_dedup_same_id_and_no_replay(self):
        self.accept();self.accept();self.process();self.process(103)
        self.assertEqual(len(self.sent),1)
    def test_unknown_not_retried(self):
        self.accept();self.process(sender=lambda *_:None);self.process(200)
        self.assertEqual(self.status(),'unknown');self.assertEqual(self.sent,[])
    def test_explicit_gateway_unavailable_waits_and_retries(self):
        self.accept();self.process(sender=lambda *_:{'status':'unavailable'})
        self.process(103);self.assertEqual(self.sent,[]);self.process(118)
        self.assertEqual(self.status(),'accepted')
    def test_expired_queue_not_sent(self):
        self.accept();self.process(702);self.assertEqual(self.status(),'expired');self.assertEqual(self.sent,[])
    def test_stale_claim_unknown_after_restart(self):
        self.accept()
        with self.connect() as c:c.execute("UPDATE orbit_whatsapp_forwards SET status='sending',attempted=102")
        self.process(163);self.assertEqual(self.status(),'unknown');self.assertEqual(self.sent,[])
    def test_validation_rejects_oversize_without_truncation(self):
        item=dict(self.item,body='x'*6001)
        self.assertEqual(self.accept(item)[0]['status'],'invalid')
    def test_stale_message_rejected(self):
        self.assertEqual(self.accept(now=701)[0]['status'],'invalid')
    def test_terminal_body_erased(self):
        self.accept();self.process()
        with self.connect() as c:self.assertEqual(c.execute('SELECT payload FROM orbit_whatsapp_forwards').fetchone()[0],b'')
    def test_unrelated_setting_not_changed(self):
        with self.connect() as c:c.execute('CREATE TABLE settings(value TEXT)');c.execute("INSERT INTO settings VALUES ('sms-alerts')")
        self.accept();self.process()
        with self.connect() as c:self.assertEqual(c.execute('SELECT value FROM settings').fetchone()[0],'sms-alerts')
    def test_pause_cancels_pending_without_sending(self):
        self.accept()
        with self.connect() as c:f.accept(c,[],self.secret,102,False)
        self.process(103);self.assertEqual(self.status(),'cancelled');self.assertEqual(self.sent,[])


if __name__=='__main__':unittest.main()
