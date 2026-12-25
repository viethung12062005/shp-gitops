#!/usr/bin/env bash
# shellcheck disable=SC2001,SC2015,SC2143,SC2231
# Validate the GitOps repo: valid YAML, clusters/uat <-> prod differ only by environment name, render the base chart + 8 services x 2 environments,
# kubeconform (with CRD schemas). Usage: tools/validate.sh [--strict]   (--strict: fail if any "FILL IN" placeholder is left empty)
# Variable: TEMPLATES_DIR = a clone of shp-platform-templates (contains charts/microservice).
set -euo pipefail
cd "$(dirname "$0")/.."
STRICT=${1:-}
TEMPLATES_DIR=${TEMPLATES_DIR:-../shp-platform-templates}
CHART="$TEMPLATES_DIR/charts/microservice"
OUT=$(mktemp -d); trap 'rm -rf "$OUT"' EXIT
fail=0
SCHEMAS=(-schema-location default -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json')

echo "== 1. Valid YAML"
python3 -I - <<'PY'
import glob, sys, yaml
bad = 0
for f in glob.glob("**/*.yaml", recursive=True):
    if "/templates/" in f: continue
    try: list(yaml.safe_load_all(open(f)))
    except Exception as e: print("  ", f, e); bad += 1
sys.exit(bad)
PY

echo "== 1b. Every alert rule has annotations.runbook_url (OBS-07)"
# Walks plain rule files, PrometheusRule spec.groups and Helm values that embed rule groups. The runbook files themselves
# live in the application repo (docs/04-devops/runbooks/); its tools/ci/check-alert-runbooks.py checks that they exist.
python3 -I - <<'PY_RUNBOOKS' || fail=1
import glob, re, sys, yaml
url_re = re.compile(r"docs/04-devops/runbooks/[A-Za-z0-9._-]+\.md$")
bad, count = [], 0
def groups_in(node):
    if isinstance(node, dict):
        g = node.get("groups")
        if isinstance(g, list) and any(isinstance(x, dict) and isinstance(x.get("rules"), list) for x in g):
            yield g
        for v in node.values():
            yield from groups_in(v)
    elif isinstance(node, list):
        for v in node:
            yield from groups_in(v)
for f in sorted(glob.glob("**/*.yaml", recursive=True) + glob.glob("**/*.yml", recursive=True)):
    if "/templates/" in f or f.startswith("tests/"): continue
    for doc in yaml.safe_load_all(open(f)):
        for groups in groups_in(doc):
            for group in groups:
                for rule in (group.get("rules") or []) if isinstance(group, dict) else []:
                    if not isinstance(rule, dict) or "alert" not in rule: continue
                    count += 1
                    url = (rule.get("annotations") or {}).get("runbook_url")
                    if not isinstance(url, str) or not url_re.search(url):
                        bad.append(f"{f}: {rule['alert']} needs annotations.runbook_url ending in docs/04-devops/runbooks/<file>.md")
print("  " + ("\n  ".join(bad) if bad else f"ok: {count} alerts carry a runbook_url"))
sys.exit(1 if bad else 0)
PY_RUNBOOKS

echo "== 2. clusters/prod = clusters/uat (replace 'uat' -> 'prod')"
for f in clusters/uat/*.yaml; do
  diff <(grep -v '^ *#' "$f" | sed 's/uat/prod/g') <(grep -v '^ *#' "clusters/prod/$(basename "$f")") >/dev/null || { echo "  mismatch: $(basename "$f")"; fail=1; }
done

echo "== 3. Render + kubeconform"
# Keycloak on OCI (IAM-01): dummy values for what envs/oci leaves empty; image digest is pinned in envs/oci/keycloak.yaml; checked again in step 3f.
KC_OCI=(keycloak platform/charts/shp-keycloak --namespace shp-iam -f envs/oci/keycloak.yaml --set hostname=shp.example.org
  --set smtp.host=smtp.example.org --set smtp.from=no-reply@example.org --set smtp.user=ci)
helm template "${KC_OCI[@]}" > "$OUT/keycloak-oci.yaml" || { echo "  render failed: keycloak oci"; fail=1; }
if helm template "${KC_OCI[@]}" --set image.digest="" > /dev/null 2>&1; then echo "  keycloak oci renders without an image digest"; fail=1; fi
# In-cluster databases on OCI (GOP-11): image digests are pinned in envs/oci/data.yaml; checked again in step 3g.
DATA_OCI=(data platform/charts/shp-data --namespace data -f envs/oci/data.yaml)
helm template "${DATA_OCI[@]}" > "$OUT/data-oci.yaml" \
  || { echo "  render failed: data oci"; fail=1; }
for digest_key in postgresql.image.digest mongodb.image.digest opensearch.image.digest ollama.image.digest; do
  if helm template "${DATA_OCI[@]}" --set "$digest_key=" > /dev/null 2>&1; then echo "  data oci renders without $digest_key"; fail=1; fi
done
# OCI Vault access (GOP-16): all three OCI fields empty renders only the operator NetworkPolicy; full config renders the store;
# any partial config must fail (step 3h).
SECRETS_OCI=(secrets platform/charts/shp-secrets --namespace external-secrets -f envs/oci/secrets.yaml)
SECRETS_DEFAULTS=(secrets platform/charts/shp-secrets)
SECRETS_DUMMY=(oci.vaultOcid=ocid1.vault.oc1.ap-singapore-1.dummy oci.compartmentOcid=ocid1.compartment.oc1..dummy oci.region=ap-singapore-1)
helm template "${SECRETS_DEFAULTS[@]}" > "$OUT/secrets-oci-empty.yaml" \
  || { echo "  render failed: secrets oci (all three fields empty)"; fail=1; }
helm template "${SECRETS_OCI[@]}" > "$OUT/secrets-oci.yaml" \
  || { echo "  render failed: secrets oci (full config)"; fail=1; }
for missing in 0 1 2; do   # two set, one empty
  sets=(); for i in 0 1 2; do [ "$i" = "$missing" ] || sets+=(--set "${SECRETS_DUMMY[$i]}"); done
  if helm template "${SECRETS_DEFAULTS[@]}" "${sets[@]}" > /dev/null 2>&1; then echo "  secrets oci renders with ${SECRETS_DUMMY[$missing]%%=*} empty"; fail=1; fi
done
for only in 0 1 2; do   # one set, two empty
  if helm template "${SECRETS_DEFAULTS[@]}" --set "${SECRETS_DUMMY[$only]}" > /dev/null 2>&1; then echo "  secrets oci renders with only ${SECRETS_DUMMY[$only]%%=*} set"; fail=1; fi
done
# Off-VM backups on OCI (GOP-18): empty S3 config renders nothing (day-1 Argo CD sync); partial S3/image config must fail;
# full config with all 5 jobs enabled renders every resource for kubeconform and step 3j.
BACKUPS_OCI=(backups platform/charts/shp-backups --namespace data -f envs/oci/backups.yaml)
BACKUPS_DEFAULTS=(backups platform/charts/shp-backups)
BACKUPS_S3=(backup.s3Endpoint=https://ns.compat.objectstorage.ap-singapore-1.oraclecloud.com backup.bucket=shp-backups backup.region=ap-singapore-1)
BACKUPS_IMG=(image.repository=ghcr.io/viethung12062005/shp-backup "image.digest=sha256:$(printf '0%.0s' {1..64})")
helm template "${BACKUPS_DEFAULTS[@]}" > "$OUT/backups-oci-empty.yaml" \
  || { echo "  render failed: backups oci (empty config)"; fail=1; }
helm template "${BACKUPS_OCI[@]}" --set jobs.rabbitmq.enabled=true --set jobs.keycloak-realm.enabled=true \
  > "$OUT/backups-oci.yaml" || { echo "  render failed: backups oci (full config)"; fail=1; }
# The CPU budget counts only the CronJobs that envs/oci enables; the full render above is for the chart checks.
helm template "${BACKUPS_OCI[@]}" > "$OUT/backups-oci-enabled.yaml" || { echo "  render failed: backups oci (enabled jobs)"; fail=1; }
for missing in 0 1 2; do   # two S3 fields set, one empty
  sets=(); for i in 0 1 2; do [ "$i" = "$missing" ] || sets+=(--set "${BACKUPS_S3[$i]}"); done
  if helm template "${BACKUPS_DEFAULTS[@]}" "${sets[@]}" --set "${BACKUPS_IMG[0]}" --set "${BACKUPS_IMG[1]}" > /dev/null 2>&1; then
    echo "  backups oci renders with ${BACKUPS_S3[$missing]%%=*} empty"; fail=1
  fi
done
for only in 0 1 2; do   # one S3 field set, two empty
  if helm template "${BACKUPS_DEFAULTS[@]}" --set "${BACKUPS_S3[$only]}" --set "${BACKUPS_IMG[0]}" --set "${BACKUPS_IMG[1]}" > /dev/null 2>&1; then
    echo "  backups oci renders with only ${BACKUPS_S3[$only]%%=*} set"; fail=1
  fi
done
for missing in 0 1; do   # S3 configured, image.repository or image.digest empty
  other=$((1 - missing))
  empty_key="${BACKUPS_IMG[$missing]%%=*}"
  if helm template "${BACKUPS_DEFAULTS[@]}" --set "${BACKUPS_S3[0]}" --set "${BACKUPS_S3[1]}" --set "${BACKUPS_S3[2]}" --set "$empty_key=" --set "${BACKUPS_IMG[$other]}" > /dev/null 2>&1; then
    echo "  backups oci renders with $empty_key empty"; fail=1
  fi
done
# GOP-19: render empty and configured audit-copy charts and reject partial configuration.
AUDIT_COPY=(audit-copy platform/charts/shp-audit-copy --namespace data -f envs/oci/audit-copy.yaml)
AUDIT_COPY_DEFAULTS=(audit-copy platform/charts/shp-audit-copy)
AUDIT_FIELDS=(s3.endpoint=https://s3.example.org s3.bucket=audit s3.region=example-1 image.repository=example.org/audit-copy image.digest=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)
helm template "${AUDIT_COPY_DEFAULTS[@]}" > "$OUT/audit-copy-oci-empty.yaml" || { echo "  audit-copy empty render failed"; fail=1; }
helm template "${AUDIT_COPY[@]}" > "$OUT/audit-copy-oci.yaml" || { echo "  audit-copy full render failed"; fail=1; }
for missing in 0 1 2 3 4; do
  sets=(--set "${AUDIT_FIELDS[$missing]%%=*}=")
  for i in 0 1 2 3 4; do [ "$i" = "$missing" ] || sets+=(--set "${AUDIT_FIELDS[$i]}"); done
  if helm template "${AUDIT_COPY_DEFAULTS[@]}" "${sets[@]}" >/dev/null 2>&1; then echo "  audit-copy renders with ${AUDIT_FIELDS[$missing]%%=*} empty"; fail=1; fi
done
if helm template "${AUDIT_COPY[@]}" --set image.digest=invalid >/dev/null 2>&1; then echo "  audit-copy renders with an invalid digest"; fail=1; fi
if helm template "${AUDIT_COPY[@]}" --set verifyActiveDeadlineSeconds=7200 >/dev/null 2>&1; then echo "  audit-copy renders with verifyActiveDeadlineSeconds >= 7200"; fail=1; fi
if helm template "${AUDIT_COPY[@]}" --set verifyActiveDeadlineSeconds=0 >/dev/null 2>&1; then echo "  audit-copy renders with verifyActiveDeadlineSeconds <= 0"; fail=1; fi
# GOP-22: optional ClamAV malware scanner (off by default; enabled render validated by kubeconform and step 3l).
CLAMAV_OCI=(clamav platform/charts/shp-clamav --namespace data -f envs/oci/clamav.yaml)
helm template "${CLAMAV_OCI[@]}" > "$OUT/clamav-oci-empty.yaml" || { echo "  clamav default render failed"; fail=1; }
if grep -qvE '^(#|---|\s*$)' "$OUT/clamav-oci-empty.yaml"; then echo "  clamav renders objects when disabled by default"; fail=1; fi
helm template "${CLAMAV_OCI[@]}" --set enabled=true > "$OUT/clamav-oci.yaml" || { echo "  clamav enabled render failed"; fail=1; }
if helm template "${CLAMAV_OCI[@]}" --set enabled=true --set image.digest="" >/dev/null 2>&1; then echo "  clamav renders without an image digest"; fail=1; fi
# GOP-12: OCI brokers. (a) the committed values (relayHost empty) must render RabbitMQ, Redis and Azurite without the SMTP relay;
# (b) with a non-secret placeholder relay host the SMTP relay is rendered too.
helm template brokers platform/charts/shp-brokers -f envs/oci/brokers.yaml --set smtp.relayHost="" > "$OUT/brokers-oci-norelay.yaml" || { echo "  render failed: brokers oci (relayHost empty)"; fail=1; }
python3 -I - "$OUT/brokers-oci-norelay.yaml" <<'PY_NORELAY' || fail=1
import sys, yaml
resources = [x for x in yaml.safe_load_all(open(sys.argv[1])) if x]
names = {(x['kind'], x['metadata']['name']) for x in resources}
errors = [f'missing {k}/{n}' for k, n in (('StatefulSet', 'rabbitmq'), ('Deployment', 'redis'), ('StatefulSet', 'azurite')) if (k, n) not in names]
if any(n == 'smtp' or n == 'brokers-smtp' for _, n in names): errors.append('SMTP objects rendered without smtp.relayHost')
print('  ' + ('; '.join(errors) if errors else 'brokers render without the SMTP relay while smtp.relayHost is empty'))
sys.exit(bool(errors))
PY_NORELAY
BROKERS_OCI=(brokers platform/charts/shp-brokers --namespace data -f envs/oci/brokers.yaml --set smtp.relayHost=smtp.example.org:587)
helm template "${BROKERS_OCI[@]}" > "$OUT/brokers-oci.yaml" || { echo "  render failed: brokers oci"; fail=1; }
for component in rabbitmq redis azurite smtp; do
  if helm template "${BROKERS_OCI[@]}" --set "$component.image.digest=" >/dev/null 2>&1; then
    echo "  brokers $component renders without an image digest"; fail=1
  fi
done
python3 -I - "$OUT/brokers-oci.yaml" <<'PY_CHECK' || fail=1
import json, sys, yaml
resources = [x for x in yaml.safe_load_all(open(sys.argv[1])) if x]
errors = []
services = [x for x in resources if x['kind'] == 'Service']
if len(services) != 4 or any(x['spec'].get('type', 'ClusterIP') != 'ClusterIP' or any('nodePort' in p for p in x['spec']['ports']) for x in services): errors.append('services must be ClusterIP only')
workloads = [x for x in resources if x['kind'] in ('Deployment', 'StatefulSet')]
containers = [c for x in workloads for c in x['spec']['template']['spec']['containers']]
smtp = [c for c in containers if c['name'] == 'smtp']
if len(smtp) != 1: errors.append('smtp relay container is not rendered')
for c in smtp:
    sc = c.get('securityContext', {})
    if sc.get('runAsNonRoot') is not True: errors.append('smtp does not set runAsNonRoot')
    if sc.get('allowPrivilegeEscalation') is not False: errors.append('smtp allows privilege escalation')
    if 'ALL' not in sc.get('capabilities', {}).get('drop', []): errors.append('smtp does not drop ALL capabilities')
    if sc.get('readOnlyRootFilesystem') is not True: errors.append('smtp root filesystem is writable')
for c in containers:
    if c['name'] == 'azurite' and '--loose' in c.get('args', []) + c.get('command', []): errors.append('azurite allows loose mode')
    for e in c.get('env', []):
        if any(s in e['name'] for s in ('PASSWORD', 'PASS', 'KEY')) and 'valueFrom' not in e: errors.append('literal credential in ' + c['name'])
policy = next(x for x in resources if x['kind'] == 'NetworkPolicy' and x['metadata']['name'] == 'brokers-azurite')
peers = [p for rule in policy['spec']['ingress'] for p in rule['from']]
expected_peers = [
    {'namespaceSelector': {'matchLabels': {'kubernetes.io/metadata.name': 'shp-apps'}}, 'podSelector': {'matchLabels': {'app.kubernetes.io/name': 'audit'}}},
    {'namespaceSelector': {'matchLabels': {'kubernetes.io/metadata.name': 'data'}}, 'podSelector': {'matchLabels': {'app.kubernetes.io/name': 'audit-immutable-copy'}}},
]
if peers != expected_peers or len(policy['spec']['ingress']) != 1 or policy['spec']['ingress'][0].get('ports') != [{'protocol': 'TCP', 'port': 10000}]: errors.append('azurite ingress is not restricted to audit and audit-immutable-copy on TCP 10000')
config = next(x for x in resources if x['kind'] == 'ConfigMap' and x['metadata']['name'] == 'rabbitmq-config')
definitions = json.loads(config['data']['definitions.json'])
exchanges = {x['name'] for x in definitions['exchanges']}
for ex in ('shp-events', 'DLX', 'shp-events.dlx'):
    if ex not in exchanges: errors.append(f'missing exchange {ex}')
queues = {x['name'] for x in definitions['queues']}
if any('shp-events.' + s + '.dlq' not in queues for s in ('clinical', 'scheduling', 'notification', 'document', 'audit', 'ai')): errors.append('missing DLQ')
if any('shp-events.' + s in queues for s in ('clinical', 'scheduling', 'notification', 'document', 'audit', 'ai')): errors.append('definitions.json pre-declares Spring Cloud Stream consumer queues (causes 406 PRECONDITION_FAILED)')
if any(k in definitions for k in ('users', 'permissions', 'user_permissions')): errors.append('definitions.json must not declare users or permissions')
if 'load_definitions' in config['data']['rabbitmq.conf'] or 'definitions.import_backend' in config['data']['rabbitmq.conf']: errors.append('rabbitmq.conf must not load definitions at boot')
if any(x['kind'] == 'Secret' for x in resources): errors.append('rendered plaintext Secret')
print('  ' + ('; '.join(errors) if errors else 'brokers security and definitions checks passed'))
sys.exit(bool(errors))
PY_CHECK
for env in uat prod; do
  helm template shp-baseline platform/charts/shp-baseline -f "envs/$env/platform.yaml" \
    --set acrLoginServer=acrshpci.azurecr.io --set gateway.hostname=api.$env.example.org --set gateway.acmeEmail=ci@example.org \
    > "$OUT/baseline-$env.yaml"
  helm template keycloak platform/charts/shp-keycloak -f "envs/$env/keycloak.yaml" \
    --set hostname=api.$env.example.org --set database.host=db.example.org --set keyVault.name=kv-ci \
    --set kubernetesClientAuth.issuer=https://oidc.example.org/ci --set keyVault.tenantId=00000000-0000-0000-0000-000000000000 --set workloadIdentity.clientId=00000000-0000-0000-0000-000000000000 \
    > "$OUT/keycloak-$env.yaml" || { echo "  render failed: keycloak $env"; fail=1; }
  helm template mlflow platform/charts/mlflow -f "envs/$env/addons/mlflow.yaml" \
    --set image.repository=acrshpci.azurecr.io/mlflow --set image.digest="sha256:$(printf '0%.0s' {1..64})" \
    --set workloadIdentity.clientId=00000000-0000-0000-0000-000000000000 --set database.host=psql-ci.postgres.database.azure.com \
    --set database.user=id-ci-mlflow --set artifacts.storageAccount=stci > "$OUT/mlflow-$env.yaml" || { echo "  render failed: $env/mlflow"; fail=1; }
  helm template ml-retrain platform/charts/ml-retrain -f "envs/$env/addons/ml-retrain.yaml" \
    --set image.repository=acrshpci.azurecr.io/ml-train --set image.digest="sha256:$(printf '0%.0s' {1..64})" > "$OUT/ml-retrain-$env.yaml" \
    || { echo "  render failed: $env/ml-retrain"; fail=1; }
  # Without a digest the chart must render nothing (no CronJob that cannot pull an image).
  [ -z "$(helm template ml-retrain platform/charts/ml-retrain -f "envs/$env/addons/ml-retrain.yaml" | grep -vE '^(#|---|\s*$)')" ] \
    || { echo "  ml-retrain renders objects without an image digest ($env)"; fail=1; }
  for d in envs/$env/*/; do
    svc=$(basename "$d"); [ "$svc" = addons ] && continue
    helm template "$svc" "$CHART" -f envs/services-common.yaml -f "envs/$env/services.yaml" -f "$d/values.yaml" \
      --set fullnameOverride="$svc" --set image.repository="acrshpci.azurecr.io/$svc" \
      --set image.digest="sha256:$(printf '0%.0s' {1..64})" --set workloadIdentity.clientId=00000000-0000-0000-0000-000000000000       > "$OUT/$env-$svc.yaml" || { echo "  render failed: $env/$svc"; fail=1; }
  done
done
echo "== 3a. OCI observability stack (OBS-05): render the pinned charts of clusters/oci/observability.yaml"
# Chart versions and value files are read from the Argo CD Applications, so this renders what the cluster would apply.
python3 -I - "$OUT" <<'PY' || fail=1
import json, re, subprocess, sys, yaml
out = sys.argv[1]
bad = []
apps = [d for d in yaml.safe_load_all(open("clusters/oci/observability.yaml")) if d]
project = next(d for d in apps if d["kind"] == "AppProject")
allowed_repos = set(project["spec"]["sourceRepos"])
rendered = {}
for app in (d for d in apps if d["kind"] == "Application"):
    name, spec = app["metadata"]["name"], app["spec"]
    for source in spec.get("sources", []):
        if "chart" not in source: continue
        if source["repoURL"] not in allowed_repos: bad.append(f"{name}: repo not allowed by the AppProject")
        cmd = ["helm", "template", source["helm"]["releaseName"], source["chart"], "--repo", source["repoURL"],
               "--version", source["targetRevision"], "--namespace", spec["destination"]["namespace"],
               "--api-versions", "monitoring.coreos.com/v1"]
        for f in source["helm"]["valueFiles"]:
            cmd += ["-f", f.replace("$values/", "")]
        run = subprocess.run(cmd, capture_output=True, text=True)
        if run.returncode:
            bad.append(f"{name}: render failed: {run.stderr.strip()[-600:]}"); continue
        open(f"{out}/oci-{name}.yaml", "w").write(run.stdout)
        rendered[name] = [d for d in yaml.safe_load_all(run.stdout) if d]
if sorted(rendered) != ["kube-prometheus-stack", "loki", "opentelemetry-collector", "tempo"]:
    bad.append(f"expected four rendered charts, got {sorted(rendered)}")
else:
    cluster_ok = {(r["group"], r["kind"]) for r in project["spec"]["clusterResourceWhitelist"]}
    namespaces = {d["namespace"] for d in project["spec"]["destinations"]}
    everything = [d for docs in rendered.values() for d in docs]
    for d in everything:
        api, kind = d["apiVersion"], d["kind"]
        if kind in ("ClusterRole", "ClusterRoleBinding", "CustomResourceDefinition", "ValidatingWebhookConfiguration",
                    "MutatingWebhookConfiguration", "Namespace", "PriorityClass", "APIService", "StorageClass"):
            group = api.split("/")[0] if "/" in api else ""
            if (group, kind) not in cluster_ok: bad.append(f"AppProject refuses cluster resource {kind}")
        ns = d["metadata"].get("namespace")
        if ns and ns not in namespaces: bad.append(f"AppProject refuses namespace {ns} ({kind} {d['metadata']['name']})")
        if kind == "Secret" and "admin-password" in (d.get("data") or {}): bad.append("a Grafana admin password is rendered")
    prom = next(d for d in rendered["kube-prometheus-stack"] if d["kind"] == "Prometheus")["spec"]
    if (prom["retention"], prom["retentionSize"]) != ("3d", "2GB"): bad.append("Prometheus retention is not 3d / 2GB")
    oci_prom_values = yaml.safe_load(open("envs/oci/addons/kube-prometheus-stack.yaml"))
    am_global = oci_prom_values.get("alertmanager", {}).get("config", {}).get("global", {})
    if am_global.get("smtp_smarthost") != "smtp.data.svc.cluster.local:587" or am_global.get("smtp_require_tls") is not False:
        bad.append("OCI Alertmanager SMTP must use smtp.data.svc.cluster.local:587 with smtp_require_tls=false")
    rmq_jobs = [j for j in oci_prom_values.get("prometheus", {}).get("prometheusSpec", {}).get("additionalScrapeConfigs", []) if j.get("job_name") == "rabbitmq"]
    if len(rmq_jobs) != 1 or rmq_jobs[0].get("kubernetes_sd_configs", [{}])[0].get("namespaces", {}).get("names") != ["data"]:
        bad.append("OCI Prometheus rabbitmq scrape job must target namespace data")
    loki = next(yaml.safe_load(d["data"]["config.yaml"]) for d in rendered["loki"] if d["kind"] == "ConfigMap" and "config.yaml" in d.get("data", {}))
    if loki["limits_config"]["retention_period"] != "72h" or not loki["compactor"]["retention_enabled"]: bad.append("Loki does not delete after 72h")
    tempo = next(yaml.safe_load(d["data"]["tempo.yaml"]) for d in rendered["tempo"] if d["kind"] == "ConfigMap" and "tempo.yaml" in d.get("data", {}))
    if tempo["backend_worker"]["compaction"]["block_retention"] != "24h": bad.append("Tempo block retention is not 24h")
    if tempo["live_store"]["max_block_bytes"] != 16777216 or tempo["live_store"]["max_live_traces_bytes"] != 67108864:
        bad.append("Tempo WAL block or live trace memory bound missing")
    tempo_container = next(d["spec"]["template"]["spec"]["containers"][0] for d in rendered["tempo"] if d["kind"] == "StatefulSet")
    if not any(e.get("name") == "GOMEMLIMIT" and e.get("value") == "1152MiB" for e in tempo_container.get("env", [])):
        bad.append("Tempo GOMEMLIMIT is not 1152MiB")
    grafana = [c for d in rendered["kube-prometheus-stack"] if d["kind"] == "Deployment" and d["metadata"]["name"].endswith("grafana")
               for c in d["spec"]["template"]["spec"]["containers"]]
    refs = {e.get("valueFrom", {}).get("secretKeyRef", {}).get("name") for c in grafana for e in c.get("env", [])}
    if "grafana-admin" not in refs: bad.append("Grafana admin does not come from Secret grafana-admin")
    services = {(d["metadata"]["name"], p["port"]) for d in everything if d["kind"] == "Service" for p in d["spec"]["ports"]}
    for need in (("opentelemetry-collector", 4318), ("loki", 3100), ("tempo", 3200), ("tempo", 4317)):
        if need not in services: bad.append(f"no Service {need[0]} with port {need[1]}")
    # What would run, printed for the reader of the log and compared with oci-k3d-runtime.md section 5. A values key
    # that a chart does not know is ignored silently, so the sizes are read back from the render.
    sizes = {}
    def record(chart, name, c):
        r = c.get("resources") or {}
        sizes[f"{chart}/{name}"] = (r.get("requests", {}).get("cpu"), r.get("requests", {}).get("memory"), r.get("limits", {}).get("memory"))
    for chart, docs in rendered.items():
        for d in docs:
            kind, name = d["kind"], d["metadata"]["name"]
            if kind in ("Deployment", "StatefulSet", "DaemonSet"):
                pod = d["spec"]["template"]["spec"]
                for c in pod["containers"]:
                    record(chart, f"{name}/{c['name']}", c)
                    if any(p.get("hostPort") for p in c.get("ports", [])) and not pod.get("hostNetwork"):
                        bad.append(f"{chart}: {name} opens a host port")
                claims = [(t["metadata"]["name"], t["spec"].get("storageClassName"), t["spec"]["resources"]["requests"]["storage"])
                          for t in d["spec"].get("volumeClaimTemplates", [])]
                print(f"  {chart}: {kind} {name} replicas={d['spec'].get('replicas', '-')} claims={claims}")
            elif kind == "PersistentVolumeClaim":
                print(f"  {chart}: claim {name} {d['spec'].get('storageClassName')} {d['spec']['resources']['requests']['storage']}")
            elif kind in ("Prometheus", "Alertmanager"):
                record(chart, kind, d["spec"])
                print(f"  {chart}: {kind} {name} storage={d['spec'].get('storage')}")
            elif kind == "ServiceMonitor" and chart != "kube-prometheus-stack":
                print(f"  {chart}: ServiceMonitor {name}")
    for name, value in sorted(sizes.items()):
        print(f"  size {name}: cpu request {value[0]}, memory request {value[1]}, limit {value[2]}")
    expected = {"/Prometheus": ("100m", "1024Mi", "1536Mi"), "/Alertmanager": ("10m", "48Mi", "96Mi"),
                "/loki": ("50m", "384Mi", "640Mi"), "/tempo": ("50m", "512Mi", "1536Mi"),
                "/opentelemetry-collector": ("50m", "128Mi", "256Mi"), "/grafana": ("40m", "192Mi", "384Mi"),
                "/grafana-sc-dashboard": ("10m", "64Mi", "128Mi"), "/kube-state-metrics": ("20m", "96Mi", "192Mi"),
                "/node-exporter": ("10m", "32Mi", "64Mi")}
    for suffix, want in expected.items():
        found = [v for k, v in sizes.items() if k.endswith(suffix)]
        if found != [want]: bad.append(f"size of {suffix[1:]}: rendered {found}, expected {want}")
    relay = next(yaml.safe_load(d["data"]["relay"]) for d in rendered["opentelemetry-collector"] if d["kind"] == "ConfigMap")
    if "filter/probes" not in relay["service"]["pipelines"]["traces"]["processors"]:
        bad.append("Tempo export does not filter probe spans")
    if any("filter/probes" in relay["service"]["pipelines"][signal]["processors"] for signal in ("logs", "metrics")):
        bad.append("Probe filter must only process traces")
    # The chart renders the exporter as otlp_grpc/tempo.
    queue = next((v.get("sending_queue") for k, v in relay["exporters"].items() if k.endswith("/tempo")), None) or {}
    batch = queue.get("batch") or {}
    if batch.get("sizer") != "bytes" or not 0 < batch.get("max_size", 0) <= 2097152 or "batch" in relay["service"]["pipelines"]["traces"]["processors"]:
        bad.append(f"collector: Tempo batches must be limited to 2 MiB by the exporter, got {batch}")
    print(f"  collector receivers={sorted(relay['receivers'])} pipelines={relay['service']['pipelines']}")
    # The redaction regexes, run here with Python on synthetic values. This does not start a collector.
    config = yaml.safe_load(open("envs/oci/addons/opentelemetry-collector.yaml"))["config"]
    literal = r'"((?:\\.|[^"\\])*)"'
    rules = []
    for statement in config["processors"]["transform/redact"]["log_statements"]:
        m = re.match(r"replace_pattern\(log\.body, " + literal + ", " + literal + r"\)", statement)
        if m: rules.append(tuple(json.loads(f'"{g}"') for g in m.groups()))
    sample = ('{"ts":"2026-01-02T03:04:05.123456789Z","nationalId":"001099012345","password":"Sup3r\\"secret",'
              '"msg":"id 001099012345 old 012345678 card HS4010123456789 mail a.b@example.org tel +84 912 345 678"}')
    masked = sample
    for pattern, replacement in rules:
        masked = re.sub(pattern, lambda _: replacement, masked)
    for secret in ("001099012345", "012345678 ", "HS4010123456789", "a.b@example.org", "912 345 678", "Sup3r", "secret\""):
        if secret in masked: bad.append(f"redaction leaves {secret!r} in the log line")
    if "2026-01-02T03:04:05.123456789Z" not in masked: bad.append("redaction damages the timestamp")
    logs = next(yaml.safe_load(d["data"]["relay"]) for d in rendered["opentelemetry-collector"] if d["kind"] == "ConfigMap")["service"]["pipelines"]
    if "file_log" not in str(logs["logs"]["receivers"]) and "filelog" not in str(logs["logs"]["receivers"]): bad.append("pod log files are not collected")
    for signal in ("logs", "traces"):
        if "transform/redact" not in logs[signal]["processors"]: bad.append(f"{signal} pipeline does not redact")
print("  " + ("\n  ".join(bad) if bad else "ok: 4 charts rendered; Tempo retention 24h; Grafana admin from a Secret; redaction masks the synthetic values"))
sys.exit(1 if bad else 0)
PY

echo "== 3b. Retraining cannot overlap (rendered CronJob)"
python3 -I - "$OUT" <<'PY' || fail=1
import glob, sys, yaml
bad = 0
for f in sorted(glob.glob(sys.argv[1] + "/ml-retrain-*.yaml")):
    docs = [d for d in yaml.safe_load_all(open(f)) if d]
    cj = [d for d in docs if d["kind"] == "CronJob"]
    if len(cj) != 1: print("  ", f, "expected exactly one CronJob"); bad += 1; continue
    s = cj[0]["spec"]; job = s["jobTemplate"]["spec"]; c = job["template"]["spec"]["containers"][0]
    checks = {
        "concurrencyPolicy is Forbid": s["concurrencyPolicy"] == "Forbid",
        "not suspended": s["suspend"] is False,
        "backoffLimit is 0 (a failed run is not retried behind its back)": job["backoffLimit"] == 0,
        "activeDeadlineSeconds is below the 7200 s lock lease": 0 < job["activeDeadlineSeconds"] < 7200,
        "restartPolicy is Never": job["template"]["spec"]["restartPolicy"] == "Never",
        "runs python -m shp_ml.retrain": c["command"][:3] == ["python", "-m", "shp_ml.retrain"],
        "image is pinned by digest": "@sha256:" in c["image"],
        "no literal MONGODB_URI": all(e["name"] != "MONGODB_URI" or "valueFrom" in e for e in c["env"]),
    }
    for name, ok in checks.items():
        if not ok: print("  ", f, "FAILED:", name); bad += 1
sys.exit(1 if bad else 0)
PY

echo "== 3g. OCI app-of-apps (GOP-17) and single-node sizing (GOP-14)"
# Renders what clusters/oci would apply: add-on charts at their pinned versions, the baseline and every service.
# Add-on renders go to a sub-directory: their CRDs have no kubeconform schema.
mkdir "$OUT/addons"
python3 -I - "$OUT" "$CHART" <<'PY' || fail=1
import glob, os, subprocess, sys, yaml
out, chart = sys.argv[1], sys.argv[2]
bad = []
def docs_of(path):
    return [d for d in yaml.safe_load_all(open(path)) if d]
def helm(target, path, *args):
    run = subprocess.run(["helm", "template", *args], capture_output=True, text=True)
    if run.returncode:
        bad.append(f"{target}: render failed: {run.stderr.strip()[-600:]}"); return []
    open(path, "w").write(run.stdout)
    return docs_of(path)

cluster = [d for f in sorted(glob.glob("clusters/oci/*.yaml")) for d in docs_of(f)]
wave = lambda d: int(d["metadata"].get("annotations", {}).get("argocd.argoproj.io/sync-wave", "0"))
projects = {d["metadata"]["name"]: d for d in cluster if d["kind"] == "AppProject"}
for d in cluster:
    if d["kind"] not in ("Application", "ApplicationSet"): continue
    name = d["metadata"]["name"]
    spec = d["spec"] if d["kind"] == "Application" else d["spec"]["template"]["spec"]
    project = projects.get(spec["project"])
    if project is None: bad.append(f"{name}: AppProject {spec['project']} is not in clusters/oci")
    elif wave(project) >= wave(d): bad.append(f"{name}: AppProject {spec['project']} is not in an earlier sync wave")
if docs_of("bootstrap/root-oci.yaml")[0]["spec"]["source"]["path"] != "clusters/oci": bad.append("root-oci does not point at clusters/oci")

appsets = {d["metadata"]["name"]: d["spec"] for d in cluster if d["kind"] == "ApplicationSet"}
rendered = {}
for e in appsets["platform"]["generators"][0]["list"]["elements"]:
    name = e["name"]
    source = [e["chart"], "--repo", e["repoURL"]] if e["repoURL"].startswith("https://") else [f"oci://{e['repoURL']}/{e['chart']}"]
    if e["repoURL"] not in projects["platform"]["spec"]["sourceRepos"]: bad.append(f"{name}: repo not allowed by the AppProject")
    values = [a for f in (f"platform/addons/{name}/values.yaml", f"envs/oci/addons/{name}.yaml") for a in ("-f", f)]
    rendered[name] = helm(name, f"{out}/addons/{name}.yaml", name, *source, "--version", e["version"], "--namespace", e["namespace"], *values)

destination = {d["metadata"]["name"]: d["spec"]["destination"].get("namespace", "") for d in cluster if d["kind"] == "Application"}
baseline_args = ["shp-baseline", "platform/charts/shp-baseline", "--namespace", destination["shp-baseline"], "-f", "envs/oci/platform.yaml"]
baseline = helm("shp-baseline", f"{out}/baseline-oci.yaml", *baseline_args,
                "--set", "gateway.hostname=shp.example.org", "--set", "gateway.acmeEmail=ci@example.org")
issuers = [d for d in baseline if d["kind"] == "ClusterIssuer"]
if not issuers or "acme-v02.api" not in issuers[0]["spec"]["acme"]["server"]: bad.append("no production ACME issuer")
proxies = [d for d in baseline if d["kind"] == "EnvoyProxy"]
if len(proxies) != 1: bad.append("expected one EnvoyProxy")

services = appsets["services"]["template"]["spec"]["sources"][0]
if not services["targetRevision"].startswith("v"): bad.append("the microservice chart is not pinned to a tag")
names = sorted(os.path.basename(os.path.dirname(f)) for f in glob.glob("envs/oci/*/values.yaml"))
expected = sorted(os.path.basename(os.path.dirname(f)) for f in glob.glob("envs/prod/*/values.yaml"))
if names != expected: bad.append(f"services of envs/oci {names} differ from envs/prod {expected}")
for name in names:
    rendered[name] = helm(name, f"{out}/oci-svc-{name}.yaml", name, chart, "--namespace", appsets["services"]["template"]["spec"]["destination"]["namespace"],
                          "-f", "envs/services-common.yaml",
                          "-f", "envs/oci/services.yaml", "-f", f"envs/oci/{name}/values.yaml",
                          "--set", f"nameOverride={name}", "--set", f"fullnameOverride={name}",
                          "--set", "image.digest=sha256:" + "0" * 64)
# Rendered by step 3a from clusters/oci/observability.yaml.
for f in sorted(glob.glob(f"{out}/oci-*.yaml")):
    name = os.path.basename(f)[4:-5]
    if not name.startswith("svc-"): rendered[name] = docs_of(f)
# Rendered by step 3 (IAM-01, GOP-11, GOP-12).
rendered["keycloak"] = docs_of(f"{out}/keycloak-oci.yaml")
rendered["data"] = docs_of(f"{out}/data-oci.yaml")
rendered["brokers"] = docs_of(f"{out}/brokers-oci.yaml")

def millis(value):
    text = str(value or "0")
    return int(text[:-1]) if text.endswith("m") else int(float(text) * 1000)
total = {}
weight = {}  # CPU request in millicores per workload: the share it gets when the node is saturated
surges = []  # rolling-update Deployment/Rollout pod CPU requests (each surge adds one extra pod)
for name, docs in rendered.items():
    for d in docs:
        kind, spec = d["kind"], d.get("spec", {})
        if kind == "PodDisruptionBudget": bad.append(f"{name}: renders a PodDisruptionBudget")
        if kind in ("Prometheus", "Alertmanager"):
            replicas = spec.get("replicas", 1)
            if replicas > 1: bad.append(f"{name}: {kind} has {replicas} replicas")
            if "memory" not in spec["resources"].get("limits", {}): bad.append(f"{name}: {kind} has no memory limit")
            total[name] = total.get(name, 0) + millis(spec["resources"]["requests"]["cpu"]) * replicas
        if kind not in ("Deployment", "StatefulSet", "DaemonSet", "Rollout"): continue
        replicas = spec.get("replicas", 1)
        if replicas > 1: bad.append(f"{name}: {d['metadata']['name']} has {replicas} replicas")
        pod_cpu = sum(millis((c.get("resources") or {}).get("requests", {}).get("cpu")) for c in spec["template"]["spec"]["containers"])
        weight[d["metadata"]["name"]] = pod_cpu
        if kind in ("Deployment", "Rollout") and spec.get("strategy", {}).get("type") != "Recreate": surges.append(pod_cpu)
        for c in spec["template"]["spec"]["containers"]:
            resources = c.get("resources") or {}
            if "memory" not in resources.get("limits", {}): bad.append(f"{name}: container {c['name']} has no memory limit")
            total[name] = total.get(name, 0) + millis(resources.get("requests", {}).get("cpu")) * replicas
for p in proxies:
    k8s = p["spec"]["provider"]["kubernetes"]
    envoy = k8s["envoyDeployment"]
    if envoy.get("replicas", 1) > 1: bad.append(f"envoy-proxy: {envoy['replicas']} replicas")
    if "memory" not in envoy["container"]["resources"].get("limits", {}): bad.append("envoy-proxy: no memory limit")
    envoy_svc = k8s.get("envoyService") or {}
    if envoy_svc.get("type") != "LoadBalancer": bad.append(f"envoy-proxy: envoyService.type is {envoy_svc.get('type')!r}, expected 'LoadBalancer'")
    if envoy_svc.get("externalTrafficPolicy") != "Local": bad.append(f"envoy-proxy: envoyService.externalTrafficPolicy is {envoy_svc.get('externalTrafficPolicy')!r}, expected 'Local'")
    total["envoy-proxy"] = millis(envoy["container"]["resources"]["requests"]["cpu"]) * envoy.get("replicas", 1)
solver = docs_of("platform/charts/shp-baseline/values.yaml")[0]["gateway"]["acmeSolverImage"]
certmanager = next(e for e in appsets["platform"]["generators"][0]["list"]["elements"] if e["name"] == "cert-manager")
if not solver.endswith(":" + certmanager["version"]): bad.append("the ACME solver image does not match the cert-manager version")
argocd = docs_of("bootstrap/argocd-values-oci.yaml")[0]
for k in ("server", "controller", "repoServer", "applicationSet", "redis"):
    comp = argocd[k]
    if comp.get("replicas", 1) > 1: bad.append(f"argocd: {k} has {comp['replicas']} replicas")
    resources = comp.get("resources") or {}
    if "memory" not in resources.get("limits", {}): bad.append(f"argocd: {k} has no memory limit")
total["argocd"] = sum(millis(argocd[k]["resources"]["requests"]["cpu"]) * argocd[k].get("replicas", 1) for k in ("server", "controller", "repoServer", "applicationSet", "redis"))
# CronJobs for the CPU peak: every manifest that clusters/oci would apply, each CronJob (namespace/name) once.
manifests = dict(rendered)
manifests["shp-baseline"] = baseline
manifests["internal-ca"] = helm("internal-ca", f"{out}/addons/internal-ca.yaml", "internal-ca",
                                "platform/charts/shp-internal-ca", "--namespace", destination["internal-ca"], "-f", "envs/oci/internal-ca.yaml")
# Rendered by step 3 with the committed envs/oci values (the enabled backup jobs only; ClamAV is off by default).
for name, stem in (("backups", "backups-oci-enabled"), ("audit-copy", "audit-copy-oci"),
                   ("secrets", "secrets-oci"), ("clamav", "clamav-oci-empty")):
    manifests[name] = docs_of(f"{out}/{stem}.yaml")
# The chart path (or remote chart name) each Helm render above came from; a source of an Application must match it.
render_of = {n: f"platform/charts/shp-{n}" for n in ("keycloak", "data", "brokers", "backups", "audit-copy", "secrets",
                                                    "clamav", "internal-ca")}
render_of["shp-baseline"] = baseline_args[1]
render_of.update({n: n for n in ("kube-prometheus-stack", "loki", "opentelemetry-collector", "tempo")})  # step 3a
# A manifest without metadata.namespace lands in the destination namespace of its Application.
namespaces = {e["name"]: e["namespace"] for e in appsets["platform"]["generators"][0]["list"]["elements"]}
namespaces.update({n: appsets["services"]["template"]["spec"]["destination"]["namespace"] for n in names})
for app in (d for d in cluster if d["kind"] == "Application"):
    name, spec = app["metadata"]["name"], app["spec"]
    namespaces[name] = spec["destination"].get("namespace", "")
    for source in spec.get("sources") or [spec["source"]]:
        path = source.get("path", "")
        chart_source = source.get("chart") or (path if os.path.exists(f"{path}/Chart.yaml") or path.startswith("platform/charts/") else "")
        if chart_source:
            if render_of.get(name) != chart_source: bad.append(f"{name}: no render of its source {chart_source} in the CPU peak check")
        elif path:  # plain manifest directory
            pattern = "**/*.y*ml" if source.get("directory", {}).get("recurse") else "*.y*ml"
            manifests[name] = manifests.get(name, []) + [
                d for f in sorted(glob.glob(f"{path}/{pattern}", recursive=True)) for d in docs_of(f)]
    if name not in manifests: bad.append(f"{name}: its manifests are not part of the CPU peak check")
for name in ("backups", "audit-copy"):
    if not any(d["kind"] == "CronJob" for d in manifests[name]): bad.append(f"{name}: no CronJob rendered")
cpu_of = lambda c: millis((c.get("resources") or {}).get("requests", {}).get("cpu"))
cronjobs = {}
for name, docs in sorted(manifests.items()):
    for d in docs:
        if d.get("kind") != "CronJob" or d["spec"].get("suspend"): continue
        job = d["spec"]["jobTemplate"]["spec"]
        pod = job["template"]["spec"]
        inits = pod.get("initContainers") or []
        for c in pod["containers"]:
            if "memory" not in (c.get("resources") or {}).get("limits", {}):
                bad.append(f"{name}: CronJob {d['metadata']['name']} container {c['name']} has no memory limit")
        # Pod request: containers plus sidecars, or the largest init container if that is more.
        running = sum(map(cpu_of, pod["containers"] + [c for c in inits if c.get("restartPolicy") == "Always"]))
        pod_cpu = max([running] + [cpu_of(c) for c in inits])
        parallelism = job.get("parallelism", 1)
        key = (d["metadata"].get("namespace") or namespaces.get(name, ""), d["metadata"]["name"])
        cronjobs[key] = max(cronjobs.get(key, 0), pod_cpu * min(parallelism, job.get("completions", parallelism)))
cronjobs_cpu = sum(cronjobs.values())
for name, value in sorted(total.items()):
    print(f"  cpu request {name}: {value}m")
print(f"  cpu request total: {sum(total.values())}m (limit 3500m)")
if sum(total.values()) > 3500: bad.append("CPU requests exceed 3.5 cores")
# Single 4-CPU node: k3s adds coredns and metrics-server (100m each, not defined here); budget two concurrent service
# rolling updates, an EnvoyProxy surge, and CronJobs.
top2_surges = sorted(surges, reverse=True)[:2]
envoy_surge = total.get("envoy-proxy", 0)
peak = sum(total.values()) + 200 + sum(top2_surges) + envoy_surge + cronjobs_cpu
print(f"  cpu request peak (k3s 200m + top2 surges {top2_surges} + envoy {envoy_surge}m + cronjobs {cronjobs_cpu}m): {peak}m (limit 3900m)")
if peak > 3900: bad.append(f"CPU requests peak {peak}m exceeds 3900m limit")
if any(d["kind"] == "ServiceMonitor" for d in rendered["brokers"]):
    bad.append("brokers: ServiceMonitor must be disabled (kube-prometheus-stack already scrapes rabbitmq)")
ai_c = next(d["spec"]["template"]["spec"]["containers"][0] for d in rendered["ai"] if d["kind"] == "Deployment")
for probe_name in ("readinessProbe", "livenessProbe"):
    if ai_c[probe_name].get("timeoutSeconds") != 5:
        bad.append(f"ai: {probe_name}.timeoutSeconds is {ai_c[probe_name].get('timeoutSeconds')!r}, expected 5")
weight["envoy"] = envoy_surge
path = ("envoy", "gateway", "scheduling", "postgresql-scheduling", "mongodb", "redis", "clinical")
behind = ("ai", "ollama", "opensearch", "tempo", "loki")
missing = [n for n in path + behind if n not in weight]
if missing: bad.append(f"no CPU weight found for {missing}")
else:
    if max(weight[n] for n in behind) > 50:
        bad.append(f"background workloads exceed 50m: { {n: weight[n] for n in behind} }")
    if min(weight[n] for n in path) <= max(weight[n] for n in behind):
        bad.append(f"request path does not outweigh background work: { {n: weight[n] for n in path + behind} }")
    if weight["scheduling"] != max(weight.values()):
        bad.append(f"scheduling ({weight['scheduling']}m) does not hold the largest CPU share (max {max(weight.values())}m)")
print("  " + ("\n  ".join(bad) if bad else "ok: every project precedes its applications; 1 replica, no PodDisruptionBudget, memory limits set"))
sys.exit(1 if bad else 0)
PY
kubeconform -strict -summary "${SCHEMAS[@]}" "$OUT"/*.yaml clusters/*/*.yaml bootstrap/root-*.yaml || fail=1

echo "== 3b. Keycloak realm copy (IAM-01): production content only, same as the application repo's source"
python3 -I - <<'PY' || fail=1
import json, re, sys
problems = []
for path in ("platform/charts/shp-keycloak/files/realm-shp.json", "platform/charts/shp-keycloak/files/realm-shp-oci.json"):
    text = open(path, encoding="utf-8").read()
    realm = json.loads(text)
    problems += [f"{path}: {t}" for t in ("localhost", "shp-test") if t in text]
    if any("serviceAccountClientId" not in u or "credentials" in u for u in realm.get("users", [])):
        problems.append(f"{path}: person users or credentials")
    # a user credential list is forbidden; the stock flow config key "credentials": "<name>" (IAM-10) is not one
    if re.search(r'"credentials"\s*:\s*\[', text): problems.append(f"{path}: credentials")
    if realm.get("realm") != "shp": problems.append(f"{path}: realm name")
    if path.endswith("realm-shp-oci.json"):
        if realm.get("ssoSessionIdleTimeout") != 1800 or realm.get("ssoSessionMaxLifespan") != 36000:
            problems.append(f"{path}: ssoSessionIdleTimeout/ssoSessionMaxLifespan must be pinned to 1800/36000 (NFR-SEC14)")
        for c in realm.get("clients", []):
            if c.get("clientId", "").startswith("svc-") or c.get("clientId") == "shp-api":
                if c.get("clientAuthenticatorType") != "client-secret" or not str(c.get("secret", "")).startswith("${SHP_OIDC_SECRET_"):
                    problems.append(f"{path}: {c.get('clientId')} does not use client-secret placeholder")
print("  " + (", ".join(problems) if problems else "ok"))
sys.exit(1 if problems else 0)
PY
# Optional: APP_DIR = checkout of smart-hospital-platform; compares the copy with the generated prod realm (no drift).
if [ -n "${APP_DIR:-}" ]; then python3 -I "$APP_DIR/tools/identity/realm.py" --check --gitops . || fail=1; else echo "  (APP_DIR not set: drift against the application repo not checked)"; fi

echo "== 3c. /idp route exposes the OIDC endpoints and never the admin console (IAM-06)"
python3 -I - "$OUT" <<'PY' || fail=1
import glob, sys, yaml
bad = []
for f in sorted(glob.glob(sys.argv[1] + "/keycloak-*.yaml")):
    routes = [d for d in yaml.safe_load_all(open(f)) if d and d.get("kind") == "HTTPRoute" and d["metadata"]["name"] == "idp"]
    if not routes:
        bad.append(f"{f}: no HTTPRoute idp"); continue
    matches = [m["path"] for r in routes[0]["spec"]["rules"] for m in r["matches"]]
    def exposed(path):
        return any(m["value"] == path if m["type"] == "Exact" else path == m["value"] or path.startswith(m["value"].rstrip("/") + "/") for m in matches)
    for path in ("/idp/admin", "/idp/admin/realms/shp/users", "/idp/admin/master/console/", "/idp/realms/master", "/idp/realms/master/protocol/openid-connect/token",
                 "/idp/realms/shp/clients-registrations/openid-connect", "/idp/health/ready", "/idp/metrics", "/idp/realms/shp/protocol/saml", "/idp"):
        if exposed(path): bad.append(f"{f}: {path} is routed to Keycloak")
    for path in ("/idp/realms/shp", "/idp/realms/shp/protocol/openid-connect/auth", "/idp/realms/shp/protocol/openid-connect/token",
                 "/idp/realms/shp/.well-known/openid-configuration", "/idp/resources/abc/login/keycloak/css/login.css"):
        if not exposed(path): bad.append(f"{f}: {path} is not routed (sign-in would break)")
print("  " + ("\n  ".join(bad) if bad else "ok: admin console, master realm, client registration, health and metrics are not routed"))
sys.exit(1 if bad else 0)
PY

echo "== 3d. Real client IP at the Gateway and the Keycloak Service (IAM-06)"
python3 -I - "$OUT" <<'PY' || fail=1
import sys, yaml
out = sys.argv[1]
bad = []

for env in ("uat", "prod"):
    docs = [d for d in yaml.safe_load_all(open(f"{out}/baseline-{env}.yaml")) if d]
    policies = [d for d in docs if d.get("kind") == "ClientTrafficPolicy"]
    if len(policies) != 1:
        bad.append(f"{env}: expected one ClientTrafficPolicy, found {len(policies)}")
        continue
    policy = policies[0]
    target = policy["spec"]["targetRefs"][0]
    if (target.get("kind"), target.get("name")) != ("Gateway", "shp-gateway"):
        bad.append(f"{env}: ClientTrafficPolicy does not target the shp-gateway Gateway")
    hops = policy["spec"].get("clientIPDetection", {}).get("xForwardedFor", {}).get("numTrustedHops")
    if not isinstance(hops, int) or hops < 0:
        bad.append(f"{env}: numTrustedHops is not set ({hops!r}); the /idp rate limit would key on the proxy address")
    keycloak = [d for d in yaml.safe_load_all(open(f"{out}/keycloak-{env}.yaml")) if d]
    services = {d["metadata"]["name"]: d for d in keycloak if d.get("kind") == "Service"}
    spec = services.get("keycloak", {}).get("spec", {})
    # The API server rejects externalTrafficPolicy on a ClusterIP Service; an exposed Service must set it.
    if spec.get("type") == "ClusterIP" and "externalTrafficPolicy" in spec:
        bad.append(f"{env}: ClusterIP Service keycloak sets externalTrafficPolicy")
    if spec.get("type") != "ClusterIP" and spec.get("externalTrafficPolicy") not in ("Local", "Cluster"):
        bad.append(f"{env}: Service keycloak has no externalTrafficPolicy")
    # The rate limit that needs the client IP must still be there.
    if not any(d.get("kind") == "BackendTrafficPolicy" and d["metadata"]["name"] == "idp" for d in keycloak):
        bad.append(f"{env}: BackendTrafficPolicy idp (rate limit) is gone")
print("  " + ("\n  ".join(bad) if bad else "ok: ClientTrafficPolicy targets the Gateway, offset 0 hops, Service fields valid, rate limit present"))
sys.exit(1 if bad else 0)
PY

echo "== 3e. Password blacklist (IAM-06, decision B5)"
python3 -I - "$OUT" platform/charts/shp-keycloak/values.yaml "$STRICT" <<'PY' || fail=1
import json, sys, yaml
out, values_file, strict = sys.argv[1], sys.argv[2], sys.argv[3] == "--strict"
minimum = yaml.safe_load(open(values_file, encoding="utf-8"))["passwordBlacklist"]["minEntries"]
problems, notes = [], []
for env in ("uat", "prod"):
    docs = [d for d in yaml.safe_load_all(open(f"{out}/keycloak-{env}.yaml")) if d]
    maps = {d["metadata"]["name"]: d for d in docs if d.get("kind") == "ConfigMap"}
    entries = int(maps.get("keycloak-password-blacklist", {}).get("metadata", {}).get("annotations", {})
                  .get("shp.example.org/password-blacklist-entries", 0))
    realm = json.loads(maps.get("keycloak-realm", {}).get("data", {}).get("realm-shp.json", "{}"))
    registration = bool(realm.get("registrationAllowed"))
    notes.append(f"{env}: {entries} entries, self-registration {'allowed' if registration else 'off'}")
    if registration and entries < minimum:
        problems.append(f"{env}: the realm allows self-registration with only {entries} blacklisted passwords (>= {minimum} required)")
    if strict and env == "prod" and entries < minimum:
        problems.append(f"prod: only {entries} blacklisted passwords; run tools/identity/fetch-breached-password-list.sh and set passwordBlacklist.file + requireCuratedList before provisioning")
    if not strict and env == "prod" and entries < minimum:
        notes[-1] += f" (starter list; --strict refuses it: {minimum} entries required)"
print("  " + "\n  ".join(problems + notes))
sys.exit(1 if problems else 0)
PY

echo "== 3f. Keycloak on OCI (IAM-01)"
python3 -I - "$OUT/keycloak-oci.yaml" <<'PY' || fail=1
import re, sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
kinds = {d["kind"] for d in docs}
def one(kind, name):
    return next(d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name)
dep = one("Deployment", "keycloak")["spec"]
c = dep["template"]["spec"]["containers"][0]
env = {e["name"]: e for e in c["env"]}
np = one("NetworkPolicy", "keycloak")["spec"]
egress = np["egress"]
ingress = np["ingress"]
db = [r for r in egress if [p["port"] for p in r["ports"]] == [5432]]
ext_secrets = {d["metadata"]["name"]: d["spec"] for d in docs if d["kind"] == "ExternalSecret"}
secret = ext_secrets.get("keycloak", {"data": []})
realm_text = one("ConfigMap", "keycloak-realm")["data"]["realm-shp.json"]
oidc_placeholders = sorted(set(re.findall(r"\$\{(SHP_OIDC_SECRET_[A-Z0-9_]+)\}", realm_text)))
self_egress_8080 = any(8080 in [p["port"] for p in r.get("ports", [])] and any("podSelector" in t and "namespaceSelector" not in t for t in r.get("to", [])) for r in egress)
self_ingress_8080 = any(8080 in [p["port"] for p in r.get("ports", [])] and any("podSelector" in f and "namespaceSelector" not in f for f in r.get("from", [])) for r in ingress)
checks = {
    "1 replica": dep["replicas"] == 1,
    "start --optimized": c["args"][:2] == ["start", "--optimized"],
    "image pinned by digest": "@sha256:" in c["image"],
    "requests 150m/768Mi, limit 896Mi": c["resources"] == {"requests": {"cpu": "150m", "memory": "768Mi"}, "limits": {"memory": "896Mi"}},
    "no SecretProviderClass": "SecretProviderClass" not in kinds,
    "ExternalSecrets rendered": sorted(ext_secrets) == ["keycloak", "keycloak-audit-rabbit", "keycloak-oidc-clients", "keycloak-otp-client"],
    "Vault secret names": sorted(d["remoteRef"]["key"] for d in secret["data"]) == ["keycloak-admin-password", "keycloak-db-password", "keycloak-smtp-password"],
    "SHP_SMTP_* set": all("SHP_SMTP_" + n in env for n in ("HOST", "PORT", "FROM", "USER", "PASSWORD")),
    "SMTP password from the Secret": "valueFrom" in env.get("SHP_SMTP_PASSWORD", {}),
    "no SHP_K8S_OIDC_ISSUER on OCI": "SHP_K8S_OIDC_ISSUER" not in env,
    "ServiceAccount token not mounted": dep["template"]["spec"]["automountServiceAccountToken"] is False,
    "all realm SHP_OIDC_SECRET_* placeholders injected": len(oidc_placeholders) >= 9 and all(
        env.get(p, {}).get("valueFrom", {}).get("secretKeyRef", {}).get("name") == "keycloak-oidc-clients" for p in oidc_placeholders),
    "self-token NetworkPolicy on :8080": self_egress_8080 and self_ingress_8080,
    "database egress selects pods in data": len(db) == 1 and "ipBlock" not in db[0]["to"][0] and "podSelector" in db[0]["to"][0]
        and db[0]["to"][0]["namespaceSelector"]["matchLabels"]["kubernetes.io/metadata.name"] == "data",
}
bad = [name for name, ok in checks.items() if not ok]
print("  " + ("FAILED: " + ", ".join(bad) if bad else "ok"))
sys.exit(1 if bad else 0)
PY

echo "== 3g. In-cluster PostgreSQL, MongoDB, OpenSearch and Ollama on OCI (GOP-11, ADR-0022)"
python3 -I - "$OUT/data-oci.yaml" "$OUT/keycloak-oci.yaml" <<'PY' || fail=1
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
kc = [d for d in yaml.safe_load_all(open(sys.argv[2])) if d]
def of(kind): return [d for d in docs if d["kind"] == kind]
def one(kind, name): return next(d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name)
bad = []
sets = {d["metadata"]["name"]: d for d in of("StatefulSet")}
if sorted(sets) != ["mongodb", "ollama", "opensearch", "postgresql-keycloak", "postgresql-scheduling"]:
    bad.append(f"StatefulSets are {sorted(sets)}")
for name, s in sets.items():
    pod = s["spec"]["template"]["spec"]
    ctrs = pod["containers"] + pod.get("initContainers", [])
    if not s["spec"].get("volumeClaimTemplates"): bad.append(f"{name}: no PVC")
    if s["spec"]["template"]["metadata"]["labels"]["app.kubernetes.io/name"] != name: bad.append(f"{name}: pod label differs from the name")
    if not pod["securityContext"].get("runAsNonRoot"): bad.append(f"{name}: may run as root")
    for c in ctrs:
        if "@sha256:" not in c["image"]: bad.append(f"{name}/{c['name']}: image not pinned by digest")
        if c["securityContext"].get("allowPrivilegeEscalation") is not False: bad.append(f"{name}/{c['name']}: privilege escalation allowed")
        if any(p.get("hostPort") for p in c.get("ports", [])): bad.append(f"{name}/{c['name']}: host port")
for svc in of("Service"):
    if svc["spec"].get("type", "ClusterIP") != "ClusterIP" or any("nodePort" in p for p in svc["spec"]["ports"]):
        bad.append(f"Service {svc['metadata']['name']} is not ClusterIP-only")
if of("Secret"): bad.append("a Secret is rendered (values must come from ExternalSecret)")
secrets = {d["metadata"]["name"]: d["spec"] for d in of("ExternalSecret")}
if sorted(secrets) != ["mongodb", "postgresql-keycloak", "postgresql-scheduling", "shp-opensearch"]: bad.append(f"ExternalSecrets are {sorted(secrets)}")
for name, spec in secrets.items():
    if (spec["secretStoreRef"]["kind"], spec["secretStoreRef"]["name"]) != ("ClusterSecretStore", "oci-vault"): bad.append(f"{name}: not the oci-vault store")
remote = {n: sorted(d["remoteRef"]["key"] for d in s["data"]) for n, s in secrets.items()}
if remote.get("postgresql-keycloak") != ["keycloak-db-password"]: bad.append("keycloak database password is not the Vault secret Keycloak uses")
if remote.get("postgresql-scheduling") == remote.get("postgresql-keycloak"): bad.append("scheduling and Keycloak databases share a password")
if remote.get("shp-opensearch") != ["opensearch-password", "opensearch-username"]: bad.append("opensearch credentials do not match shp-opensearch Vault keys")
# OpenSearch security + TLS + sizing and Ollama bge-m3 + sizing
os_cm = yaml.safe_load(one("ConfigMap", "opensearch-config")["data"]["opensearch.yml"])
if os_cm.get("plugins.security.disabled") is not False or os_cm.get("plugins.security.ssl.http.enabled") is not True:
    bad.append("opensearch security plugin or HTTP TLS is disabled")
os_pod = sets["opensearch"]["spec"]["template"]["spec"]
if not any((v.get("secret") or {}).get("secretName") == "opensearch-tls" for v in os_pod.get("volumes", [])):
    bad.append("opensearch does not mount Secret opensearch-tls")
os_env = {e["name"]: e for e in os_pod["containers"][0]["env"]}
if os_env.get("OPENSEARCH_JAVA_OPTS", {}).get("value") != "-Xms896m -Xmx896m":
    bad.append("opensearch heap is not -Xms896m -Xmx896m")
ol_c = sets["ollama"]["spec"]["template"]["spec"]["containers"][0]
ol_env = {e["name"]: e.get("value") for e in ol_c["env"]}
if (ol_env.get("OLLAMA_MAX_LOADED_MODELS"), ol_env.get("OLLAMA_NUM_PARALLEL"), ol_env.get("OLLAMA_KEEP_ALIVE")) != ("1", "2", "30m"):
    bad.append(f"ollama env mismatch: {ol_env}")
if not any(m["mountPath"] == "/root/.ollama" for m in ol_c["volumeMounts"]):
    bad.append("ollama does not mount PVC at /root/.ollama")
# Authentication on every database
for name in ("postgresql-keycloak", "postgresql-scheduling"):
    env = {e["name"]: e for e in sets[name]["spec"]["template"]["spec"]["containers"][0]["env"]}
    if "secretKeyRef" not in env["POSTGRES_PASSWORD"].get("valueFrom", {}): bad.append(f"{name}: password is not from a Secret")
mongo = sets["mongodb"]["spec"]["template"]["spec"]
args = mongo["containers"][0]["args"]
if not any(a.startswith("--keyFile=") for a in args): bad.append("mongodb: no keyfile (authentication)")
if "--replSet=rs0" not in args: bad.append("mongodb: not a replica set")
if "MONGO_INITDB_ROOT_PASSWORD" not in [e["name"] for e in mongo["containers"][0]["env"]]: bad.append("mongodb: no root user")
probes = mongo["containers"][0]
if probes["readinessProbe"].get("httpGet") != {"path": "/", "port": "mongodb"}: bad.append("mongodb: readiness does not ask the server for an answer")
live = probes["livenessProbe"]
if live.get("httpGet") != {"path": "/", "port": "mongodb"}: bad.append("mongodb: liveness must use httpGet / on port mongodb")
if (live.get("timeoutSeconds") or 0) < 5 or (live.get("failureThreshold") or 0) < 6:
    bad.append(f"mongodb: liveness timeout/threshold too tight ({live.get('timeoutSeconds')}/{live.get('failureThreshold')})")
init = next((c for c in mongo["containers"] if c["name"] == "replset-init"), None)
script = init["command"][-1] if init else ""
if "NotYetInitialized" not in script or "rs.initiate" not in script: bad.append("mongodb: replica set initialisation is not guarded by rs.status()")
if script.count('members: [{ _id: 0') != 1: bad.append("mongodb: replica set is not a single member")
import re
active = "\n".join(line for line in script.splitlines() if not line.lstrip().startswith("#"))
if not re.search(r"&&\s*pause=600\s*\|\|\s*\{[^}]*pause=30", active):
    bad.append("mongodb: replica set check does not back off to 600s on success and 30s on failure")
# TERM must end replset-init at once, also while mongosh runs. The real script runs with a stub mongosh that hangs.
import os, pathlib, signal, subprocess, tempfile, time
with tempfile.TemporaryDirectory() as stub:
    pathlib.Path(stub, "mongosh").write_text("#!/bin/sh\necho started > \"$STUB/started\"\nexec sleep 30\n")
    os.chmod(f"{stub}/mongosh", 0o755)
    for delay, what in ((0.3, "in the first round"), (1.5, "while mongosh runs")):
        proc = subprocess.Popen(["sh", "-c", script], env={"PATH": f"{stub}:{os.environ['PATH']}", "STUB": stub,
                                "MONGO_ROOT_USERNAME": "u", "MONGO_ROOT_PASSWORD": "stub"},
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        time.sleep(delay)
        proc.send_signal(signal.SIGTERM)
        try:
            if proc.wait(timeout=3) != 0: bad.append(f"mongodb: replset-init TERM {what}: exit {proc.returncode}")
        except subprocess.TimeoutExpired:
            bad.append(f"mongodb: replset-init does not end on TERM {what}")
        finally:
            try: os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError: pass
    if not pathlib.Path(stub, "started").exists(): bad.append("mongodb: replset-init never started mongosh")
# Isolation: deny by default, each database admits only its own clients
policies = {d["metadata"]["name"]: d["spec"] for d in of("NetworkPolicy")}
if policies.get("default-deny", {}).get("podSelector") != {} or policies["default-deny"].get("ingress") or policies["default-deny"].get("egress"):
    bad.append("default-deny is not a deny-all policy")
def peers(policy, port):
    return [f for r in policy["ingress"] if [p["port"] for p in r["ports"]] == [port] for f in r["from"]]
def sources(policy, port):
    return [(f["namespaceSelector"]["matchLabels"]["kubernetes.io/metadata.name"] if "namespaceSelector" in f else "same-pods") for f in peers(policy, port)]
BACKUP_PEER = {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "data"}}, "podSelector": {"matchLabels": {"app.kubernetes.io/component": "backup"}}}
def admits_client_and_backup(policy, client_ns):
    ps = peers(policy, 5432)
    other = [f for f in ps if f != BACKUP_PEER]
    return len(ps) == 2 and len(other) == 1 and (other[0].get("namespaceSelector") or {}).get("matchLabels", {}).get("kubernetes.io/metadata.name") == client_ns
if not admits_client_and_backup(policies["postgresql-keycloak"], "shp-iam"): bad.append("Keycloak database does not admit exactly shp-iam and the data backup pod on 5432")
if not admits_client_and_backup(policies["postgresql-scheduling"], "shp-apps"): bad.append("scheduling database does not admit exactly shp-apps and the data backup pod on 5432")
AI_PEER = [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "shp-apps"}}, "podSelector": {"matchLabels": {"app.kubernetes.io/name": "ai"}}}]
if peers(policies["opensearch"], 9200) != AI_PEER: bad.append("opensearch does not admit exactly shp-apps/ai on 9200")
if peers(policies["ollama"], 11434) != AI_PEER: bad.append("ollama does not admit exactly shp-apps/ai on 11434")
if "shp-iam" in sources(policies["postgresql-scheduling"], 5432) or "shp-iam" in sources(policies["mongodb"], 27017): bad.append("shp-iam reaches a database that is not its own")
# The pod labels and host that Keycloak (envs/oci/keycloak.yaml) points at must exist
kc_policy = next(d for d in kc if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == "keycloak")["spec"]["egress"]
wanted = next(r["to"][0]["podSelector"]["matchLabels"] for r in kc_policy if [p["port"] for p in r["ports"]] == [5432])
labels = sets["postgresql-keycloak"]["spec"]["template"]["metadata"]["labels"]
if any(labels.get(k) != v for k, v in wanted.items()): bad.append(f"pod labels {labels} do not match Keycloak's database selector {wanted}")
# envs/oci/keycloak.yaml database.host is postgresql-keycloak.data.svc.cluster.local: Service postgresql-keycloak in data on 5432
if ("postgresql-keycloak", 5432) not in {(d["metadata"]["name"], p["port"]) for d in of("Service") for p in d["spec"]["ports"]}: bad.append("no Service postgresql-keycloak on 5432")
print("  " + ("\n  ".join(bad) if bad else "ok: 3 StatefulSets with PVCs, ClusterIP only, passwords from ExternalSecret, MongoDB replica set with keyfile and guarded init, databases isolated"))
sys.exit(1 if bad else 0)
PY

echo "== 3h. OCI Vault, External Secrets Operator and the metadata endpoint (GOP-16, ADR-0025)"
python3 -I - "$OUT" "$STRICT" <<'PY' || fail=1
import glob, ipaddress, os, re, sys, yaml
out = sys.argv[1]
IMDS = ipaddress.ip_address("169.254.169.254")
bad = []
def load(path): return [d for d in yaml.safe_load_all(open(path)) if d]
secrets, data, brokers, kc = load(f"{out}/secrets-oci.yaml"), load(f"{out}/data-oci.yaml"), load(f"{out}/brokers-oci.yaml"), load(f"{out}/keycloak-oci.yaml")
secrets_empty = load(f"{out}/secrets-oci-empty.yaml")
of = lambda docs, kind: [d for d in docs if d["kind"] == kind]

# 0. Committed envs/oci/secrets.yaml (all three fields empty): only the operator NetworkPolicy renders
for kind in ("ClusterSecretStore", "ExternalSecret"):
    if of(secrets_empty, kind): bad.append(f"empty oci config renders {kind} objects")
empty_np = sorted((d["metadata"]["namespace"], d["metadata"]["name"]) for d in of(secrets_empty, "NetworkPolicy"))
EXPECTED_NP = [("external-secrets", "external-secrets"), ("external-secrets", "external-secrets-controller")]
if empty_np != EXPECTED_NP: bad.append(f"empty oci config must render only the two external-secrets NetworkPolicies, got {empty_np}")

# 1. The store: instance principal, no credential
stores = of(secrets, "ClusterSecretStore")
if [s["metadata"]["name"] for s in stores] != ["oci-vault"]: bad.append("expected exactly one ClusterSecretStore oci-vault")
else:
    oracle = stores[0]["spec"]["provider"]["oracle"]
    if oracle.get("principalType") != "InstancePrincipal": bad.append(f"oci-vault principalType is {oracle.get('principalType')}")
    if "auth" in oracle: bad.append("oci-vault carries an auth block (API key reference)")
    for field in ("vault", "region", "compartment"):
        if not oracle.get(field): bad.append(f"oci-vault has no {field}")

# 2. ExternalSecrets: names only, one store, one hour, no overlap with shp-data and shp-keycloak
external = of(secrets, "ExternalSecret")
mine = [(d["metadata"]["namespace"], d["metadata"]["name"]) for d in external]
if len(set(mine)) != len(mine): bad.append("duplicate ExternalSecret in shp-secrets")
for other, label in ((data, "shp-data"), (brokers, "shp-brokers"), (kc, "shp-keycloak")):
    for d in of(other, "ExternalSecret"):
        ref = d["spec"]["secretStoreRef"]
        if (ref["kind"], ref["name"]) != ("ClusterSecretStore", "oci-vault"): bad.append(f"{label}: {d['metadata']['name']} does not use ClusterSecretStore oci-vault")
        target = d["spec"].get("target", {}).get("name", d["metadata"]["name"])
        for ns, name in mine:
            if name == target and ns == d["metadata"].get("namespace"): bad.append(f"{label} and shp-secrets both create Secret {ns}/{name}")
for d in external:
    spec, name = d["spec"], d["metadata"]["name"]
    if spec["refreshInterval"] != "1h": bad.append(f"{name}: refreshInterval is {spec['refreshInterval']}")
    if (spec["secretStoreRef"]["kind"], spec["secretStoreRef"]["name"]) != ("ClusterSecretStore", "oci-vault"): bad.append(f"{name}: not the oci-vault store")
    for item in spec["data"]:
        if set(item) != {"secretKey", "remoteRef"} or set(item["remoteRef"]) != {"key"}: bad.append(f"{name}: data entry is not a plain Vault reference: {sorted(item)}")
need = {("monitoring", "grafana-admin"): {"admin-user", "admin-password"}, ("shp-apps", "shp-clinical-keys"): {"national-id-enc-key", "national-id-hash-key"},
        ("shp-apps", "shp-object-storage"): {"s3-access-key", "s3-secret-key"},
        ("shp-apps", "shp-llm-credentials"): {"deepseek-api-key", "gemini-api-key"},
        ("shp-apps", "shp-opensearch"): {"opensearch-username", "opensearch-password"},
        ("shp-apps", "shp-ai-db"): {"mongodb-uri"},
        ("shp-apps", "shp-ai-broker"): {"rabbitmq-url"},
        ("shp-apps", "shp-ml-db"): {"mongodb-uri"},
        ("shp-apps", "shp-ml-broker"): {"rabbitmq-url"},
        ("shp-apps", "shp-audit-storage"): {"azurite-audit-account", "azurite-audit-key", "connection-string"},
        ("shp-apps", "shp-oidc-clients"): {"shp-api", *(f"svc-{s}" for s in ("gateway", "scheduling", "clinical", "document", "notification", "audit", "ai", "ml"))},
        ("shp-apps", "shp-backup-keys"): {"backup-age-public-key"}, ("data", "redis-credentials"): {"redis-password"},
        ("data", "rabbitmq-credentials"): {"rabbitmq-default-user", "rabbitmq-default-pass"},
        ("data", "azurite-audit-credentials"): {"azurite-audit-account", "azurite-audit-key"},
        ("data", "smtp-relay-credentials"): {"smtp-relay-username", "smtp-relay-password"},
        ("shp-iam", "keycloak-client-secrets"): {f"svc-{s}" for s in ("gateway", "scheduling", "clinical", "document", "notification", "audit", "ai", "ml")}}
found = {(d["metadata"]["namespace"], d["metadata"]["name"]): {i["secretKey"] for i in d["spec"]["data"]} for d in external}
for key, keys in need.items():
    if found.get(key) != keys: bad.append(f"ExternalSecret {key[0]}/{key[1]}: keys {sorted(found.get(key, []))}, expected {sorted(keys)}")
secrets_doc = open("envs/oci/secrets.yaml").read()
# Expand brace shorthand in envs/oci/secrets.yaml comments for Vault name documentation check
expanded_doc = secrets_doc
for m in re.finditer(r"([A-Za-z0-9_-]+)\{([A-Za-z0-9_,-]+)\}", secrets_doc):
    expanded_doc += " " + " ".join(m.group(1) + item for item in m.group(2).split(","))
all_ext = external + of(data, "ExternalSecret") + of(brokers, "ExternalSecret") + of(kc, "ExternalSecret") + of(load(f"{out}/backups-oci.yaml"), "ExternalSecret") + of(load(f"{out}/audit-copy-oci.yaml"), "ExternalSecret")
for d in all_ext:
    for item in d["spec"]["data"]:
        vkey = item["remoteRef"]["key"]
        if vkey not in expanded_doc:
            bad.append(f"OCI Vault secret {vkey!r} (referenced by {d['metadata']['namespace']}/{d['metadata']['name']}) is not documented in envs/oci/secrets.yaml")

# 3. No plaintext: no Secret object, no inline value anywhere in the render
if of(secrets, "Secret"): bad.append("a Secret is rendered by shp-secrets")
text = open(f"{out}/secrets-oci.yaml").read()
for marker in ("stringData", "PRIVATE KEY", "AGE-SECRET-KEY", "accessKey", "secretKey: |"):
    if marker in text: bad.append(f"shp-secrets render contains {marker!r}")
if "fingerprint" in text.lower() or "privatekey" in text.lower(): bad.append("shp-secrets render names an API key credential")

# 4. The metadata endpoint: only External Secrets Operator may allow it
def port_hits(p):
    port = p.get("port", 80)
    if port == "http": return True
    if not isinstance(port, int): return False
    return port <= 80 <= p.get("endPort", port)
def covers(rule):
    ports = rule.get("ports")
    if ports and not any(port_hits(p) for p in ports): return False
    if not rule.get("to"): return True        # no destination: every destination
    for peer in rule["to"]:
        block = peer.get("ipBlock")
        if block is None:
            # podSelector: {} and namespaceSelector: {} select pods, never an address outside the cluster pod network;
            # only a peer with no selector at all means every destination
            if "namespaceSelector" not in peer and "podSelector" not in peer: return True
            continue
        if IMDS in ipaddress.ip_network(block["cidr"], strict=False) and not any(IMDS in ipaddress.ip_network(e, strict=False) for e in block.get("except", [])):
            return True
    return False
policies = []
OCI_FILES = ("secrets-oci*.yaml", "data-oci.yaml", "brokers-oci.yaml", "keycloak-oci.yaml", "baseline-oci.yaml", "oci-*.yaml")
scanned = sorted({f for pat in OCI_FILES for f in glob.glob(f"{out}/{pat}")})   # OCI renders only (not uat-*, prod-*, ml-retrain-*); not out/addons: third-party charts
for f in scanned:
    policies += [d for d in load(f) if d["kind"] == "NetworkPolicy"]
my = {(d["metadata"]["namespace"], d["metadata"]["name"]): d["spec"] for d in of(secrets, "NetworkPolicy")}
for d in policies:
    ns = d["metadata"].get("namespace")
    if (ns, d["metadata"]["name"]) == ("external-secrets", "external-secrets-controller"): continue   # the only verified exemption, checked below
    for rule in d["spec"].get("egress") or []:
        if covers(rule): bad.append(f"NetworkPolicy {ns}/{d['metadata']['name']} allows 169.254.169.254")
        # broad 0.0.0.0/0 is only the Entra ID token endpoint of ml-retrain: HTTPS only, metadata endpoint excepted (covers() proved the latter)
        broad_ok = [p.get("port") for p in rule.get("ports") or []] == [443]
        namespace_wide = not (d["spec"].get("podSelector") or {}).get("matchLabels")    # podSelector: {} would override every service allowlist
        if ns == "shp-apps" and (namespace_wide or not broad_ok) and any((p.get("ipBlock") or {}).get("cidr") == "0.0.0.0/0" for p in rule.get("to") or []): bad.append(f"NetworkPolicy {ns}/{d['metadata']['name']} adds broad 0.0.0.0/0 egress (overrides service allowlists)")
deny, ctl = my.get(("external-secrets", "external-secrets")), my.get(("external-secrets", "external-secrets-controller"))
if deny is None: bad.append("no default-deny NetworkPolicy for the external-secrets namespace")
else:
    if deny["podSelector"] != {} or set(deny["policyTypes"]) != {"Ingress", "Egress"}: bad.append("the external-secrets policy is not a deny-by-default policy for every pod of its namespace")
    if any(covers(r) for r in deny["egress"]): bad.append("the namespace-wide external-secrets policy allows 169.254.169.254 (only the controller may)")
    # base policy: exactly two egress rules, DNS and kube-apiserver; no public HTTPS, nothing else
    eg = deny.get("egress") or []
    if len(eg) != 2: bad.append(f"the namespace-wide external-secrets policy must have exactly 2 egress rules (DNS, kube-apiserver), got {len(eg)}")
    def is_dns(r):
        to, ports = r.get("to") or [], r.get("ports") or []
        sel = lambda x: ((x.get("namespaceSelector") or {}).get("matchLabels") or {}).get("kubernetes.io/metadata.name") == "kube-system" \
                        or ((x.get("podSelector") or {}).get("matchLabels") or {}).get("k8s-app") == "kube-dns"
        return len(to) >= 1 and all("ipBlock" not in x and sel(x) for x in to) and \
               sorted((p.get("protocol"), p.get("port")) for p in ports) == [("TCP", 53), ("UDP", 53)]
    def is_api(r):
        to, ports = r.get("to") or [], r.get("ports") or []
        def private(x):
            blk = x.get("ipBlock")
            if not blk or set(x) != {"ipBlock"} or blk.get("except"): return False
            net = ipaddress.ip_network(blk["cidr"], strict=False)
            return net.prefixlen >= 8 and net.is_private
        return len(to) >= 1 and all(private(x) for x in to) and \
               sorted((p.get("protocol"), p.get("port")) for p in ports) == [("TCP", 443), ("TCP", 6443)]
    if sum(1 for r in eg if is_dns(r)) != 1: bad.append("the namespace-wide external-secrets policy needs exactly one DNS egress rule (UDP/TCP 53 to kube-system / kube-dns)")
    if sum(1 for r in eg if is_api(r)) != 1: bad.append("the namespace-wide external-secrets policy needs exactly one kube-apiserver egress rule (TCP 443/6443 to private API server CIDRs)")
    for r in eg:
        if not is_dns(r) and not is_api(r): bad.append(f"the namespace-wide external-secrets policy has an unexpected egress rule: {r}")
if ctl is None: bad.append("no external-secrets-controller NetworkPolicy")
else:
    if (ctl["podSelector"] or {}).get("matchLabels") != {"app.kubernetes.io/name": "external-secrets"}: bad.append("the controller policy does not select exactly app.kubernetes.io/name: external-secrets")
    CTL_EGRESS = [
        {"to": [{"ipBlock": {"cidr": "169.254.169.254/32"}}], "ports": [{"port": 80, "protocol": "TCP"}]},
        {"to": [{"ipBlock": {"cidr": "0.0.0.0/0", "except": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"]}}], "ports": [{"port": 443, "protocol": "TCP"}]},
    ]
    norm = lambda r: {"to": [{"ipBlock": {"cidr": x["ipBlock"]["cidr"], **({"except": sorted(x["ipBlock"]["except"])} if x["ipBlock"].get("except") else {})}} if set(x) == {"ipBlock"} else x for x in r.get("to") or []],
                      "ports": r.get("ports"), **{k: v for k, v in r.items() if k not in ("to", "ports")}}
    want = [norm(r) for r in CTL_EGRESS]
    got = [norm(r) for r in ctl.get("egress") or []]
    if len(got) != 2: bad.append(f"the controller policy must have exactly 2 egress rules (IMDS, OCI Vault HTTPS), got {len(got)}")
    if want[0] not in got: bad.append("the controller policy must allow exactly 169.254.169.254/32 on TCP 80 (ports == [{port: 80, protocol: TCP}])")
    if want[1] not in got: bad.append("the controller policy must have exactly one HTTPS rule: TCP 443 to 0.0.0.0/0 except 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16")
    if len(got) == 2 and want[0] in got and want[1] in got and got[0] == got[1]: bad.append("the controller policy has a duplicated egress rule")
    for r in got:
        if r not in want: bad.append(f"the controller policy has an unexpected egress rule: {r}")
if sorted(my) != EXPECTED_NP: bad.append(f"shp-secrets must render only the two external-secrets NetworkPolicies, got {sorted(my)}")
# Namespaces with a default-deny egress policy: it must still select every pod
for ns in ("data",):
    deny = [d for d in policies if d["metadata"].get("namespace") == ns and d["metadata"]["name"] == "default-deny"]
    if not deny or deny[0]["spec"]["podSelector"] != {}: bad.append(f"{ns}: no default-deny policy for every pod")

# 5. The operator add-on: single node sizing of oci-k3d-runtime.md section 5 (30m CPU, 96Mi, limit 192Mi)
sizing = {"cpu": 0, "request": 0, "limit": 0}
mi = lambda v: int(str(v).removesuffix("Mi"))
for d in load(f"{out}/addons/external-secrets.yaml"):
    if d["kind"] != "Deployment": continue
    if d["spec"].get("replicas", 1) != 1: bad.append(f"external-secrets: {d['metadata']['name']} has {d['spec']['replicas']} replicas")
    for c in d["spec"]["template"]["spec"]["containers"]:
        r = c["resources"]
        sizing["cpu"] += int(str(r["requests"]["cpu"]).removesuffix("m")); sizing["request"] += mi(r["requests"]["memory"]); sizing["limit"] += mi(r["limits"]["memory"])
        if c["securityContext"].get("allowPrivilegeEscalation") is not False or d["spec"]["template"]["spec"]["securityContext"].get("runAsNonRoot") is not True:
            bad.append(f"external-secrets: {c['name']} may run as root or escalate")
if sizing != {"cpu": 30, "request": 96, "limit": 192}: bad.append(f"external-secrets sizing is {sizing}, expected 30m / 96Mi / 192Mi")
crds = [d for d in load(f"{out}/addons/external-secrets.yaml") if d["kind"] == "CustomResourceDefinition"]
# 6. CRDs of the rendered chart (0.16.2) serve the API version we render and know the Oracle provider fields
served = {}
for d in crds:
    served[d["spec"]["names"]["kind"]] = {v["name"]: v for v in d["spec"]["versions"] if v.get("served")}
for kind, docs in (("ClusterSecretStore", stores), ("ExternalSecret", external)):
    if "v1" not in served.get(kind, {}): bad.append(f"the operator CRD {kind} does not serve external-secrets.io/v1")
    for d in docs:
        if d["apiVersion"] != "external-secrets.io/v1": bad.append(f"{kind} {d['metadata']['name']} uses apiVersion {d['apiVersion']}, expected external-secrets.io/v1")
# every rendered OCI ClusterSecretStore and ExternalSecret against the openAPIV3Schema of the served CRD (required, types, enums, unknown fields)
def check(v, sc, path, errs):
    if sc.get("x-kubernetes-int-or-string"):
        if not isinstance(v, (int, str)) or isinstance(v, bool): errs.append(f"{path}: expected int or string")
        return
    if v is None:
        if not sc.get("nullable"): errs.append(f"{path}: null is not allowed")
        return
    t = sc.get("type")
    ok = {"object": lambda: isinstance(v, dict), "array": lambda: isinstance(v, list), "string": lambda: isinstance(v, str),
          "boolean": lambda: isinstance(v, bool), "integer": lambda: isinstance(v, int) and not isinstance(v, bool),
          "number": lambda: isinstance(v, (int, float)) and not isinstance(v, bool)}
    if t in ok and not ok[t](): errs.append(f"{path}: expected {t}, got {type(v).__name__}"); return
    if "enum" in sc and v not in sc["enum"]: errs.append(f"{path}: {v!r} is not one of {sc['enum']}")
    if isinstance(v, str):
        if "minLength" in sc and len(v) < sc["minLength"]: errs.append(f"{path}: shorter than {sc['minLength']}")
        if "pattern" in sc and not re.search(sc["pattern"], v): errs.append(f"{path}: does not match {sc['pattern']}")
    if isinstance(v, list):
        if "minItems" in sc and len(v) < sc["minItems"]: errs.append(f"{path}: fewer than {sc['minItems']} items")
        for i, item in enumerate(v):
            if "items" in sc: check(item, sc["items"], f"{path}[{i}]", errs)
    if isinstance(v, dict):
        props = sc.get("properties", {})
        for r in sc.get("required", []):
            if r not in v: errs.append(f"{path}: missing required field {r}")
        for k, item in v.items():
            if k in props: check(item, props[k], f"{path}.{k}", errs)
            elif isinstance(sc.get("additionalProperties"), dict): check(item, sc["additionalProperties"], f"{path}.{k}", errs)
            elif sc.get("additionalProperties") is True or sc.get("x-kubernetes-preserve-unknown-fields"): continue
            else: errs.append(f"{path}.{k}: unknown field (not in the CRD schema)")
crd_checked = 0
for path in scanned:
    f = os.path.basename(path)
    for d in load(path):
        if d.get("kind") not in ("ClusterSecretStore", "ExternalSecret"): continue
        sc = served.get(d["kind"], {}).get(d["apiVersion"].split("/")[-1], {}).get("schema", {}).get("openAPIV3Schema")
        if sc is None: bad.append(f"{f}: {d['kind']} {d['metadata']['name']}: no served CRD schema for {d['apiVersion']}"); continue
        crd_checked += 1
        errs = []
        body = {k: v for k, v in d.items() if k not in ("apiVersion", "kind", "metadata")}   # metadata and type meta are validated by the API server itself
        top = {**sc, "required": [r for r in sc.get("required", []) if r in body or r not in ("apiVersion", "kind", "metadata")]}
        check(body, top, "", errs)
        bad += [f"{f}: {d['kind']} {d['metadata']['name']}: {e}" for e in errs]
if crd_checked == 0: bad.append("no ClusterSecretStore or ExternalSecret found in the OCI renders to validate against the CRD schema")
if "v1" in served.get("ClusterSecretStore", {}):
    props = served["ClusterSecretStore"]["v1"]["schema"]["openAPIV3Schema"]["properties"]["spec"]["properties"]["provider"]["properties"].get("oracle", {}).get("properties", {})
    for field in ("vault", "compartment", "region", "principalType"):
        if field not in props: bad.append(f"the ClusterSecretStore CRD has no spec.provider.oracle.{field}")
# only the controller Deployment carries the label the controller NetworkPolicy selects (webhook and cert-controller must not get IMDS)
labelled = sorted(d["metadata"]["name"] for d in load(f"{out}/addons/external-secrets.yaml")
                  if d["kind"] == "Deployment" and d["spec"]["template"]["metadata"].get("labels", {}).get("app.kubernetes.io/name") == "external-secrets")
if labelled != ["external-secrets"]: bad.append(f"app.kubernetes.io/name: external-secrets must select only the controller Deployment, got {labelled}")
print("  " + ("\n  ".join(bad) if bad else f"ok: store oci-vault uses InstancePrincipal; {len(external)} ExternalSecrets of plain Vault references; no overlap with shp-data/shp-keycloak; only the operator may reach 169.254.169.254; operator {sizing}"))
sys.exit(1 if bad else 0)
PY

echo "== 3i. OCI service data wiring (GOP-13, ADR-0021 to ADR-0025)"
python3 -I - "$OUT" <<'PY' || fail=1
import glob, os, sys, yaml
out = sys.argv[1]
load = lambda f: [d for d in yaml.safe_load_all(open(f)) if d]
bad = []
names = sorted(os.path.basename(os.path.dirname(f)) for f in glob.glob("envs/oci/*/values.yaml"))
# What External Secrets creates in shp-apps: Secret name -> keys
secrets = {d["metadata"]["name"]: {i["secretKey"] for i in d["spec"]["data"]} for d in load(f"{out}/secrets-oci.yaml")
           if d["kind"] == "ExternalSecret" and d["metadata"]["namespace"] == "shp-apps"}
PRIVATE = {"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"}
used = 0
# Env names that hold a credential; a non-secret setting such as TOKEN_ENDPOINT or TOKEN_URL is not one
CRED_WORDS = ("PASSWORD", "PASSWD", "SECRET", "API_KEY", "APIKEY", "ACCESS_KEY", "PRIVATE_KEY", "ACCESS_TOKEN", "AUTH_TOKEN", "CONNECTION_STRING")
def is_credential(var, value):
    n = var.upper()
    if not value: return False
    if any(w in n for w in CRED_WORDS) or n.endswith("_KEY") or n.endswith("_TOKEN") or n == "TOKEN": return True
    if n.endswith("_URI") or n.endswith("_URL"): return "@" in str(value)   # a URI that embeds user:password@
    return False
flows = {"audit": ("azurite", 10000), "scheduling": ("postgresql-scheduling", 5432), "notification": ("smtp", 1587)}
found = set()
for name in names:
    path = f"{out}/oci-svc-{name}.yaml"
    if not os.path.exists(path): bad.append(f"{name}: not rendered by step 3g"); continue
    docs = load(path)
    text = open(path).read()
    # No Azure identity, Key Vault CSI or JDBC plugin settings
    for marker in ("azure.workload.identity", "SecretProviderClass", "secrets-store.csi", "AZURE_CLIENT_ID", "AZURE_TENANT_ID", "authenticationPluginClassName", "AzurePostgresqlAuthenticationPlugin", "azurecr.io"):
        if marker in text: bad.append(f"{name}: renders {marker!r}")
    for d in docs:
        pod = (d.get("spec", {}).get("template", {}).get("spec") if d["kind"] in ("Deployment", "Rollout") else None)
        if not pod: continue
        for c in pod["containers"] + pod.get("initContainers", []):
            for e in c.get("env", []):
                ref = e.get("valueFrom", {}).get("secretKeyRef")
                if ref:
                    used += 1
                    if ref["name"] not in secrets: bad.append(f"{name}: {e['name']} reads Secret {ref['name']}, which shp-secrets does not create in shp-apps")
                    elif ref["key"] not in secrets[ref["name"]]: bad.append(f"{name}: {e['name']} reads key {ref['key']} that Secret {ref['name']} does not have")
                elif is_credential(e["name"], e.get("value")):
                    bad.append(f"{name}: {e['name']} carries a plaintext value")
        if any("csi" in v for v in pod.get("volumes", [])): bad.append(f"{name}: mounts a CSI volume")
    # Egress: per flow, no catch-all, azurite only for audit
    for d in docs:
        if d["kind"] != "NetworkPolicy": continue
        for rule in d["spec"].get("egress") or []:
            ports = [p.get("port") for p in rule.get("ports") or []]
            for peer in rule.get("to") or [{}]:
                block = peer.get("ipBlock")
                if not peer:
                    bad.append(f"{name}: an egress rule has no destination (every destination)")
                if block and block["cidr"] in ("0.0.0.0/0", "::/0"):
                    if ports != [443] or not PRIVATE <= set(block.get("except", [])): bad.append(f"{name}: broad egress {block['cidr']} must be port 443 only with private ranges excluded")
                    if name not in ("document", "ai"): bad.append(f"{name}: Internet egress is only for document and ai")
                elif block: bad.append(f"{name}: egress to address range {block['cidr']}")
                ns = (peer.get("namespaceSelector") or {}).get("matchLabels", {}).get("kubernetes.io/metadata.name")
                label = (peer.get("podSelector") or {}).get("matchLabels", {}).get("app.kubernetes.io/name")
                if (label == "azurite" or 10000 in ports) and name != "audit": bad.append(f"{name}: egress to azurite")
                if label == "postgresql-scheduling" and name != "scheduling": bad.append(f"{name}: egress to the scheduling database")
                if label == "smtp" and name != "notification": bad.append(f"{name}: egress to smtp")
                for svc, (lbl, port) in flows.items():
                    if name == svc and ns == "data" and label == lbl and port in ports: found.add(svc)
    eg = next((d for d in docs if d["kind"] == "NetworkPolicy"), None)
    if eg is None or not eg["spec"].get("egress"): bad.append(f"{name}: no egress allowlist")
# Required restricted flows: checked after every service was read
for svc, (lbl, port) in flows.items():
    if svc in names and svc not in found: bad.append(f"{svc}: no egress to {lbl} (port {port})")
print("  " + ("\n  ".join(bad) if bad else f"ok: {len(names)} OCI services render; {used} secretEnv references exist in shp-apps; no Azure identity, CSI or JDBC plugin; no plaintext secret; no catch-all egress; azurite only for audit"))
sys.exit(1 if bad else 0)
PY

echo "== 3j. Off-VM backups on OCI (GOP-18, ADR-0022, ADR-0025)"
python3 -I - "$OUT/backups-oci.yaml" "$OUT/backups-oci-empty.yaml" <<'PY' || fail=1
import re, sys, yaml
full_path, empty_path = sys.argv[1], sys.argv[2]
docs = [d for d in yaml.safe_load_all(open(full_path)) if d]
empty_docs = [d for d in yaml.safe_load_all(open(empty_path)) if d]
bad = []

if empty_docs:
    bad.append(f"empty backups config must render 0 resources, got {len(empty_docs)}")

cjs = [d for d in docs if d["kind"] == "CronJob"]
if len(cjs) != 5:
    bad.append(f"expected 5 backup CronJobs, got {len(cjs)}")
minutes = set()
for cj in cjs:
    name, spec = cj["metadata"]["name"], cj["spec"]
    m = re.match(r"^(\d+) \* \* \* \*$", spec.get("schedule", ""))
    if not m or not (0 <= int(m.group(1)) <= 59):
        bad.append(f"{name}: schedule {spec.get('schedule')!r} is not hourly")
    else:
        minutes.add(int(m.group(1)))
    if spec.get("concurrencyPolicy") != "Forbid":
        bad.append(f"{name}: concurrencyPolicy is {spec.get('concurrencyPolicy')!r}, expected Forbid")
    pod = spec["jobTemplate"]["spec"]["template"]["spec"]
    if (pod.get("securityContext") or {}).get("runAsNonRoot") is not True:
        bad.append(f"{name}: pod securityContext.runAsNonRoot is not true")
    for c in pod.get("containers", []):
        sc = c.get("securityContext") or {}
        if sc.get("allowPrivilegeEscalation") is not False:
            bad.append(f"{name}/{c['name']}: allowPrivilegeEscalation is not false")
        if "ALL" not in (sc.get("capabilities") or {}).get("drop", []):
            bad.append(f"{name}/{c['name']}: capabilities.drop does not include ALL")
        if not re.search(r"@sha256:[0-9a-f]{64}$", c.get("image", "")):
            bad.append(f"{name}/{c['name']}: image not pinned by @sha256: digest")
        for e in c.get("env", []):
            if any(w in e["name"].upper() for w in ("PASSWORD", "SECRET", "KEY", "TOKEN")):
                if "value" in e or "secretKeyRef" not in (e.get("valueFrom") or {}):
                    bad.append(f"{name}/{c['name']}: env {e['name']} must come from secretKeyRef")
if len(cjs) == 5 and len(minutes) != 5:
    bad.append(f"backup CronJobs are not staggered (distinct minutes: {sorted(minutes)})")

if any(d["kind"] == "Secret" for d in docs):
    bad.append("shp-backups rendered a plaintext Secret")
text = open(full_path).read()
for marker in ("AGE-SECRET-KEY", "PRIVATE KEY"):
    if marker in text:
        bad.append(f"shp-backups render contains {marker!r}")
script_cm = next((d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "backup-script"), None)
script = (script_cm or {}).get("data", {}).get("backup.sh", "")
if "age -r" not in script:
    bad.append("backup.sh does not encrypt with age (-r)")

nps = [d for d in docs if d["kind"] == "NetworkPolicy"]
if len(nps) != 1 or nps[0]["metadata"]["name"] != "backup":
    bad.append(f"expected exactly one NetworkPolicy 'backup', got {[d['metadata']['name'] for d in nps]}")
else:
    spec = nps[0]["spec"]
    if (spec.get("podSelector") or {}).get("matchLabels") != {"app.kubernetes.io/component": "backup"}:
        bad.append("backup NetworkPolicy does not select app.kubernetes.io/component: backup")
    if spec.get("ingress"):
        bad.append("backup NetworkPolicy must not allow ingress")
    EXCLUDED = {"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"}
    STORE_PORTS = {("TCP", 5432), ("TCP", 27017), ("TCP", 15672), ("TCP", 8080)}
    dns = https = stores = 0
    for r in spec.get("egress") or []:
        to, ports = r.get("to") or [], sorted((p.get("protocol"), p.get("port")) for p in r.get("ports") or [])
        if ports == [("TCP", 53), ("UDP", 53)] and len(to) == 1 and "ipBlock" not in to[0] and ((to[0].get("namespaceSelector") or {}).get("matchLabels") or {}).get("kubernetes.io/metadata.name") == "kube-system":
            dns += 1
        elif ports == [("TCP", 443)] and len(to) == 1 and set(to[0]) == {"ipBlock"} and to[0]["ipBlock"].get("cidr") == "0.0.0.0/0" and EXCLUDED <= set(to[0]["ipBlock"].get("except") or []):
            https += 1
        elif len(ports) == 1 and ports[0] in STORE_PORTS and len(to) == 1 and "ipBlock" not in to[0] and "podSelector" in to[0]:
            stores += 1
        else:
            bad.append(f"backup NetworkPolicy has unexpected egress rule: {r}")
    if (dns, https, stores) != (1, 1, 5):
        bad.append(f"backup NetworkPolicy egress counts (dns, https, stores) = {(dns, https, stores)}, expected (1, 1, 5)")

print("  " + ("\n  ".join(bad) if bad else "ok: empty config renders 0 objects; 5 staggered Forbid CronJobs non-root + @sha256:; age encryption; no plaintext secrets; NetworkPolicy restricts egress to DNS, stores, and public 443 (IMDS/RFC1918 excluded)"))
sys.exit(1 if bad else 0)
PY
bash -n tools/restore-oci-backup.sh || fail=1
bash -n platform/charts/shp-backups/files/backup.sh || fail=1
bash -n tools/validate.sh || fail=1

echo "== 3k. Immutable audit copy (GOP-19)"
shellcheck platform/charts/shp-audit-copy/files/copy-audit.sh || fail=1
bash -n platform/charts/shp-audit-copy/files/copy-audit.sh || fail=1
python3 -I - "$OUT" <<'PY_AUDIT' || { rc=$?; echo "  FAIL: 3k audit-copy Python check failed (exit $rc)" >&2; fail=1; }
import os, re, sys, yaml
out = sys.argv[1]
def load(name):
    with open(os.path.join(out, name)) as f: return [d for d in yaml.safe_load_all(f) if d]
bad = []
if load("audit-copy-oci-empty.yaml"): bad.append("empty configuration must render no objects")
docs = load("audit-copy-oci.yaml")
def one(kind):
    items = [d for d in docs if d.get("kind") == kind]
    if len(items) != 1: raise ValueError(f"expected one {kind}")
    return items[0]
try:
    jobs = {d["metadata"]["name"]: d for d in docs if d.get("kind") == "CronJob"}
    if set(jobs) != {"audit-immutable-copy", "audit-immutable-verify"}: raise ValueError("expected both audit CronJobs")
    job = jobs["audit-immutable-copy"]["spec"]
    verify_job = jobs["audit-immutable-verify"]["spec"]
    if verify_job.get("schedule") != "0 3 * * *" or verify_job.get("concurrencyPolicy") != "Forbid": bad.append("incorrect verification schedule or concurrency")
    copy_deadline = job["jobTemplate"]["spec"].get("activeDeadlineSeconds")
    verify_deadline = verify_job["jobTemplate"]["spec"].get("activeDeadlineSeconds")
    if copy_deadline != 540: bad.append(f"copy job activeDeadlineSeconds must stay 540 (got {copy_deadline})")
    if not (isinstance(verify_deadline, int) and verify_deadline == 3600 and 0 < verify_deadline < 7200):
        bad.append(f"verify job activeDeadlineSeconds must default to 3600 and stay below 7200 (got {verify_deadline})")
    copy_template = job["jobTemplate"]["spec"]["template"]
    verify_template = verify_job["jobTemplate"]["spec"]["template"]
    import copy
    normalized = copy.deepcopy(verify_template)
    env = normalized["spec"]["containers"][0]["env"]
    if env.count({"name": "VERIFY_FULL_BUCKET", "value": "true"}) != 1: bad.append("verification job must enable full bucket verification")
    else: env.remove({"name": "VERIFY_FULL_BUCKET", "value": "true"})
    copy_tmp_vol = next((v for v in copy_template["spec"]["volumes"] if v["name"] == "tmp"), {})
    verify_tmp_vol = next((v for v in normalized["spec"]["volumes"] if v["name"] == "tmp"), {})
    if copy_tmp_vol.get("emptyDir") != {"sizeLimit": "64Mi"}:
        bad.append(f"copy job tmp emptyDir must stay 64Mi (got {copy_tmp_vol.get('emptyDir')})")
    if verify_tmp_vol.get("emptyDir") != {"sizeLimit": "64Mi"}:
        bad.append(f"verify job tmp emptyDir must stay 64Mi (got {verify_tmp_vol.get('emptyDir')})")
    copy_res = copy_template["spec"]["containers"][0].get("resources")
    verify_res = normalized["spec"]["containers"][0].get("resources")
    if copy_res != {"requests": {"cpu": "30m", "memory": "128Mi"}, "limits": {"memory": "512Mi"}}:
        bad.append(f"copy job resources must stay unchanged (got {copy_res})")
    if verify_res != {"requests": {"cpu": "30m", "memory": "128Mi"}, "limits": {"memory": "1Gi"}}:
        bad.append(f"verify job resources must have 1Gi memory limit (got {verify_res})")
    else:
        normalized["spec"]["containers"][0]["resources"] = copy.deepcopy(copy_res)
    if normalized != copy_template: bad.append("verification job pod must match copy job pod")
    if job.get("schedule") != "*/10 * * * *" or job.get("concurrencyPolicy") != "Forbid": bad.append("incorrect schedule or concurrency")
    pod = job["jobTemplate"]["spec"]["template"]["spec"]
    sec = pod["securityContext"]
    if sec.get("runAsNonRoot") is not True or not sec.get("runAsUser") or sec.get("seccompProfile", {}).get("type") != "RuntimeDefault": bad.append("pod security context is not restricted")
    for c in pod["containers"]:
        cs = c.get("securityContext", {})
        if not re.search(r"@sha256:[a-f0-9]{64}$", c["image"]) or cs.get("allowPrivilegeEscalation") is not False or cs.get("readOnlyRootFilesystem") is not True or "ALL" not in cs.get("capabilities", {}).get("drop", []): bad.append("container image or security context invalid")
    if one("ExternalSecret")["spec"]["secretStoreRef"] != {"kind": "ClusterSecretStore", "name": "oci-vault"}: bad.append("wrong secret store")
    policy = one("NetworkPolicy")["spec"]
    expected = [
        {"to": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}}}], "ports": [{"protocol": "UDP", "port": 53}, {"protocol": "TCP", "port": 53}]},
        {"to": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "data"}}, "podSelector": {"matchLabels": {"app.kubernetes.io/name": "azurite"}}}], "ports": [{"protocol": "TCP", "port": 10000}]},
        {"to": [{"ipBlock": {"cidr": "0.0.0.0/0", "except": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"]}}], "ports": [{"protocol": "TCP", "port": 443}]},
    ]
    if policy.get("podSelector", {}).get("matchLabels") != {"app.kubernetes.io/name": "audit-immutable-copy"} or policy.get("egress") != expected or policy.get("ingress"): bad.append("network policy differs from the restricted allowlist")
    with open("platform/charts/shp-audit-copy/files/copy-audit.sh", encoding="utf-8") as f:
        script = f.read()
    # Exercise real chain validation, including skipped sequence numbers and corruption.
    import hashlib, json
    namespace = {"__name__": "audit_test"}
    exec(script.split("<<'PYTHON'\n", 1)[1].rsplit("\nPYTHON", 1)[0], namespace)
    first = "v1/2026/01/01/00/node-1.ndjson"
    third = "v1/2026/01/01/00/node-3.ndjson"
    def batch(prev, prev_hash):
        body = b'{"event":1}\n'
        header = json.dumps({"type": "batch-header", "prevBatch": prev, "prevHash": prev_hash, "count": 1}).encode() + b"\n"
        return (header + body, {"batchhash": hashlib.sha256(prev_hash.encode() + body).hexdigest()})
    genesis = batch(None, "0" * 64)
    linked = batch(first, genesis[1]["batchhash"])
    batches = {first: genesis, third: linked}
    namespace["verify_existing_genesis"](batches, batches.__getitem__)
    namespace["verify_full_bucket"](batches, batches.__getitem__)
    fetched = []
    def track_fetch(key):
        fetched.append(key)
        return batches[key]
    namespace["verify_existing_genesis"](batches, track_fetch)
    if fetched != [first, third]: bad.append("incremental verification must read genesis and tip")
    corrupt_tip = {first: genesis, third: (linked[0] + b"tampered", linked[1])}
    try:
        namespace["verify_existing_genesis"](corrupt_tip, corrupt_tip.__getitem__)
    except (RuntimeError, ValueError):
        pass
    else:
        bad.append("incremental verification accepted a corrupt tip")
    for invalid in (batch(first, "f" * 64), batch("v1/2026/01/01/00/node-2.ndjson", genesis[1]["batchhash"]), (linked[0] + b"tampered", linked[1])):
        broken = {first: genesis, third: invalid}
        try:
            namespace["verify_full_bucket"](broken, broken.__getitem__)
        except (RuntimeError, ValueError):
            pass
        else:
            bad.append("full verification accepted a tampered or forked chain")
    # Exercise bounded parallel reads in verify_full_bucket (OBS-12): multi-instance chain + negative cases.
    import tempfile, threading, time
    def check_parallel_verify():
        multi = {}
        for inst in ("node-a", "node-b"):
            prev_k, prev_h = None, "0" * 64
            for seq in (1, 2, 3):
                k = f"v1/2026/01/01/00/{inst}-{seq}.ndjson"
                b = batch(prev_k, prev_h)
                multi[k] = b
                prev_k, prev_h = k, b[1]["batchhash"]
        lock = threading.Lock()
        inflight, peak, seen = 0, 0, []
        def parallel_fetch(key):
            nonlocal inflight, peak
            with lock:
                inflight += 1
                if inflight > peak: peak = inflight
                seen.append(key)
            time.sleep(0.01)
            try:
                return multi[key]
            finally:
                with lock:
                    inflight -= 1
        namespace["verify_full_bucket"](multi, parallel_fetch, max_workers=3)
        if sorted(seen) != sorted(multi) or len(seen) != len(multi):
            bad.append("parallel full verification did not read every batch exactly once")
        if peak < 1 or peak > 3:
            bad.append(f"parallel full verification exceeded max_workers=3 (peak={peak})")
        try:
            namespace["verify_full_bucket"](multi, multi.__getitem__, max_workers=0)
        except ValueError:
            pass
        else:
            bad.append("verify_full_bucket accepted max_workers=0")
        # Integrity negative cases: corrupt mid-chain, broken hash link, missing middle batch,
        # wrong order, truncated batch, wrong genesis, failed download.
        corrupt_mid = dict(multi)
        mid_key = "v1/2026/01/01/00/node-a-2.ndjson"
        corrupt_mid[mid_key] = (multi[mid_key][0] + b"tampered", multi[mid_key][1])
        missing_mid = {k: v for k, v in multi.items() if k != mid_key}
        broken_link = dict(multi)
        tail_key = "v1/2026/01/01/00/node-b-3.ndjson"
        broken_link[tail_key] = batch("v1/2026/01/01/00/node-b-2.ndjson", "e" * 64)
        truncated = dict(multi)
        truncated[mid_key] = (multi[mid_key][0][:-1], multi[mid_key][1])
        wrong_genesis = dict(multi)
        gen_key = "v1/2026/01/01/00/node-a-1.ndjson"
        wrong_genesis[gen_key] = batch(None, "1" * 64)
        wrong_order = dict(multi)
        wrong_order["v1/2026/01/01/00/node-a-2.ndjson"], wrong_order["v1/2026/01/01/00/node-a-3.ndjson"] = (
            multi["v1/2026/01/01/00/node-a-3.ndjson"], multi["v1/2026/01/01/00/node-a-2.ndjson"],
        )
        for label, case in (
            ("corrupt mid-chain", corrupt_mid),
            ("missing middle batch", missing_mid),
            ("broken hash link", broken_link),
            ("truncated batch", truncated),
            ("wrong genesis", wrong_genesis),
            ("wrong order", wrong_order),
        ):
            try:
                namespace["verify_full_bucket"](case, case.__getitem__, max_workers=3)
            except (RuntimeError, ValueError):
                pass
            else:
                bad.append(f"parallel full verification accepted {label}")
        def failing_fetch(key):
            if key == mid_key:
                raise RuntimeError("simulated download failure")
            return multi[key]
        try:
            namespace["verify_full_bucket"](multi, failing_fetch, max_workers=3)
        except RuntimeError:
            pass
        else:
            bad.append("parallel full verification accepted a failed download")
    check_parallel_verify()
    # Streaming verification tests (OBS-12): pipe-based verification with fake aws generating data on the fly.
    def check_streaming_verify():
        import shutil, stat, subprocess
        t_start = time.monotonic()
        base_rec = json.dumps({"ts": "2026-12-23T00:00:00Z", "actor": "clinician-1", "action": "READ_PATIENT", "detail": ""}).encode() + b"\n"
        rec_64k = json.dumps({"ts": "2026-12-23T00:00:00Z", "actor": "clinician-1", "action": "READ_PATIENT", "detail": "x" * (65536 - len(base_rec))}).encode() + b"\n"
        if len(rec_64k) != 65536:
            bad.append(f"64 KiB synthetic event size mismatch: {len(rec_64k)}")
            return
        chunk_16 = rec_64k * 16  # 1 MiB repeated chunk
        def compute_hash(prev_hash, count):
            hasher = hashlib.sha256(prev_hash.encode("utf-8"))
            full_chunks, rem = divmod(count, 16)
            for _ in range(full_chunks):
                hasher.update(chunk_16)
            for _ in range(rem):
                hasher.update(rec_64k)
            return hasher.hexdigest()

        hash_5000_genesis = compute_hash("0" * 64, 5000)
        hash_4_genesis = compute_hash("0" * 64, 4)
        hash_4_second = compute_hash(hash_4_genesis, 4)

        fake_aws_src = r'''#!/usr/bin/env python3
import configparser, fcntl, json, os, sys

with open(os.environ["FAKE_AWS_MANIFEST"], encoding="utf-8") as mf:
    manifest = json.load(mf)

args = sys.argv[1:]
if len(args) < 3 or args[0] != "--endpoint-url":
    sys.stderr.write("missing --endpoint-url\n")
    sys.exit(2)
rest = args[2:]

if rest[0] == "s3api":
    op = rest[1]
    if op == "list-objects-v2":
        contents = []
        for key, spec in manifest.items():
            item = {"Key": key}
            if "list_size" in spec:
                item["Size"] = spec["list_size"]
            contents.append(item)
        sys.stdout.write(json.dumps({"Contents": contents, "IsTruncated": False}))
        sys.exit(0)
    if op == "head-object":
        key = rest[rest.index("--key") + 1]
        spec = manifest[key]
        # A HEAD always reports ContentLength (a missing one is a transfer error): the length of a complete batch unless the case overrides it.
        hdr_len = len(json.dumps({"type": "batch-header", "prevBatch": spec["prevBatch"], "prevHash": spec["prevHash"], "count": spec["count"]}).encode("utf-8")) + 1
        resp = {"Metadata": {"batchhash": spec["batchhash"]}, "ContentLength": spec.get("head_size", hdr_len + spec["count"] * 65536)}
        sys.stdout.write(json.dumps(resp))
        sys.exit(0)
    sys.stderr.write(f"unsupported s3api op: {op}\n")
    sys.exit(2)

if rest[0] == "s3" and rest[1] == "cp":
    uri, dst = rest[2], rest[3]
    if dst != "-" or not uri.startswith("s3://"):
        sys.stderr.write("expected s3 cp to stdout\n")
        sys.exit(2)
    key = uri.split("/", 3)[3]
    spec = manifest[key]
    mode = spec.get("mode", "valid")
    if mode == "valid":
        aws_cfg_path = os.environ.get("AWS_CONFIG_FILE") or ""
        if not aws_cfg_path or not os.path.isfile(aws_cfg_path):
            sys.stderr.write("missing private AWS_CONFIG_FILE for bounded streaming download\n")
            sys.exit(2)
        if (os.stat(aws_cfg_path).st_mode & 0o077) != 0:
            sys.stderr.write("AWS_CONFIG_FILE must have private 0600 permissions\n")
            sys.exit(2)
        cfg = configparser.ConfigParser()
        cfg.read(aws_cfg_path, encoding="utf-8")
        s3_block = cfg.get("default", "s3", fallback="")
        s3_opts = {}
        for ln in s3_block.splitlines():
            if "=" in ln:
                k, v = ln.split("=", 1)
                s3_opts[k.strip()] = v.strip()
        if (s3_opts.get("max_concurrent_requests") != "1"
                or s3_opts.get("multipart_chunksize") != "1MB"
                or s3_opts.get("multipart_threshold") != "10GB"
                or "max_queue_size" in s3_opts):
            sys.stderr.write(f"unexpected AWS s3 transfer config: {s3_opts}\n")
            sys.exit(2)
    state_file = os.environ.get("FAKE_AWS_CONCURRENCY_FILE")
    def bump(delta):
        if not state_file:
            return
        with open(state_file, "a+", encoding="utf-8") as sf:
            fcntl.flock(sf, fcntl.LOCK_EX)
            sf.seek(0)
            raw = sf.read().strip()
            cur, peak = (int(x) for x in raw.split()) if raw else (0, 0)
            cur += delta
            if cur > peak:
                peak = cur
            sf.seek(0)
            sf.truncate()
            sf.write(f"{cur} {peak}\n")
            sf.flush()
            fcntl.flock(sf, fcntl.LOCK_UN)
    bump(1)
    try:
        out = sys.stdout.buffer
        hdr = json.dumps({
            "type": "batch-header",
            "prevBatch": spec["prevBatch"],
            "prevHash": spec["prevHash"],
            "count": spec["count"],
        }).encode("utf-8") + b"\n"
        base_rec = json.dumps({"ts": "2026-12-23T00:00:00Z", "actor": "clinician-1", "action": "READ_PATIENT", "detail": ""}).encode() + b"\n"
        rec_64k = json.dumps({"ts": "2026-12-23T00:00:00Z", "actor": "clinician-1", "action": "READ_PATIENT", "detail": "x" * (65536 - len(base_rec))}).encode() + b"\n"
        chunk_16 = rec_64k * 16
        try:
            out.write(hdr)
            if mode == "overlong_line":
                pad = b"x" * 65536
                out.write(b'{"detail":"')
                for _ in range(32):
                    out.write(pad)
                out.write(b'"}\n')
                out.flush()
                sys.exit(0)
            emit_count = spec.get("emit_count", spec["count"])
            full_chunks, rem = divmod(emit_count, 16)
            for _ in range(full_chunks):
                out.write(chunk_16)
            for _ in range(rem):
                out.write(rec_64k)
            if mode == "truncated_midline":
                out.write(rec_64k[:-10])
            out.flush()
        except BrokenPipeError:
            sys.exit(0)
        if mode == "fail_after_valid_rc":
            sys.exit(1)
        if mode == "fail_after_valid_stderr":
            sys.stderr.write("download failed: simulated stream error\n")
            sys.stderr.flush()
            sys.exit(0)
        if mode == "fail_after_valid_stderr_blanks":
            sys.stderr.write("   \t\n")
            sys.stderr.flush()
            sys.exit(0)
        if mode == "fail_after_valid_stderr_padded":
            sys.stderr.write((" " * 4096) + "download failed: past stderr cap\n")
            sys.stderr.flush()
            sys.exit(0)
        sys.exit(0)
    finally:
        bump(-1)

sys.stderr.write(f"unsupported aws args: {rest}\n")
sys.exit(2)
'''

        def read_proc_tree_rss_bytes(root_pid):
            # Sum VmRSS across root_pid and its direct children; also track root VmHWM.
            total_rss = 0
            root_hwm = 0
            pids = [root_pid]
            try:
                for task_dir in os.listdir(f"/proc/{root_pid}/task"):
                    ch_path = f"/proc/{root_pid}/task/{task_dir}/children"
                    try:
                        with open(ch_path, encoding="utf-8") as cf:
                            pids.extend(int(p) for p in cf.read().split())
                    except OSError:
                        pass
            except OSError:
                pass
            for pid in set(pids):
                try:
                    with open(f"/proc/{pid}/status", encoding="utf-8") as sf:
                        for ln in sf:
                            if ln.startswith("VmRSS:"):
                                total_rss += int(ln.split()[1]) * 1024
                            elif pid == root_pid and ln.startswith("VmHWM:"):
                                root_hwm = int(ln.split()[1]) * 1024
                except OSError:
                    pass
            return max(total_rss, root_hwm)

        def run_script_scenario(manifest, track_concurrency=False):
            with tempfile.TemporaryDirectory() as work_dir:
                bin_dir = os.path.join(work_dir, "bin")
                tmp_watch = os.path.join(work_dir, "tmp")
                os.makedirs(bin_dir)
                os.makedirs(tmp_watch)
                aws_path = os.path.join(bin_dir, "aws")
                with open(aws_path, "w", encoding="utf-8") as af:
                    af.write(fake_aws_src)
                os.chmod(aws_path, 0o755)
                manifest_path = os.path.join(work_dir, "manifest.json")
                with open(manifest_path, "w", encoding="utf-8") as mf:
                    json.dump(manifest, mf)
                conc_path = os.path.join(work_dir, "conc.txt") if track_concurrency else ""
                env = dict(os.environ)
                env.pop("AWS_CONFIG_FILE", None)
                env.pop("AWS_PROFILE", None)
                env.update({
                    "PATH": f"{bin_dir}:{os.environ.get('PATH', '')}",
                    "TMPDIR": tmp_watch,
                    "HOME": tmp_watch,
                    "S3_ENDPOINT": "http://fake-s3.local",
                    "S3_BUCKET": "shp-audit",
                    "AZURE_STORAGE_ACCOUNT": "test",
                    "VERIFY_FULL_BUCKET": "true",
                    "FAKE_AWS_MANIFEST": manifest_path,
                })
                if conc_path:
                    env["FAKE_AWS_CONCURRENCY_FILE"] = conc_path
                proc = subprocess.Popen(
                    ["bash", "platform/charts/shp-audit-copy/files/copy-audit.sh"],
                    env=env,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                )
                stop = threading.Event()
                stats = {"peak_files": 0, "peak_bytes": 0, "peak_rss": 0}
                def monitor():
                    while not stop.is_set():
                        files, nbytes = 0, 0
                        for root, _, fnames in os.walk(tmp_watch):
                            for fn in fnames:
                                fp = os.path.join(root, fn)
                                try:
                                    nbytes += os.stat(fp).st_size
                                    files += 1
                                except OSError:
                                    pass
                        if files > stats["peak_files"]:
                            stats["peak_files"] = files
                        if nbytes > stats["peak_bytes"]:
                            stats["peak_bytes"] = nbytes
                        rss = read_proc_tree_rss_bytes(proc.pid)
                        if rss > stats["peak_rss"]:
                            stats["peak_rss"] = rss
                        stop.wait(0.02)
                mon = threading.Thread(target=monitor, daemon=True)
                mon.start()
                stdout, stderr = proc.communicate()
                stop.set()
                mon.join()
                peak_conc = 0
                if conc_path and os.path.exists(conc_path):
                    with open(conc_path, encoding="utf-8") as cf:
                        parts = cf.read().strip().split()
                        if len(parts) == 2:
                            peak_conc = int(parts[1])
                return proc.returncode, stdout, stderr, stats["peak_files"], stats["peak_bytes"], stats["peak_rss"], peak_conc

        # 1) A valid 5,000 x 64 KiB batch (~312.5 MiB) passes with no object body in /tmp.
        rc, _, err, pf, pb, prss, _ = run_script_scenario({
            "v1/2026/01/01/00/single-1.ndjson": {
                "prevBatch": None, "prevHash": "0" * 64, "count": 5000,
                "batchhash": hash_5000_genesis, "list_size": 5000 * 65536 + 128,
            }
        })
        if rc != 0:
            bad.append(f"valid 5,000x64KiB batch failed (rc={rc}): {err.strip()}")
        if pf > 1 or pb > 4096:
            bad.append(f"single 5,000x64KiB verify wrote object data to /tmp (files={pf}, bytes={pb})")

        # 2) Four 5,000 x 64 KiB batches at once stay under 600 MiB memory bound with no object body in /tmp.
        quad_manifest = {
            f"v1/2026/01/01/00/quad{i}-1.ndjson": {
                "prevBatch": None, "prevHash": "0" * 64, "count": 5000,
                "batchhash": hash_5000_genesis, "list_size": 5000 * 65536 + 128,
            }
            for i in range(4)
        }
        rc, _, err, pf, pb, prss, pconc = run_script_scenario(quad_manifest, track_concurrency=True)
        if rc != 0:
            bad.append(f"4x 5,000x64KiB concurrent verify failed (rc={rc}): {err.strip()}")
        if pf > 1 or pb > 4096:
            bad.append(f"4x 5,000x64KiB verify wrote object data to /tmp (files={pf}, bytes={pb})")
        if prss >= 600 * 1024 * 1024:
            bad.append(f"4x 5,000x64KiB verify exceeded 600 MiB RSS limit (peak_rss={prss})")
        if pconc != 4:
            bad.append(f"4x 5,000x64KiB verify expected peak concurrency 4, got {pconc}")

        # 3) Wrong declared sizes in listing and HEAD change nothing when HEAD declares fewer bytes than arrive.
        # (A HEAD ContentLength larger than the bytes delivered is a transfer error; see tools/test_copy_audit.py.)
        k1 = "v1/2026/01/01/00/wrongsz-1.ndjson"
        k2 = "v1/2026/01/01/00/wrongsz-2.ndjson"
        rc, _, err, _, _, _, _ = run_script_scenario({
            k1: {"prevBatch": None, "prevHash": "0" * 64, "count": 4, "batchhash": hash_4_genesis, "list_size": 1, "head_size": 1},
            k2: {"prevBatch": k1, "prevHash": hash_4_genesis, "count": 4, "batchhash": hash_4_second, "list_size": 10**12, "head_size": 1},
        })
        if rc != 0:
            bad.append(f"wrong declared sizes caused verify failure (rc={rc}): {err.strip()}")

        # 4) Truncated stream fails (both mid-line and line-boundary).
        for label, extra in (
            ("truncated mid-line", {"mode": "truncated_midline", "emit_count": 2}),
            ("truncated count", {"mode": "truncated_count", "emit_count": 2}),
        ):
            rc, _, _, _, _, _, _ = run_script_scenario({
                "v1/2026/01/01/00/trunc-1.ndjson": {
                    "prevBatch": None, "prevHash": "0" * 64, "count": 4, "batchhash": hash_4_genesis, **extra
                }
            })
            if rc != 1:
                bad.append(f"{label} did not exit 1 (rc={rc})")

        # 5) aws failure after valid lines fails (non-zero exit, stderr text, whitespace-only stderr, and truncated stderr).
        for label, mode in (
            ("aws non-zero after valid lines", "fail_after_valid_rc"),
            ("aws stderr after valid lines", "fail_after_valid_stderr"),
            ("aws blank stderr after valid lines", "fail_after_valid_stderr_blanks"),
            ("aws padded stderr past cap after valid lines", "fail_after_valid_stderr_padded"),
        ):
            rc, _, _, _, _, _, _ = run_script_scenario({
                "v1/2026/01/01/00/failaws-1.ndjson": {
                    "prevBatch": None, "prevHash": "0" * 64, "count": 4, "batchhash": hash_4_genesis, "mode": mode
                }
            })
            if rc != 1:
                bad.append(f"{label} did not exit 1 (rc={rc})")

        # 6) Over-long line fails with exit 1 without memory blow-up.
        rc, _, _, _, _, prss_ol, _ = run_script_scenario({
            "v1/2026/01/01/00/overlong-1.ndjson": {
                "prevBatch": None, "prevHash": "0" * 64, "count": 1, "batchhash": "0" * 64, "mode": "overlong_line"
            }
        })
        if rc != 1:
            bad.append(f"over-long line did not exit 1 (rc={rc})")
        if prss_ol >= 256 * 1024 * 1024:
            bad.append(f"over-long line caused high memory usage (peak_rss={prss_ol})")

        # 7) Child process is terminated and reaped even when the stderr reader thread fails to start.
        from unittest.mock import patch as _patch
        spawned = {}
        def fake_open_stream(*args, **kwargs):
            p = subprocess.Popen(
                [sys.executable, "-c", "import time; time.sleep(30)"],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            spawned["proc"] = p
            return p
        class FailingThread:
            def __init__(self, *args, **kwargs):
                pass
            def start(self):
                raise RuntimeError("can't start new thread")
            def join(self, timeout=None):
                pass
            def is_alive(self):
                return False
        try:
            with _patch.dict(namespace, {
                "s3_head_object": lambda *a, **kw: {"ContentLength": 1, "Metadata": {"batchhash": "0" * 64}},
                "s3_open_stream": fake_open_stream,
            }), _patch.object(namespace["threading"], "Thread", FailingThread):
                try:
                    namespace["s3_verify_batch"]("http://fake-s3.local", "shp-audit", "v1/2026/01/01/00/reap-1.ndjson")
                except RuntimeError:
                    pass
                else:
                    bad.append("s3_verify_batch did not propagate thread start failure")
            proc = spawned.get("proc")
            if proc is None:
                bad.append("thread-start-failure test did not spawn child process")
            else:
                if proc.returncode is None:
                    bad.append("s3_verify_batch did not reap child when stderr thread failed to start")
                try:
                    os.kill(proc.pid, 0)
                    bad.append("s3_verify_batch left child process alive after stderr thread start failure")
                except ProcessLookupError:
                    pass
        finally:
            proc = spawned.get("proc")
            if proc is not None and proc.poll() is None:
                proc.kill()
                proc.wait()

        # 8) 128 KiB line limit applies only to full-bucket verification, preserving copy job validate() behavior.
        big_body = json.dumps({"event": 1, "detail": "x" * 160000}).encode("utf-8") + b"\n"
        big_hdr = json.dumps({"type": "batch-header", "prevBatch": None, "prevHash": "0" * 64, "count": 1}).encode("utf-8") + b"\n"
        big_meta = {"batchhash": hashlib.sha256(("0" * 64).encode("utf-8") + big_body).hexdigest()}
        big_bytes = big_hdr + big_body
        big_key = "v1/2026/01/01/00/bigline-1.ndjson"
        try:
            namespace["validate"](big_bytes, big_meta)
        except Exception as err_big:
            bad.append(f"copy validate() must still accept >128 KiB lines (got {err_big})")
        try:
            namespace["verify_full_bucket"]({big_key: (big_bytes, big_meta)}, {big_key: (big_bytes, big_meta)}.__getitem__)
        except RuntimeError:
            pass
        else:
            bad.append("verify_full_bucket must reject >128 KiB lines")

        elapsed = time.monotonic() - t_start
        if elapsed >= 60.0:
            bad.append(f"streaming verify test suite took too long ({elapsed:.1f}s >= 60s)")
    check_streaming_verify()
    # Run the copy loop with a reversed backlog and record storage operations.
    from unittest.mock import patch
    from types import SimpleNamespace
    events = []
    blobs = [{"name": key, "metadata": batches[key][1], "properties": {"etag": "sealed"}}
             for key in (third, first)]
    objects = {}
    def fake_download(account, endpoint, *args, **kwargs):
        key, path = args[args.index("--name") + 1], args[args.index("--file") + 1]
        events.append(("download", key))
        with open(path, "wb") as f: f.write(batches[key][0])
        return SimpleNamespace(returncode=0, stderr="")
    def fake_aws(endpoint, *args, **kwargs):
        assert args[0] == "put-object"
        key, path = args[args.index("--key") + 1], args[args.index("--body") + 1]
        events.append(("put", key))
        with open(path, "rb") as f: objects[key] = (f.read(), batches[key][1])
        return SimpleNamespace(returncode=0, stdout="{}", stderr="")
    def fake_fetch(endpoint, bucket, key, path):
        events.append(("readback", key))
        return objects[key]
    with patch.dict(os.environ, {"S3_ENDPOINT": "test", "S3_BUCKET": "test", "AZURE_STORAGE_ACCOUNT": "test", "VERIFY_FULL_BUCKET": "false"}), \
         patch.dict(namespace, {"list_s3_keys": lambda *a: set(), "az": lambda *a: blobs,
                                "az_run": fake_download, "aws": fake_aws, "s3_fetch_batch": fake_fetch}):
        namespace["main"]()
    if events != [(op, key) for key in (first, third) for op in ("download", "put", "readback")]:
        bad.append(f"copy loop did not process batches one at a time in order: {events}")
    if not re.search(r'az\([^)]*"list"[^)]*"--num-results"\s*,\s*"\*"', script):
        bad.append("copy-audit.sh must pass --num-results '*' to az storage blob list")
    az_download = re.search(r'az_run\([^)]*"download"[^)]*"--if-match"[^)]*allowed\s*=\s*True', script, re.DOTALL)
    if not (az_download
            and all(tok in script for tok in ("ConditionNotMet", "PreconditionFailed", "412"))
            and re.search(r'(?:412|ConditionNotMet|PreconditionFailed)[\s\S]{0,300}\bcontinue\b', script)):
        bad.append("copy-audit.sh must handle ETag precondition failures (412/ConditionNotMet/PreconditionFailed) without aborting the loop")
    if not ("def list_s3_keys(" in script and "existing_s3_keys = list_s3_keys(" in script
            and 'blob["name"] not in existing_s3_keys' in script and az_download):
        bad.append("copy-audit.sh must skip existing keys before downloading candidates")
    main_match = re.search(r'def main\([^)]*\):[\s\S]*?(?=\nif __name__|\Z)', script)
    main_body = main_match.group(0) if main_match else ""
    put_object = re.search(r'aws\([^)]*"put-object"', main_body)
    if not ("compute_existing_tip_by_instance(" in main_body
            and "s3_head_batchhash(" in main_body
            and 'candidates.sort(key=lambda blob: (*parse_batch_path(blob["name"]), blob["name"]))' in main_body
            and 'tip = tip_by_instance.get(instance)' in main_body
            and put_object and main_body.index('tip = tip_by_instance.get(instance)') < put_object.start()
            and 'seq <= tip_seq or prev != tip_key or prev_hash.lower() != tip_hash.lower()' in main_body
            and 'prev is not None or prev_hash != "0" * 64' in main_body
            and 's3_fetch_batch(endpoint, bucket, key, stage_path)' in main_body[put_object.start():]
            and 'tip_by_instance[instance] = (seq, key, batch_hash)' in main_body[put_object.start():]
            and 'os.remove(stage_path)' in main_body[put_object.start():]):
        bad.append("copy-audit.sh must validate and copy one sorted batch at a time, verify read-back and advance its tip")
    genesis_fn_match = re.search(r'def verify_existing_genesis\([^)]*\):[\s\S]*?(?=\ndef |\Z)', script)
    genesis_fn_body = genesis_fn_match.group(0) if genesis_fn_match else ""
    full_fn_match = re.search(r'def verify_full_bucket\([^)]*\):[\s\S]*?(?=\ndef |\Z)', script)
    full_fn_body = full_fn_match.group(0) if full_fn_match else ""
    main_match = re.search(r'def main\([^)]*\):[\s\S]*?(?=\nif __name__|\Z)', script)
    main_body = main_match.group(0) if main_match else ""
    genesis_call = re.search(r'verify_existing_genesis\(\s*existing_s3_keys\b', main_body)
    full_call = re.search(r'verify_full_bucket\(\s*existing_s3_keys\b', main_body)
    main_put = re.search(r'aws\([^)]*"put-object"', main_body)
    if not (genesis_fn_body
            and "validate(" in genesis_fn_body
            and '"0" * 64' in genesis_fn_body
            and genesis_call
            and main_put
            and genesis_call.start() < main_put.start()
            and re.search(r'if\s+existing_s3_keys\s*:[\s\S]{0,400}else\s*:\s*\n\s*verify_existing_genesis\(\s*existing_s3_keys\b', main_body)):
        bad.append("copy-audit.sh must call verify_existing_genesis unconditionally on existing_s3_keys before put-object")
    if not (full_fn_body
            and "validate(" in full_fn_body
            and '"0" * 64' in full_fn_body
            and "duplicate genesis batch" in full_fn_body
            and '"VERIFY_FULL_BUCKET"' in main_body
            and full_call
            and main_put
            and full_call.start() < main_put.start()
            and re.search(r'if\s+verify_full_enabled\s*:\s*\n\s*verify_full_bucket\(\s*existing_s3_keys\b', main_body)):
        bad.append("copy-audit.sh must define verify_full_bucket and trigger it via VERIFY_FULL_BUCKET on existing_s3_keys before put-object")
except (KeyError, ValueError, TypeError) as e: bad.append(str(e))
print("  " + ("; ".join(bad) if bad else "ok: audit-copy configuration, security and egress"))
sys.exit(bool(bad))
PY_AUDIT

echo "== 3k. Audit copy: transfer errors retried, invalid content reported at once (OBS-13)"
python3 -I tools/test_copy_audit.py platform/charts/shp-audit-copy/files/copy-audit.sh || fail=1

echo "== 3l. Optional ClamAV malware scanner (GOP-22)"
python3 -I - "$OUT" <<'PY_CLAMAV' || fail=1
import os, re, sys, yaml
out = sys.argv[1]
def load(name):
    with open(os.path.join(out, name)) as f: return [d for d in yaml.safe_load_all(f) if d]
bad = []
if load("clamav-oci-empty.yaml"):
    bad.append("default clamav configuration must render 0 objects")
docs = load("clamav-oci.yaml")
def one(kind, name):
    items = [d for d in docs if d.get("kind") == kind]
    if len(items) != 1 or items[0].get("metadata", {}).get("name") != name:
        raise ValueError(f"expected exactly 1 {kind} named {name!r}, got {[d.get('metadata', {}).get('name') for d in items]}")
    return items[0]
try:
    one("PersistentVolumeClaim", "clamav-signatures")
    dep = one("Deployment", "clamav")["spec"]
    if dep.get("replicas") != 1:
        bad.append(f"Deployment clamav replicas is {dep.get('replicas')!r}, expected 1")
    pod = dep["template"]["spec"]
    if pod.get("automountServiceAccountToken") is not False:
        bad.append("Deployment clamav pod must set automountServiceAccountToken: false")
    pod_sc = pod.get("securityContext") or {}
    if pod_sc.get("runAsNonRoot") is not True or not pod_sc.get("runAsUser"):
        bad.append("Deployment clamav pod securityContext must enforce non-root")
    pvc_vols = {v["name"] for v in pod.get("volumes") or [] if (v.get("persistentVolumeClaim") or {}).get("claimName") == "clamav-signatures"}
    if not pvc_vols:
        bad.append("Deployment clamav does not declare PVC volume clamav-signatures")
    containers = pod.get("containers") or []
    if len(containers) != 1:
        bad.append(f"Deployment clamav expected 1 container, got {len(containers)}")
    for c in containers:
        if c.get("command") != ["/init-unprivileged"]:
            bad.append(f"container {c.get('name')}: command must be ['/init-unprivileged']")
        if not re.search(r"@sha256:[0-9a-f]{64}$", c.get("image", "")):
            bad.append(f"container {c.get('name')}: image not pinned by @sha256: digest")
        if not ((c.get("resources") or {}).get("limits") or {}).get("memory"):
            bad.append(f"container {c.get('name')}: resources.limits.memory is not set")
        c_sc = c.get("securityContext") or {}
        if c_sc.get("allowPrivilegeEscalation") is not False or "ALL" not in (c_sc.get("capabilities") or {}).get("drop", []):
            bad.append(f"container {c.get('name')}: container securityContext must disallow privilege escalation and drop ALL")
        if not any(p.get("containerPort") == 3310 for p in c.get("ports") or []):
            bad.append(f"container {c.get('name')}: missing containerPort 3310")
        if not any(m.get("name") in pvc_vols and m.get("mountPath") == "/var/lib/clamav" for m in c.get("volumeMounts") or []):
            bad.append(f"container {c.get('name')}: PVC clamav-signatures not mounted at /var/lib/clamav")
    svc = one("Service", "clamav")["spec"]
    if svc.get("type", "ClusterIP") != "ClusterIP" or not any(p.get("port") == 3310 for p in svc.get("ports") or []):
        bad.append("Service clamav must be ClusterIP exposing port 3310")
    policy = one("NetworkPolicy", "clamav")["spec"]
    expected_ingress = [{
        "from": [{
            "namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "shp-apps"}},
            "podSelector": {"matchLabels": {"app.kubernetes.io/name": "document"}},
        }],
        "ports": [{"protocol": "TCP", "port": 3310}],
    }]
    if policy.get("ingress") != expected_ingress:
        bad.append("NetworkPolicy clamav ingress must allow only TCP 3310 from shp-apps/document")
    EXCLUDED = {"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"}
    dns = https = 0
    for r in policy.get("egress") or []:
        to = r.get("to") or []
        ports = sorted((p.get("protocol"), p.get("port")) for p in r.get("ports") or [])
        if ports == [("TCP", 53), ("UDP", 53)] and len(to) == 1 and "ipBlock" not in to[0] and ((to[0].get("namespaceSelector") or {}).get("matchLabels") or {}).get("kubernetes.io/metadata.name") == "kube-system":
            dns += 1
        elif ports == [("TCP", 443)] and len(to) == 1 and set(to[0]) == {"ipBlock"} and to[0]["ipBlock"].get("cidr") == "0.0.0.0/0" and EXCLUDED <= set(to[0]["ipBlock"].get("except") or []):
            https += 1
        else:
            bad.append(f"NetworkPolicy clamav has unexpected egress rule: {r}")
    if (dns, https) != (1, 1):
        bad.append(f"NetworkPolicy clamav egress counts (dns, https) = {(dns, https)}, expected (1, 1)")
    doc_np_path = os.path.join(out, "oci-svc-document.yaml")
    if os.path.exists(doc_np_path):
        doc_egress = [r for d in load("oci-svc-document.yaml") if d.get("kind") == "NetworkPolicy" for r in (d.get("spec") or {}).get("egress") or []]
    else:
        with open("envs/oci/document/values.yaml") as f:
            doc_egress = ((yaml.safe_load(f) or {}).get("networkPolicy") or {}).get("egress") or []
    has_clamav_egress = any(
        any(p.get("port") == 3310 and p.get("protocol", "TCP") == "TCP" for p in r.get("ports") or [])
        and any(
            ((peer.get("namespaceSelector") or {}).get("matchLabels") or {}).get("kubernetes.io/metadata.name") == "data"
            and ((peer.get("podSelector") or {}).get("matchLabels") or {}).get("app.kubernetes.io/name") == "clamav"
            for peer in r.get("to") or []
        )
        for r in doc_egress
    )
    if not has_clamav_egress:
        bad.append("document NetworkPolicy must allow TCP 3310 egress to data/clamav")
except (KeyError, ValueError, TypeError) as e:
    bad.append(str(e))
print("  " + ("; ".join(bad) if bad else "ok: clamav off by default; enabled renders PVC, non-root Deployment, Service 3310, and restricted NetworkPolicy"))
sys.exit(bool(bad))
PY_CLAMAV

echo "== 3m. Internal CA (GOP-23) and public routes (GOP-21)"
helm template internal-ca platform/charts/shp-internal-ca -f envs/oci/internal-ca.yaml > "$OUT/internal-ca.yaml" \
  || { echo "  render failed: internal-ca"; fail=1; }
helm template baseline platform/charts/shp-baseline -f envs/oci/platform.yaml \
  --set gateway.hostname=shp.example.org,gateway.acmeEmail=ci@example.org > "$OUT/gateway-tls.yaml" \
  || { echo "  render failed: baseline with a hostname"; fail=1; }
kubeconform -strict -summary "${SCHEMAS[@]}" "$OUT/internal-ca.yaml" "$OUT/gateway-tls.yaml" || fail=1
python3 -I - "$OUT" <<'PY_TLS' || fail=1
import sys, yaml
out = sys.argv[1]
def load(path): return [d for d in yaml.safe_load_all(open(path)) if d]
bad = []
ca = load(out + "/internal-ca.yaml")
certs = {(d["metadata"]["namespace"], d["metadata"]["name"]): d["spec"] for d in ca if d["kind"] == "Certificate"}
issuers = {d["metadata"]["name"]: d["spec"] for d in ca if d["kind"] == "ClusterIssuer"}
root = certs.pop(("cert-manager", "shp-internal-root-ca"), {})
if not root.get("isCA") or root.get("issuerRef", {}).get("name") != "shp-selfsigned-bootstrap": bad.append("root CA certificate")
if issuers.get("shp-internal-ca", {}).get("ca", {}).get("secretName") != root.get("secretName"): bad.append("ClusterIssuer shp-internal-ca")
need = {"data": "postgresql-keycloak postgresql-scheduling mongodb redis rabbitmq azurite smtp opensearch ollama mlflow",
        "shp-iam": "keycloak", "monitoring": "prometheus", "observability": "loki tempo opentelemetry-collector"}
for ns, names in need.items():
    bad += [f"no certificate {ns}/{n}" for n in names.split() if (ns, n + "-tls") not in certs]
for (ns, name), spec in certs.items():
    if spec.get("renewBefore") != "720h" or spec.get("duration") != "2160h" or spec["issuerRef"]["name"] != "shp-internal-ca" \
       or not any(h.endswith(f".{ns}.svc.cluster.local") for h in spec.get("dnsNames", [])):
        bad.append(f"certificate {ns}/{name}: lifetime, issuer or DNS SAN")
prom = certs.get(("monitoring", "prometheus-tls"), {}).get("dnsNames", [])
for svc in ("prometheus", "kube-prometheus-stack-prometheus"):
    if f"{svc}.monitoring.svc.cluster.local" not in prom: bad.append(f"prometheus certificate has no SAN for Service {svc}")
os_cert = certs.get(("data", "opensearch-tls"), {})
if os_cert.get("commonName") != "opensearch.data.svc.cluster.local" or "client auth" not in os_cert.get("usages", []):
    bad.append("opensearch-tls needs commonName opensearch.data.svc.cluster.local and client auth usage")
ca_pols = [d for d in ca if d["kind"] == "ClusterPolicy" and d["metadata"]["name"] == "shp-sync-internal-ca-bundle"]
if len(ca_pols) != 1 or "tls.key" in str(ca_pols[0]) or "ca.key" in str(ca_pols[0]) or "shp-internal-ca-bundle" not in str(ca_pols[0]):
    bad.append("Kyverno ClusterPolicy shp-sync-internal-ca-bundle missing or exposes private key")
routes = {d["metadata"]["name"]: d["spec"] for d in load(out + "/gateway-tls.yaml") if d["kind"] == "HTTPRoute"}
if "RequestRedirect" not in str(routes.get("https-redirect")): bad.append("no HTTP->HTTPS redirect")
if not all(w in str(routes.get("audit-exports")) for w in ("/api/v1/audit/exports", "no-store")): bad.append("audit export route")
web = yaml.safe_load(open("envs/oci/web/values.yaml"))
conf = "".join(f["content"] for f in web["configFiles"] if f["path"] == "/etc/nginx/shp-security-headers.conf")
if not all(w in conf for w in ("default-src 'self';", "img-src 'self' data: blob:;", "frame-src 'self' blob:;", "objectstorage.ap-singapore-1.oraclecloud.com")): bad.append("web CSP")
print("  " + ("; ".join(bad) if bad else "ok: CA, certificates, redirect, audit export route, web CSP"))
sys.exit(bool(bad))
PY_TLS
shellcheck tools/verify-incluster-tls.sh || fail=1

echo "== 4. Required placeholders still empty"
empty=$(grep -rnE '^\s*(acrLoginServer|vaultOcid|compartmentOcid|region|hostname|acmeEmail|OIDC_AUTHORITY|OIDC_AUDIENCE|repository|clientId|SPRING_DATASOURCE_URL|SPRING_DATASOURCE_USERNAME|storageAccount|host|user|tenantId|name|issuer): ""' envs || true)
# Web app runtime config (JSON inside envs/<env>/web/values.yaml): login server and SPA client ID.
web_empty=$(grep -rnE '"(authority|clientId)": ""' envs || true)
empty=$(printf '%s\n%s\n' "$empty" "$web_empty" | sed '/^$/d')
if [ -n "$empty" ]; then
  echo "$empty" | sed 's/^/  /'
  [ "$STRICT" = --strict ] && { echo "  --strict: must be filled in before provisioning an environment"; fail=1; } || echo "  (warning; fill in before provisioning an environment)"
fi
[ $fail = 0 ] && echo "OK" || { echo "FAILED"; exit 1; }
