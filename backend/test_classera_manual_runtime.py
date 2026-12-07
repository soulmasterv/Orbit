import copy
from datetime import datetime
import sqlite3
from types import SimpleNamespace
import unittest
from classera_manual_runtime import Runtime
from classera_manual_sms import ManualProblem,migrate


class ManualRuntimeTests(unittest.TestCase):
    def setUp(self):
        self.db=sqlite3.connect(':memory:');self.db.row_factory=sqlite3.Row;migrate(self.db)
        self.db.execute('CREATE TABLE orbit_report_channel_artifacts(class_name,report_date,forced,created_at,pdf_hash,filename)')
        self.record={'identity_revision':'revision','activity_status':'allowed','signup_session':None,'subscriptions':[
            {'class_name':'12F','status':'active','channels':{'selected':'sms'},'sms':{'opted_in':True,'verified_at':123},'ai_enabled':0}]}
        channels=SimpleNamespace(detail=lambda phone:copy.deepcopy(self.record),production=lambda:True)
        self.runtime=Runtime(channels,self.db,SimpleNamespace(segments=lambda body:('GSM',len(body),1)),
            allowed=lambda phone:True,exam_allowed=lambda *args:True,
            cfg={'enabled':True,'dry_run':False,'max_segments':3},clock=lambda:datetime(2026,12,2))
    def tearDown(self):self.db.close()
    def test_production_requires_all_three_gates(self):
        self.assertTrue(self.runtime.production())
        self.runtime.cfg['dry_run']=True;self.assertFalse(self.runtime.production())
        self.runtime.cfg['dry_run']=False;self.runtime.cfg['enabled']=False;self.assertFalse(self.runtime.production())
    def test_suspension_or_exam_pause_blocks_saved_request(self):
        revision,allowed,_=self.runtime.state('201000000001','12F');self.assertTrue(allowed)
        self.runtime.exam_allowed=lambda *args:False
        self.assertFalse(self.runtime.validate('201000000001','12F',revision))
        self.runtime.exam_allowed=lambda *args:True;self.record['activity_status']='suspended'
        self.assertFalse(self.runtime.validate('201000000001','12F',revision))
    def test_report_change_invalidates_queued_revision(self):
        revision,_,_=self.runtime.state('201000000001','12F')
        self.db.execute("INSERT INTO orbit_report_channel_artifacts VALUES('12F','2026-12-02',0,123,'changed','2_12.pdf')")
        self.assertFalse(self.runtime.validate('201000000001','12F',revision))
    def test_artifact_selects_newest_non_forced_report_even_when_not_from_today(self):
        self.db.execute("INSERT INTO orbit_report_channel_artifacts VALUES('12F','2026-11-30',0,100,'older','30_11_26.pdf')")
        self.db.execute("INSERT INTO orbit_report_channel_artifacts VALUES('12F','2026-12-01',0,200,'newest','1_12_26.pdf')")
        self.db.execute("INSERT INTO orbit_report_channel_artifacts VALUES('12F','2026-12-02',1,300,'forced','2_12_26.pdf')")
        self.assertEqual(self.runtime.artifact('12F')['pdf_hash'],'newest')

    def test_missing_consent_and_wrong_channel_fail_closed(self):
        self.record['subscriptions'][0]['sms']['opted_in']=False
        self.assertFalse(self.runtime.state('201000000001','12F')[1])
        self.record['subscriptions'][0]['sms']['opted_in']=True
        self.record['subscriptions'][0]['channels']['selected']='whatsapp'
        self.assertFalse(self.runtime.state('201000000001','12F')[1])
    def test_plain_text_uses_today_and_no_report_or_provider_call(self):
        body,day=self.runtime.prepare('201000000001',{'kind':'text','text':' Hello ','class_name':'12F'})
        self.assertEqual((body,day),('Hello','2026-12-02'))
    def test_both_classes_report_messages_use_the_confirmed_scheme_free_link(self):
        checks=[]
        self.runtime.check_report=lambda phone,artifact:checks.append(artifact['class_name'])
        for klass in ['12F','12E']:
            self.record['subscriptions'][0]['class_name']=klass
            self.runtime.artifact=lambda selected:{'class_name':selected,'report_date':'2026-12-02','filename':'2_12.pdf','summary':'Fixture'}
            body,day=self.runtime.prepare('201000000001',{'kind':'report','text':'','class_name':klass})
            self.assertTrue(any('www.labbing.space/'+klass+'/'+name in body
                                for name in ['2_12.pdf','2026-12-02.pdf']))
            self.assertNotIn('https://',body);self.assertNotIn('http://',body)
        self.assertEqual(checks,['12F','12E'])
