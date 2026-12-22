#!/usr/bin/env bash
# Alert checks: every alert has a severity and a `team` that Alertmanager delivers somewhere, `promtool check rules`,
# `promtool test rules` (tests/promtool/<rule file>_test.yaml, which loads that file's spec as rules.yaml) and
# `amtool` on the Alertmanager config. Needs python3 + PyYAML, promtool and amtool (CI installs them).
# Variable: APP_DIR = checkout of smart-hospital-platform; the reminder test must equal the copy there.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$(mktemp -d); trap 'rm -rf "$OUT"' EXIT

echo "== 1. Every alert team has a route with a delivering receiver"
python3 -I - "$OUT" <<'PY'
import glob, os, sys, yaml
out = sys.argv[1]
config = yaml.safe_load(open("platform/addons/kube-prometheus-stack/values.yaml"))["alertmanager"]["config"]
receivers = {r["name"]: r for r in config["receivers"]}
routes, bad, teams = config["route"]["routes"], [], set()
os.mkdir(out + "/rules")
for f in sorted(glob.glob("platform/observability/rules/*.yaml")):
    spec = yaml.safe_load(open(f))["spec"]
    stem = os.path.basename(f)[:-5]
    yaml.safe_dump(spec, open(f"{out}/rules/{stem}.yaml", "w"), sort_keys=False, width=1000000)
    for rule in (r for g in spec["groups"] for r in g["rules"] if "alert" in r):
        labels = rule.get("labels", {})
        if not labels.get("team") or labels.get("severity") not in ("critical", "warning"):
            bad.append(f"{f}: {rule['alert']} needs a team and a severity (critical or warning)")
        else:
            teams.add((labels["team"], labels["severity"]))
for team, _ in sorted(teams):
    route = next((r for r in routes if f'team = "{team}"' in r.get("matchers", [])), None)
    delivers = route and any(k.endswith("_configs") and v for k, v in receivers.get(route["receiver"], {}).items())
    if not delivers:
        bad.append(f'team "{team}" has no route to a receiver with an integration')
yaml.safe_dump(config, open(out + "/alertmanager.yaml", "w"), sort_keys=False)
with open(out + "/teams", "w") as fh:
    for team, severity in sorted(teams):
        route = next((r for r in routes if f'team = "{team}"' in r.get("matchers", [])), {})
        fh.write(f"{team} {severity} {route.get('receiver', 'null')}\n")
print("  " + ("\n  ".join(sorted(set(bad))) if bad else "ok: " + ", ".join(sorted({t for t, _ in teams}))))
sys.exit(1 if bad else 0)
PY

echo "== 2. Rule names, then promtool check rules"
python3 -I tools/check-rule-names.py platform/observability/rules/*.yaml platform/observability/dashboards/*.yaml
promtool check rules "$OUT"/rules/*.yaml

echo "== 3. promtool test rules"
for t in tests/promtool/*_test.yaml; do
  stem=$(basename "$t" _test.yaml); mkdir -p "$OUT/test-$stem"
  cp "$OUT/rules/$stem.yaml" "$OUT/test-$stem/rules.yaml"; cp "$t" "$OUT/test-$stem/test.yaml"
  promtool test rules "$OUT/test-$stem/test.yaml"
done
if [ -n "${APP_DIR:-}" ]; then
  cmp tests/promtool/notification-alerts_test.yaml "$APP_DIR/docs/04-devops/observability/reminder-latency/alerts_test.yaml"
else
  echo "  (APP_DIR not set: drift of the reminder test against the application repo not checked)"
fi

echo "== 4. Alertmanager config and routing"
amtool check-config "$OUT/alertmanager.yaml"
while read -r team severity receiver; do
  amtool config routes test --config.file="$OUT/alertmanager.yaml" --verify.receivers="$receiver" "team=$team" "severity=$severity"
done < "$OUT/teams"
amtool config routes test --config.file="$OUT/alertmanager.yaml" --verify.receivers=platform-owner alertname=Watchdog severity=none
echo OK
