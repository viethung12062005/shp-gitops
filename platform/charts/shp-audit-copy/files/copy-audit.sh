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
import signal
import subprocess
import sys
import tempfile
import threading
import time

DEFAULT_VERIFY_WORKERS = 4
MAX_LINE_BYTES = 128 * 1024  # above 64 KiB CloudEvent limit plus envelope
MAX_STDERR_BYTES = 4096
# A HEAD or download that fails for transport reasons is tried this many times in total, pausing between tries.
TRANSFER_ATTEMPTS = 3
TRANSFER_RETRY_PAUSE_SECONDS = 1
EXIT_WAIT_SECONDS = 30
ERROR_TEXT_LIMIT = 300
VERIFY_AWS_CONFIG = (
    "[default]\n"
    "s3 =\n"
    "    max_concurrent_requests = 1\n"
    "    multipart_threshold = 10GB\n"
    "    multipart_chunksize = 1MB\n"
)
path_pattern = re.compile(r"v1/\d{4}/\d{2}/\d{2}/\d{2}/([^/]+)-(\d+)\.ndjson\Z")
hex_pattern = re.compile(r"[0-9a-fA-F]{64}\Z")

class TransferError(RuntimeError):
    """A HEAD or download failed, or delivered fewer bytes than S3 reports. Retried; never reported as invalid content."""

class Terminated(RuntimeError):
    """SIGTERM arrived: stop at once, print the summary line, exit non-zero. Never retried."""

# Set by the SIGTERM handler. Live aws s3 cp children are tracked so the handler can stop them.
_terminating = threading.Event()
_children_lock = threading.RLock()
_children = set()

_stats_lock = threading.Lock()
_stats = {"checked": 0, "retried": set()}

def note_checked():
    with _stats_lock:
        _stats["checked"] += 1

def note_retry(key):
    with _stats_lock:
        _stats["retried"].add(key)

def stats_summary():
    with _stats_lock:
        return _stats["checked"], len(_stats["retried"])

def short_text(text, limit=ERROR_TEXT_LIMIT):
    collapsed = " ".join(text.split())
    return collapsed if len(collapsed) <= limit else collapsed[:limit] + "..."

def stderr_detail(text, byte_count=0):
    if text:
        return f": {text}"
    return f": ({byte_count} bytes on stderr)" if byte_count else ""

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
                raise RuntimeError("unexpected S3 audit object key")
            keys.add(key)
        if not listing.get("IsTruncated"):
            break
        token = listing.get("NextContinuationToken")
        if not token:
            raise RuntimeError("truncated S3 listing missing NextContinuationToken")
    return keys

# Permanent HEAD errors: retrying cannot help, so they are raised at once (as a failed HEAD always was before the retry).
ABSENT_PATTERN = re.compile(r"\(404\)|\bNoSuchKey\b|\bNotFound\b|\bNot Found\b")
DENIED_PATTERN = re.compile(r"\(403\)|\bAccessDenied\b|\bForbidden\b")

def s3_head_object(endpoint, bucket, key):
    for attempt in range(1, TRANSFER_ATTEMPTS + 1):
        result = aws(endpoint, "head-object", "--bucket", bucket, "--key", key, allowed=True)
        if result.returncode == 0:
            try:
                info = json.loads(result.stdout)
            except ValueError:
                info = None
            if isinstance(info, dict):
                return info
            detail = "unparseable output"
        else:
            stderr_text = result.stderr or ""
            if ABSENT_PATTERN.search(stderr_text) or DENIED_PATTERN.search(stderr_text):
                reason = "object absent" if ABSENT_PATTERN.search(stderr_text) else "access denied"
                raise RuntimeError(
                    f"command failed: aws s3api head-object for {key}: {reason}{stderr_detail(short_text(stderr_text))}"
                )
            detail = f"exit {result.returncode}{stderr_detail(short_text(stderr_text))}"
        if attempt == TRANSFER_ATTEMPTS:
            raise TransferError(f"head-object for {key} failed after {attempt} attempts: {detail}")
        if _terminating.is_set():
            raise Terminated(f"SIGTERM received; head-object for {key} not retried")
        note_retry(key)
        time.sleep(TRANSFER_RETRY_PAUSE_SECONDS)

def s3_head_metadata(endpoint, bucket, key):
    return s3_head_object(endpoint, bucket, key).get("Metadata") or {}

def s3_head_batchhash(endpoint, bucket, key):
    metadata = s3_head_metadata(endpoint, bucket, key)
    normalized = {k.lower(): str(v).lower() for k, v in metadata.items()}
    return normalized.get("batchhash")

def s3_download_batch(endpoint, bucket, key, tmp_file):
    stdout = aws(endpoint, "get-object", "--bucket", bucket, "--key", key, tmp_file).stdout
    info = json.loads(stdout) if stdout.strip() else {}
    metadata = info.get("Metadata")
    if not metadata:
        metadata = s3_head_metadata(endpoint, bucket, key)
    return metadata

def s3_fetch_batch(endpoint, bucket, key, tmp_file):
    metadata = s3_download_batch(endpoint, bucket, key, tmp_file)
    with open(tmp_file, "rb") as stream:
        return stream.read(), metadata

def _fetch_batch_once(endpoint, bucket, key, tmp_file):
    result = aws(endpoint, "get-object", "--bucket", bucket, "--key", key, tmp_file, allowed=True)
    failed = result.returncode != 0
    info = json.loads(result.stdout) if not failed and result.stdout.strip() else {}
    if failed or _content_length(info) is None or not info.get("Metadata"):
        # No usable answer from get-object: S3's HEAD gives the length and the metadata.
        info = s3_head_object(endpoint, bucket, key)
    expected = _content_length(info)
    if expected is None:
        # Permanent: a retry cannot make S3 report a length.
        raise RuntimeError(f"command failed: no ContentLength for {key}; the download length cannot be checked")
    received = os.path.getsize(tmp_file)
    exit_text = f"exit {result.returncode}{stderr_detail(short_text(result.stderr or ''))}" if failed else ""
    if received != expected:
        raise TransferError(f"aws s3api get-object for {key} delivered {received} of {expected} bytes"
                            + (f", {exit_text}" if failed else ""))
    with open(tmp_file, "rb") as stream:
        raw = stream.read()
    metadata = info.get("Metadata") or {}
    if failed:
        try:
            validate(raw, metadata)
        except (ValueError, KeyError, UnicodeError):
            # Every byte arrived and the content is wrong: the caller reports it once, never as a transfer error.
            return raw, metadata
        raise TransferError(f"aws s3api get-object for {key} {exit_text}")
    return raw, metadata

def s3_fetch_batch_bounded(endpoint, bucket, key, tmp_file):
    # Used by verify_existing_genesis only. An interrupted or short download is retried (TRANSFER_ATTEMPTS in total);
    # a complete download is returned unchanged, so a content error is raised once, by the caller, and never retried.
    for attempt in range(1, TRANSFER_ATTEMPTS + 1):
        try:
            return _fetch_batch_once(endpoint, bucket, key, tmp_file)
        except TransferError as error:
            if attempt == TRANSFER_ATTEMPTS:
                raise TransferError(f"transfer failed for {key} after {attempt} attempts: {error}") from error
            if _terminating.is_set():
                raise Terminated(f"SIGTERM received; {key} not retried") from error
            note_retry(key)
            time.sleep(TRANSFER_RETRY_PAUSE_SECONDS)

def write_verify_aws_config(directory):
    path = os.path.join(directory, "aws-verify.conf")
    content = VERIFY_AWS_CONFIG
    profile = (os.environ.get("AWS_PROFILE") or "").strip()
    if profile and profile != "default":
        content += (
            f"\n[profile {profile}]\n"
            "s3 =\n"
            "    max_concurrent_requests = 1\n"
            "    multipart_threshold = 10GB\n"
            "    multipart_chunksize = 1MB\n"
        )
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as cfg:
        cfg.write(content)
    return path

def _drain_stderr(pipe, state, limit=MAX_STDERR_BYTES):
    captured = 0
    try:
        while True:
            chunk = pipe.read(4096)
            if not chunk:
                break
            state["bytes"] += len(chunk)
            if captured < limit:
                take = chunk[:limit - captured]
                state["chunks"].append(take)
                captured += len(take)
    finally:
        pipe.close()

def s3_open_stream(endpoint, bucket, key, aws_config_file=None):
    env = None
    if aws_config_file:
        env = dict(os.environ)
        env["AWS_CONFIG_FILE"] = aws_config_file
    with _children_lock:
        if _terminating.is_set():
            raise Terminated("SIGTERM received; no new aws s3 cp started")
        proc = subprocess.Popen(
            ["aws", "--endpoint-url", endpoint, "s3", "cp", f"s3://{bucket}/{key}", "-", "--only-show-errors"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=65536,
            env=env,
        )
        _children.add(proc)
    return proc

class _CountingReader:
    """Wraps the download pipe: counts bytes and records whether the stream ended (a short final read)."""

    def __init__(self, raw):
        self._raw = raw
        self.received = 0
        self.ended = False

    def readline(self, size=-1):
        line = self._raw.readline(size)
        self.received += len(line)
        if not line or (not line.endswith(b"\n") and (size < 0 or len(line) < size)):
            self.ended = True
        return line

def _stop_process(proc):
    # Stop a child we no longer need. Its exit status is not evidence of anything once we stopped it.
    if proc.poll() is None:
        try:
            proc.terminate()
        except OSError:
            pass
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            try:
                proc.kill()
            except OSError:
                pass
            proc.wait()

def _wait_for_exit(proc):
    try:
        return proc.wait(timeout=EXIT_WAIT_SECONDS)
    except subprocess.TimeoutExpired:
        _stop_process(proc)
        raise TransferError(f"aws s3 cp did not exit within {EXIT_WAIT_SECONDS}s after its output ended")

def _content_length(info):
    value = info.get("ContentLength")
    if isinstance(value, int) and not isinstance(value, bool) and value >= 0:
        return value
    return None

def _stream_batch_once(bucket, key, metadata, expected, endpoint, aws_config_file):
    proc = s3_open_stream(endpoint, bucket, key, aws_config_file=aws_config_file)
    stderr_state = {"bytes": 0, "chunks": []}
    stderr_thread = None
    thread_started = False
    reader = None
    content_error = None
    result = None
    returncode = None
    stopped_early = False
    try:
        stderr_thread = threading.Thread(
            target=_drain_stderr,
            args=(proc.stderr, stderr_state),
            daemon=True,
        )
        stderr_thread.start()
        thread_started = True
        reader = _CountingReader(proc.stdout)
        try:
            result = validate_stream(reader, metadata)
        except ValueError as error:
            content_error = error
        if content_error is not None and not reader.ended:
            # The content is wrong while bytes are still arriving: stop the download. Its exit status is ignored.
            stopped_early = True
            _stop_process(proc)
        else:
            returncode = _wait_for_exit(proc)
    finally:
        if proc.stdout is not None:
            try:
                proc.stdout.close()
            except OSError:
                pass
        if not thread_started and proc.stderr is not None:
            try:
                proc.stderr.close()
            except OSError:
                pass
        _stop_process(proc)
        with _children_lock:
            _children.discard(proc)
        if thread_started:
            stderr_thread.join(timeout=5)
    if thread_started and stderr_thread.is_alive():
        raise RuntimeError("command failed: aws s3 cp stderr did not close")
    if _terminating.is_set():
        raise Terminated("SIGTERM received; download stopped")
    stderr_bytes = stderr_state["bytes"]
    stderr_text = short_text(b"".join(stderr_state["chunks"]).decode("utf-8", errors="replace"))
    received = reader.received if reader is not None else 0
    expected_text = "unknown" if expected is None else str(expected)
    if stopped_early:
        raise content_error
    if content_error is not None and expected is not None and received >= expected:
        # Every byte arrived and the content is wrong: invalid, reported at once, never retried.
        # The exit status of aws does not change this.
        raise content_error
    if returncode != 0:
        raise TransferError(
            f"aws s3 cp exit {returncode}, received {received} of {expected_text} bytes"
            f"{stderr_detail(stderr_text, stderr_bytes)}"
        )
    if expected is not None and received < expected:
        raise TransferError(
            f"aws s3 cp delivered {received} of {expected} bytes{stderr_detail(stderr_text, stderr_bytes)}"
        )
    if content_error is not None:
        # All bytes arrived and the content is still wrong: invalid, reported at once, never retried.
        raise content_error
    if stderr_bytes > 0:
        raise RuntimeError(f"command failed: aws s3 cp stderr: {stderr_text or f'({stderr_bytes} bytes on stderr)'}")
    return result

def s3_verify_batch(endpoint, bucket, key, aws_config_file=None):
    info = s3_head_object(endpoint, bucket, key)
    metadata = info.get("Metadata") or {}
    expected = _content_length(info)
    if expected is None:
        # Without a declared length a short download cannot be told from a complete one: fail closed.
        raise TransferError(f"head-object for {key} returned no ContentLength; the download length cannot be checked")
    owned_tmp_dir = None
    if aws_config_file is None:
        owned_tmp_dir = tempfile.TemporaryDirectory(prefix="audit-aws-")
    try:
        if aws_config_file is None:
            aws_config_file = write_verify_aws_config(owned_tmp_dir.name)
        for attempt in range(1, TRANSFER_ATTEMPTS + 1):
            try:
                return _stream_batch_once(bucket, key, metadata, expected, endpoint, aws_config_file)
            except TransferError as error:
                if attempt == TRANSFER_ATTEMPTS:
                    raise TransferError(f"transfer failed for {key} after {attempt} attempts: {error}") from error
                if _terminating.is_set():
                    raise Terminated(f"SIGTERM received; {key} not retried") from error
                note_retry(key)
                time.sleep(TRANSFER_RETRY_PAUSE_SECONDS)
    finally:
        if owned_tmp_dir is not None:
            owned_tmp_dir.cleanup()

def _readline_bounded(stream, max_line_bytes=MAX_LINE_BYTES):
    if max_line_bytes is None:
        line = stream.readline()
        if not line:
            return b""
        if not line.endswith(b"\n"):
            raise ValueError("missing final newline")
        return line
    line = stream.readline(max_line_bytes + 1)
    if not line:
        return b""
    if len(line) > max_line_bytes:
        raise ValueError(f"line exceeds maximum length ({max_line_bytes} bytes)")
    if not line.endswith(b"\n"):
        raise ValueError("missing final newline")
    return line

def validate_stream(stream, metadata, max_line_bytes=MAX_LINE_BYTES):
    header_line = _readline_bounded(stream, max_line_bytes)
    if not header_line:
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
        line = _readline_bounded(stream, max_line_bytes)
        if not line:
            break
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

def validate(data, metadata, max_line_bytes=None):
    return validate_stream(io.BytesIO(data), metadata, max_line_bytes=max_line_bytes)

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
        note_checked()
        _, max_key = items[-1]
        if max_key != min_key:
            raw_bytes, metadata = fetch_batch(max_key)
            try:
                validate(raw_bytes, metadata)
            except (ValueError, KeyError, UnicodeError, json.JSONDecodeError) as error:
                raise RuntimeError(f"invalid existing tip batch {max_key}: {error}") from error
            note_checked()
        for i in range(1, len(items)):
            prev_seq, prev_key = items[i - 1]
            seq, key = items[i]
            if seq <= prev_seq:
                raise RuntimeError(
                    f"non-increasing audit sequence: {key} (sequence={seq}) "
                    f"follows {prev_key} (sequence={prev_seq})"
                )

def verify_full_bucket(existing_keys, fetch_batch, max_workers=DEFAULT_VERIFY_WORKERS):
    if max_workers < 1:
        raise ValueError(f"max_workers must be >= 1, got {max_workers}")
    existing_key_set = set(existing_keys or ())
    if not existing_key_set:
        return
    by_instance = {}
    for key in existing_key_set:
        instance, seq = parse_batch_path(key)
        by_instance.setdefault(instance, []).append((seq, key))

    ordered_items = []
    for instance in sorted(by_instance):
        items = sorted(by_instance[instance], key=lambda item: (item[0], item[1]))
        for seq, key in items:
            ordered_items.append((instance, seq, key))

    def fetch_and_validate(key):
        try:
            result = fetch_batch(key)
            if len(result) == 4:
                prev, prev_hash, batch_hash, _ = result
            else:
                raw_bytes, metadata = result
                try:
                    prev, prev_hash, batch_hash, _ = validate(raw_bytes, metadata, max_line_bytes=MAX_LINE_BYTES)
                finally:
                    del raw_bytes
        except (ValueError, KeyError, UnicodeError, json.JSONDecodeError) as error:
            raise RuntimeError(f"invalid existing batch {key}: {error}") from error
        return prev, prev_hash, batch_hash

    executor = ThreadPoolExecutor(max_workers=max_workers)
    pending = deque()
    it = iter(ordered_items)
    try:
        for _ in range(max_workers):
            item = next(it, None)
            if item is None:
                break
            instance, seq, key = item
            pending.append((instance, seq, key, executor.submit(fetch_and_validate, key)))
        current_instance = None
        expected_prev_seq = None
        expected_prev_key = None
        expected_prev_hash = None
        while pending:
            instance, seq, key, future = pending.popleft()
            prev, prev_hash, batch_hash = future.result()
            next_item = next(it, None)
            if next_item is not None:
                n_inst, n_seq, n_key = next_item
                pending.append((n_inst, n_seq, n_key, executor.submit(fetch_and_validate, n_key)))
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
            note_checked()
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

    existing_s3_keys = list_s3_keys(endpoint, bucket)
    with tempfile.TemporaryDirectory() as tmp:
        stage_path = os.path.join(tmp, "batch")
        def fetch_batch(key):
            fd, path = tempfile.mkstemp(prefix="batch-", dir=tmp)
            os.close(fd)
            try:
                return s3_fetch_batch_bounded(endpoint, bucket, key, path)
            finally:
                if os.path.exists(path):
                    os.remove(path)
        verify_aws_config = None
        if existing_s3_keys and verify_full_enabled:
            verify_aws_config = write_verify_aws_config(tmp)
        def verify_batch(key):
            return s3_verify_batch(endpoint, bucket, key, aws_config_file=verify_aws_config)
        if existing_s3_keys:
            if verify_full_enabled:
                verify_full_bucket(existing_s3_keys, verify_batch)
                print(f"Full-bucket audit chain verified ({len(existing_s3_keys)} objects in S3); "
                      f"keys retried after transfer errors: {stats_summary()[1]}")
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
            note_checked()

        print(f"Verified {copied_count} newly copied audit batches ({len(existing_s3_keys)} existing in S3); "
              f"keys retried after transfer errors: {stats_summary()[1]}")

def _on_sigterm(signum, frame):
    # Stop the aws children (they would otherwise run on after this process exits), then unwind to the summary line.
    with _children_lock:
        _terminating.set()
        children = list(_children)
    for child in children:
        try:
            child.terminate()
        except OSError:
            pass
    raise Terminated("SIGTERM received; verification stopped")

if __name__ == "__main__":
    signal.signal(signal.SIGTERM, _on_sigterm)
    try:
        main()
    except (RuntimeError, ValueError, KeyError, OSError, UnicodeError) as error:
        checked, retried = stats_summary()
        print(f"Audit copy failed: {type(error).__name__}: {error} "
              f"(batches checked so far: {checked}; keys retried after transfer errors: {retried})", file=sys.stderr)
        sys.exit(1)
PYTHON
