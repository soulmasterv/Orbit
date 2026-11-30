import os
from pathlib import Path
import unittest
from unittest.mock import patch
import orbit_phone_repair as repair


class ServiceEnvironmentTests(unittest.TestCase):
    def test_existing_owner_bus_is_selected(self):
        with patch.object(os,'getuid',return_value=1000,create=True),patch.object(Path,'is_socket',return_value=True):
            environment=repair.service_environment()
        self.assertEqual(environment['XDG_RUNTIME_DIR'],'/run/user/1000')
        self.assertEqual(environment['DBUS_SESSION_BUS_ADDRESS'],'unix:path=/run/user/1000/bus')
    def test_missing_bus_reports_failure_before_changes(self):
        result=type('Result',(),{'returncode':1,'stderr':'Failed to connect to bus: No medium found'})()
        with patch.object(repair.subprocess,'run',return_value=result):
            with self.assertRaisesRegex(ValueError,'No files changed'):repair.check_service_bus()


if __name__=='__main__':unittest.main()
