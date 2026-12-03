from contextlib import contextmanager,nullcontext
from contextvars import ContextVar
from datetime import datetime
from pathlib import Path
from types import SimpleNamespace
import math,sqlite3,unittest,uuid
import test_classera_channels as fixtures
PHONE=fixtures.PHONE
from classera_channel_delivery import Runtime,CAIRO,public_link,sms_body,run_sms

class DeliveryTests(unittest.TestCase):
    body=fixtures.ChannelTests.body
    tearDown=fixtures.ChannelTests.tearDown
    def setUp(self):
        fixtures.ChannelTests.setUp(self);self.now=datetime(2026,12,1,15,0,tzinfo=CAIRO)
        self.shared=self.root/'classera/shared';self.shared.mkdir(parents=True)
        self.pdf=self.shared.parent/'classera-1/downloads/12F 1_12_26.pdf';self.pdf.parent.mkdir(parents=True);self.pdf.write_bytes(b'%PDF-fixture-only')
        self.monitor_path=self.root/'monitor.db';self.run=str(uuid.uuid4())
        with self.monitor_db() as c:
            c.executescript('CREATE TABLE orbit_report_runs(id TEXT,report TEXT,class_id TEXT,report_date TEXT,created_at INTEGER,expected_known INTEGER); CREATE TABLE orbit_report_targets(report TEXT,class_id TEXT,report_date TEXT,phone TEXT); CREATE TABLE orbit_delivery_attempts(phone TEXT,class_id TEXT,report_date TEXT);')
            c.execute('INSERT INTO orbit_report_runs VALUES(?,?,?,?,?,?)',(self.run,'12F 1_12_26','12F','2026-12-01',int(self.now.timestamp()),1))
            c.execute('INSERT INTO orbit_report_targets VALUES(?,?,?,?)',('12F 1_12_26','12F','2026-12-01',PHONE))
        context=ContextVar('fixture-report');context.set(self.run)
        self.monitor=SimpleNamespace(_CONTEXT=context,Store=lambda:SimpleNamespace(connect=lambda readonly=False:self.monitor_db()),klass=lambda value,report:value)
        self.runtime=Runtime(self.service,self.monitor,self.shared,clock=lambda:self.now)
        with self.service.connect() as c:
            c.executescript('CREATE TABLE attempts(id TEXT,phone TEXT,class_id TEXT,report_date TEXT,status TEXT,test INTEGER); CREATE TABLE dry_runs(id TEXT PRIMARY KEY,created_at INTEGER,report_date TEXT,class_id TEXT,recipient_hash TEXT,decision TEXT,encoding TEXT,segments INTEGER);')
        self.cfg={'enabled':True,'dry_run':False,'max_segments':3,'cutoff':'22:00'}
        self.worker={'segments':lambda text:('GSM',max(1,math.ceil(len(text)/160))),'preference':lambda db,phone,klass:True}
        self.calls=[]
    @contextmanager
    def monitor_db(self):
        c=sqlite3.connect(self.monitor_path);c.row_factory=sqlite3.Row
        try:
            yield c;c.commit()
        finally:c.close()
    def select_sms(self,production=True):
        with self.service.connect() as c:c.execute('INSERT INTO preferences(phone,class_id,opted_in,verified_at,evidence) VALUES(?,?,?,?,?)',(PHONE,'12F',1,123,'Existing explicit permission'))
        self.service.production=lambda:production
        self.service.update(PHONE,self.body('sms'))
    def publish(self):self.runtime.publish('Existing generated summary.',self.pdf)
    def run_worker(self,**kwargs):
        def dispatch(db,phone,klass,day,body,reason,validate):
            db.execute('BEGIN IMMEDIATE')
            if not validate():db.rollback();return {'status':'blocked'}
            db.execute('INSERT INTO attempts VALUES(?,?,?,?,?,0)',(str(uuid.uuid4()),phone,klass,day,'submitted'));db.commit()
            self.calls.append((phone,body,reason));return {'status':'submitted'}
        with self.service.connect() as db:
            return run_sms(self.worker,db,self.cfg,dispatch=dispatch,reconcile=lambda db:None,
                can_reply=kwargs.get('can_reply',lambda phone:True),scheduled_allowed=kwargs.get('scheduled_allowed',lambda klass,report:True),
                delivery_lock=lambda klass:nullcontext(),service=self.runtime)
    def test_sms_selected_works_without_any_whatsapp_attempt_and_only_once(self):
        self.publish();self.select_sms();self.run_worker();self.run_worker()
        self.assertEqual(len(self.calls),1);self.assertEqual(self.calls[0][2],'selected_sms')
        self.assertIn('www.labbing.space/12F/1_12_26.pdf',self.calls[0][1]);self.assertNotIn('http',self.calls[0][1])
    def test_whatsapp_selected_never_uses_sms_fallback(self):
        self.publish();self.run_worker();self.assertEqual(self.calls,[])
        self.assertTrue(self.runtime.whatsapp_allowed(PHONE));self.assertFalse(self.runtime.whatsapp_allowed(PHONE))
    def test_sms_selection_suppresses_whatsapp_even_while_production_is_off(self):
        self.publish();self.select_sms(False)
        self.assertFalse(self.runtime.whatsapp_allowed(PHONE));self.run_worker();self.assertEqual(self.calls,[])
        with self.service.connect(True) as c:self.assertEqual(c.execute('SELECT count(*) FROM dry_runs').fetchone()[0],1)
    def test_exam_restrictions_activity_restrictions_and_cutoff_are_preserved(self):
        self.publish();self.select_sms()
        self.run_worker(can_reply=lambda phone:False);self.run_worker(scheduled_allowed=lambda klass,report:False)
        self.now=self.now.replace(hour=23);self.run_worker();self.assertEqual(self.calls,[])
    def test_changed_report_file_cannot_be_sent(self):
        self.publish();self.select_sms();self.pdf.write_bytes(b'%PDF-changed');self.run_worker();self.assertEqual(self.calls,[])
    def test_prior_whatsapp_or_unknown_sms_blocks_cross_channel_delivery(self):
        self.publish();self.select_sms()
        with self.monitor_db() as c:c.execute('INSERT INTO orbit_delivery_attempts VALUES(?,?,?)',(PHONE,'12F','2026-12-01'))
        self.run_worker();self.assertEqual(self.calls,[])
        with self.monitor_db() as c:c.execute('DELETE FROM orbit_delivery_attempts')
        with self.service.connect() as c:c.execute('INSERT INTO attempts VALUES(?,?,?,?,?,?)',('unknown','+'+PHONE,'12F','2026-12-01','unknown',0))
        self.run_worker();self.assertEqual(self.calls,[])
    def test_production_off_dry_runs_are_deduplicated_and_never_reserve_dispatch(self):
        self.publish();self.select_sms(False);self.run_worker();self.run_worker()
        with self.service.connect(True) as c:
            self.assertEqual(c.execute('SELECT count(*) FROM dry_runs').fetchone()[0],1)
            self.assertEqual(c.execute('SELECT count(*) FROM orbit_report_channel_claims').fetchone()[0],0)
        self.assertEqual(self.calls,[])
    def test_manual_force_keeps_whatsapp_scope_and_does_not_enable_sms(self):
        with self.monitor_db() as c:c.execute('UPDATE orbit_report_runs SET expected_known=0')
        self.publish();self.assertEqual(self.runtime.candidates(),[])
        self.assertTrue(self.runtime.whatsapp_allowed(PHONE));self.assertFalse(self.runtime.whatsapp_allowed(PHONE))
    def test_no_ai_preference_does_not_receive_ai_summary(self):
        artifact={'class_name':'12F','report_date':'2026-12-01','filename':self.pdf.name,'summary':'AI detail'}
        body=sms_body(artifact,False,3,self.worker['segments']);self.assertNotIn('AI detail',body)
        self.assertNotIn('AI detail',sms_body(artifact,True,3,self.worker['segments']))
    def test_report_link_date_mismatch_and_path_escape_are_rejected(self):
        self.assertEqual(public_link('12F','2026-12-01','12F 1_12.pdf'),'www.labbing.space/12F/1_12.pdf')
        with self.assertRaises(ValueError):public_link('12F','2026-12-02',self.pdf.name)
        with self.assertRaises(ValueError):public_link('12F','2026-12-01','../1_12_26.pdf')
        with self.assertRaises(RuntimeError):self.runtime.publish('summary',self.root/'unknown.pdf')
    def test_opening_records_and_saving_channel_do_not_publish_or_dispatch(self):
        self.service.listing();self.service.detail(PHONE);self.service.update(PHONE,self.body('sms'))
        with self.service.connect(True) as c:
            self.assertEqual(c.execute('SELECT count(*) FROM orbit_report_channel_artifacts').fetchone()[0],0)
            self.assertEqual(c.execute('SELECT count(*) FROM orbit_report_channel_claims').fetchone()[0],0)
        self.assertEqual(self.calls,[])
