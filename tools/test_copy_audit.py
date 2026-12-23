#!/usr/bin/env python3
"""Behaviour tests for the audit-copy verify path: transfer errors versus invalid content (OBS-13).

Runs the real copy-audit.sh in full-bucket verify mode with a fake `aws` first on PATH. The fake reads
its behaviour per case (plan.json) and counts its calls, so each test can assert how many attempts ran.
Usage: python3 -I tools/test_copy_audit.py [path/to/copy-audit.sh]
"""
import hashlib
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_SCRIPT = ROOT / "platform/charts/shp-audit-copy/files/copy-audit.sh"
KEY = "v1/2026/12/22/15/audit-1.ndjson"
KEYS_FOUR = [f"v1/2026/12/22/15/{name}-1.ndjson" for name in ("alpha", "bravo", "charlie", "delta")]
ZERO = "0" * 64

FAKE_AWS = r'''#!/usr/bin/env python3
# Fake aws for tools/test_copy_audit.py. Behaviour comes from plan.json in FAKE_AWS_CASE.
import fcntl, json, os, signal, sys, time

case = os.environ["FAKE_AWS_CASE"]

def load(name):
    with open(os.path.join(case, name), encoding="utf-8") as f:
        return json.load(f)

def next_step(counter, plan_key):
    # Parallel workers call this concurrently: the call counter is updated under a lock.
    path = os.path.join(case, counter)
    with open(os.path.join(case, "lock"), "a+", encoding="utf-8") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        count = 0
        if os.path.exists(path):
            with open(path, encoding="utf-8") as f:
                count = int(f.read() or 0)
        with open(path, "w", encoding="utf-8") as f:
            f.write(str(count + 1))
        fcntl.flock(lock, fcntl.LOCK_UN)
    plan = load("plan.json")[plan_key]
    return plan[min(count, len(plan) - 1)]

args = sys.argv[1:]
if len(args) < 3 or args[0] != "--endpoint-url":
    sys.stderr.write("fake aws: unexpected arguments\n")
    sys.exit(2)
rest = args[2:]
if rest[0] == "s3api" and rest[1] == "list-objects-v2":
    sys.stdout.write(json.dumps({"Contents": [{"Key": k} for k in load("keys.json")], "IsTruncated": False}))
    sys.exit(0)
if rest[0] == "s3api" and rest[1] == "head-object":
    step = next_step("head.count", "head")
    if step["rc"]:
        sys.stderr.write(step.get("stderr", ""))
        sys.exit(step["rc"])
    sys.stdout.write(json.dumps(load("head.json")))
    sys.exit(0)
if rest[0] == "s3api" and rest[1] == "get-object":
    # The 10-minute verify path: body to the output file (rest[6]), answer to stdout.
    step = next_step("get.count", "get")
    with open(os.path.join(case, step["file"]), "rb") as f:
        data = f.read()
    if step.get("cut") is not None:
        data = data[: int(len(data) * step["cut"])]
    with open(rest[6], "wb") as f:
        f.write(data)
    if step["rc"]:
        sys.stderr.write(step.get("stderr", ""))
        sys.exit(step["rc"])
    sys.stdout.write(json.dumps(load("get.json")))
    sys.exit(0)
if rest[0] == "s3" and rest[1] == "cp" and rest[3] == "-":
    step = next_step("cp.count", "cp")
    if step.get("hang"):
        # Stands in for a slow download: record the pid so the test can check the process is gone, then wait.
        with open(os.path.join(case, "aws.pid"), "w", encoding="utf-8") as f:
            f.write(str(os.getpid()))
        time.sleep(600)
    with open(os.path.join(case, step["file"]), "rb") as f:
        data = f.read()
    if step.get("cut") is not None:
        data = data[: int(len(data) * step["cut"])]
    code = step["rc"]
    try:
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()
    except BrokenPipeError:
        sys.stderr.write("fake aws: broken pipe\n")
        code = 1
    if step.get("kill"):
        # Killed by a signal after writing its bytes: the exit status is -SIGKILL, not a code.
        os.kill(os.getpid(), signal.SIGKILL)
    if step.get("stderr"):
        sys.stderr.write(step["stderr"])
        sys.stderr.flush()
    sys.exit(code)
sys.stderr.write("fake aws: unsupported call\n")
sys.exit(2)
'''

def make_events():
    return [json.dumps({"ts": "2026-12-22T15:00:00Z", "seq": i, "action": "READ_PATIENT"}).encode() + b"\n"
            for i in range(3)]

EVENTS = make_events()
HEADER = json.dumps({"type": "batch-header", "prevBatch": None, "prevHash": ZERO, "count": len(EVENTS)}).encode() + b"\n"
GOOD = HEADER + b"".join(EVENTS)
DIGEST = hashlib.sha256(ZERO.encode("utf-8") + b"".join(EVENTS)).hexdigest()
CHANGED = GOOD.replace(b"READ_PATIENT", b"READ_PATIENX", 1)  # same length, different content
# One more event line after the declared count: the object is longer than its HEAD length, and its content is wrong.
EXTRA_EVENT = json.dumps({"ts": "2026-12-22T15:00:01Z", "seq": 3, "action": "READ_PATIENT"}).encode() + b"\n"
KEY_TWO = "v1/2026/12/22/15/audit-2.ndjson"  # a second batch of the same instance: the tip of the 10-minute verify
# Stored object that is shorter than the batch it claims (one event dropped); its HEAD length matches the short body.
SHORT_OBJECT = HEADER + b"".join(EVENTS[:-1])
# Valid JSON lines up to a bad line near the start, then ~3.6 MB more: the copy must stop early.
BIG = HEADER + b'{"broken\n' + b"".join(EVENTS) * 20000

def step(file="good", rc=0, cut=None, stderr="", **extra):
    return {"file": file, "rc": rc, "cut": cut, "stderr": stderr, **extra}

HEAD_OK = {"rc": 0}
HEAD_404 = {"rc": 1, "stderr": "An error occurred (404) when calling the HeadObject operation: Not Found"}
HEAD_403 = {"rc": 1, "stderr": "An error occurred (403) when calling the HeadObject operation: Forbidden"}
FINAL_NONE = "(batches checked so far: 0; keys retried after transfer errors: 0)"
FINAL_ONE_RETRY = "(batches checked so far: 0; keys retried after transfer errors: 1)"

CASES = [
    {"name": "valid batch passes with no retry",
     "plan": {"cp": [step()]}, "rc": 0, "cp": 1, "head": 1,
     "final": "keys retried after transfer errors: 0"},
    {"name": "download cut once then good passes after one retry",
     "plan": {"cp": [step(cut=0.5, rc=1, stderr="connection reset by peer"), step()]},
     "rc": 0, "cp": 2, "head": 1,
     "final": "keys retried after transfer errors: 1"},
    {"name": "download cut every time is a transfer error, not invalid content",
     "plan": {"cp": [step(cut=0.5, rc=1, stderr="connection reset by peer")]},
     "rc": 1, "cp": 3, "head": 1,
     "contains": ["TransferError", "after 3 attempts", "exit 1", "connection reset by peer"],
     "absent": ["invalid existing batch"],
     "final": FINAL_ONE_RETRY},
    {"name": "empty body with exit 1 is a transfer error",
     "plan": {"cp": [step(cut=0.0, rc=1, stderr="403 Forbidden")]},
     "rc": 1, "cp": 3, "head": 1,
     "contains": ["TransferError", "received 0 of", "403 Forbidden"],
     "absent": ["invalid existing batch"],
     "final": FINAL_ONE_RETRY},
    {"name": "exit 0 with a short body is a transfer error",
     "plan": {"cp": [step(cut=0.5, rc=0)]},
     "rc": 1, "cp": 3, "head": 1,
     "contains": ["TransferError", "delivered"],
     "absent": ["invalid existing batch"],
     "final": FINAL_ONE_RETRY},
    {"name": "aws killed by a signal is a transfer error, retried",
     "plan": {"cp": [step(cut=0.5, kill=True)]},
     "rc": 1, "cp": 3, "head": 1,
     "contains": ["TransferError", "exit -9", "after 3 attempts"],
     "absent": ["invalid existing batch"],
     "final": FINAL_ONE_RETRY},
    {"name": "exit 0 with stderr on a good batch is refused, not retried (unchanged behaviour)",
     "plan": {"cp": [step(stderr="warning: slow network")]},
     "rc": 1, "cp": 1, "head": 1,
     "contains": ["aws s3 cp stderr", "warning: slow network"],
     "absent": ["TransferError"],
     "final": FINAL_NONE},
    {"name": "full length without final newline is invalid, one attempt",
     "files": {"good": GOOD[:-1]},
     "plan": {"cp": [step()]}, "rc": 1, "cp": 1, "head": 1,
     "contains": ["invalid existing batch", "missing final newline"],
     "absent": ["TransferError"],
     "final": FINAL_NONE},
    {"name": "short stored object whose HEAD length matches is invalid, one attempt",
     "files": {"good": SHORT_OBJECT},
     "plan": {"cp": [step()]}, "rc": 1, "cp": 1, "head": 1,
     "contains": ["invalid existing batch", "count mismatch"],
     "absent": ["TransferError"],
     "final": FINAL_NONE},
    {"name": "changed content with full length is invalid, one attempt",
     "files": {"good": CHANGED},
     "plan": {"cp": [step()]}, "rc": 1, "cp": 1, "head": 1,
     "contains": ["invalid existing batch", "hash mismatch"],
     "absent": ["TransferError"],
     "final": FINAL_NONE},
    {"name": "full bytes, bad hash and exit 1 is one attempt and the content error",
     "files": {"good": CHANGED},
     "plan": {"cp": [step(rc=1, stderr="simulated exit after full body")]}, "rc": 1, "cp": 1, "head": 1,
     "contains": ["invalid existing batch", "hash mismatch"],
     "absent": ["TransferError"],
     "final": FINAL_NONE},
    {"name": "stderr noise on a cut download is shortened and not reported as invalid",
     "plan": {"cp": [step(cut=0.5, rc=1, stderr="noise" * 200 + "reset")]},
     "rc": 1, "cp": 3, "head": 1,
     "contains": ["TransferError", "..."],
     "absent": ["invalid existing batch", "noise" * 100],
     "final": FINAL_ONE_RETRY},
    {"name": "stopping at bad content ignores the exit status of the stopped download",
     "files": {"good": BIG},
     "plan": {"cp": [step()]}, "rc": 1, "cp": 1, "head": 1,
     "contains": ["invalid existing batch"],
     "absent": ["TransferError"],
     "final": FINAL_NONE},
    {"name": "HEAD declaring more bytes than arrive is a transfer error",
     "content_length": len(GOOD) + 10,
     "plan": {"cp": [step()]}, "rc": 1, "cp": 3, "head": 1,
     "contains": ["TransferError", "delivered"],
     "absent": ["invalid existing batch"],
     "final": FINAL_ONE_RETRY},
    {"name": "HEAD without ContentLength is a transfer error (fail closed), no download",
     "no_content_length": True,
     "plan": {"cp": [step()]}, "rc": 1, "cp": 0, "head": 1,
     "contains": ["TransferError", "ContentLength"],
     "absent": ["invalid existing batch"],
     "final": FINAL_NONE},
    {"name": "HEAD failing once is retried",
     "plan": {"cp": [step()], "head": [{"rc": 1, "stderr": "Could not connect to the endpoint URL"}, HEAD_OK]},
     "rc": 0, "cp": 1, "head": 2,
     "final": "keys retried after transfer errors: 1"},
    {"name": "HEAD failing every time is a transfer error",
     "plan": {"cp": [step()], "head": [{"rc": 1, "stderr": "Could not connect to the endpoint URL"}]},
     "rc": 1, "cp": 0, "head": 3,
     "contains": ["TransferError", "head-object", "after 3 attempts", "Could not connect"],
     "final": FINAL_ONE_RETRY},
    {"name": "HEAD 404 (object absent) is permanent: one attempt, no retry",
     "plan": {"cp": [step()], "head": [HEAD_404]},
     "rc": 1, "cp": 0, "head": 1,
     "contains": ["object absent", "head-object"],
     "absent": ["TransferError", "after 3 attempts"],
     "final": FINAL_NONE},
    {"name": "HEAD 403 (access denied) is permanent: one attempt, no retry",
     "plan": {"cp": [step()], "head": [HEAD_403]},
     "rc": 1, "cp": 0, "head": 1,
     "contains": ["access denied", "head-object"],
     "absent": ["TransferError", "after 3 attempts"],
     "final": FINAL_NONE},
    {"name": "several workers: four batches in parallel all pass",
     "keys": KEYS_FOUR,
     "plan": {"cp": [step()]}, "rc": 0, "cp": 4, "head": 4,
     "contains": ["Full-bucket audit chain verified (4 objects in S3)"],
     "final": "keys retried after transfer errors: 0"},
    {"name": "several workers: one of four downloads is cut once and retried",
     "keys": KEYS_FOUR,
     "plan": {"cp": [step(cut=0.5, rc=1, stderr="connection reset by peer"), step()]},
     "rc": 0, "cp": 5, "head": 4,
     "final": "keys retried after transfer errors: 1"},
    {"name": "object longer than its HEAD with wrong content and exit 1 is invalid, one attempt",
     "files": {"good": CHANGED + EXTRA_EVENT}, "content_length": len(GOOD),
     "plan": {"cp": [step(rc=1, stderr="simulated exit after full body")]}, "rc": 1, "cp": 1, "head": 1,
     "contains": ["invalid existing batch", "count mismatch"],
     "absent": ["TransferError"],
     "final": FINAL_NONE},
    # 10-minute verify (VERIFY_FULL_BUCKET=false): genesis and tip are fetched with get-object, not cp.
    {"name": "10-minute verify: valid batch passes with no retry",
     "verify_full": False,
     "plan": {"get": [step()]}, "rc": 0, "get": 1, "cp": 0, "head": 0,
     "contains": ["Verified 0 newly copied audit batches (1 existing in S3)"],
     "final": "keys retried after transfer errors: 0"},
    {"name": "10-minute verify: download cut once then good passes after one retry",
     "verify_full": False,
     "plan": {"get": [step(cut=0.5), step()]}, "rc": 0, "get": 2, "cp": 0, "head": 0,
     "final": "keys retried after transfer errors: 1"},
    {"name": "10-minute verify: download cut every time is a transfer error, not invalid content",
     "verify_full": False,
     "plan": {"get": [step(cut=0.5, rc=1, stderr="connection reset by peer")]},
     "rc": 1, "get": 3, "cp": 0, "head": 3,
     "contains": ["TransferError", "after 3 attempts", "exit 1", "connection reset by peer"],
     "absent": ["invalid existing"],
     "final": FINAL_ONE_RETRY},
    {"name": "10-minute verify: exit 0 with a short body is a transfer error, retried",
     "verify_full": False,
     "plan": {"get": [step(cut=0.5, rc=0)]},
     "rc": 1, "get": 3, "cp": 0, "head": 0,
     "contains": ["TransferError", "delivered"],
     "absent": ["invalid existing"],
     "final": FINAL_ONE_RETRY},
    {"name": "10-minute verify: full length with exit 1 and good content is a transfer error, retried",
     "verify_full": False,
     "plan": {"get": [step(rc=1, stderr="simulated exit after full body")]},
     "rc": 1, "get": 3, "cp": 0, "head": 3,
     "contains": ["TransferError", "after 3 attempts", "simulated exit after full body"],
     "absent": ["invalid existing"],
     "final": FINAL_ONE_RETRY},
    {"name": "10-minute verify: genesis with full bytes and bad hash is one attempt and invalid",
     "verify_full": False, "files": {"good": CHANGED},
     "plan": {"get": [step()]}, "rc": 1, "get": 1, "cp": 0, "head": 0,
     "contains": ["invalid existing genesis batch", "hash mismatch"],
     "absent": ["TransferError"],
     "final": FINAL_NONE},
    {"name": "10-minute verify: genesis with full bytes, bad hash and exit 1 is one attempt and invalid",
     "verify_full": False, "files": {"good": CHANGED},
     "plan": {"get": [step(rc=1, stderr="simulated exit after full body")]}, "rc": 1, "get": 1, "cp": 0, "head": 1,
     "contains": ["invalid existing genesis batch", "hash mismatch"],
     "absent": ["TransferError"],
     "final": FINAL_NONE},
    {"name": "10-minute verify: tip cut every time is a transfer error, not invalid content",
     "verify_full": False, "keys": [KEY, KEY_TWO],
     "plan": {"get": [step(), step(cut=0.5, rc=1, stderr="connection reset by peer")]},
     "rc": 1, "get": 4, "cp": 0, "head": 3,
     "contains": ["TransferError", "after 3 attempts", "connection reset by peer"],
     "absent": ["invalid existing"],
     "final": "(batches checked so far: 1; keys retried after transfer errors: 1)"},
    {"name": "10-minute verify: tip with full bytes and bad hash is one attempt and invalid",
     "verify_full": False, "keys": [KEY, KEY_TWO], "files": {"good": GOOD, "bad": CHANGED},
     "plan": {"get": [step(file="good"), step(file="bad")]}, "rc": 1, "get": 2, "cp": 0, "head": 0,
     "contains": ["invalid existing tip batch", KEY_TWO, "hash mismatch"],
     "absent": ["TransferError"],
     "final": "(batches checked so far: 1; keys retried after transfer errors: 0)"},
    {"name": "10-minute verify: HEAD without ContentLength is refused at once, no retry",
     "verify_full": False, "no_content_length": True,
     "plan": {"get": [step()]}, "rc": 1, "get": 1, "cp": 0, "head": 1,
     "contains": ["no ContentLength"],
     "absent": ["TransferError", "invalid existing"],
     "final": FINAL_NONE},
]

def last_line(text):
    lines = [line for line in text.splitlines() if line.strip()]
    return lines[-1] if lines else ""

def count_file(case_dir, name):
    path = case_dir / name
    return int(path.read_text(encoding="utf-8") or 0) if path.exists() else 0

def write_case_dir(work, files, head, keys, plan):
    case_dir = Path(tempfile.mkdtemp(dir=work))
    for name, data in files.items():
        (case_dir / name).write_bytes(data)
    (case_dir / "head.json").write_text(json.dumps(head), encoding="utf-8")
    # get-object answers with the same length and metadata as HEAD.
    (case_dir / "get.json").write_text(json.dumps(head), encoding="utf-8")
    (case_dir / "keys.json").write_text(json.dumps(keys), encoding="utf-8")
    # Calls the case does not script succeed.
    (case_dir / "plan.json").write_text(json.dumps({"head": [HEAD_OK], **plan}), encoding="utf-8")
    return case_dir

def make_env(bin_dir, case_dir, verify_full=True):
    env = dict(os.environ)
    env.update({
        "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}",
        "S3_ENDPOINT": "http://fake-s3.invalid:9000",
        "S3_BUCKET": "audit",
        "AZURE_STORAGE_ACCOUNT": "acct",
        "VERIFY_FULL_BUCKET": "true" if verify_full else "false",
        "FAKE_AWS_CASE": str(case_dir),
    })
    return env

def run_case(case, script, bin_dir, work):
    files = case.get("files", {"good": GOOD})
    head = {"Metadata": {"batchhash": DIGEST}}
    if not case.get("no_content_length"):
        head["ContentLength"] = case.get("content_length", len(files["good"]))
    case_dir = write_case_dir(work, files, head, case.get("keys", [KEY]), case["plan"])
    proc = subprocess.run(["bash", str(script)], env=make_env(bin_dir, case_dir, case.get("verify_full", True)),
                          capture_output=True, text=True, timeout=120)
    problems = []
    if proc.returncode != case["rc"]:
        problems.append(f"exit {proc.returncode}, expected {case['rc']}")
    output = proc.stdout + proc.stderr
    for text in case.get("contains", []):
        if text not in output:
            problems.append(f"output lacks {text!r}")
    for text in case.get("absent", []):
        if text in output:
            problems.append(f"output has forbidden {text[:40]!r}")
    cp_calls = count_file(case_dir, "cp.count")
    head_calls = count_file(case_dir, "head.count")
    get_calls = count_file(case_dir, "get.count")
    if cp_calls != case["cp"]:
        problems.append(f"aws s3 cp ran {cp_calls} times, expected {case['cp']}")
    if head_calls != case["head"]:
        problems.append(f"aws s3api head-object ran {head_calls} times, expected {case['head']}")
    if get_calls != case.get("get", 0):
        problems.append(f"aws s3api get-object ran {get_calls} times, expected {case.get('get', 0)}")
    final = last_line(proc.stdout if proc.returncode == 0 else proc.stderr)
    if case.get("final") and case["final"] not in final:
        problems.append(f"final line {final[:200]!r} lacks {case['final']!r}")
    return problems

def run_sigterm(script, bin_dir, work):
    # SIGTERM while a download is in flight: the summary line must print, exit non-zero, and the aws child must be gone.
    case_dir = write_case_dir(work, {"good": GOOD}, {"ContentLength": len(GOOD), "Metadata": {"batchhash": DIGEST}},
                              [KEY], {"cp": [step(hang=True)]})
    proc = subprocess.Popen(["bash", str(script)], env=make_env(bin_dir, case_dir),
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    pid_file = case_dir / "aws.pid"
    deadline = time.monotonic() + 60
    while not pid_file.exists() and proc.poll() is None and time.monotonic() < deadline:
        time.sleep(0.05)
    if not pid_file.exists():
        proc.kill()
        proc.communicate()
        return ["aws s3 cp never started before SIGTERM"]
    proc.send_signal(signal.SIGTERM)
    _, stderr = proc.communicate(timeout=60)
    problems = []
    if proc.returncode != 1:
        problems.append(f"exit {proc.returncode}, expected 1")
    final = last_line(stderr)
    if "Audit copy failed: Terminated" not in final:
        problems.append(f"final line {final[:200]!r} lacks 'Audit copy failed: Terminated'")
    if FINAL_NONE not in final:
        problems.append(f"final line {final[:200]!r} lacks {FINAL_NONE!r}")
    aws_pid = int((case_dir / "aws.pid").read_text(encoding="utf-8"))
    try:
        os.kill(aws_pid, 0)
        problems.append(f"aws child {aws_pid} still running after SIGTERM")
    except ProcessLookupError:
        pass
    return problems

def main():
    script = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else DEFAULT_SCRIPT
    failed = 0
    with tempfile.TemporaryDirectory(prefix="copy-audit-test-") as work_name:
        work = Path(work_name)
        bin_dir = work / "bin"
        bin_dir.mkdir()
        (bin_dir / "aws").write_text(FAKE_AWS, encoding="utf-8")
        (bin_dir / "aws").chmod(0o755)
        # The verify path lists the Azure blobs after the S3 check; none are pending in these cases.
        (bin_dir / "az").write_text("#!/bin/sh\necho '[]'\n", encoding="utf-8")
        (bin_dir / "az").chmod(0o755)
        runs = [(case["name"], lambda c=case: run_case(c, script, bin_dir, work)) for case in CASES]
        runs.append(("SIGTERM prints the summary line, exits 1 and stops the aws child",
                     lambda: run_sigterm(script, bin_dir, work)))
        for name, run in runs:
            problems = run()
            if problems:
                failed += 1
                print(f"FAIL {name}: " + "; ".join(problems))
            else:
                print(f"PASS {name}")
    total = len(runs)
    print(f"copy-audit verify tests: {total - failed} passed, {failed} failed, {total} total")
    return 1 if failed else 0

if __name__ == "__main__":
    sys.exit(main())
