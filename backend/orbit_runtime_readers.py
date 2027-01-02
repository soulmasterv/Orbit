"""Read-only service integration helpers. Never return upstream secrets."""
from datetime import datetime, timezone
from pathlib import Path
import http.client
import json
import re
import socket

import requests
from logs_adapter import LogsAdapter

DOCKER_SOCKET = "/var/run/docker.sock"
DOCKER_TIMEOUT_SECONDS = 5
DOCKER_MAX_RESPONSE_BYTES = 2 * 1024 * 1024
DOCKER_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$")
DOCKER_ID = re.compile(r"^[0-9a-f]{12,64}$")


def checked_time(value):
    if isinstance(value, bool):
        return None
    try:
        if isinstance(value, (int, float)):
            return datetime.fromtimestamp(value, timezone.utc).isoformat()
        if isinstance(value, str) and len(value) <= 40:
            datetime.fromisoformat(value.replace("Z", "+00:00"))
            return value
    except (ValueError, TypeError, OverflowError, OSError):
        pass
    return None


def monitor_snapshot(loader, mapper, http=None, metadata_reader=None):
    module = loader()
    client = http or requests.Session()
    # Existing password is used server-to-server only; no new login bypass.
    try:
        login = client.post("http://127.0.0.1:8080/login",
            data={"username": module.ADMIN_USER, "password": module.ADMIN_PASS},
            timeout=5, allow_redirects=False)
        if login.status_code not in (200, 302):
            return {}
        response = client.get("http://127.0.0.1:8080/api/status", timeout=5, allow_redirects=False)
        if response.status_code != 200:
            return {}
        records = response.json()
        if not isinstance(records, list) or len(records) > 1000:
            return {}
        from gemini_key_metadata import build_metadata
        # Injected fixture transports never read real configuration implicitly.
        metadata = (metadata_reader or build_metadata)(records) if http is None or metadata_reader is not None else {}
        result = {}
        for index, record in enumerate(records, start=1):
            if not isinstance(record, dict):
                continue
            auth = record.get("auth") or {}
            manual = record.get("manual") or {}
            result["key-" + str(index)] = {
                "status": mapper(record.get("state")),
                "lastAuthenticationCheck": checked_time(auth.get("checked")),
                "lastGenerationCheck": checked_time(manual.get("checked")),
                "enabled": record.get("enabled", True) is True,
                "metadata": metadata.get("key-" + str(index)),
            }
        return result
    except (requests.RequestException, ValueError, TypeError, AttributeError):
        return {}
    finally:
        if http is None:
            client.close()


class DockerSocketConnection(http.client.HTTPConnection):
    """HTTP over the local Docker Engine Unix socket; never opens a TCP port."""

    def __init__(self, socket_path=DOCKER_SOCKET, timeout=DOCKER_TIMEOUT_SECONDS):
        super().__init__("localhost", timeout=timeout)
        self.socket_path = socket_path

    def connect(self):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(self.socket_path)
        self.sock = sock


def _docker_request(path, socket_path=DOCKER_SOCKET, connection_factory=None):
    if not isinstance(path, str) or not path.startswith("/") or ".." in path.split("?")[0].split("/"):
        raise ValueError("Invalid Docker API path")
    factory = connection_factory or DockerSocketConnection
    connection = factory(socket_path, timeout=DOCKER_TIMEOUT_SECONDS)
    try:
        connection.request("GET", path, headers={"Host": "localhost"})
        response = connection.getresponse()
        if response.status != 200:
            raise RuntimeError("Docker Engine request failed")
        payload = response.read(DOCKER_MAX_RESPONSE_BYTES + 1)
        if len(payload) > DOCKER_MAX_RESPONSE_BYTES:
            raise ValueError("Docker response exceeded the read limit")
        return payload
    finally:
        connection.close()


def _docker_multiplexed_frames(payload):
    """Decode Docker's 8-byte stdout/stderr frame headers; None means TTY/raw."""
    frames = []
    offset = 0
    while offset < len(payload):
        if offset + 8 > len(payload):
            return None
        stream = payload[offset]
        if stream not in (1, 2) or payload[offset + 1:offset + 4] != b"\x00\x00\x00":
            return None
        size = int.from_bytes(payload[offset + 4:offset + 8], "big")
        end = offset + 8 + size
        if end > len(payload):
            return None
        frames.append((stream, payload[offset + 8:end]))
        offset = end
    return frames


def parse_docker_log_stream(payload, limit=500):
    """Normalize Docker multiplexed or TTY logs to bounded stdout/stderr rows."""
    limit = min(max(int(limit), 1), 500)
    frames = _docker_multiplexed_frames(payload)
    if frames is None:
        frames = [(1, payload)]  # TTY containers expose one unframed stream.
    rows = []
    for stream_id, chunk in frames:
        stream = "stdout" if stream_id == 1 else "stderr"
        for raw_line in chunk.splitlines():
            line = raw_line.decode("utf-8", errors="replace").rstrip("\r")
            if not line:
                continue
            timestamp = None
            if " " in line:
                candidate, remainder = line.split(" ", 1)
                timestamp = checked_time(candidate)
                if timestamp is not None:
                    line = remainder
            rows.append({"stream": stream, "text": line[:2000], "timestamp": timestamp})
    return rows[-limit:]


def docker_container_logs(container_id, limit=500, socket_path=DOCKER_SOCKET, connection_factory=None):
    if not isinstance(container_id, str) or not DOCKER_ID.fullmatch(container_id):
        raise ValueError("Invalid Docker container identifier")
    limit = min(max(int(limit), 1), 500)
    path = (f"/containers/{container_id}/logs?stdout=1&stderr=1&tail={limit}&timestamps=1")
    payload = _docker_request(path, socket_path=socket_path, connection_factory=connection_factory)
    return parse_docker_log_stream(payload, limit=limit)


def docker_container_readers(socket_path=DOCKER_SOCKET, connection_factory=None):
    """Create callbacks only for names returned by the local Docker daemon."""
    try:
        payload = _docker_request("/containers/json?all=1", socket_path, connection_factory)
        containers = json.loads(payload.decode("utf-8"))
    except (OSError, ValueError, TypeError, RuntimeError, http.client.HTTPException):
        return None
    if not isinstance(containers, list) or len(containers) > 500:
        return None
    readers = {}
    for item in containers:
        if not isinstance(item, dict):
            continue
        container_id = item.get("Id")
        names = item.get("Names")
        if not isinstance(container_id, str) or not DOCKER_ID.fullmatch(container_id) or not isinstance(names, list):
            continue
        for raw_name in names[:4]:
            if not isinstance(raw_name, str):
                continue
            name = raw_name[1:] if raw_name.startswith("/") else raw_name
            if not DOCKER_NAME.fullmatch(name) or name in readers:
                continue
            readers[name] = lambda limit, ident=container_id: docker_container_logs(
                ident, limit, socket_path=socket_path, connection_factory=connection_factory)
    return readers


def process_logs(processes, names, roots=("/home/local/.pm2/logs",), docker_readers=None):
    allowed = set(names)
    registered = {}
    resolved = [Path(root).resolve(strict=True) for root in roots]
    for process in processes:
        if not isinstance(process, dict):
            continue
        ident = process.get("pm_id")
        name = process.get("name")
        if type(ident) is not int or ident < 0 or name not in allowed:
            continue
        env = process.get("pm2_env") or {}
        streams = {}
        for stream, key in [("stdout", "pm_out_log_path"), ("stderr", "pm_err_log_path")]:
            raw = env.get(key)
            if not isinstance(raw, str):
                continue
            try:
                path = Path(raw)
                if path.is_symlink():
                    continue
                path = path.resolve(strict=True)
                if path.is_file() and any(path.is_relative_to(root) for root in resolved):
                    streams[stream] = path
            except (OSError, ValueError):
                continue
        if streams:
            registered[ident] = streams
    if docker_readers is None:
        docker_readers = docker_container_readers()
    return LogsAdapter(log_roots=roots, processes=registered, docker_readers=docker_readers)
