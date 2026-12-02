import unittest
import sys
from types import SimpleNamespace
from unittest.mock import patch
from install_current_pm2_logs import patched


class CurrentPM2LogsTests(unittest.TestCase):
    def test_discovers_only_managed_names_and_preserves_other_routes(self):
        source = 'def build_logs_adapter():\n    return process_logs(pm2_raw(), APPROVED_LOG_PROCESSES.values())\n\ndef owner_route():\n    return "unchanged"\n'
        result = patched(source)
        observed = []
        scope = {'pm2_raw': lambda: [{'pm_id': 37, 'name': 'New service'}],
                 'process_logs': lambda rows, names: observed.append((rows, names))}
        exec(result, scope)
        with patch.dict(sys.modules, {'orbit_runtime_readers': SimpleNamespace(process_logs=scope['process_logs'])}):
            scope['build_logs_adapter']()
        self.assertEqual(observed[0][1], {'New service'})
        self.assertEqual(scope['owner_route'](), 'unchanged')

    def test_changed_source_fails_closed(self):
        for source in ['', 'def build_logs_adapter():\n    return None\n']:
            with self.assertRaises(RuntimeError):
                patched(source)
