# Backing up and restoring the OCI cluster

Owner: SA. Last reviewed: 2026-12-17. Review cadence: 90 days. Applies to the OCI k3d VM (GOP-18, ADR-0022, ADR-0025, PRD-03).

- **When to use**: day-1 enablement of off-VM backups, verifying backup freshness, running a restore drill, or recovering a data store within PRD-03 targets (**RPO <= 1h**, **RTO <= 4h**).
- **When NOT to use**: rotating secrets or database passwords (use `docs/secrets-rotation-oci.md`), or managing non-OCI local dev clusters.

## Prerequisites

- **OCI Object Storage bucket**: versioning enabled and a bucket lifecycle rule configured as a second retention guard (managed by Terraform). Set `backup.s3Endpoint`, `backup.bucket`, `backup.region`, and the pinned `linux/arm64` tool image (`image.repository`, `image.tag`, `image.digest`) in `envs/oci/backups.yaml`.
- **OCI Vault secrets** (synced into namespace `data` by External Secrets Operator via `ClusterSecretStore/oci-vault`, `refreshInterval: 1h`):
  - `backup-age-public-key`: `age1...` public key only. The matching `age` identity (private key) stays offline with the backup owner and never lives in git or in the cluster.
  - `backup-s3-access-key` and `backup-s3-secret-key`: OCI Customer Secret Key scoped to write and list on the backup bucket.
  - `keycloak-admin-password`: required only when `jobs.keycloak-realm.enabled` is `true`.
- **Operator tools** (for restore or drill): `age`, `sha256sum`, `aws` (v2), `kubectl`, `pg_restore` (PostgreSQL 17), `mongorestore`, `curl`, and `jq`.

## Schedule and retention

Chart: `platform/charts/shp-backups` (namespace `data`). All CronJobs run in `Etc/UTC` with `concurrencyPolicy: Forbid`, `backoffLimit: 0`, and `activeDeadlineSeconds: 540` (shorter than the 10-minute gap between jobs so only one backup runs at a time). Plaintext dumps exist only in a pipe to `age` and are never written unencrypted to disk.

| CronJob | Schedule (UTC) | Component | Default state |
|---|---|---|---|
| `backup-postgres-scheduling` | `5 * * * *` | `postgres-scheduling` | Enabled |
| `backup-postgres-keycloak` | `15 * * * *` | `postgres-keycloak` | Enabled |
| `backup-mongodb` | `25 * * * *` | `mongodb` | Enabled |
| `backup-rabbitmq` | `35 * * * *` | `rabbitmq` | Disabled (needs management plugin on 15672 and NetworkPolicy ingress) |
| `backup-keycloak-realm` | `45 * * * *` | `keycloak-realm` | Disabled (needs NetworkPolicy ingress on 8080; realm is already in `postgres-keycloak`) |

- **Local retention (VM PVC `backup`, `/backup/<component>`)**: newest **6** `.age` archives (plus `.sha256` sidecars) per component.
- **Off-VM retention (OCI Object Storage)**:
  - `s3://<bucket>/hourly/<component>/`: **2 days** (hourly cadence satisfies **RPO <= 1h**).
  - `s3://<bucket>/daily/<component>/`: **30 days** (first successful run after `00:00 UTC` each day).

## 1. Diagnose backup health (read-only)

1. Check ExternalSecret sync:
   ```bash
   kubectl -n data get externalsecret backup-credentials
   ```
   Expected: `STATUS` is `SecretSynced`. If not, check `kubectl -n data describe externalsecret backup-credentials` and `docs/secrets-rotation-oci.md`.
2. Check CronJobs and recent jobs:
   ```bash
   kubectl -n data get cronjobs,jobs -l app.kubernetes.io/part-of=shp-backups
   ```
   Expected: enabled CronJobs show a `LAST SCHEDULE` within the last 60 minutes and `COMPLETIONS` `1/1`. If a job failed, inspect `kubectl -n data logs job/<job-name>`.

   Alerts (`platform/observability/rules/backup-alerts.yaml`): `ShpBackupTooOld` fires when a backup CronJob has not succeeded for 3 hours, `ShpAuditCopyTooOld` after 1 hour, `ShpAuditCopyVerifyTooOld` after 26 hours. Finished Jobs are removed after 24 hours (`ttlSecondsAfterFinished`).
3. Check the latest off-VM object in OCI Object Storage:
   ```bash
   aws --endpoint-url <s3-endpoint> s3 ls s3://<bucket>/hourly/<component>/ | tail -n 4
   ```
   Expected: a `.age` archive and matching `.age.sha256` sidecar stamped within the last hour.

## 2. Restore drill and recovery (`tools/restore-oci-backup.sh`)

> Destructive restore steps (step 4) must be run by the human operator. For a drill, point the target environment variables at an isolated scratch database/instance rather than production.

1. Download the archive and its checksum sidecar from OCI Object Storage:
   ```bash
   aws --endpoint-url <s3-endpoint> s3 cp s3://<bucket>/hourly/<component>/<archive>.age ./
   aws --endpoint-url <s3-endpoint> s3 cp s3://<bucket>/hourly/<component>/<archive>.age.sha256 ./
   ```
   Expected: both files download with matching names.
2. Preview the restore plan without reading or changing data:
   ```bash
   ./tools/restore-oci-backup.sh --file ./<archive>.age --identity <age-identity-file> --dry-run
   ```
   Expected: prints steps 1–3 (`verify`, `decrypt`, `restore_<component>`) and exits `0`.
3. Verify checksum integrity and full decryption (non-destructive):
   ```bash
   ./tools/restore-oci-backup.sh --file ./<archive>.age --identity <age-identity-file> --verify-only
   ```
   Expected: `<archive>.age: OK` followed by `ok: ./<archive>.age decrypts completely`. If `checksum mismatch` appears, stop and choose the previous archive.
4. **(Destructive — human operator only)** Export the target connection variables for the component and run the restore:
   - **PostgreSQL** (`postgres-scheduling`, `postgres-keycloak`):
     ```bash
     export PGHOST=<host> PGPORT=<port> PGUSER=<user> PGDATABASE=<db> PGPASSWORD=<password>
     ./tools/restore-oci-backup.sh --file ./<archive>.age --identity <age-identity-file>
     ```
   - **MongoDB** (`mongodb`):
     ```bash
     export MONGO_URI=<mongodb-uri>
     ./tools/restore-oci-backup.sh --file ./<archive>.age --identity <age-identity-file>
     ```
   - **RabbitMQ** (`rabbitmq`):
     ```bash
     export RABBITMQ_URL=<https-or-http-url> RABBITMQ_USER=<user> RABBITMQ_PASSWORD=<password>
     ./tools/restore-oci-backup.sh --file ./<archive>.age --identity <age-identity-file>
     ```
   - **Keycloak realm** (`keycloak-realm` — masks client secrets, which must be re-applied from OCI Vault; to rebuild Keycloak completely, restore `postgres-keycloak` instead):
     ```bash
     export KC_URL=<url> KC_REALM=<realm> KC_ADMIN_USER=<user> KC_ADMIN_PASSWORD=<password>
     ./tools/restore-oci-backup.sh --file ./<archive>.age --identity <age-identity-file>
     ```
   Expected: prints `restoring <component> from <archive>.age` and `done: <component> restored` with exit code `0`.

## 3. Verification

- Confirm `tools/restore-oci-backup.sh` exited `0` with `done: <component> restored`.
- Check restored data (for PostgreSQL: `psql -c '\dt'` and key table row counts; for MongoDB: `mongosh "$MONGO_URI" --eval 'db.getMongo().getDBNames()'`).
- Confirm dependent pods in `shp-apps` / `shp-iam` are `Ready` and pass health checks.
- Record drill metrics: archive age **<= 1h (RPO)** and total recovery duration **<= 4h (RTO)**.

## 4. Rollback and escalation

- **Before a live restore**, trigger an immediate backup of the current state (if the store is still readable):
  ```bash
  kubectl -n data create job --from=cronjob/backup-<component> pre-restore-$(date -u +%Y%m%d%H%M)
  ```
- **Rollback**: if the restored point-in-time is wrong or inconsistent, re-run section 2 with the `pre-restore` archive (or the next-newest verified archive in `s3://<bucket>/hourly/<component>/`).
- **Escalation**: if the offline `age` identity is unavailable or OCI Object Storage is unreachable, escalate immediately to the SA / platform owner (response target <= 30 min during incident to preserve the 4h RTO).
