#!/usr/bin/env python3
"""Integration tests: real PostGIS + age, fake R2 and SSH, no production access.

Requires: Linux, Docker's local socket, cached postgis/postgis:17-master image,
age/age-keygen, jq and GNU utilities. Run: python3 projects/gps/backup/tests/test_backup.py
"""
import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest
import uuid

BACKUP_DIR = Path(__file__).resolve().parents[1]
CLI = BACKUP_DIR / "gps-db.sh"
DOCKER = shutil.which("docker")
IMAGE = os.environ.get("GPS_TEST_POSTGIS_IMAGE", "postgis/postgis:17-master")


def run(*args, **kwargs):
    return subprocess.run(args, text=True, capture_output=True, check=True, **kwargs)


class BackupIntegration(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        for binary in ("docker", "age", "age-keygen", "jq", "flock", "timeout"):
            if not shutil.which(binary):
                raise RuntimeError(f"Missing test dependency: {binary}")
        cls.temp = tempfile.TemporaryDirectory(prefix="gps-backup-test-")
        cls.root = Path(cls.temp.name)
        cls.addClassCleanup(cls.temp.cleanup)
        cls.docker = [DOCKER, "--host", "unix:///var/run/docker.sock"]
        # Inspect the cache first; testing must not unexpectedly pull an image.
        run(*cls.docker, "image", "inspect", IMAGE)
        suffix = uuid.uuid4().hex[:12]
        cls.source = f"gps-backup-test-source-{suffix}"
        cls.target = f"gps-backup-test-target-{suffix}"
        for name in (cls.source, cls.target):
            run(*cls.docker, "run", "--detach", "--network", "none", "--name", name,
                "--label", "cloud.amjad.gps.restore-target=local-only",
                "--env", "POSTGRES_USER=gps_test", "--env", "POSTGRES_DB=postgres",
                "--env", "POSTGRES_PASSWORD=test-only-password", IMAGE)
            cls.addClassCleanup(subprocess.run, [*cls.docker, "rm", "-fv", name],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            for attempt in range(60):
                ready = subprocess.run([*cls.docker, "exec", name, "pg_isready", "-U", "gps_test"],
                                       capture_output=True)
                if ready.returncode == 0:
                    # Check TCP as well: the image's initialization server uses
                    # only a Unix socket and may still be creating extensions.
                    ready = subprocess.run([*cls.docker, "exec", name, "pg_isready", "-h", "127.0.0.1", "-U", "gps_test"], capture_output=True)
                    if ready.returncode == 0:
                        break
                time.sleep(1)
            else:
                raise RuntimeError(f"Test PostGIS did not start: {name}")
        cls.sql(cls.source, "postgres", "CREATE TABLE gps_sample (id serial PRIMARY KEY, label text, position geometry(Point,4326)); INSERT INTO gps_sample(label, position) VALUES ('test tracker', ST_SetSRID(ST_Point(36.3,33.5),4326));")
        cls.identity = cls.root / "identity.txt"
        run("age-keygen", "-o", str(cls.identity))
        cls.recipient = run("age-keygen", "-y", str(cls.identity)).stdout.strip()
        cls.identity.chmod(0o600)

    @classmethod
    def sql(cls, container, database, query):
        return run(*cls.docker, "exec", container, "psql", "-X", "-U", "gps_test",
                   "-d", database, "-At", "-v", "ON_ERROR_STOP=1", "-c", query).stdout.strip()

    def setUp(self):
        self.case = Path(tempfile.mkdtemp(dir=self.root))
        self.home = self.case / "home"
        self.home.mkdir()
        self.r2 = self.case / "r2"
        self.r2.mkdir()
        binaries = self.case / "bin"
        binaries.mkdir()
        self.env = os.environ.copy()
        self.env.pop("SUDO_USER", None)
        self.env.update(HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / ".config"),
                        XDG_STATE_HOME=str(self.home / ".local/state"),
                        GPS_TEST_R2=str(self.r2), GPS_TEST_HOME=str(self.home),
                        GPS_TEST_DOCKER=DOCKER, PATH=f"{binaries}:{os.environ['PATH']}")
        scripts = {
            "aws": (BACKUP_DIR / "tests/fake_aws.py").read_text(),
            "getent": '#!/bin/bash\nprintf "%s:x:%s:%s::%s:/bin/bash\\n" "$2" "$(id -u)" "$(id -g)" "$GPS_TEST_HOME"\n',
            "ssh": '#!/bin/bash\nexec bash -c "${!#}"\n',
            "docker": '''#!/bin/bash
if [[ -n ${GPS_TEST_FAIL_DUMP:-} && "$*" == *pg_dump* ]]; then
  printf 'partial dump'; exit 3
fi
if [[ -n ${GPS_TEST_FAIL_RESTORE:-} && "$*" == *'--single-transaction'* ]]; then
  echo 'Simulated SQL restore error' >&2; exit 9
fi
if [[ ${1:-} == --host ]]; then
  [[ $2 == unix:///var/run/docker.sock ]] || exit 99
  shift 2
fi
exec "$GPS_TEST_DOCKER" --host unix:///var/run/docker.sock "$@"
''',
        }
        for name, script in scripts.items():
            path = binaries / name
            path.write_text(script)
            path.chmod(0o700)
        self.config = self.home / "secrets/gps-backup.env"
        self.config.parent.mkdir()
        self.config.write_text(f"""R2_ENDPOINT=https://{'a' * 32}.r2.cloudflarestorage.com
R2_BUCKET=test-backups
R2_PREFIX=gps/postgres
R2_ACCESS_KEY_ID=test-access-key
R2_SECRET_ACCESS_KEY=test-secret-key
AGE_RECIPIENT={self.recipient}
AGE_IDENTITY_FILE={self.identity}
GPS_POSTGRES_CONTAINER={self.source}
LOCAL_POSTGRES_CONTAINER={self.target}
LOCAL_DOCKER_SOCKET=/var/run/docker.sock
SSH_TARGET=test-vps
REMOTE_BACKUP_SCRIPT={CLI}
MIN_FREE_MB=1
MAX_PENDING_MB=64
LOCK_WAIT_SECONDS=1
""")
        self.config.chmod(0o600)
        self.pending = self.home / "backups/gps/r2/pending"
        self.objects = self.r2 / "objects/test-backups/gps/postgres"

    def cli(self, *args, success=True, **environment):
        result = subprocess.run(["bash", str(CLI), "--config", str(self.config), *args],
                                env={**self.env, **environment}, text=True, capture_output=True, timeout=90)
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
        return result

    def change_config(self, **values):
        with self.config.open("a") as config:
            for key, value in values.items():
                config.write(f"{key}={value}\n")

    def new_database(self):
        return "gps_restore_test_" + uuid.uuid4().hex[:12]

    def database_exists(self, name):
        return self.sql(self.target, "postgres", f"SELECT count(*) FROM pg_database WHERE datname='{name}'") == "1"

    def test_round_trip_and_existing_database_protection(self):
        backup_id = self.cli("backup").stdout.strip()
        self.assertRegex(backup_id, r"^\d{8}T\d{6}Z-[a-f0-9]{16}$")
        self.assertEqual(self.cli("list").stdout.strip(), backup_id)
        self.assertIn(backup_id, self.cli("status").stdout)
        name = self.new_database()
        self.cli("restore", "--backup", backup_id, "--database", name)
        self.assertEqual(self.sql(self.target, name, "SELECT label || '|' || ST_AsText(position) FROM gps_sample"),
                         "test tracker|POINT(36.3 33.5)")
        self.assertEqual(self.sql(self.target, name, "INSERT INTO gps_sample(label) VALUES ('local') RETURNING id").splitlines()[0], "2")
        self.cli("restore", "--backup", backup_id, "--database", name, success=False)
        self.assertEqual(self.sql(self.target, name, "SELECT count(*) FROM gps_sample"), "2")
        self.assertEqual(list(self.pending.iterdir()), [])
        self.assertEqual(self.sql(self.source, "postgres", "SELECT count(*) FROM gps_sample"), "1")

    def test_failed_dump_never_publishes(self):
        self.cli("backup", success=False, GPS_TEST_FAIL_DUMP="1")
        self.assertFalse(self.objects.exists())
        self.assertEqual(list(self.pending.iterdir()), [])

    def test_failed_upload_and_retry_same_id(self):
        self.cli("backup", success=False, GPS_TEST_FAIL_UPLOAD="archive")
        manifest = next(self.pending.glob("*.json"))
        backup_id = manifest.stem
        self.assertEqual(self.cli("list").stdout.strip(), "")
        self.assertEqual(self.cli("retry-upload", "--backup", backup_id).stdout.strip(), backup_id)
        self.assertEqual(self.cli("list").stdout.strip(), backup_id)

    def test_failed_commit_marker_is_not_a_completed_backup(self):
        self.cli("backup", success=False, GPS_TEST_FAIL_UPLOAD="manifest")
        self.assertEqual(len(list(self.objects.glob("*.dump.age"))), 1)
        self.assertEqual(self.cli("list").stdout.strip(), "")
        backup_id = next(self.pending.glob("*.json")).stem
        self.cli("retry-upload", "--backup", backup_id)
        self.assertEqual(self.cli("list").stdout.strip(), backup_id)

    def test_remote_metadata_mismatch_does_not_commit(self):
        self.cli("backup", success=False, GPS_TEST_BAD_HEAD="1")
        self.assertEqual(self.cli("list").stdout.strip(), "")

    def test_corruption_and_wrong_key_never_create_a_database(self):
        backup_id = self.cli("backup").stdout.strip()
        path = self.objects / f"{backup_id}.dump.age"
        original = path.read_bytes()
        path.write_bytes(original + b"corrupt")
        name = self.new_database()
        result = self.cli("restore", "--latest", "--database", name, success=False)
        self.assertIn("checksum/size mismatch", result.stderr)
        self.assertFalse(self.database_exists(name))
        path.write_bytes(original)
        wrong_key = self.case / "wrong-key"
        run("age-keygen", "-o", str(wrong_key))
        wrong_key.chmod(0o600)
        self.change_config(AGE_IDENTITY_FILE=wrong_key)
        result = self.cli("restore", "--latest", "--database", name, success=False)
        self.assertIn("no identity matched", result.stderr)
        self.assertFalse(self.database_exists(name))

    def test_failed_sql_restore_removes_only_new_database(self):
        backup_id = self.cli("backup").stdout.strip()
        name = self.new_database()
        result = self.cli("restore", "--backup", backup_id, "--database", name,
                          success=False, GPS_TEST_FAIL_RESTORE="1")
        self.assertIn("Local restore failed", result.stderr)
        self.assertFalse(self.database_exists(name))
        self.assertTrue(self.database_exists("postgres"))

    def test_incompatible_postgis_and_unsafe_target_are_rejected(self):
        backup_id = self.cli("backup").stdout.strip()
        path = self.objects / f"{backup_id}.json"
        manifest = json.loads(path.read_text())
        manifest["postgis"] = "0.0.0"
        path.write_text(json.dumps(manifest))
        name = self.new_database()
        result = self.cli("restore", "--latest", "--database", name, success=False)
        self.assertIn("PostGIS version must match", result.stderr)
        self.assertFalse(self.database_exists(name))
        self.change_config(LOCAL_POSTGRES_CONTAINER="gps-postgres")
        result = self.cli("restore", "--latest", success=False)
        self.assertIn("Unsafe local restore container", result.stderr)

    def test_fresh_sync_uses_exact_ssh_result(self):
        name = self.new_database()
        self.assertEqual(self.cli("sync", "--fresh", "--database", name).stdout.strip(), name)
        self.assertTrue(self.database_exists(name))
        self.assertEqual(len(list(self.objects.glob("*.json"))), 1)

    def test_retention_preserves_unrelated_rules_and_fails_closed(self):
        unrelated = {"ID": "other-project", "Status": "Enabled", "Filter": {"Prefix": "other/"}, "Expiration": {"Days": 90}}
        path = self.r2 / "lifecycle.json"
        path.write_text(json.dumps({"Rules": [unrelated]}))
        self.cli("lifecycle", "--apply", "--admin-profile", "test-admin")
        rules = json.loads(path.read_text())["Rules"]
        self.assertIn(unrelated, rules)
        self.assertEqual(len(rules), 3)
        self.change_config(RETENTION_DAYS=7)
        self.cli("lifecycle", "--apply", "--admin-profile", "test-admin")
        rules = json.loads(path.read_text())["Rules"]
        self.assertEqual(len(rules), 3)
        self.assertEqual(rules[1]["Expiration"]["Days"], 7)
        before = path.read_bytes()
        self.cli("lifecycle", "--apply", "--admin-profile", "test-admin", success=False, GPS_TEST_LIFECYCLE_DENIED="1")
        self.assertEqual(path.read_bytes(), before)

    def test_lock_staleness_and_private_config(self):
        root = self.home / "backups/gps"
        root.mkdir(parents=True)
        with (root / ".operation.lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = self.cli("backup", success=False)
            self.assertIn("lock timed out", result.stderr)
        backup_id = self.cli("backup").stdout.strip()
        path = self.objects / f"{backup_id}.json"
        manifest = json.loads(path.read_text())
        manifest["created_at"] = 1
        path.write_text(json.dumps(manifest))
        self.cli("status", success=False)
        self.config.chmod(0o644)
        self.cli("check-config", success=False)

    def test_config_is_never_executed_and_invalid_options_fail(self):
        marker = self.case / "must-not-exist"
        self.change_config(R2_SECRET_ACCESS_KEY=f"$(touch {marker})")
        self.cli("check-config")
        self.assertFalse(marker.exists())
        self.cli("restore", "--backup", "../../bad", success=False)
        self.cli("restore", "--latest", "--database", "postgres", success=False)
        self.cli("sync", success=False)


if __name__ == "__main__":
    unittest.main(verbosity=2)
