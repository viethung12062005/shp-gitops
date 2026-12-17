#!/usr/bin/env bash
set -euo pipefail
# The image supplies Python 3, Azure CLI and AWS CLI; credentials come from the environment.
exec python3 - <<'PYTHON'
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile

endpoint = os.environ["S3_ENDPOINT"]
bucket = os.environ["S3_BUCKET"]
account = os.environ["AZURE_STORAGE_ACCOUNT"]
blob_endpoint = f"http://azurite.data.svc.cluster.local:10000/{account}"
path_pattern = re.compile(r"v1/\d{4}/\d{2}/\d{2}/\d{2}/[^/]+-\d+\.ndjson\Z")
hex_pattern = re.compile(r"[0-9a-fA-F]{64}\Z")

def run(args, allowed=False):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if result.returncode and not allowed:
        raise RuntimeError(f"command failed: {args[0]} {args[1]} (exit {result.returncode})")
    return result

def az(*args):
    return json.loads(run(["az", "storage", "blob", *args, "--account-name", account,
                           "--blob-endpoint", blob_endpoint, "--output", "json", "--only-show-errors"]).stdout)

def aws(*args, allowed=False):
    return run(["aws", "--endpoint-url", endpoint, "s3api", *args, "--output", "json"], allowed)

def validate(data, metadata):
    if not data.endswith(b"\n"):
        raise ValueError("missing final newline")
    lines = data.split(b"\n")
    header = json.loads(lines[0])
    if not isinstance(header, dict):
        raise ValueError("invalid header")
    prev = header.get("prevBatch")
    prev_hash = header.get("prevHash")
    count = header.get("count")
    if (header.get("type") != "batch-header" or not isinstance(prev_hash, str)
            or not hex_pattern.fullmatch(prev_hash) or type(count) is not int or count < 0
            or (prev is not None and (not isinstance(prev, str) or not path_pattern.fullmatch(prev)))):
        raise ValueError("invalid header")
    if len(lines) - 2 != count:
        raise ValueError("count mismatch")
    for line in lines[1:-1]:
        json.loads(line)
    digest = hashlib.sha256(prev_hash.encode("utf-8") + b"\n".join(lines[1:])).hexdigest()
    normalized = {k.lower(): str(v).lower() for k, v in (metadata or {}).items()}
    if normalized.get("batchhash") != digest:
        raise ValueError("hash mismatch")
    return prev, prev_hash, digest

def main():
    with tempfile.TemporaryDirectory() as tmp:
        file = os.path.join(tmp, "batch")
        blobs = az("list", "--container-name", "audit", "--include", "m")
        for blob in blobs:
            key = blob["name"]
            if not path_pattern.fullmatch(key):
                continue
            # A conditional read prevents copying a blob changed after its metadata was listed.
            try:
                az("download", "--container-name", "audit", "--name", key, "--file", file,
                   "--if-match", blob["properties"]["etag"], "--overwrite", "true")
                with open(file, "rb") as stream:
                    _, _, digest = validate(stream.read(), blob.get("metadata"))
            except (ValueError, KeyError, UnicodeError, json.JSONDecodeError):
                print("Skipping an unsealed audit blob", file=sys.stderr)
                continue
            found = aws("head-object", "--bucket", bucket, "--key", key, allowed=True)
            if found.returncode == 0:
                continue
            # Only a confirmed 404 permits an upload; authorization and network failures fail closed.
            if not re.search(r"\b(404|NoSuchKey|NotFound)\b", found.stderr):
                raise RuntimeError("S3 head-object failed")
            aws("put-object", "--bucket", bucket, "--key", key, "--body", file,
                "--metadata", f"batchhash={digest}", "--checksum-algorithm", "SHA256",
                "--if-none-match", "*")
        listing = json.loads(aws("list-objects-v2", "--bucket", bucket, "--prefix", "v1/").stdout)
        chain = {}
        for item in listing.get("Contents", []):
            key = item["Key"]
            if not path_pattern.fullmatch(key):
                raise RuntimeError("unexpected object in audit prefix")
            info = json.loads(aws("head-object", "--bucket", bucket, "--key", key).stdout)
            aws("get-object", "--bucket", bucket, "--key", key, file)
            with open(file, "rb") as stream:
                chain[key] = validate(stream.read(), info.get("Metadata"))
        successors = set()
        for key, (prev, prev_hash, _) in chain.items():
            if prev is None:
                if prev_hash != "0" * 64:
                    raise RuntimeError("invalid genesis hash")
            elif prev not in chain or chain[prev][2] != prev_hash.lower() or prev in successors:
                raise RuntimeError("broken or forked audit chain")
            else:
                successors.add(prev)
        for key in chain:
            seen = set()
            current = key
            while current is not None:
                if current in seen:
                    raise RuntimeError("audit chain cycle")
                seen.add(current)
                current = chain[current][0]
        print(f"Verified {len(chain)} audit batches")

try:
    main()
except (RuntimeError, ValueError, KeyError, OSError, UnicodeError) as error:
    print(f"Audit copy failed: {type(error).__name__}", file=sys.stderr)
    sys.exit(1)
PYTHON
