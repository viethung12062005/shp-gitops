# Public routes and in-cluster TLS (OCI cluster)

Tasks GOP-21 and GOP-23; decisions ADR-0021 and ADR-0023 in the application repository.

## Public routes (GOP-21)

One Gateway (`shp-gateway`). With `gateway.hostname` and `gateway.acmeEmail` set in `envs/oci/platform.yaml`, it has an
HTTPS listener with a Let's Encrypt certificate and (`gateway.httpsRedirect`) redirects HTTP to HTTPS for that hostname. A request by IP address
or another host name is not redirected.

| Path | Service |
|---|---|
| `/` | web |
| `/api`, `/fhir` | gateway |
| `/api/v1/audit/exports` | gateway, then audit; `Cache-Control: no-store` |
| `/idp` | Keycloak (no admin console) |

## Direct upload to Object Storage

- CSP: `envs/oci/web/values.yaml` mounts a copy of the web image's header file with the S3-compatible Object Storage host of
  `ap-singapore-1` added to `connect-src`. `default-src 'self'` is unchanged.
- Bucket CORS is not managed here (infrastructure repository). Required rule: origin `https://<gateway.hostname>`,
  methods `PUT` and `GET`, the headers the presigned request signs; no `*` origin.

## Audit export download

Decision: the DPO downloads through the public API (`GET /api/v1/audit/exports/{id}/download`), and the audit service
streams the CSV from the in-cluster audit store. The store gets no public route and no presigned link, because a link to
it names a cluster-internal host.

Status: the route exists here; **the audit service does not implement `/download` yet**. It needs a design and contract
change and an implementation in the application repository, so the download does not work until then.

## In-cluster TLS (GOP-23)

`platform/charts/shp-internal-ca`: self-signed bootstrap issuer, then a root CA (ECDSA P-256, 10 years, namespace
`cert-manager`), then `ClusterIssuer` `shp-internal-ca`, then one certificate per server (90 days, renewed 30 days
early) in Secret `<name>-tls`.

Remaining work: no server or client is configured to use these certificates yet, so traffic is still plaintext.
`tools/verify-incluster-tls.sh` is expected to fail until that is done. Certificates for OpenSearch, Ollama and MLflow
are prepared although they are not deployed here; the audit blob store is Azurite.

### CA trust distribution

Workloads verify servers with the CA certificate, published as ConfigMap `shp-internal-ca-bundle`, key `ca.crt`.

- With trust-manager (not installed): set `trustBundle.enabled: true` in `envs/oci/internal-ca.yaml`; its trust
  namespace must be `cert-manager`.
- Without it: a workload in the namespace of a server can mount `ca.crt` from that server's `<name>-tls` Secret (mount
  only that key, never `tls.key`). For other namespaces an operator creates the ConfigMap from the `tls.crt` of Secret
  `shp-internal-root-ca`.
