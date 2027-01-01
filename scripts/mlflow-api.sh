#!/usr/bin/env bash
# Call the in-cluster MLflow REST API through a temporary port-forward.
# Usage: scripts/mlflow-api.sh METHOD PATH [JSON_BODY]   e.g. scripts/mlflow-api.sh GET /health
# Body goes to stdout (pretty-printed when JSON); "HTTP <code>" goes to stderr; exit 22 on HTTP >= 400.
set -euo pipefail

NS="${NS:-llm-team}"
[ "$(kubectl config current-context)" = minikube ] || { echo "ERROR: kubectl context is not minikube" >&2; exit 1; }
method="${1:?usage: mlflow-api.sh METHOD PATH [JSON_BODY]}"
path="${2:?usage: mlflow-api.sh METHOD PATH [JSON_BODY]}"
body="${3:-}"

pf_log="$(mktemp)"
kubectl -n "$NS" port-forward --address 127.0.0.1 svc/mlflow :5000 >"$pf_log" 2>&1 &
pf_pid=$!
resp="$(mktemp)"
trap 'kill "$pf_pid" 2>/dev/null || true; rm -f "$pf_log" "$resp"' EXIT

port=""
for _ in $(seq 1 50); do
  port="$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) ->.*/\1/p' "$pf_log" | head -n1)"
  [ -n "$port" ] && break
  kill -0 "$pf_pid" 2>/dev/null || { cat "$pf_log" >&2; exit 1; }
  sleep 0.2
done
[ -n "$port" ] || { echo "port-forward did not start" >&2; exit 1; }

curl_args=(-sS -o "$resp" -w '%{http_code}' -X "$method" "http://127.0.0.1:${port}${path}")
[ -n "$body" ] && curl_args+=(-H 'Content-Type: application/json' -d "$body")
code="$(curl "${curl_args[@]}")"

jq . "$resp" 2>/dev/null || cat "$resp"
echo "HTTP ${code}" >&2
[ "$code" -lt 400 ] || exit 22
