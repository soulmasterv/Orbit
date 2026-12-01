import sqlite3
import tempfile
from pathlib import Path
import threading
import unittest
import phone_push_delivery as p


class Closing(sqlite3.Connection):
    def __exit__(self,*args):
        try:return super().__exit__(*args)
        finally:self.close()


class ReceiptTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.path=Path(self.temp.name)/'test.db'
        with self.connect() as c:p.init(c)
        self.calls=[];self.subscription={'endpoint':'https://example.invalid/test-subscription'}
    def tearDown(self):self.temp.cleanup()
    def connect(self):return sqlite3.connect(self.path,timeout=5,factory=Closing)
    def sender(self,subscription,payload):self.calls.append(payload);return 201,None
    def deliver(self,key='incident:error',now=100,sender=None):
        return p.deliver(self.connect,key,self.subscription,{'event_id':'synthetic'},sender or self.sender,now)
    def test_same_target_record_sent_once(self):
        self.assertEqual(self.deliver()[0],201);self.assertEqual(self.deliver(now=101)[0],208)
        self.assertEqual(len(self.calls),1)
    def test_recovery_is_distinct_from_error(self):
        self.deliver();self.deliver('incident:recovery');self.assertEqual(len(self.calls),2)
    def test_uncertain_timeout_not_replayed(self):
        self.deliver(sender=lambda *_:(0,'transport_error'))
        self.assertEqual(self.deliver(now=200),(0,'uncertain_delivery'));self.assertEqual(self.calls,[])
    def test_crash_after_claim_not_replayed(self):
        import hashlib
        target=hashlib.sha256(self.subscription['endpoint'].encode()).hexdigest()
        with self.connect() as c:c.execute("INSERT INTO phone_push_receipts VALUES (?,?,'sending',100,0)",('incident:error',target))
        self.assertEqual(self.deliver(now=101),(0,'in_progress'))
        self.assertEqual(self.deliver(now=221),(0,'uncertain_delivery'));self.assertEqual(self.calls,[])
    def test_explicit_http_failure_can_retry(self):
        self.assertEqual(self.deliver(sender=lambda *_:(503,'webpush_error'))[0],503)
        self.assertEqual(self.deliver(now=200)[0],201);self.assertEqual(len(self.calls),1)
    def test_accepted_receipt_survives_restart(self):
        self.deliver()
        with self.connect() as c:p.init(c)
        self.assertEqual(self.deliver(now=200)[0],208)
    def test_concurrent_delivery_claims_only_one_sender(self):
        start=threading.Event();finish=threading.Event();errors=[]
        def slow(*args):start.set();finish.wait(5);return self.sender(*args)
        def run():
            try:self.deliver(sender=slow)
            except Exception as e:errors.append(e)
        thread=threading.Thread(target=run);thread.start();self.assertTrue(start.wait(5))
        result=self.deliver(now=101);finish.set();thread.join(5)
        self.assertEqual(result,(0,'in_progress'));self.assertEqual(errors,[]);self.assertEqual(len(self.calls),1)
    def test_receipts_store_hash_only(self):
        self.deliver()
        with self.connect() as c:
            row=c.execute('SELECT target FROM phone_push_receipts').fetchone()
            self.assertEqual(len(row[0]),64);self.assertNotIn('https',row[0])


if __name__=='__main__':unittest.main()
