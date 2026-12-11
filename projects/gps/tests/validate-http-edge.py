#!/usr/bin/env python3
"""Local-only Nginx routing, scanner rejection and forwarding regression."""
import http.client
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[3]
IMAGE = os.environ.get("NGINX_TEST_IMAGE", "nginx:alpine")


def run(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT).strip()


def request(port, path, method="GET", headers=None, body=None):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    connection.request(method, path, body=body, headers=headers or {})
    response = connection.getresponse()
    result = response.status, dict(response.getheaders()), response.read().decode()
    connection.close()
    return result


def validate(config, directory, name, test):
    path = Path(directory) / (name + ".conf")
    path.write_text(config)
    container = "gps-edge-test-" + uuid.uuid4().hex[:12]
    try:
        run("docker", "run", "--rm", "-d", "--name", container,
            "-p", "127.0.0.1::3000", "-v", f"{path}:/etc/nginx/nginx.conf:ro", IMAGE)
        bindings = json.loads(run("docker", "inspect", "--format", "{{json .NetworkSettings.Ports}}", container))
        port = int(bindings["3000/tcp"][0]["HostPort"])
        for attempt in range(50):
            try:
                request(port, "/edge-health")
                break
            except (OSError, http.client.HTTPException):
                if attempt == 49:
                    raise
                time.sleep(0.1)
        test(port)
        if name == "edge":
            logs = run("docker", "logs", container)
            rows = [json.loads(line) for line in logs.splitlines() if line.startswith('{"time":')]
            assert rows and any(row["blocked"] == 1 for row in rows)
            assert all("bodyBytes" in row and "upstreamSeconds" in row for row in rows)
            assert "private-test-value" not in logs
    finally:
        subprocess.run(["docker", "rm", "-f", container], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def test_edge(port):
    for path in ["/.env", "/%2eenv", "/foo/../.env", "/.GiT/config", "/vendor/phpunit/eval.php", "/wp-admin/", "/x.PHP/test", "/foo/.env.production", "/cgi-bin/test"]:
        assert request(port, path)[0] == 404, path
    for path, target in [("/health", "api"), ("/api/ingest/telemetry", "api"), ("/api/devices/123/commands", "api"), ("/webhook/telegram/test", "messaging"), ("/socket.io/?transport=websocket", "realtime"), ("/config.js", "api"), ("/robots.txt", "api")]:
        status, headers, body = request(port, path, headers={"X-Forwarded-For": "203.0.113.7"})
        assert status == 200 and body == target, (path, status, body)
        assert headers.get("X-Test-Client") == "203.0.113.7"
    assert request(port, "/api/ingest/telemetry", method="POST")[0] == 200
    assert request(port, "/api/devices", method="OPTIONS")[0] == 200
    status, headers, _ = request(port, "/socket.io/", headers={"Upgrade": "websocket", "Connection": "Upgrade"})
    assert status == 200 and headers.get("X-Test-Upgrade") == "websocket"
    assert request(port, "/edge-health")[0] == 200
    request(port, "/api/auth/login?token=private-test-value")


def test_host(port):
    for path, host in [("/gps-backend/api/devices", "amjad.cloud"), ("/api/devices", "gps-backend.amjad.cloud")]:
        status, _, client = request(port, path, headers={"Host": host, "X-Forwarded-For": "198.51.100.66", "X-Real-IP": "198.51.100.66", "CF-Connecting-IP": "198.51.100.66"})
        assert status == 200 and "198.51.100.66" not in client, (path, client)
    # Phone photos commonly exceed Nginx's default 1 MiB request limit.
    # The public hop must accept the same bounded uploads as the GPS edge.
    for path, host in [("/gps-backend/api/vehicles", "amjad.cloud"), ("/api/vehicles/31", "gps-backend.amjad.cloud")]:
        status, _, _ = request(port, path, method="POST" if path.endswith("vehicles") else "PUT",
                               headers={"Host": host, "Content-Type": "application/octet-stream"},
                               body=b"x" * (2 * 1024 * 1024))
        assert status == 200, ("phone photo upload rejected", path, status)


with tempfile.TemporaryDirectory(prefix="gps-edge-validation-") as temporary:
    edge = (ROOT / "projects/gps/backend/nginx.backend.conf").read_text()
    for host, port in [("api:3000", 3003), ("realtime:3001", 3004), ("messaging-gateway:3002", 3005)]:
        edge = edge.replace(host, f"127.0.0.1:{port}")
    mocks = ""
    for port, target in [(3003, "api"), (3004, "realtime"), (3005, "messaging")]:
        mocks += f'''server {{ listen {port}; access_log off; add_header X-Test-Client $http_x_forwarded_for always;
          add_header X-Test-Upgrade $http_upgrade always; return 200 "{target}"; }}\n'''
    edge = edge.rsplit("}", 1)[0] + mocks + "}\n"
    validate(edge, temporary, "edge", test_edge)
    generated = Path(temporary) / "generated.conf"
    subprocess.run(["bash", str(ROOT / "nginx/setup_nginx.sh")], check=True,
                   stdout=subprocess.DEVNULL,
                   env={**os.environ, "NGINX_RENDER_ONLY": "true", "NGINX_OUTPUT_FILE": str(generated)})
    host = generated.read_text().replace("listen 80", "listen 3000").replace("[::]:80", "[::]:3000")
    host = 'events {}\nhttp {\n' + host + '\nserver { listen 3100; return 200 "$http_x_forwarded_for"; }\n}\n'
    validate(host, temporary, "host", test_host)
print("PASS: normalized probes, valid routes/methods, WebSocket upgrade forwarding, safe logs and host header replacement")
