import json
import tempfile,unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock,patch
from orbit_runtime_readers import monitor_snapshot,process_logs,parse_docker_log_stream,docker_container_readers
from install_runtime_readers import patched

class RuntimeReadersTests(unittest.TestCase):
    def test_monitor_uses_cached_status_all_keys_and_drops_sensitive_fields(self):
        module=SimpleNamespace(ADMIN_USER="placeholder",ADMIN_PASS="placeholder")
        http=Mock();http.post.return_value.status_code=302;http.get.return_value.status_code=200
        http.get.return_value.json.return_value=[
            {"state":"WORKING","name":"private-sentinel","key":"private-sentinel","auth":{"checked":1793010000},"manual":{"checked":1793010010}}
            for _ in range(12)]
        result=monitor_snapshot(lambda:module,lambda s:"Working",http)
        self.assertEqual(len(result),12);self.assertIn("key-12",result)
        self.assertNotIn("private-sentinel",str(result))
        self.assertIn("2026",result["key-12"]["lastAuthenticationCheck"])
        self.assertFalse(http.post.call_args.kwargs["allow_redirects"])
        self.assertFalse(http.get.call_args.kwargs["allow_redirects"])
        self.assertEqual(http.get.call_count,1)
    def test_monitor_auth_failure_does_not_leak_or_test_keys(self):
        module=SimpleNamespace(ADMIN_USER="private",ADMIN_PASS="private")
        http=Mock();http.post.return_value.status_code=403
        self.assertEqual(monitor_snapshot(lambda:module,lambda s:s,http),{})
        http.get.assert_not_called()
    def test_logs_resolve_current_ids_and_still_restrict_names_paths(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);log=root/"process.log";log.write_text("Ready\nAuthorization: Bearer private-sentinel\n")
            rows=[{"pm_id":27,"name":"Classera-webhook","pm2_env":{"pm_out_log_path":str(log)}},
                  {"pm_id":9,"name":"Unapproved","pm2_env":{"pm_out_log_path":str(log)}}]
            adapter=process_logs(rows,{"Classera-webhook"},(root,))
            code,payload=adapter.handle("GET","/api/process/27/logs",authenticated=True)
            self.assertEqual(code,200);self.assertNotIn("private-sentinel",str(payload))
            self.assertEqual(adapter.handle("GET","/api/process/9/logs",authenticated=True)[0],404)
            self.assertEqual(adapter.handle("GET","/api/process/27/logs")[0],401)
    def test_replaced_or_external_log_is_never_allowed(self):
        with tempfile.TemporaryDirectory() as temp, tempfile.TemporaryDirectory() as outside:
            log=Path(outside)/"secret";log.write_text("sensitive")
            rows=[{"pm_id":1,"name":"Allowed","pm2_env":{"pm_out_log_path":str(log)}}]
            adapter=process_logs(rows,{"Allowed"},(temp,))
            self.assertEqual(adapter.handle("GET","/api/process/1/logs",authenticated=True)[0],404)
    def test_installer_fails_closed_on_changed_functions(self):
        with self.assertRaises(RuntimeError):patched("def read_gemini():\n    return {}\n")

    def test_docker_multiplexed_streams_keep_stdout_stderr_and_timestamps(self):
        def frame(stream, text):
            payload=text.encode()
            return bytes([stream,0,0,0])+len(payload).to_bytes(4,"big")+payload
        stamp="2027-01-02T01:02:03.123456Z"
        payload=frame(1,stamp+" app ready\n")+frame(2,stamp+" warning\n")
        rows=parse_docker_log_stream(payload,limit=10)
        self.assertEqual([row["stream"] for row in rows],["stdout","stderr"])
        self.assertEqual([row["text"] for row in rows],["app ready","warning"])
        self.assertEqual(rows[0]["timestamp"],stamp)

    def test_docker_inventory_is_the_only_source_of_allowed_container_names(self):
        container_id="a"*64
        inventory=json.dumps([
            {"Id":container_id,"Names":["/orbit-api","/bad name","/../escape"]},
            {"Id":"not-a-container-id","Names":["/ignored"]},
        ]).encode()
        log_payload=bytes([1,0,0,0])+len(b"service ready\n").to_bytes(4,"big")+b"service ready\n"
        with patch("orbit_runtime_readers._docker_request",side_effect=[inventory,log_payload]) as request:
            readers=docker_container_readers()
            self.assertEqual(list(readers),["orbit-api"])
            rows=readers["orbit-api"](20)
        self.assertEqual(rows[0]["text"],"service ready")
        self.assertIn("/containers/"+container_id+"/logs?stdout=1&stderr=1&tail=20&timestamps=1",
                      request.call_args_list[1].args[0])

    def test_docker_socket_unavailable_is_distinct_from_empty_inventory(self):
        with patch("orbit_runtime_readers._docker_request", side_effect=OSError("offline")):
            self.assertIsNone(docker_container_readers())
        with patch("orbit_runtime_readers._docker_request", return_value=b"[]"):
            self.assertEqual(docker_container_readers(), {})
