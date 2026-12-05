#!/usr/bin/env python3
"""Filesystem stand-in for the R2 transport. Never contacts AWS or Cloudflare."""
import json
import os
from pathlib import Path
import shutil
import sys

root = Path(os.environ["GPS_TEST_R2"])
args = sys.argv[1:]
index = next(i for i, arg in enumerate(args) if arg in ("s3", "s3api"))
service, command = args[index:index + 2]
args = args[index + 2:]


def option(name):
    return args[args.index(name) + 1]


def fail(message):
    print(message, file=sys.stderr)
    sys.exit(1)


def object_path(uri):
    return root / "objects" / uri.removeprefix("s3://")


with (root / "calls.jsonl").open("a") as log:
    log.write(json.dumps([service, command, *args]) + "\n")

if service == "s3" and command == "cp":
    source, target = args[:2]
    uploading = target.startswith("s3://")
    if uploading:
        kind = "manifest" if target.endswith(".json") else "archive"
        if os.environ.get("GPS_TEST_FAIL_UPLOAD") == kind:
            fail("Simulated upload failure")
    source = object_path(source) if source.startswith("s3://") else Path(source)
    target = object_path(target) if uploading else Path(target)
    target.parent.mkdir(parents=True, exist_ok=True)
    if not source.exists():
        fail("NoSuchKey")
    shutil.copyfile(source, target)
    if uploading and "--metadata" in args:
        metadata = dict(item.split("=", 1) for item in option("--metadata").split(","))
        path = root / "metadata" / target.relative_to(root / "objects")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(metadata))
elif command == "head-object":
    path = Path(option("--bucket")) / option("--key")
    result = {
        "ContentLength": (root / "objects" / path).stat().st_size,
        "Metadata": json.loads((root / "metadata" / path).read_text()),
    }
    if os.environ.get("GPS_TEST_BAD_HEAD"):
        result["ContentLength"] += 1
    print(json.dumps(result))
elif command == "list-objects-v2":
    bucket = root / "objects" / option("--bucket")
    objects = []
    for path in bucket.rglob("*"):
        key = str(path.relative_to(bucket))
        if path.is_file() and key.startswith(option("--prefix")):
            objects.append({"Key": key, "LastModified": path.stat().st_mtime_ns})
    print(json.dumps({"Contents": objects}))
elif command == "get-bucket-lifecycle-configuration":
    if os.environ.get("GPS_TEST_LIFECYCLE_DENIED"):
        fail("AccessDenied")
    path = root / "lifecycle.json"
    if not path.exists():
        fail("NoSuchLifecycleConfiguration")
    print(path.read_text())
elif command == "put-bucket-lifecycle-configuration":
    path = Path(option("--lifecycle-configuration").removeprefix("file://"))
    shutil.copyfile(path, root / "lifecycle.json")
else:
    fail(f"Unexpected fake AWS operation: {command}")
