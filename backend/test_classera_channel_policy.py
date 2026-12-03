import sqlite3,tempfile,unittest,uuid
from pathlib import Path
from contextlib import closing
from classera_channels import Channels,ChannelProblem
from classera_channel_policy import ChannelPolicy
from test_classera_channels import DirectoryFixture,SmsFixture,PHONE


class ChannelPolicyTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.root=Path(self.temp.name)
        self.directory=DirectoryFixture(self.root/'canonical.db')
        with closing(sqlite3.connect(self.directory.path)) as c:
            c.execute('CREATE TABLE subscribers(phone,class_name)')
            c.executemany('INSERT INTO subscribers VALUES(?,?)',[(PHONE,'12F'),(PHONE,'12E')])
            c.commit()
        with closing(sqlite3.connect(self.root/'sms_state.db')) as c:
            c.executescript('CREATE TABLE preferences(phone TEXT,class_id TEXT,opted_in INTEGER,verified_at INTEGER,evidence TEXT,updated_at INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(phone,class_id));CREATE TABLE consent_audit(id INTEGER PRIMARY KEY,phone TEXT,class_id TEXT,action TEXT,evidence TEXT,at INTEGER);')
        self.channels=Channels(SmsFixture(self.root,self.directory));self.channels.migrate()
        self.policy=ChannelPolicy(self.channels);self.policy.migrate()
    def tearDown(self):self.temp.cleanup()
    def move_sms(self):
        value=self.channels.detail(PHONE);sub=value['subscriptions'][0]
        self.channels.update(PHONE,{'request_id':str(uuid.uuid4()),'class_name':'12F','channel':'sms','expected_revision':sub['channels']['revision'],'expected_identity_revision':value['identity_revision'],'sms_confirmed':True})
    def test_new_default_preserves_existing_choices_without_enrollment(self):
        old=self.policy.settings()
        self.policy.set_default({'channel':'sms','expected_revision':old['revision']})
        with self.channels.connect(True) as c:
            self.assertEqual(self.channels.selection(c,PHONE,'12F')[0],'whatsapp')
            self.assertEqual(self.channels.selection(c,'201000000002','12F')[0],'sms')
            self.assertEqual(c.execute('SELECT count(*) FROM preferences').fetchone()[0],0)
    def test_stale_default_and_invalid_channels_rejected(self):
        for body in [{'channel':'both','expected_revision':self.policy.settings()['revision']},{'channel':'sms','expected_revision':'stale'}]:
            with self.assertRaises(ChannelProblem):self.policy.set_default(body)
    def test_bulk_sms_never_infers_consent(self):
        value=self.policy.preview({'request_id':str(uuid.uuid4()),'channel':'sms'})
        self.assertEqual(value['eligible'],2)
        with self.assertRaises(ChannelProblem):self.policy.apply(value['id'])
        with self.channels.connect(True) as c:
            self.assertEqual(c.execute('SELECT count(*) FROM preferences').fetchone()[0],0)
            self.assertEqual(c.execute('SELECT count(*) FROM consent_audit').fetchone()[0],0)
        self.policy.apply(value['id'],consent_reviewed=True)
        with self.channels.connect(True) as c:
            self.assertEqual(c.execute('SELECT count(*) FROM consent_audit').fetchone()[0],2)
    def test_bulk_whatsapp_is_previewed_and_replay_does_not_repeat(self):
        self.move_sms();identifier=str(uuid.uuid4())
        preview=self.policy.preview({'request_id':identifier,'channel':'whatsapp'})
        self.assertEqual(preview['eligible'],1)
        self.assertEqual(self.channels.detail(PHONE)['subscriptions'][0]['channels']['selected'],'sms')
        result=self.policy.apply(identifier);self.assertEqual(result['changed'],1)
        self.assertEqual(self.policy.apply(identifier),result)
        self.assertEqual(self.channels.detail(PHONE)['subscriptions'][0]['channels']['selected'],'whatsapp')
    def test_changed_child_revision_is_reported_partial(self):
        self.move_sms();preview=self.policy.preview({'request_id':str(uuid.uuid4()),'channel':'whatsapp'})
        self.directory.revision='b'*64
        result=self.policy.apply(preview['id']);self.assertEqual(result['state'],'partial');self.assertEqual(result['failed'],1)
    def test_interrupted_apply_requires_status_review_without_retry(self):
        preview=self.policy.preview({'request_id':str(uuid.uuid4()),'channel':'whatsapp'})
        with self.channels.connect() as c:c.execute("UPDATE orbit_channel_bulk SET state='applying' WHERE id=?",(preview['id'],))
        with self.assertRaises(ChannelProblem):self.policy.apply(preview['id'])
        self.assertEqual(self.policy.operation(preview['id'])['state'],'applying')
    def test_preview_id_conflict_rejected(self):
        identifier=str(uuid.uuid4());self.policy.preview({'request_id':identifier,'channel':'whatsapp'})
        with self.assertRaises(ChannelProblem):self.policy.preview({'request_id':identifier,'channel':'sms'})
