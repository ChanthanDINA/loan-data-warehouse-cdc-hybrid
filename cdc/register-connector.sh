#!/usr/bin/env bash
set -euo pipefail
BASE_URL="${CONNECT_URL:-http://localhost:8083}"
FILE="$(dirname "$0")/connect/register-connectors/postgres-source.json"
NAME="$(python -c 'import json,sys; print(json.load(open(sys.argv[1]))["name"])' "$FILE")"
if curl -fsS "$BASE_URL/connectors/$NAME/config" >/dev/null; then
  curl -fsS -X PUT "$BASE_URL/connectors/$NAME/config" -H 'Content-Type: application/json' -d "$(python -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["config"]))' "$FILE")"
else
  curl -fsS -X POST "$BASE_URL/connectors" -H 'Content-Type: application/json' -d "$(cat "$FILE")"
fi
