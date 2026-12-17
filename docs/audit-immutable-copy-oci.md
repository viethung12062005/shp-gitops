# OCI immutable audit copy

Owner: platform operations. Last reviewed: 2026-12-17. Review every 90 days.

GOP-19 is not deployed or verified. Do not treat the bucket as the immutable audit original until the copy job, retention rule, and the drill below have all passed. Audit continues to write to Azurite in the meantime.

## Prepare the bucket

1. An OCI administrator creates a private, dedicated Object Storage bucket and a time-bound retention rule for the required retention period. Confirm the period with the data owner; this repository does not define it.
2. Before locking the rule, check the bucket, retention duration, permissions and recovery plan with the owner. Locking a retention rule is irreversible. Record the rule and bucket identifiers in the operational inventory, not credentials in Git.
3. The administrator locks the rule, confirms that it is locked, and tests overwrite and deletion rejection using a disposable test object subject to that rule. A successful initial upload alone does not demonstrate immutability. Confirm behavior of conditional S3 writes and versioning against the actual OCI endpoint.
4. Store the Azurite account and key as `azurite-audit-account` and `azurite-audit-key`, and the OCI S3 access and secret keys as `audit-s3-access-key` and `audit-s3-secret-key` in OCI Vault. Grant only the required access. The External Secrets Operator retrieves them through `oci-vault`.

## Copy SLA and investigation

The intended schedule is every ten minutes; every completed batch must reach the locked bucket within 15 minutes. Measure from completion of the source batch to successful verification of the bucket object, including scheduling and retries. Alert and investigate when the age of any uncopied completed batch approaches 15 minutes; a successful CronJob by itself does not establish the SLA. Check job failures, Vault synchronization, Azurite availability, DNS, egress, OCI permissions, bucket retention and object integrity. Escalate a missed SLA to the platform on-call and preserve the source data; do not delete or overwrite bucket objects to repair a failure.

## Integrity drill

Run this drill with synthetic data in a dedicated test bucket before enabling the production copy. Create at least two batches for one audit instance, wait for the copy, and verify that both bucket objects are present within 15 minutes. Read the objects back from the bucket, recompute each batch hash, and verify predecessor names and hashes from the genesis batch through the chain head. Exercise missing, altered and forked batches in the disposable test environment and confirm that verification fails and alerts. Repeat after credential rotation and periodically according to the operational test schedule.

The writer stores each batch as `v1/yyyy/MM/dd/HH/<instance>-<sequence>.ndjson`. The first line is a `batch-header` containing `prevBatch`, `prevHash` and `count`; subsequent lines are records. The writer's `batchHash` metadata is SHA-256 of the UTF-8 previous hash followed by the record lines, including each trailing newline. A complete batch must have the declared count, a final newline and a computed hash matching that metadata. The first batch has a null predecessor and 64 zeroes as its previous hash. Incomplete append blobs must not be copied as completed batches. The writer does not create separate sealed manifest objects.

Chain verification alone cannot detect removal of the newest objects without an independently retained prior chain head. Preserve and compare trusted verification checkpoints as part of the drill. Real OCI retention, S3 conditional writes, copy latency and recovery remain unverified until exercised in the target environment.
