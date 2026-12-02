import sqlite3
import unittest
import uuid
from classera_manual_sms import ManualSMS, ManualProblem, ManualTransportDB, migrate


class ManualSMSTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(':memory:'); migrate(self.db)
        self.enabled = True; self.allowed = True; self.calls = []
        self.service = ManualSMS(self.db,production=lambda:self.enabled,
            validate=lambda *args:self.allowed,
            prepare=lambda phone,p:(p['text'] or 'www.labbing.space/12F/2_12.pdf','2026-12-02'),
            dispatch=self.send)
        self.payload = dict(request_id=str(uuid.uuid4()),class_name='12F',kind='text',text='Hello',expected_revision='fixture',confirmed=True)
    def tearDown(self): self.db.close()
    def send(self,*args,**kwargs):
        self.calls.append(args)
        self.assertTrue(kwargs['validate']())
        return {'status':'queued'}
    def test_queue_does_not_send_and_replay_is_one_operation(self):
        self.service.submit('201000000001',self.payload)
        self.service.submit('201000000001',self.payload)
        self.assertEqual(self.calls,[])
        self.assertEqual(self.service.run_one()['status'],'accepted')
        self.assertIsNone(self.service.run_one()); self.assertEqual(len(self.calls),1)
    def test_conflicting_id_is_rejected(self):
        self.service.submit('201000000001',self.payload)
        with self.assertRaises(ManualProblem):
            self.service.submit('201000000001',{**self.payload,'text':'Changed'})
    def test_production_off_never_queues(self):
        self.enabled=False
        with self.assertRaises(ManualProblem): self.service.submit('201000000001',self.payload)
        self.assertIsNone(self.service.run_one()); self.assertEqual(self.calls,[])
    def test_dispatch_rechecks_suspension(self):
        self.service.submit('201000000001',self.payload); self.allowed=False
        self.assertEqual(self.service.run_one()['status'],'rejected'); self.assertEqual(self.calls,[])
    def test_uncertain_dispatch_is_never_repeated(self):
        self.service.submit('201000000001',self.payload)
        def uncertain(*args,**kwargs): self.calls.append(args); raise TimeoutError()
        self.service.dispatch=uncertain
        self.assertEqual(self.service.run_one()['status'],'unknown')
        self.assertIsNone(self.service.run_one()); self.assertEqual(len(self.calls),1)
    def test_report_payload_and_confirmation(self):
        with self.assertRaises(ManualProblem): self.service.submit('201000000001',{**self.payload,'confirmed':False})
        self.service.submit('201000000001',{**self.payload,'kind':'report','text':''})
        self.service.run_one(); self.assertEqual(self.calls[0][4],'www.labbing.space/12F/2_12.pdf')
    def test_manual_attempt_does_not_consume_scheduled_report_reservation(self):
        self.db.execute('CREATE TABLE attempts(id TEXT PRIMARY KEY,phone TEXT,class_id TEXT,report_date TEXT,UNIQUE(phone,class_id,report_date))')
        self.db.execute("INSERT INTO attempts VALUES('daily','201000000001','12F','2026-12-02')")
        ManualTransportDB(self.db).execute("INSERT INTO attempts(id,phone,class_id,report_date,status,created_at,updated_at) VALUES('manual','201000000001','12F','2026-12-02','unknown',1,1)")
        self.assertEqual(self.db.execute('SELECT count(*) FROM attempts').fetchone()[0],1)
        self.assertEqual(self.db.execute('SELECT count(*) FROM orbit_manual_sms_attempts').fetchone()[0],1)
