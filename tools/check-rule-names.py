#!/usr/bin/env python3
"""Reject recording rules whose name is not a classic metric name, and SLO references written with hyphens.

promtool 3 accepts UTF-8 names, but PromQL reads an unquoted `slo:p1-find-slots:x` as a subtraction, and the rules did not
load in the cluster. Usage: check-rule-names.py <PrometheusRule or dashboard yaml>...
"""
import re
import sys

import yaml

NAME = re.compile(r"[a-zA-Z_:][a-zA-Z0-9_:]*")
HYPHENATED = re.compile(r"\bslo:[a-z0-9_]*-[a-z0-9_-]*:")
bad = []
for path in sys.argv[1:]:
    text = open(path, encoding="utf-8").read()
    bad += [f"{path}: hyphenated series name {m}" for m in sorted(set(HYPHENATED.findall(text)))]
    for doc in yaml.safe_load_all(text):
        for group in ((doc or {}).get("spec") or {}).get("groups", []):
            bad += [f"{path}: invalid recording rule name {r['record']}"
                    for r in group["rules"] if "record" in r and not NAME.fullmatch(r["record"])]
print("  " + ("\n  ".join(bad) if bad else "ok"))
sys.exit(1 if bad else 0)
