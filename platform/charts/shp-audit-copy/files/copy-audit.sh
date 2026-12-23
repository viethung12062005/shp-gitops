#!/usr/bin/env bash
set -euo pipefail
# The image supplies Python 3, Azure CLI and AWS CLI; credentials come from the environment.
exec python3 - <<'PYTHON'
from collections import deque
from concurrent.futures import ThreadPoolExecutor
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tempfile

DEFAULT_VERIFY_WORKERS = 4
DEFAULT_VERIFY_TMP_SIZE_LIMIT = 256 * 1024 * 1024
path_pattern = re.compile(r"v1/\d{4}/\d{2}/\d{2}/\d{2}/([^/]+)-(\d+)\.ndjson\Z")
hex_pattern = re.compile(r"[0-9a-fA-F]{64}\Z")
size_pattern = re.compile(r"(\d+)(Ki|Mi|Gi|Ti|K|M|G|T)?\Z")
SIZE_UNITS = {
    None: 1,
    "Ki": 1024,
    "Mi": 1024 ** 2,
    "Gi": 1024 ** 3,
    "Ti": 1024 ** 4,
    "K": 1000,
    "M": 1000 ** 2,
    "G": 1000 ** 3,
    "T": 1000 ** 4,
}

def parse_byte_size(raw):
    if type(raw) is int:
        if raw <= 0:
            raise ValueError(f"byte size must be positive, got {raw}")
        return raw
    if not isinstance(raw, str):
        raise ValueError(f"invalid byte size: {raw!r}")
    match = size_pattern.fullmatch(raw.strip())
    if not match:
        raise ValueError(f"invalid byte size: {raw!r}")
    value = int(match.group(1)) * SIZE_UNITS[match.group(2)]
    if value <= 0:
        raise ValueError(f"byte size must be positive, got {raw!r}")
    return value

def compute_verify_byte_limits(tmp_size_limit):
    if type(tmp_size_limit) is not int or tmp_size_limit <= 0:
        raise ValueError(f"tmp_size_limit must be a positive int, got {tmp_size_limit!r}")
    # Keep headroom below emptyDir.sizeLimit for CLI/Python temp files and filesystem overhead.
    headroom = min(32 * 1024 * 1024, max(tmp_size_limit // 8, 1))
    max_single_bytes = tmp_size_limit - headroom
    budget_bytes = min(max_single_bytes, (tmp_size_limit * 3) // 4)
    if budget_bytes < 1 or max_single_bytes < 1:
        raise ValueError(f"tmp_size_limit too small: {tmp_size_limit}")
    return budget_bytes, max_single_bytes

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
    keys = {}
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
                raise RuntimeError("unexpected S3 audit object key")
            size = item.get("Size")
            if size is not None and (type(size) is not int or size < 0):
                raise RuntimeError(f"invalid S3 object size for {key}")
            keys[key] = size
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

def s3_head_size(endpoint, bucket, key):
    info = json.loads(aws(endpoint, "head-object", "--bucket", bucket, "--key", key).stdout)
    size = info.get("ContentLength")
    if type(size) is not int or size < 0:
        raise RuntimeError(f"missing or invalid ContentLength for {key}")
    return size

def s3_download_batch(endpoint, bucket, key, tmp_file):
    stdout = aws(endpoint, "get-object", "--bucket", bucket, "--key", key, tmp_file).stdout
    info = json.loads(stdout) if stdout.strip() else {}
    metadata = info.get("Metadata")
    if not metadata:
        head = json.loads(aws(endpoint, "head-object", "--bucket", bucket, "--key", key).stdout)
        metadata = head.get("Metadata")
    return metadata

def s3_fetch_batch(endpoint, bucket, key, tmp_file):
    metadata = s3_download_batch(endpoint, bucket, key, tmp_file)
    with open(tmp_file, "rb") as stream:
        return stream.read(), metadata

def s3_verify_batch(endpoint, bucket, key, tmp_file):
    metadata = s3_download_batch(endpoint, bucket, key, tmp_file)
    with open(tmp_file, "rb") as stream:
        return validate_stream(stream, metadata)

def validate_stream(stream, metadata):
    header_line = stream.readline()
    if not header_line or not header_line.endswith(b"\n"):
        raise ValueError("missing final newline")
    header = json.loads(header_line[:-1])
    if not isinstance(header, dict):
        raise ValueError("invalid header")
    prev = header.get("prevBatch")
    prev_hash = header.get("prevHash")
    count = header.get("count")
    if (header.get("type") != "batch-header" or not isinstance(prev_hash, str)
            or not hex_pattern.fullmatch(prev_hash) or type(count) is not int or count < 0
            or (prev is not None and (not isinstance(prev, str) or not path_pattern.fullmatch(prev)))):
        raise ValueError("invalid header")
    hasher = hashlib.sha256(prev_hash.encode("utf-8"))
    seen = 0
    while True:
        line = stream.readline()
        if not line:
            break
        if not line.endswith(b"\n"):
            raise ValueError("missing final newline")
        json.loads(line[:-1])
        hasher.update(line)
        seen += 1
    if seen != count:
        raise ValueError("count mismatch")
    digest = hasher.hexdigest()
    normalized = {k.lower(): str(v).lower() for k, v in (metadata or {}).items()}
    if normalized.get("batchhash") != digest:
        raise ValueError("hash mismatch")
    return prev, prev_hash, digest, count

def validate(data, metadata):
    return validate_stream(io.BytesIO(data), metadata)

def compute_existing_tip_by_instance(existing_keys):
    tips = {}
    for existing_key in existing_keys:
        existing_instance, existing_sequence = parse_batch_path(existing_key)
        candidate = (existing_sequence, existing_key)
        if existing_instance not in tips or candidate > tips[existing_instance]:
            tips[existing_instance] = candidate
    return tips

def _extract_batch_fields(entry):
    if len(entry) == 5:
        _, prev, prev_hash, batch_hash, _ = entry
        return prev, prev_hash, batch_hash
    if len(entry) == 3:
        prev, prev_hash, batch_hash = entry
        return prev, prev_hash, batch_hash
    raise ValueError(f"unexpected batch entry tuple length: {len(entry)}")

def verify_chain(pending, existing_keys=None, head_hash_lookup=None):
    existing_keys = set(existing_keys or ())
    existing_tip_by_instance = compute_existing_tip_by_instance(existing_keys)

    pending_by_instance = {}
    for key, entry in pending.items():
        if key in existing_keys:
            raise RuntimeError(f"pending batch already exists in S3: {key}")
        instance, seq = parse_batch_path(key)
        prev, prev_hash, batch_hash = _extract_batch_fields(entry)
        pending_by_instance.setdefault(instance, []).append((seq, key, prev, prev_hash, batch_hash))

    for instance, items in pending_by_instance.items():
        items.sort(key=lambda item: (item[0], item[1]))
        first_seq, first_key, first_prev, first_prev_hash, first_batch_hash = items[0]

        if instance in existing_tip_by_instance:
            tip_seq, tip_key = existing_tip_by_instance[instance]
            if first_seq <= tip_seq:
                raise RuntimeError(
                    f"broken or forked audit chain: {first_key} (sequence={first_seq}) "
                    f"does not exceed existing tip {tip_key} (sequence={tip_seq})"
                )
            if first_prev is None:
                raise RuntimeError(
                    f"duplicate genesis batch for instance {instance}: "
                    f"{first_key} follows existing S3 tip {tip_key}"
                )
            if first_prev != tip_key:
                raise RuntimeError(
                    f"broken or forked audit chain: {first_key} references {first_prev} "
                    f"instead of existing tip {tip_key}"
                )
            if head_hash_lookup is None:
                raise RuntimeError(f"missing head_hash_lookup for existing tip {tip_key}")
            expected_hash = head_hash_lookup(tip_key)
            if not isinstance(expected_hash, str) or not hex_pattern.fullmatch(expected_hash):
                raise RuntimeError(f"missing or invalid batchhash metadata for predecessor {tip_key}")
            if expected_hash.lower() != first_prev_hash.lower():
                raise RuntimeError(f"broken or forked audit chain: hash mismatch for {first_key}")
        else:
            if first_prev is not None:
                raise RuntimeError(
                    f"broken or forked audit chain: first batch {first_key} for new instance "
                    f"{instance} is not genesis (prev={first_prev})"
                )
            if first_prev_hash != "0" * 64:
                raise RuntimeError(f"invalid genesis hash for {first_key}")

        expected_prev_seq = first_seq
        expected_prev_key = first_key
        expected_prev_hash = first_batch_hash.lower()

        for seq, key, prev, prev_hash, batch_hash in items[1:]:
            if prev is None:
                raise RuntimeError(f"duplicate genesis batch for instance {instance}: {key}")
            if seq <= expected_prev_seq:
                raise RuntimeError(
                    f"non-increasing audit sequence: {key} (sequence={seq}) "
                    f"follows {expected_prev_key} (sequence={expected_prev_seq})"
                )
            if prev != expected_prev_key:
                raise RuntimeError(
                    f"broken or forked audit chain: {key} references {prev} "
                    f"instead of {expected_prev_key}"
                )
            if prev_hash.lower() != expected_prev_hash:
                raise RuntimeError(f"broken or forked audit chain: hash mismatch for {key}")
            expected_prev_seq = seq
            expected_prev_key = key
            expected_prev_hash = batch_hash.lower()

def verify_existing_genesis(existing_keys, fetch_batch):
    existing_keys = set(existing_keys or ())
    if not existing_keys:
        return
    by_instance = {}
    for key in existing_keys:
        instance, seq = parse_batch_path(key)
        by_instance.setdefault(instance, []).append((seq, key))
    for instance in sorted(by_instance):
        items = sorted(by_instance[instance], key=lambda item: (item[0], item[1]))
        _, min_key = items[0]
        raw_bytes, metadata = fetch_batch(min_key)
        try:
            prev, prev_hash, _, _ = validate(raw_bytes, metadata)
        except (ValueError, KeyError, UnicodeError, json.JSONDecodeError) as error:
            raise RuntimeError(f"invalid existing genesis batch {min_key}: {error}") from error
        if prev is not None:
            raise RuntimeError(
                f"missing genesis batch for instance {instance}: "
                f"lowest existing batch {min_key} has prevBatch={prev}"
            )
        if prev_hash != "0" * 64:
            raise RuntimeError(
                f"invalid genesis hash for existing batch {min_key}: prevHash={prev_hash}"
            )
        _, max_key = items[-1]
        if max_key != min_key:
            raw_bytes, metadata = fetch_batch(max_key)
            try:
                validate(raw_bytes, metadata)
            except (ValueError, KeyError, UnicodeError, json.JSONDecodeError) as error:
                raise RuntimeError(f"invalid existing tip batch {max_key}: {error}") from error
        for i in range(1, len(items)):
            prev_seq, prev_key = items[i - 1]
            seq, key = items[i]
            if seq <= prev_seq:
                raise RuntimeError(
                    f"non-increasing audit sequence: {key} (sequence={seq}) "
                    f"follows {prev_key} (sequence={prev_seq})"
                )

def verify_full_bucket(
    existing_keys,
    fetch_batch,
    max_workers=DEFAULT_VERIFY_WORKERS,
    key_sizes=None,
    size_lookup=None,
    tmp_size_limit=None,
):
    if max_workers < 1:
        raise ValueError(f"max_workers must be >= 1, got {max_workers}")
    if tmp_size_limit is None:
        tmp_size_limit = DEFAULT_VERIFY_TMP_SIZE_LIMIT
    budget_bytes, max_single_bytes = compute_verify_byte_limits(tmp_size_limit)

    if key_sizes is None and isinstance(existing_keys, dict) and all(
        v is None or type(v) is int for v in existing_keys.values()
    ):
        key_sizes = existing_keys
    existing_key_set = set(existing_keys or ())
    if not existing_key_set:
        return
    by_instance = {}
    for key in existing_key_set:
        instance, seq = parse_batch_path(key)
        by_instance.setdefault(instance, []).append((seq, key))

    def resolve_size(key):
        size = key_sizes.get(key) if key_sizes is not None else None
        if size is None and size_lookup is not None:
            size = size_lookup(key)
        if size is None:
            return 0
        if type(size) is not int or size < 0:
            raise RuntimeError(f"invalid audit batch size for {key}: {size!r}")
        return size

    ordered_items = []
    for instance in sorted(by_instance):
        items = sorted(by_instance[instance], key=lambda item: (item[0], item[1]))
        for seq, key in items:
            size = resolve_size(key)
            if size > max_single_bytes:
                raise RuntimeError(
                    f"audit batch {key} ({size} bytes) exceeds temporary storage limit "
                    f"({max_single_bytes} bytes usable of {tmp_size_limit} bytes)"
                )
            ordered_items.append((instance, seq, key, size))

    def fetch_and_validate(key):
        try:
            result = fetch_batch(key)
            if len(result) == 4:
                prev, prev_hash, batch_hash, _ = result
            else:
                raw_bytes, metadata = result
                try:
                    prev, prev_hash, batch_hash, _ = validate(raw_bytes, metadata)
                finally:
                    del raw_bytes
        except (ValueError, KeyError, UnicodeError, json.JSONDecodeError) as error:
            raise RuntimeError(f"invalid existing batch {key}: {error}") from error
        return prev, prev_hash, batch_hash

    executor = ThreadPoolExecutor(max_workers=max_workers)
    pending = deque()
    in_flight_bytes = 0
    it = iter(ordered_items)
    next_item = next(it, None)

    def submit_ready():
        nonlocal in_flight_bytes, next_item
        while next_item is not None and len(pending) < max_workers:
            n_inst, n_seq, n_key, n_size = next_item
            # Allow a single batch above budget to run alone when nothing else is in flight.
            if pending and in_flight_bytes + n_size > budget_bytes:
                break
            pending.append((n_inst, n_seq, n_key, n_size, executor.submit(fetch_and_validate, n_key)))
            in_flight_bytes += n_size
            next_item = next(it, None)

    try:
        submit_ready()
        current_instance = None
        expected_prev_seq = None
        expected_prev_key = None
        expected_prev_hash = None
        while pending:
            instance, seq, key, size, future = pending.popleft()
            prev, prev_hash, batch_hash = future.result()
            in_flight_bytes -= size
            submit_ready()
            if instance != current_instance:
                current_instance = instance
                expected_prev_seq = None
                expected_prev_key = None
                expected_prev_hash = None
            if expected_prev_key is None:
                if prev is not None:
                    raise RuntimeError(
                        f"missing genesis batch for instance {instance}: "
                        f"lowest existing batch {key} has prevBatch={prev}"
                    )
                if prev_hash != "0" * 64:
                    raise RuntimeError(
                        f"invalid genesis hash for existing batch {key}: prevHash={prev_hash}"
                    )
            else:
                if prev is None:
                    raise RuntimeError(f"duplicate genesis batch for instance {instance}: {key}")
                if seq <= expected_prev_seq:
                    raise RuntimeError(
                        f"non-increasing audit sequence: {key} (sequence={seq}) "
                        f"follows {expected_prev_key} (sequence={expected_prev_seq})"
                    )
                if prev != expected_prev_key:
                    raise RuntimeError(
                        f"broken or forked audit chain: {key} references {prev} "
                        f"instead of {expected_prev_key}"
                    )
                if prev_hash.lower() != expected_prev_hash:
                    raise RuntimeError(f"broken or forked audit chain: hash mismatch for {key}")
            expected_prev_seq = seq
            expected_prev_key = key
            expected_prev_hash = batch_hash.lower()
    finally:
        executor.shutdown(wait=True, cancel_futures=True)

def main():
    endpoint = os.environ["S3_ENDPOINT"]
    bucket = os.environ["S3_BUCKET"]
    account = os.environ["AZURE_STORAGE_ACCOUNT"]
    blob_endpoint = f"http://azurite.data.svc.cluster.local:10000/{account}"
    verify_full_raw = (os.environ.get("VERIFY_FULL_BUCKET") or "false").strip().lower()
    if verify_full_raw not in ("true", "false"):
        raise ValueError(f"invalid VERIFY_FULL_BUCKET value: {verify_full_raw}")
    verify_full_enabled = verify_full_raw == "true"
    tmp_limit_raw = (os.environ.get("VERIFY_TMP_SIZE_LIMIT") or "").strip()
    verify_tmp_limit = parse_byte_size(tmp_limit_raw) if tmp_limit_raw else DEFAULT_VERIFY_TMP_SIZE_LIMIT

    existing_s3_keys = list_s3_keys(endpoint, bucket)
    with tempfile.TemporaryDirectory() as tmp:
        stage_path = os.path.join(tmp, "batch")
        def fetch_batch(key):
            fd, path = tempfile.mkstemp(prefix="batch-", dir=tmp)
            os.close(fd)
            try:
                return s3_fetch_batch(endpoint, bucket, key, path)
            finally:
                if os.path.exists(path):
                    os.remove(path)
        def verify_batch(key):
            fd, path = tempfile.mkstemp(prefix="batch-", dir=tmp)
            os.close(fd)
            try:
                return s3_verify_batch(endpoint, bucket, key, path)
            finally:
                if os.path.exists(path):
                    os.remove(path)
        def lookup_size(key):
            return s3_head_size(endpoint, bucket, key)
        if existing_s3_keys:
            if verify_full_enabled:
                verify_full_bucket(existing_s3_keys, verify_batch, size_lookup=lookup_size, tmp_size_limit=verify_tmp_limit)
                print(f"Full-bucket audit chain verified ({len(existing_s3_keys)} objects in S3)")
                return
            else:
                verify_existing_genesis(existing_s3_keys, fetch_batch)
            if os.path.exists(stage_path):
                os.remove(stage_path)
        elif verify_full_enabled:
            print("Full-bucket audit chain verified (0 objects in S3)")
            return
        blobs = az(account, blob_endpoint, "list", "--container-name", "audit", "--include", "m", "--num-results", "*")
        candidates = [blob for blob in blobs if path_pattern.fullmatch(blob["name"])
                      and blob["name"] not in existing_s3_keys]
        candidates.sort(key=lambda blob: (*parse_batch_path(blob["name"]), blob["name"]))
        existing_tips = compute_existing_tip_by_instance(existing_s3_keys)
        tip_by_instance = {}
        for instance in {parse_batch_path(blob["name"])[0] for blob in candidates}:
            if instance in existing_tips:
                tip_seq, tip_key = existing_tips[instance]
                tip_hash = s3_head_batchhash(endpoint, bucket, tip_key)
                if not isinstance(tip_hash, str) or not hex_pattern.fullmatch(tip_hash):
                    raise RuntimeError(f"missing or invalid batchhash metadata for predecessor {tip_key}")
                tip_by_instance[instance] = (tip_seq, tip_key, tip_hash)

        copied_count = 0
        for blob in candidates:
            key = blob["name"]
            instance, seq = parse_batch_path(key)
            etag = (blob.get("properties") or {}).get("etag")
            if not etag:
                print("Skipping an unsealed audit blob", file=sys.stderr)
                continue
            # A conditional read prevents copying a blob changed after its metadata was listed.
            download = az_run(account, blob_endpoint, "download", "--container-name", "audit", "--name", key,
                              "--file", stage_path, "--if-match", etag, "--overwrite", "true", allowed=True)
            if download.returncode != 0:
                if os.path.exists(stage_path):
                    os.remove(stage_path)
                if re.search(r"\b(412|ConditionNotMet|PreconditionFailed)\b", download.stderr, re.IGNORECASE):
                    print(f"Warning: skipping audit blob modified during download (ETag mismatch): {key}",
                          file=sys.stderr)
                    continue
                raise RuntimeError(f"command failed: az download (exit {download.returncode})")
            try:
                with open(stage_path, "rb") as stream:
                    prev, prev_hash, batch_hash, count = validate(stream.read(), blob.get("metadata"))
            except (ValueError, KeyError, UnicodeError, json.JSONDecodeError):
                os.remove(stage_path)
                print("Skipping an unsealed audit blob", file=sys.stderr)
                continue
            tip = tip_by_instance.get(instance)
            if tip is None:
                if prev is not None or prev_hash != "0" * 64:
                    raise RuntimeError(f"invalid genesis batch {key}")
            else:
                tip_seq, tip_key, tip_hash = tip
                if seq <= tip_seq or prev != tip_key or prev_hash.lower() != tip_hash.lower():
                    raise RuntimeError(f"broken or forked audit chain: {key} does not extend {tip_key}")
            aws(endpoint, "put-object", "--bucket", bucket, "--key", key, "--body", stage_path,
                "--metadata", f"batchhash={batch_hash}", "--checksum-algorithm", "SHA256",
                "--if-none-match", "*")
            raw_bytes, metadata = s3_fetch_batch(endpoint, bucket, key, stage_path)
            rb_prev, rb_prev_hash, rb_hash, rb_count = validate(raw_bytes, metadata)
            if (rb_prev, rb_prev_hash, rb_hash, rb_count) != (prev, prev_hash, batch_hash, count):
                raise RuntimeError(f"S3 read-back mismatch for {key}")
            tip_by_instance[instance] = (seq, key, batch_hash)
            os.remove(stage_path)
            copied_count += 1

        print(f"Verified {copied_count} newly copied audit batches ({len(existing_s3_keys)} existing in S3)")

if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, KeyError, OSError, UnicodeError) as error:
        print(f"Audit copy failed: {type(error).__name__}: {error}", file=sys.stderr)
        sys.exit(1)
PYTHON
