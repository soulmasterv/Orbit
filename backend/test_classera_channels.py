import sqlite3,tempfile,unittest,uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from contextlib import contextmanager,closing
from classera_channels import Channels,ChannelProblem,digest

PHONE='201000000001'
class DirectoryFixture:
    def __init__(self,path):self.path=path;self.revision='a'*64
    @contextmanager
    def connect(self):
        c=sqlite3.connect(self.path);c.row_factory=sqlite3.Row
        try:yield c
        finally:c.close()
    def record(self,c,phone):return {'phone':phone,'revision':self.revision,'signup_session':None,'subscriptions':[{'class_name':'12F'},{'class_name':'12E'}]}
    def listing(self):return {'classes':[{'id':'12F','class_name':'12F'},{'id':'12E','class_name':'12E'}],'students':[self.record(None,PHONE)]}
class SmsFixture:
    def __init__(self,root,directory):self.root=root;self.directory=directory
    def record(self,c,identity,details=False):
        result={'phone':identity['phone'],'name':'Fixture','identity_revision':identity['revision'],'activity_status':'allowed','subscriptions':[]}
        for row in identity['subscriptions']:
            pref=c.execute('SELECT opted_in,verified_at,evidence FROM preferences WHERE phone IN (?,?) AND class_id=?',(identity['phone'],'+'+identity['phone'],row['class_name'])).fetchone()
            sms={'opted_in':bool(pref[0]) if pref else False,'verified_at':pref[1] if pref else None,'evidence':pref[2] if pref else None}
            sms['revision']=digest(sms)
            result['subscriptions'].append({**row,'name':'Fixture','status':'active','can_opt_in':True,'sms':sms})
        if details:result.update(consent_history=[],delivery_history=[],events=[])
        return result
class ChannelTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.root=Path(self.temp.name)
        self.identity=DirectoryFixture(self.root/'canonical.sqlite');sqlite3.connect(self.identity.path).close()
        with closing(sqlite3.connect(self.root/'sms_state.db')) as c:
            c.executescript('CREATE TABLE preferences(phone TEXT,class_id TEXT,opted_in INTEGER,verified_at INTEGER,evidence TEXT,updated_at INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(phone,class_id)); CREATE TABLE consent_audit(id INTEGER PRIMARY KEY,phone TEXT,class_id TEXT,action TEXT,evidence TEXT,at INTEGER);');c.commit()
        self.service=Channels(SmsFixture(self.root,self.identity));self.service.migrate()
    def tearDown(self):self.temp.cleanup()
    def body(self,channel='sms',klass='12F'):
        student=self.service.detail(PHONE);sub=next(s for s in student['subscriptions'] if s['class_name']==klass)
        return {'request_id':str(uuid.uuid4()),'class_name':klass,'channel':channel,'expected_revision':sub['channels']['revision'],'expected_identity_revision':student['identity_revision'],'sms_confirmed':channel=='sms'}
    def test_default_whatsapp_no_automatic_sms_or_consent(self):
        value=self.service.listing();self.assertFalse(value['production_approved'])
        for sub in value['students'][0]['subscriptions']:
            self.assertEqual(sub['channels']['selected'],'whatsapp');self.assertFalse(sub['channels']['sms_enabled']);self.assertFalse(sub['sms']['opted_in'])
        with self.service.connect(True) as c:self.assertEqual(c.execute('SELECT count(*) FROM orbit_report_channels').fetchone()[0],0)
    def test_reviewed_sms_move_records_confirmation_and_changes_only_one_class(self):
        value=self.service.update(PHONE,self.body());f,e=value['subscriptions']
        self.assertEqual(f['channels']['selected'],'sms');self.assertFalse(f['channels']['whatsapp_enabled']);self.assertTrue(f['channels']['sms_enabled'])
        self.assertEqual(e['channels']['selected'],'whatsapp');self.assertTrue(f['sms']['opted_in']);self.assertTrue(f['sms']['verified_at'])
        self.assertEqual(f['channels']['sms_blocks'],['production_disabled'])
        with self.service.connect(True) as c:self.assertEqual(c.execute('SELECT count(*) FROM consent_audit').fetchone()[0],1)
    def test_both_is_rejected_and_off_is_separate_from_class_membership(self):
        with self.assertRaises(ChannelProblem):self.service.update(PHONE,self.body('both'))
        value=self.service.update(PHONE,self.body('none'));self.assertEqual(len(value['subscriptions']),2)
        self.assertFalse(value['subscriptions'][0]['channels']['whatsapp_enabled']);self.assertFalse(value['subscriptions'][0]['channels']['sms_enabled'])
    def test_stale_identity_or_preference_changes_nothing(self):
        body=self.body();self.identity.revision='b'*64
        with self.assertRaises(ChannelProblem):self.service.update(PHONE,body)
        body=self.body();self.service.update(PHONE,self.body('none'))
        with self.assertRaises(ChannelProblem):self.service.update(PHONE,body)
        self.assertEqual(self.service.detail(PHONE)['subscriptions'][0]['channels']['selected'],'none')
    def test_replay_is_durable_and_changed_replay_is_rejected(self):
        body=self.body();self.service.update(PHONE,body);other=Channels(self.service.sms)
        self.assertEqual(other.update(PHONE,body)['subscriptions'][0]['channels']['selected'],'sms')
        with self.assertRaises(ChannelProblem):other.update(PHONE,{**body,'channel':'none','sms_confirmed':False})
        with other.connect(True) as c:self.assertEqual(c.execute('SELECT count(*) FROM orbit_report_channel_operations').fetchone()[0],1)
    def test_failure_between_update_and_receipt_rolls_back_everything(self):
        with self.service.connect() as c:c.execute("CREATE TRIGGER fixture_failure BEFORE INSERT ON orbit_report_channel_operations BEGIN SELECT RAISE(ABORT,'fixture'); END")
        with self.assertRaises(sqlite3.IntegrityError):self.service.update(PHONE,self.body())
        self.assertEqual(self.service.detail(PHONE)['subscriptions'][0]['channels']['selected'],'whatsapp')
        with self.service.connect(True) as c:
            self.assertEqual(c.execute('SELECT count(*) FROM orbit_report_channels').fetchone()[0],0)
            self.assertEqual(c.execute('SELECT count(*) FROM orbit_report_channel_operations').fetchone()[0],0)
            self.assertEqual(c.execute('SELECT count(*) FROM preferences').fetchone()[0],0)
            self.assertEqual(c.execute('SELECT count(*) FROM consent_audit').fetchone()[0],0)
    def test_unknown_class_cannot_create_a_subscription(self):
        body=self.body();body['class_name']='12D'
        with self.assertRaises(ChannelProblem):self.service.update(PHONE,body)
        self.assertEqual(len(self.service.detail(PHONE)['subscriptions']),2)
    def claim(self,channel='whatsapp',**kwargs):
        return self.service.claim(PHONE,'12F','2026-12-01',channel,validate=lambda:True,previous_attempt=lambda:False,**kwargs)
    def test_reserved_report_cannot_cross_channels_after_switch(self):
        self.claim()
        with self.assertRaises(ChannelProblem):self.claim()
        self.service.production=lambda:True
        self.service.update(PHONE,self.body('sms'))
        with self.assertRaises(ChannelProblem) as caught:self.claim('sms')
        self.assertEqual(caught.exception.code,'already_reserved')
    def test_dispatch_requires_selection_and_all_original_safeguards(self):
        for validate,prior in [(False,False),(True,True),(None,False),(True,None)]:
            with self.assertRaises(ChannelProblem):self.service.claim(PHONE,'12F','2026-12-01','whatsapp',validate=lambda:validate,previous_attempt=lambda:prior)
        with self.assertRaises(ChannelProblem):self.claim('sms')
        with self.service.connect(True) as c:self.assertEqual(c.execute('SELECT count(*) FROM orbit_report_channel_claims').fetchone()[0],0)
    def test_sms_reservation_requires_preexisting_authorization_and_production(self):
        self.service.update(PHONE,self.body('sms'))
        with self.assertRaises(ChannelProblem):self.claim('sms')
        self.service.production=lambda:True
        with self.service.connect() as c:c.execute('DELETE FROM preferences')
        with self.assertRaises(ChannelProblem):self.claim('sms')
        self.service.update(PHONE,self.body('sms'))
        self.assertIsInstance(self.claim('sms'),str)
    def test_confirmed_force_scope_is_distinct_but_not_reusable(self):
        self.claim();operation=str(uuid.uuid4());self.claim(force_operation=operation)
        with self.assertRaises(ChannelProblem):self.claim(force_operation=operation)
        with self.assertRaises(ChannelProblem):self.claim(force_operation='unconfirmed')
    def test_concurrent_switches_have_one_winner_and_no_partial_state(self):
        bodies=[self.body('sms'),self.body('none')]
        def save(body):
            try:return self.service.update(PHONE,body)['subscriptions'][0]['channels']['selected']
            except ChannelProblem as e:return e.code
        with ThreadPoolExecutor(max_workers=2) as pool:results=list(pool.map(save,bodies))
        self.assertEqual(results.count('preference_changed'),1)
        with self.service.connect(True) as c:self.assertEqual(c.execute('SELECT count(*) FROM orbit_report_channel_operations').fetchone()[0],1)
    def test_concurrent_report_reservations_have_one_winner(self):
        def reserve(_):
            try:self.claim();return 'reserved'
            except ChannelProblem as e:return e.code
        with ThreadPoolExecutor(max_workers=2) as pool:results=list(pool.map(reserve,range(2)))
        self.assertCountEqual(results,['reserved','already_reserved'])
    def test_transport_connection_reservation_rolls_back_with_its_attempt(self):
        with self.service.connect() as c:
            c.execute('BEGIN IMMEDIATE')
            self.service.claim(PHONE,'12F','2026-12-01','whatsapp',validate=lambda:True,previous_attempt=lambda:False,connection=c)
            self.assertEqual(c.execute('SELECT count(*) FROM orbit_report_channel_claims').fetchone()[0],1)
            c.rollback()
        with self.service.connect(True) as c:self.assertEqual(c.execute('SELECT count(*) FROM orbit_report_channel_claims').fetchone()[0],0)
    def test_transport_connection_must_own_the_correct_database_transaction(self):
        with self.service.connect() as c:
            with self.assertRaises(ChannelProblem):self.service.claim(PHONE,'12F','2026-12-01','whatsapp',validate=lambda:True,previous_attempt=lambda:False,connection=c)
    def test_sms_confirmation_cannot_be_omitted_or_inferred_from_membership(self):
        for confirmed in [False,None,1,'yes']:
            with self.assertRaises(ChannelProblem):self.service.update(PHONE,{**self.body(),'sms_confirmed':confirmed})
        with self.service.connect(True) as c:
            self.assertEqual(c.execute('SELECT count(*) FROM preferences').fetchone()[0],0)
            self.assertEqual(c.execute('SELECT count(*) FROM consent_audit').fetchone()[0],0)
    def test_move_back_disables_sms_and_keeps_existing_verification(self):
        value=self.service.update(PHONE,self.body());verified=value['subscriptions'][0]['sms']['verified_at']
        changed=self.service.update(PHONE,self.body('whatsapp'))
        self.assertFalse(changed['subscriptions'][0]['sms']['opted_in'])
        self.assertEqual(changed['subscriptions'][0]['sms']['verified_at'],verified)
        with self.service.connect(True) as c:self.assertEqual(c.execute('SELECT count(*) FROM consent_audit').fetchone()[0],2)
