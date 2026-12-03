import sqlite3,unittest,uuid
from types import SimpleNamespace
from orbit_personal_sms import PersonalSMS,SMSProblem,migrate,number


class PersonalSMSTests(unittest.TestCase):
    def setUp(self):
        self.db=sqlite3.connect(':memory:');migrate(self.db);self.enabled=True;self.calls=[]
        self.transport=SimpleNamespace(segments=lambda text:('GSM',len(text),1),dispatch=self.send)
        self.service=PersonalSMS(self.db,self.transport,lambda:self.enabled,day=lambda:'2026-12-03')
        self.body={'request_id':str(uuid.uuid4()),'phone':'010 0000 0001','text':'Fixture message','confirmed':True}
    def tearDown(self):self.db.close()
    def send(self,*args,**kwargs):
        self.assertTrue(kwargs['validate']());self.calls.append(args);return {'status':'queued'}
    def test_numbers_accept_egyptian_and_international_formatting(self):
        self.assertEqual(number('010 0000 0001'),'+201000000001')
        self.assertEqual(number('00 44 7700 900123'),'+447700900123')
        for value in ['abc','../private','+0','01000000001;command']:
            with self.assertRaises(SMSProblem):number(value)
    def test_submission_and_history_do_not_dispatch(self):
        result=self.service.submit(self.body);self.assertEqual(result['status'],'queued')
        self.assertEqual(self.service.listing()['messages'][0]['phone'],'+201000000001')
        self.assertEqual(self.service.listing()['messages'][0]['text'],'Fixture message')
        self.assertEqual(self.calls,[])
    def test_control_characters_are_rejected_without_queuing(self):
        for text in ['Hello\x00world','Hello\x1bworld','Hello\x7fworld']:
            with self.assertRaises(SMSProblem):self.service.submit({**self.body,'text':text})
        self.assertEqual(self.service.listing()['messages'],[])
    def test_same_request_is_durable_and_never_queues_twice(self):
        self.service.submit(self.body);self.service.submit(self.body)
        self.assertEqual(self.service.run_one()['status'],'accepted')
        self.assertIsNone(self.service.run_one());self.assertEqual(len(self.calls),1)
        self.assertEqual(self.service.submit(self.body)['status'],'accepted')
    def test_changed_request_id_payload_rejected(self):
        self.service.submit(self.body)
        with self.assertRaises(SMSProblem):self.service.submit({**self.body,'text':'Changed'})
    def test_production_and_confirmation_required(self):
        with self.assertRaises(SMSProblem):self.service.submit({**self.body,'confirmed':False})
        self.enabled=False
        with self.assertRaises(SMSProblem):self.service.submit(self.body)
        self.assertIsNone(self.service.run_one());self.assertEqual(self.calls,[])
    def test_uncertain_delivery_is_not_repeated(self):
        self.service.submit(self.body)
        def uncertain(*a,**kw):self.calls.append(a);raise TimeoutError()
        self.transport.dispatch=uncertain
        self.assertEqual(self.service.run_one()['status'],'unknown')
        self.assertIsNone(self.service.run_one());self.assertEqual(len(self.calls),1)
    def test_personal_messages_do_not_require_or_create_classera_membership(self):
        self.service.submit(self.body);self.service.run_one()
        tables={r[0] for r in self.db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        self.assertEqual(tables,{'orbit_personal_sms','orbit_personal_sms_attempts'})
        self.assertEqual(self.calls[0][2],'personal')
    def test_recipient_settings_rechecked_before_dispatch(self):
        self.service.submit(self.body);self.enabled=False
        self.assertEqual(self.service.run_one()['status'],'rejected');self.assertEqual(self.calls,[])
