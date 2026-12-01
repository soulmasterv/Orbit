import ast,sys,types,unittest
from unittest.mock import patch
from install_classera_channels import patch_sender,patch_api,patch_worker

SENDER='''def _post(payload):
    return provider(payload)
def _notify_all(report_title, ai_summary, pdf_path):
    force_resend=False
    skipped=0
    orbit_monitor.begin_report(report_title, '12F', recipients, forced=force_resend)
    for to in recipients:
        if not reserve(report_title,to):
            skipped += 1
            continue
        get_status(report_title,to)
        send_template(to)
    return skipped
'''
API='''def register(app,owner_token,directory):
    def endpoint(handler): return handler
    def linked(): return directory
    app.add_url_rule('/original',view_func=endpoint(lambda: {'ok': True}))
'''
WORKER='''def original_helper(): return True
def run(db,cfg):
    from exam_break import delivery_lock, scheduled_allowed
    from classera_access import can_reply
    from sms_transport import dispatch, reconcile
    return {'old':1}
def main():return run(None,{})
'''
class SourcePlanTests(unittest.TestCase):
    def test_sender_skip_happens_before_legacy_reservation_or_http(self):
        changed=patch_sender(SENDER);calls=[]
        module=types.ModuleType('classera_channel_delivery')
        module.begin_report=lambda *a,**k:calls.append('begin')
        module.whatsapp_allowed=lambda *a:False
        ns={'provider':lambda p:calls.append('http'),'recipients':['fixture'],
            'orbit_monitor':types.SimpleNamespace(record_skip=lambda p:calls.append('skip')),
            'reserve':lambda *a:calls.append('reserve') or True,'get_status':lambda *a:None,'send_template':lambda p:calls.append('send')}
        with patch.dict(sys.modules,{'classera_channel_delivery':module}):exec(compile(changed,'<fixture>','exec'),ns)
        self.assertEqual(ns['_notify_all']('fixture','summary','fixture.pdf'),1);self.assertEqual(calls,['begin','skip'])
    def test_whatsapp_path_keeps_original_reservation_and_send(self):
        changed=patch_sender(SENDER);calls=[]
        module=types.ModuleType('classera_channel_delivery');module.begin_report=lambda *a,**k:None;module.whatsapp_allowed=lambda *a:True
        ns={'recipients':['fixture'],'orbit_monitor':object(),'reserve':lambda *a:calls.append('reserve') or True,
            'get_status':lambda *a:None,'send_template':lambda p:calls.append('send'),'provider':lambda p:None}
        with patch.dict(sys.modules,{'classera_channel_delivery':module}):exec(compile(changed,'<fixture>','exec'),ns)
        self.assertEqual(ns['_notify_all']('fixture','summary','fixture.pdf'),0);self.assertEqual(calls,['reserve','send'])
    def test_worker_replaces_fallback_planning_but_keeps_original_transport_and_main(self):
        changed=patch_worker(WORKER);tree=ast.parse(changed)
        self.assertEqual(ast.dump(ast.parse(WORKER).body[-1]),ast.dump(tree.body[-1]))
        self.assertIn('dispatch=dispatch',changed);self.assertIn('delivery_lock=delivery_lock',changed)
    def test_api_keeps_owner_wrapper_and_explicit_startup_migration(self):
        changed=patch_api(API)
        self.assertIn('_OrbitChannels(linked(), production_approved).migrate()',changed)
        self.assertIn('_register_channels(app, endpoint, linked, production_approved)',changed)
    def test_repeated_or_changed_layout_is_rejected(self):
        for fn,source in [(patch_sender,SENDER),(patch_worker,WORKER),(patch_api,API)]:
            with self.assertRaises(RuntimeError):fn(fn(source))
        with self.assertRaises(RuntimeError):patch_sender(SENDER.replace('force_resend=False','different=False'))
    def test_existing_keyword_only_force_parameter_is_preserved(self):
        source=SENDER.replace('def _notify_all(report_title, ai_summary, pdf_path):\n    force_resend=False','def _notify_all(report_title, ai_summary, pdf_path, *, force_resend=False):')
        changed=patch_sender(source)
        original=next(n for n in ast.parse(source).body if isinstance(n,ast.FunctionDef) and n.name=='_notify_all')
        updated=next(n for n in ast.parse(changed).body if isinstance(n,ast.FunctionDef) and n.name=='_notify_all')
        self.assertEqual(ast.dump(original.args),ast.dump(updated.args))
