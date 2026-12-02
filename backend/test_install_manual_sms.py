import unittest
from install_manual_sms import patch_api,patch_worker


class ManualInstallerTests(unittest.TestCase):
    def test_worker_keeps_scheduled_sender(self):
        old='def run(db,cfg):\n    return run_sms(db,cfg)\n'
        result=patch_worker(old)
        self.assertIn('run_manual_sms(db)',result);self.assertIn('return run_sms(db,cfg)',result)
        with self.assertRaises(RuntimeError):patch_worker(result)
    def test_api_reuses_existing_wrapper(self):
        old='def register(app,owner_token,directory):\n    endpoint=owner_token\n    linked=directory\n    production_approved=True\n'
        result=patch_api(old)
        self.assertIn('register_manual_sms(app, endpoint, linked, production_approved)',result)
        with self.assertRaises(RuntimeError):patch_api(result)
    def test_changed_layout_rejected(self):
        for fn in [patch_api,patch_worker]:
            with self.assertRaises(RuntimeError):fn('def unrelated():\n    pass\n')
