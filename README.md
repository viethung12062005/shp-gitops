# shp-gitops

Desired state of the Kubernetes clusters (`uat`, `prod`) for the Smart Hospital Platform. **Argo CD** reads this repo and syncs it on its own.
Nobody runs `kubectl apply` or `helm install` by hand against a cluster. Every change goes through a commit or PR into `main`.
Architecture decisions: ADR-0009, ADR-0010, ADR-0011 in the application repo.

```mermaid
flowchart LR
  CI["pipeline svc-&lt;name&gt;<br/>(app repo)"] -- "gitops-promote:<br/>writes image.digest" --> R["envs/&lt;env&gt;/&lt;svc&gt;/values.yaml"]
  ROOT["bootstrap/root-&lt;env&gt;.yaml"] --> CL["clusters/&lt;env&gt;/"]
  CL --> P["ApplicationSet platform<br/>cert-manager · kyverno · argo-rollouts<br/>keda · envoy-gateway · otel-collector"]
  CL --> B["shp-baseline<br/>namespace PSA · default-deny<br/>Kyverno policies · Gateway/TLS"]
  CL --> S["ApplicationSet services<br/>1 Application per service with a digest"]
  R --> S
  S -- "chart microservice<br/>(templates repo)" --> K[("namespace shp-apps")]
```

## Layout
| Path | Content | Who edits it |
|---|---|---|
| `bootstrap/argocd-values.yaml`, `bootstrap/root-<env>.yaml` | Installs Argo CD and the root Application (app-of-apps); applied once by ENV-01 | SA |
| `clusters/<env>/projects.yaml` | AppProjects `platform` (add-ons) and `shp-apps` (services may only deploy into namespace `shp-apps` and cannot create cluster-scoped resources) | SA |
| `clusters/<env>/platform.yaml` | ApplicationSet for add-ons (pinned chart version) + the `shp-baseline` Application | SA |
| `clusters/<env>/services.yaml` | Service ApplicationSet: every `envs/<env>/<svc>/values.yaml` that **has a digest** becomes one Application | SA |
| `platform/addons/<name>/values.yaml` | Add-on values; per-environment overrides live in `envs/<env>/addons/<name>.yaml` | SA |
| `platform/charts/shp-keycloak/` | Keycloak (ADR-0017, IAM-01): namespace `shp-iam` (PSA restricted, default-deny NetworkPolicy), 2 replicas in prod, realm `shp` imported from `files/realm-shp.json`, `/idp` HTTPRoute + ReferenceGrant. Values: `envs/<env>/keycloak.yaml` | SA |
| `platform/charts/shp-baseline/` | Namespace at PSA restricted, default-deny NetworkPolicy, 4 Kyverno policies (ACR only, cosign signature, no `:latest`, resources/probes required), Gateway + Let's Encrypt, and the `ClientTrafficPolicy` that gives Envoy the real client IP | SA |
| `platform/charts/mlflow/`, `envs/<env>/addons/mlflow.yaml` | MLflow tracking + model registry in namespace `shp-deps` (GOP-10): PostgreSQL backend store, artifacts on the Blob `mlops` container, both through Workload Identity (no password or key); NetworkPolicy limits callers to `shp-apps` | SA |
| `platform/charts/ml-retrain/`, `envs/<env>/addons/ml-retrain.yaml` | CronJob (`concurrencyPolicy: Forbid`, no retries) that runs `python -m shp_ml.retrain` in `shp-apps` (MLO-04); renders nothing until the training image digest is set | SA |
| `clusters/oci/observability.yaml`, `envs/oci/addons/`, `platform/oci/observability/` | Observability of the single OCI k3d VM (OBS-05): Prometheus, Alertmanager, Grafana, Loki, Tempo, OpenTelemetry Collector, scrape NetworkPolicy. Before the first sync, create Secret `grafana-admin` (`admin-user`, `admin-password`) in namespace `monitoring` from Vault | SA |
| `clusters/oci/data.yaml`, `platform/charts/shp-data/`, `envs/oci/data.yaml` | In-cluster PostgreSQL (Keycloak and scheduling, one StatefulSet each) and single-member MongoDB replica set in namespace `data` on the OCI k3d VM (GOP-11, ADR-0022) | SA |
| `envs/services-common.yaml`, `envs/<env>/services.yaml` | Values shared by every service (OTLP, OIDC, replica count) | SA |
| `envs/<env>/<svc>/values.yaml` | Per-service values; **`image.digest` is written by the pipeline, never edited by hand** | pipeline / SA |
| `tools/validate.sh`, `tools/identity/` | Local/CI validation; `apply-realm.sh` reconciles a running realm, `fetch-breached-password-list.sh` downloads the pinned password blacklist | SA |
| `tools/check-alerts.sh`, `tests/promtool/` | CI: rule names, alert rules, rule unit tests and Alertmanager routing (needs `promtool`, `amtool`) | SA |
| Secret `alertmanager-smtp` (namespace `monitoring`, not in git) | Keys `password`, `ca.crt` for alert e-mail through the SMTP relay; recipients are aliases the relay maps (`platform-owner@`, `ml-owner@shp.internal`) | SA |
| `docs/runbooks/` | Operational procedures, starting with [the realm runbook](docs/runbooks/keycloak-realm.md) | SA |

`clusters/uat` and `clusters/prod` are the same apart from the environment name. `tools/validate.sh` checks that.

## How code reaches an environment
1. Merge into `main` of the app repo. The `svc-<name>` pipeline builds the image, scans it, signs it with cosign, pushes it to ACR, then runs `gitops-promote`.
2. **uat:** the bot commits the new digest to `envs/uat/<svc>/values.yaml`. **prod:** the bot opens a PR, the SA reviews and merges it (the `deploy-prod` environment needs approval).
3. Argo CD sees the change and deploys. Kyverno blocks images that did not come from ACR or carry no pipeline signature.
4. **Rollback:** `git revert` the promote commit and merge. Argo CD goes back to the previous digest, usually in under 5 minutes.

## Before you provision an environment (ENV-01)
Fill in the fields that are still empty. None of them is a secret; the values come from Terraform outputs and the Keycloak realm (ADR-0017; `OIDC_AUTHORITY` = `https://<gateway.hostname>/idp/realms/shp`, `OIDC_AUDIENCE` = `shp-api`):
- `envs/<env>/platform.yaml`: `acrLoginServer`, `gateway.hostname`, `gateway.acmeEmail`.
- `envs/<env>/services.yaml`: `OIDC_AUTHORITY`, `OIDC_AUDIENCE`.
- `envs/<env>/addons/mlflow.yaml` (GOP-10): `image.repository` and `image.digest` (the MLflow image with the PostgreSQL and Azure drivers, recipe in `platform/charts/mlflow/values.yaml`), `workloadIdentity.clientId`, `database.host`, `database.user` (Entra principal of the mlflow identity), `artifacts.storageAccount`.
- `envs/<env>/<svc>/values.yaml`: `image.repository` = `<acrLoginServer>/<svc>`.
- `envs/<env>/keycloak.yaml` (IAM-01): `hostname` (= `gateway.hostname`), `database.host`, `workloadIdentity.clientId`, `keyVault.name`, `keyVault.tenantId`, `kubernetesClientAuth.issuer` (the AKS OIDC issuer URL); all but the last are in `terraform output keycloak_values` (IAC-16). The Key Vault secrets `keycloak-db-password` and `keycloak-admin-password` are created by Terraform and mounted by the Secrets Store CSI driver; they never appear here.
- `envs/<env>/keycloak.yaml` before the realm serves real users: `passwordBlacklist.file` = the fetched curated list and `passwordBlacklist.requireCuratedList: true` (see [the realm runbook](docs/runbooks/keycloak-realm.md) §3); until then self-registration stays off.
- `envs/<env>/platform.yaml`: `gateway.xffNumTrustedHops` = the number of L7 proxies in front of the Gateway's load balancer (0 today; 1 once Azure Front Door/WAF is there), so the per-client `/idp` rate limit sees the real client address.

Check with `tools/validate.sh --strict` (it fails while a field is empty). Secrets, including Argo CD's repo read credential and the
Application Insights connection string, are created by ENV-01 directly inside the cluster from Key Vault. **Never commit a secret to this repo.**

## Keycloak on OCI (IAM-01)
`clusters/oci/keycloak.yaml` (AppProject and Application `keycloak`) renders the same chart with `envs/oci/keycloak.yaml`: one replica, `start --optimized`, database `postgresql-keycloak` in namespace `data`, an `ExternalSecret` from OCI Vault. The root Application `bootstrap/root-oci.yaml` syncs it (GOP-17). Before the first sync:
- Fill in `hostname`, `image.digest` (published optimized image, CIT-14), `smtp.host`, `smtp.from` and `smtp.user`; the chart refuses to render while one is empty.
- OCI Vault holds `keycloak-db-password`, `keycloak-admin-password` and `keycloak-smtp-password`; the `ClusterSecretStore` `oci-vault` exists (GOP-16).
- The database pods carry `app.kubernetes.io/name: postgresql-keycloak` and their NetworkPolicy admits `shp-iam` on 5432 (GOP-11).
- Not verified on a cluster: the discovery and JWKS fetch from the Kubernetes API server, ExternalSecret sync, the database path and mail. Behind the k3d load balancer all clients may share one source address, so measure the `/idp` rate limit before real use.

## In-cluster databases on OCI (GOP-11)
`clusters/oci/data.yaml` (AppProject and Application `data`, sync wave -2) renders `platform/charts/shp-data` with `envs/oci/data.yaml` into namespace `data` (PSA restricted, default-deny NetworkPolicy): `postgresql-keycloak` and `postgresql-scheduling` (one StatefulSet, PVC, Service and Secret each, so the two databases share no server, credential or network path, ADR-0022) and `mongodb` (single-member replica set `rs0`, root user and keyfile authentication; the `replset-init` sidecar runs `rs.initiate()` only while `rs.status()` reports `NotYetInitialized`, so it is safe to repeat). Services are ClusterIP only, no NodePort. The root Application `bootstrap/root-oci.yaml` syncs it (GOP-17). Before the first sync:
- Fill in `postgresql.image.digest` and `mongodb.image.digest` in `envs/oci/data.yaml`; the chart refuses to render while one is empty.
- OCI Vault holds `keycloak-db-password` (also read by Keycloak), `scheduling-db-password`, `mongodb-root-password` and `mongodb-keyfile` (6 to 1024 base64 characters); the `ClusterSecretStore` `oci-vault` exists (GOP-16). The chart creates one `ExternalSecret` per database; no value is in git.
- `tools/validate.sh` step 3g checks the render. Not verified on a cluster: the image tags and digests, PVC sizes, the MongoDB entrypoint with `--keyFile` and `MONGO_INITDB_ROOT_*`, the scheduling and MongoDB client labels (the clients are all pods of `shp-apps` until their labels are confirmed), and service connection strings.

## Argo CD on the OCI VM (GOP-17)
The OCI cluster (ADR-0021) is described by `clusters/oci/`, `envs/oci/` and `bootstrap/root-oci.yaml`. `uat` and `prod` are not changed.

`install-k3d.sh` (application repo, `infra/bootstrap/`) creates the cluster but does not install Argo CD. The owner does it once, on the VM, from a checkout of this repository, after `install-k3d.sh`:

```bash
kubectl create namespace argocd
kubectl create namespace monitoring
read -rsp "Grafana admin password: " pw; echo   # not echoed, not in the shell history
printf '%s' "$pw" | kubectl -n monitoring create secret generic grafana-admin --from-literal=admin-user=admin --from-file=admin-password=/dev/stdin; unset pw
helm repo add argo https://argoproj.github.io/argo-helm
helm upgrade --install argocd argo/argo-cd --version 10.11.5 -n argocd -f bootstrap/argocd-values-oci.yaml --wait
kubectl apply -f bootstrap/root-oci.yaml
```

Sign in with `kubectl -n argocd port-forward svc/argocd-server 8443:443` as `admin`; the first password is in Secret `argocd-initial-admin-secret`. Change it and delete that Secret. No repository credential is needed.

The root Application waits for each wave to be healthy (`clusters/oci/projects.yaml` lists the waves), so a missing Secret `grafana-admin`, or databases that cannot sync yet (empty image digests, no External Secrets), also hold back the later waves.

Not ready on OCI: External Secrets and OCI Vault (GOP-16), the database image digests in `envs/oci/data.yaml` (GOP-11), the broker (GOP-12), service data settings and egress rules (GOP-13), MLflow and the retraining job, image digests in `envs/oci/<service>/values.yaml` (CIT-14; the promote pipeline writes only `uat` and `prod`), and the public host name in `envs/oci/platform.yaml`, `envs/oci/services.yaml` and `envs/oci/web/values.yaml`. The sizes are estimates; nothing is measured.

## Keycloak realm (IAM-01, IAM-06)
`platform/charts/shp-keycloak/files/realm-shp.json` is a **copy** of `identity/realm/dist/realm-shp-prod.json` in the application repo, which `tools/identity/realm.py` builds from the same source as the local realm (so local and cluster cannot drift). Do not edit it here: change `identity/realm/` in the application repo, run the generator, and copy the file. `tools/validate.sh` always checks the copy for development content (users, `shp-test`, `localhost`, credentials); with `APP_DIR=<checkout of smart-hospital-platform>` it also compares the copy with the generated file, and CI sets `APP_DIR` from the `APP_DEPLOY_KEY` deploy key. It also fails when the rendered `/idp` route would expose the admin console, the master realm, client registration, health or metrics, when the real-client-IP policy or the route rate limit is missing, and when a realm allows self-registration with a starter password blacklist.

Keycloak imports a realm only when it does not exist yet (`--import-realm`), so a realm change does **not** reach a running environment by itself. Use [the realm runbook](docs/runbooks/keycloak-realm.md): `tools/identity/apply-realm.sh` reconciles a running realm (`--check` reports drift without changing anything), and `tools/identity/fetch-breached-password-list.sh` provides the pinned breached-password list that a realm serving real users needs.

## Local checks
```bash
TEMPLATES_DIR=../shp-platform-templates tools/validate.sh   # needs helm 3.18, kubeconform 0.7, python3 + PyYAML
APP_DIR=../smart-hospital-platform TEMPLATES_DIR=../shp-platform-templates tools/validate.sh   # also checks realm drift
```
The script checks the YAML, compares `clusters/uat` with `prod`, renders the base chart, Keycloak and 8 services × 2 environments, then runs kubeconform with the CRD
schemas (Argo CD, Kyverno, Gateway API, Envoy Gateway, cert-manager, Argo Rollouts). The tooling for `tools/identity/apply-realm.sh`
(its `--exec` mode) is exercised against a throwaway Keycloak container, never against a shared cluster.

## Not built yet (SA backlog)
- **ENV-01**: the `env-provision` workflow (infra repo) installs Argo CD from `bootstrap/`, creates the Secrets from Key Vault, waits for healthy, runs a smoke test.
- **Database and message bus for services in the cloud**: waiting on the data IaC modules (IAC-09..16). Once they exist, add the non-sensitive variables to `envs/<env>/<svc>/values.yaml`,
  and let passwords go through `keyVault.objects` + Workload Identity (`workloadIdentity.clientId`).
- **CIT-09**: pin the `microservice` chart by tag instead of by branch.
- **`main` branch**: Argo CD and the promote bot use `main`. This repo needs `main` as its default branch; create it with a PR from the working branch.
