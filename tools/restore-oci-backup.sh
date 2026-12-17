#!/usr/bin/env bash
# Restore one off-VM backup of the OCI cluster (GOP-18, docs/backup-restore-oci.md).
# Decrypts an age archive with an identity file you supply (the private key never lives in git or in the cluster), checks the
# sha256 sidecar when there is one, and restores into the target you name through the standard client variables.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: restore-oci-backup.sh --file <archive.age> --identity <age-identity-file> [--component <name>] [--sha256 <file>]
                             [--verify-only] [--dry-run]

  --file        encrypted archive downloaded from the bucket: <component>-<UTC stamp>.<ext>.age
  --identity    age identity (private key) file of the backup owner
  --component   postgres | mongodb | rabbitmq | keycloak; default: taken from the file name
  --sha256      checksum file; default: <archive>.sha256 when it exists
  --verify-only check the checksum and that the archive decrypts completely; restore nothing
  --dry-run     print what would run; read nothing and change nothing

Target, from the environment (nothing is read from the cluster):
  postgres   PGHOST PGPORT PGUSER PGDATABASE PGPASSWORD      pg_restore --clean --if-exists into an existing database
  mongodb    MONGO_URI                                        mongorestore --drop of every database in the archive
  rabbitmq   RABBITMQ_URL RABBITMQ_USER RABBITMQ_PASSWORD     POST /api/definitions (management API)
  keycloak   KC_URL KC_REALM KC_ADMIN_USER KC_ADMIN_PASSWORD  admin API partialImport, OVERWRITE
             The realm export masks client secrets; they come from OCI Vault. To rebuild Keycloak completely
             restore the postgres-keycloak archive instead.
USAGE
}

file="" identity="" component="" sums="" verify_only=0 dry_run=0
while [ $# -gt 0 ]; do
  case $1 in
    --file) file=${2:?--file needs a value}; shift 2 ;;
    --identity) identity=${2:?--identity needs a value}; shift 2 ;;
    --component) component=${2:?--component needs a value}; shift 2 ;;
    --sha256) sums=${2:?--sha256 needs a value}; shift 2 ;;
    --verify-only) verify_only=1; shift ;;
    --dry-run) dry_run=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done
if [ -z "$file" ] || [ -z "$identity" ]; then
  echo "--file and --identity are required" >&2
  usage >&2
  exit 2
fi

if [ -z "$component" ]; then
  case $(basename "$file") in
    postgres-*) component=postgres ;;
    mongodb-*) component=mongodb ;;
    rabbitmq-*) component=rabbitmq ;;
    keycloak-*) component=keycloak ;;
    *) echo "cannot tell the component from the file name; pass --component" >&2; exit 2 ;;
  esac
fi
case $component in
  postgres | mongodb | rabbitmq | keycloak) ;;
  *) echo "unknown component: $component" >&2; exit 2 ;;
esac
if [ -z "$sums" ] && [ -f "$file.sha256" ]; then
  sums=$file.sha256
fi

curl_quote() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

# What each component does with the decrypted stream (stdin).
restore_postgres() { pg_restore --clean --if-exists --no-owner --exit-on-error --dbname "$PGDATABASE"; }
restore_mongodb() { mongorestore --uri "$MONGO_URI" --archive --gzip --drop; }
# curl reads credentials from a private config file, never from the command line; the body is a temporary file in the same
# private directory, removed on return.
restore_rabbitmq() {
  local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
  printf 'user = "%s:%s"\n' "$(curl_quote "$RABBITMQ_USER")" "$(curl_quote "$RABBITMQ_PASSWORD")" > "$tmp/cfg"
  curl -fsS -K "$tmp/cfg" -H 'Content-Type: application/json' -d @- "${RABBITMQ_URL}/api/definitions"
}
restore_keycloak() {
  local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
  jq '. + {ifResourceExists: "OVERWRITE"}' > "$tmp/body.json"
  printf 'data-urlencode = "client_id=admin-cli"\ndata-urlencode = "grant_type=password"\ndata-urlencode = "username=%s"\ndata-urlencode = "password=%s"\n' \
    "$(curl_quote "$KC_ADMIN_USER")" "$(curl_quote "$KC_ADMIN_PASSWORD")" > "$tmp/cfg"
  # The answer becomes a curl config line with the bearer header; it is never held in a shell variable.
  curl -fsS -K "$tmp/cfg" "${KC_URL}/realms/master/protocol/openid-connect/token" \
    | jq -er '"header = \"Authorization: Bearer " + .access_token + "\""' > "$tmp/auth"
  curl -fsS -K "$tmp/auth" -H 'Content-Type: application/json' -d @- < "$tmp/body.json" "${KC_URL}/admin/realms/${KC_REALM}/partialImport"
}

if [ "$dry_run" = 1 ]; then
  echo "dry run: nothing is read or changed"
  echo "1. verify  sha256sum -c ${sums:-<no checksum file found>}"
  echo "2. decrypt age -d -i $identity $file"
  if [ "$verify_only" = 1 ]; then echo "3. stop    --verify-only: the stream goes to /dev/null"; else echo "3. restore | restore_$component  (target from the environment, see --help)"; fi
  exit 0
fi

[ -f "$file" ] || { echo "no such file: $file" >&2; exit 1; }
[ -f "$identity" ] || { echo "no such identity file: $identity" >&2; exit 1; }
command -v age > /dev/null || { echo "age is not installed" >&2; exit 1; }

if [ -n "$sums" ]; then
  # The sidecar names the file without a directory.
  (cd "$(dirname "$file")" && sha256sum -c "$(realpath "$sums")") || { echo "checksum mismatch: do not restore this archive" >&2; exit 1; }
else
  echo "warning: no checksum file; age still authenticates the archive while decrypting" >&2
fi

if [ "$verify_only" = 1 ]; then
  age -d -i "$identity" "$file" > /dev/null
  echo "ok: $file decrypts completely"
  exit 0
fi

case $component in
  postgres) : "${PGHOST:?}" "${PGUSER:?}" "${PGDATABASE:?}" "${PGPASSWORD:?}" ;;
  mongodb) : "${MONGO_URI:?}" ;;
  rabbitmq) : "${RABBITMQ_URL:?}" "${RABBITMQ_USER:?}" "${RABBITMQ_PASSWORD:?}" ;;
  keycloak) : "${KC_URL:?}" "${KC_REALM:?}" "${KC_ADMIN_USER:?}" "${KC_ADMIN_PASSWORD:?}" ;;
esac
echo "restoring $component from $(basename "$file")"
age -d -i "$identity" "$file" | "restore_$component"
echo "done: $component restored"
