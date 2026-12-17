#!/usr/bin/env bash
# GOP-23: in-cluster TLS checks, run by an operator against the cluster of the current kubeconfig. It only reads and
# port-forwards. Port-forwarding bypasses NetworkPolicy, so this checks the servers, not the network rules.
# Per endpoint: (1) TLS handshake verified against the internal CA and the service name, (2) the same handshake with an
# unrelated CA fails, (3) a plaintext request gets no plaintext answer. Exit status 1 on any FAIL or SKIP.
# It does not check that each client verifies its server: check the client settings separately.
#
# Renewal test (manual, once per data store; record the results):
#   1. note the serial: openssl s_client ... | openssl x509 -noout -serial -dates
#   2. start a client loop against the service
#   3. cmctl renew <name>-tls -n <namespace>   (changes the cluster: operator only)
#   4. wait for the certificate to be Ready, then check the new serial and that the loop saw no error. A server that
#      does not reload its certificate needs a rolling restart.
#
# Usage: tools/verify-incluster-tls.sh      Needs: kubectl, openssl 3, timeout.
set -euo pipefail

CA_NAMESPACE=${CA_NAMESPACE:-cert-manager}
LOCAL_PORT=${LOCAL_PORT:-18443}
TMP=$(mktemp -d)
PF=""
fail=0
# shellcheck disable=SC2317,SC2329  # invoked by the EXIT trap
cleanup() { [ -z "$PF" ] || kill "$PF" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT

kubectl -n "$CA_NAMESPACE" get secret shp-internal-root-ca -o 'jsonpath={.data.tls\.crt}' | base64 -d >"$TMP/ca.crt"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=untrusted \
  -keyout "$TMP/bad.key" -out "$TMP/bad.crt" 2>/dev/null

# namespace service tls-port plaintext-port protocol
ENDPOINTS="
data postgresql-keycloak 5432 5432 postgres
data postgresql-scheduling 5432 5432 postgres
data mongodb 27017 27017 mongo
data redis 6379 6379 redis
data rabbitmq 5671 5672 amqp
data rabbitmq 15691 15692 http
data azurite 10000 10000 http
data smtp 587 587 smtp
data opensearch 9200 9200 http
data ollama 11434 11434 http
data mlflow 5000 5000 http
shp-iam keycloak 8443 8080 http
monitoring kube-prometheus-stack-prometheus 9090 9090 http
observability loki 3100 3100 http
observability tempo 3200 3200 http
observability tempo 4317 4317 grpc
observability tempo 4318 4318 http
observability opentelemetry-collector 4317 4317 grpc
observability opentelemetry-collector 4318 4318 http
"

forward() { # namespace service port
  kubectl -n "$1" port-forward "svc/$2" "$LOCAL_PORT:$3" >"$TMP/pf.log" 2>&1 &
  PF=$!
  for _ in $(seq 50); do
    grep -q 'Forwarding from' "$TMP/pf.log" && return 0
    kill -0 "$PF" 2>/dev/null || return 1
    sleep 0.2
  done
  return 1
}
stop_forward() {
  [ -z "$PF" ] || { kill "$PF" 2>/dev/null || true; wait "$PF" 2>/dev/null || true; }
  PF=""
}

handshake() { # ca-file host protocol
  local args=(-connect "127.0.0.1:$LOCAL_PORT" -CAfile "$1" -no-CApath -no-CAstore -verify_return_error
    -verify_hostname "$2" -servername "$2")
  case $3 in postgres | smtp) args+=(-starttls "$3") ;; esac
  timeout 10 openssl s_client "${args[@]}" </dev/null >/dev/null 2>&1
}

# Succeeds when the server answers in plaintext.
plaintext_accepted() { # protocol
  local reply
  reply=$(
    exec 3<>"/dev/tcp/127.0.0.1/$LOCAL_PORT" || exit 0
    case $1 in
      postgres) printf '\0\0\0\x17\0\003\0\0user\0postgres\0\0' >&3 ;; # startup message without SSL
      redis) printf 'PING\r\n' >&3 ;;
      # OP_MSG {hello: 1, $db: "admin"}: MongoDB does not speak HTTP, so an HTTP probe would always look refused
      mongo)
        # shellcheck disable=SC2016  # "$db" is the literal BSON field name
        printf '\x34\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\xdd\x07\x00\x00\x00\x00\x00\x00\x00\x1f\x00\x00\x00\x10hello\x00\x01\x00\x00\x00\x02$db\x00\x06\x00\x00\x00admin\x00\x00' >&3 ;;
      amqp) printf 'AMQP\0\0\x09\x01' >&3 ;;
      smtp) printf 'EHLO probe\r\nQUIT\r\n' >&3 ;;
      http) printf 'GET / HTTP/1.0\r\n\r\n' >&3 ;;
      grpc) printf 'PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n' >&3 ;;
    esac
    timeout 5 head -c 512 <&3 | tr -d '\0'
  ) || true
  case $1 in
    postgres) [[ $reply == R* ]] ;;
    redis) [[ $reply == +PONG* || $reply == -NOAUTH* ]] ;;
    mongo) [[ $reply == *maxWireVersion* ]] ;; # a hello reply over plaintext
    amqp) [[ -n $reply && $reply != AMQP* ]] ;;
    smtp) [[ $reply == *250[-\ ]AUTH* ]] ;; # AUTH offered before STARTTLS
    http) [[ $reply == HTTP/* && $reply != *'HTTP request to an HTTPS server'* ]] ;;
    grpc) [[ -n $reply && $reply != $'\x15'* ]] ;; # anything but a TLS alert
  esac
}

result() {
  echo "$1 $2"
  [ "$1" = PASS ] || fail=1
}

while read -r ns svc tls_port plain_port proto; do
  [ -n "$ns" ] || continue
  host="$svc.$ns.svc.cluster.local"
  if ! kubectl -n "$ns" get service "$svc" >/dev/null 2>&1 </dev/null; then
    result SKIP "$host: no such Service"
    continue
  fi
  if forward "$ns" "$svc" "$tls_port"; then
    if handshake "$TMP/ca.crt" "$host" "$proto"; then
      result PASS "$host:$tls_port TLS verified"
      if handshake "$TMP/bad.crt" "$host" "$proto"; then
        result FAIL "$host:$tls_port accepted with an untrusted CA"
      else
        result PASS "$host:$tls_port untrusted CA refused"
      fi
    else
      result FAIL "$host:$tls_port no verified TLS"
    fi
  else
    result FAIL "$host:$tls_port cannot port-forward"
  fi
  stop_forward
  if forward "$ns" "$svc" "$plain_port"; then
    if plaintext_accepted "$proto"; then
      result FAIL "$host:$plain_port accepts plaintext"
    else
      result PASS "$host:$plain_port plaintext refused"
    fi
  elif [ "$plain_port" = "$tls_port" ]; then
    result FAIL "$host:$plain_port cannot port-forward"
  else
    result PASS "$host:$plain_port plaintext port not exposed"
  fi
  stop_forward
done <<<"$ENDPOINTS"

exit "$fail"
