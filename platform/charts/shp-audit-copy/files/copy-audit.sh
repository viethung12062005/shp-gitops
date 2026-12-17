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

path_pattern = re.compile(r"v1/\d{4}/\d{2}/\d{2}/\d{2}/([^/]+)-(\d+)\.ndjson\Z")
hex_pattern = re.compile(r"[0-9a-fA-F]{64}\Z")

def parse_batch_path(path):
    match = path_pattern.fullmatch(path)
    if not match:
        raise ValueError(f"invalid audit batch path: {path}")
    return match.group(1), int(match.group(2))

def run(args, allowed=False):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if result.returncode and not allowed:
        raise RuntimeError(f"command failed: {args[0]} {args[1]} (exit {result.returncode})")
    return result

def az_run(account, blob_endpoint, *args, allowed=False):
    return run(["az", "storage", "blob", *args, "--account-name", account,
                "--blob-endpoint", blob_endpoint, "--output", "json", "--only-show-errors"], allowed)

def az(account, blob_endpoint, *args):
    return json.loads(az_run(account, blob_endpoint, *args).stdout)

def aws(endpoint, *args, allowed=False):
    return run(["aws", "--endpoint-url", endpoint, "s3api", *args, "--output", "json"], allowed)

def list_s3_keys(endpoint, bucket):
    keys = set()
    token = None
    while True:
        args = ["list-objects-v2", "--bucket", bucket, "--prefix", "v1/", "--no-paginate"]
        if token:
            args.extend(["--continuation-token", token])
        stdout = aws(endpoint, *args).stdout
        listing = json.loads(stdout) if stdout.strip() else {}
        for item in listing.get("Contents", []):
            key = item["Key"]
            if not path_pattern.fullmatch(key):
                raise RuntimeError(f"unexpected object in audit prefix: {key}")
            keys.add(key)
        if not listing.get("IsTruncated"):
            break
        token = listing.get("NextContinuationToken")
        if not token:
            raise RuntimeError("truncated S3 listing missing NextContinuationToken")
    return keys

def s3_head_batchhash(endpoint, bucket, key):
    info = json.loads(aws(endpoint, "head-object", "--bucket", bucket, "--key", key).stdout)
    normalized = {k.lower(): str(v).lower() for k, v in (info.get("Metadata") or {}).items()}
    return normalized.get("batchhash")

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

def verify_chain(batches, existing_keys=None, head_hash_lookup=None):
    existing_keys = set(existing_keys or ())
    existing_seqs_by_instance = {}
    for existing_key in existing_keys:
        existing_instance, existing_sequence = parse_batch_path(existing_key)
        existing_seqs_by_instance.setdefault(existing_instance, set()).add(existing_sequence)

    genesis_by_instance = {}
    successors = set()
    for key, (prev, prev_hash, _) in batches.items():
        curr_instance, curr_sequence = parse_batch_path(key)
        if prev is None:
            if prev_hash != "0" * 64:
                raise RuntimeError("invalid genesis hash")
            if curr_instance in genesis_by_instance:
                raise RuntimeError(
                    f"duplicate genesis batch for instance {curr_instance}: "
                    f"{genesis_by_instance[curr_instance]} and {key}"
                )
            if any(seq < curr_sequence for seq in existing_seqs_by_instance.get(curr_instance, ())):
                raise RuntimeError(
                    f"duplicate genesis batch for instance {curr_instance}: "
                    f"{key} follows earlier S3 batch"
                )
            genesis_by_instance[curr_instance] = key
        else:
            prev_instance, prev_sequence = parse_batch_path(prev)
            if prev_instance != curr_instance:
                raise RuntimeError(
                    f"cross-instance audit chain link: {key} (instance={curr_instance}) "
                    f"references {prev} (instance={prev_instance})"
                )
            if prev_sequence >= curr_sequence:
                raise RuntimeError(
                    f"non-increasing audit sequence: {key} (sequence={curr_sequence}) "
                    f"references {prev} (sequence={prev_sequence})"
                )
            if prev in successors:
                raise RuntimeError(f"broken or forked audit chain: duplicate successor for {prev}")
            if prev in batches:
                expected_hash = batches[prev][2].lower()
            elif prev in existing_keys and head_hash_lookup is not None:
                expected_hash = head_hash_lookup(prev)
                if not isinstance(expected_hash, str) or not hex_pattern.fullmatch(expected_hash):
                    raise RuntimeError(f"missing or invalid batchhash metadata for predecessor {prev}")
                expected_hash = expected_hash.lower()
            else:
                raise RuntimeError(f"broken or forked audit chain: missing predecessor {prev}")
            if expected_hash != prev_hash.lower():
                raise RuntimeError(f"broken or forked audit chain: hash mismatch for {key}")
            successors.add(prev)

    for key in batches:
        seen = set()
        current = key
        while current is not None and current in batches:
            if current in seen:
                raise RuntimeError("audit chain cycle")
            seen.add(current)
            current = batches[current][0]

def main():
    endpoint = os.environ["S3_ENDPOINT"]
    bucket = os.environ["S3_BUCKET"]
    account = os.environ["AZURE_STORAGE_ACCOUNT"]
    blob_endpoint = f"http://azurite.data.svc.cluster.local:10000/{account}"

    existing_s3_keys = list_s3_keys(endpoint, bucket)
    copied_keys = []
    with tempfile.TemporaryDirectory() as tmp:
        file = os.path.join(tmp, "batch")
        blobs = az(account, blob_endpoint, "list", "--container-name", "audit", "--include", "m", "--num-results", "*")
        for blob in blobs:
            key = blob["name"]
            if not path_pattern.fullmatch(key):
                continue
            if key in existing_s3_keys:
                continue
            # A conditional read prevents copying a blob changed after its metadata was listed.
            etag = (blob.get("properties") or {}).get("etag")
            if not etag:
                print("Skipping an unsealed audit blob", file=sys.stderr)
                continue
            download = az_run(account, blob_endpoint, "download", "--container-name", "audit", "--name", key,
                              "--file", file, "--if-match", etag, "--overwrite", "true", allowed=True)
            if download.returncode != 0:
                if re.search(r"\b(412|ConditionNotMet|PreconditionFailed)\b", download.stderr, re.IGNORECASE):
                    print(f"Warning: skipping audit blob modified during download (ETag mismatch): {key}",
                          file=sys.stderr)
                    continue
                raise RuntimeError(f"command failed: az download (exit {download.returncode})")
            try:
                with open(file, "rb") as stream:
                    _, _, digest = validate(stream.read(), blob.get("metadata"))
            except (ValueError, KeyError, UnicodeError, json.JSONDecodeError):
                print("Skipping an unsealed audit blob", file=sys.stderr)
                continue
            found = aws(endpoint, "head-object", "--bucket", bucket, "--key", key, allowed=True)
            if found.returncode == 0:
                existing_s3_keys.add(key)
                continue
            # Only a confirmed 404 permits an upload; authorization and network failures fail closed.
            if not re.search(r"\b(404|NoSuchKey|NotFound)\b", found.stderr):
                raise RuntimeError("S3 head-object failed")
            aws(endpoint, "put-object", "--bucket", bucket, "--key", key, "--body", file,
                "--metadata", f"batchhash={digest}", "--checksum-algorithm", "SHA256",
                "--if-none-match", "*")
            copied_keys.append(key)

        newly_copied = {}
        for key in copied_keys:
            info = json.loads(aws(endpoint, "head-object", "--bucket", bucket, "--key", key).stdout)
            aws(endpoint, "get-object", "--bucket", bucket, "--key", key, file)
            with open(file, "rb") as stream:
                newly_copied[key] = validate(stream.read(), info.get("Metadata"))

        verify_chain(
            newly_copied,
            existing_keys=existing_s3_keys,
            head_hash_lookup=lambda prev_key: s3_head_batchhash(endpoint, bucket, prev_key),
        )
        print(f"Verified {len(newly_copied)} newly copied audit batches ({len(existing_s3_keys)} existing in S3)")

if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, KeyError, OSError, UnicodeError) as error:
        print(f"Audit copy failed: {type(error).__name__}: {error}", file=sys.stderr)
        sys.exit(1)
PYTHON
