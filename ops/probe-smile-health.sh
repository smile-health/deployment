#!/usr/bin/env bash
# Probe SMILE Health API: login, lalu panggil daftar endpoint tetap (read-only GET) dan catat
# {name, method, path, status, ms, rows, sha} sebagai JSON lines.
#
# Pemakaian:
#   BASE=https://smile-health.badr.co.id PROBE_USER=... PROBE_PASS=... ops/probe-smile-health.sh out.jsonl
#   PROBE_CRED_FILE=/path/creds ops/probe-smile-health.sh out.jsonl   # baris 1 user, baris 2 password
#
# Env opsional:
#   BASE            default https://smile-health.badr.co.id. Host ini punya semua prefix
#                   (/auth /core /main /warehouse-report /wms). Host smile-health-api.badr.co.id
#                   TIDAK punya /warehouse-report/, jadi endpoint itu akan salah rute di sana.
#   PROGRAM_ID      default 1 (header x-program-id dan query program_id)
#   PROBE_FROM/TO   default 2025-01-01 / 2025-12-31 (jendela tetap supaya before/after sebanding)
#   PROBE_PAGE_SIZE default 5
#   PROBE_TIMEOUT   default 120 detik per request
# Password tidak pernah dicetak atau dilewatkan lewat argumen proses.
set -euo pipefail

OUT="${1:?usage: probe-smile-health.sh <out.jsonl>}"
BASE="${BASE:-https://smile-health.badr.co.id}"
BASE="${BASE%/}"
PROGRAM_ID="${PROGRAM_ID:-1}"
FROM="${PROBE_FROM:-2025-01-01}"
TO="${PROBE_TO:-2025-12-31}"
PS="${PROBE_PAGE_SIZE:-5}"
TIMEOUT="${PROBE_TIMEOUT:-120}"

command -v jq >/dev/null || { echo "jq diperlukan" >&2; exit 2; }
command -v curl >/dev/null || { echo "curl diperlukan" >&2; exit 2; }

if [[ -n "${PROBE_CRED_FILE:-}" ]]; then
  [[ -r "$PROBE_CRED_FILE" ]] || { echo "PROBE_CRED_FILE tidak terbaca" >&2; exit 2; }
  PROBE_USER="$(sed -n 1p "$PROBE_CRED_FILE")"
  PROBE_PASS="$(sed -n 2p "$PROBE_CRED_FILE")"
fi
: "${PROBE_USER:?set PROBE_USER (atau PROBE_CRED_FILE)}"
: "${PROBE_PASS:?set PROBE_PASS (atau PROBE_CRED_FILE)}"

TMP="$(mktemp -d)"
chmod 700 "$TMP"
trap 'rm -rf "$TMP"' EXIT

# --- Login: POST /auth/login (form-urlencoded), header Device-Type: web.
# Respons: {"authDetails": {"access_token": "..."}} (lihat packages/global-tests/test/api/warehouse/auth.setup.ts)
jq -rn --arg u "$PROBE_USER" --arg p "$PROBE_PASS" \
  '"username=\($u|@uri)&password=\($p|@uri)&fcm_token="' > "$TMP/login.body"
code="$(curl -sS -o "$TMP/login.json" -w '%{http_code}' --max-time 60 \
  -X POST "$BASE/auth/login" \
  -H 'Content-Type: application/x-www-form-urlencoded' -H 'Device-Type: web' \
  --data @"$TMP/login.body")"
rm -f "$TMP/login.body"
if [[ "$code" != "200" ]]; then
  echo "login gagal: HTTP $code" >&2
  exit 1
fi
TOKEN="$(jq -r '.authDetails.access_token // empty' "$TMP/login.json")"
rm -f "$TMP/login.json"
[[ -n "$TOKEN" ]] || { echo "login OK tapi access_token kosong" >&2; exit 1; }
# Header Authorization lewat file supaya tidak muncul di daftar proses.
{
  printf 'Authorization: Bearer %s\n' "$TOKEN"
  printf 'Device-Type: web\n'
  printf 'x-program-id: %s\n' "$PROGRAM_ID"
  printf 'Accept-Language: en\n'
} > "$TMP/headers"
unset TOKEN PROBE_PASS

# Parameter umum. Field tak dikenal diabaikan zod; ini gabungan param wajib tiap modul:
#  - from/to/information_type/material_level_id : monitoring/transaction
#  - period                                     : consumption-supply, order-response, asset-monitoring-device
#  - year/month                                 : cce
#  - page/paginate                              : pagination
Q="program_id=${PROGRAM_ID}&from=${FROM}&to=${TO}&page=1&paginate=${PS}&information_type=1&material_level_id=2&period=month&year=${FROM%%-*}&month=5"
W="/warehouse-report"

# name|path|query
ENDPOINTS=$(cat <<LIST
profile|/core/account/profile|
wh-monitoring-transaction-chart|$W/monitoring/transaction/chart|$Q
wh-monitoring-transaction-big-number|$W/monitoring/transaction/big-number|$Q
wh-monitoring-transaction-province|$W/monitoring/transaction/province|$Q
wh-monitoring-transaction-regency|$W/monitoring/transaction/regency|$Q
wh-monitoring-transaction-entity|$W/monitoring/transaction/entity|$Q
wh-monitoring-transaction-material|$W/monitoring/transaction/material|$Q
wh-monitoring-transaction-reason|$W/monitoring/transaction/reason|$Q
wh-consumption-supply-review|$W/consumption-supply/review|$Q
wh-consumption-supply-material|$W/consumption-supply/material|$Q
wh-consumption-supply-entity|$W/consumption-supply/entity|$Q
wh-consumption-supply-location|$W/consumption-supply/location|$Q
wh-order-response-review|$W/order-response/review|$Q
wh-order-response-material|$W/order-response/material|$Q
wh-order-response-entity|$W/order-response/entity|$Q
wh-order-response-location|$W/order-response/location|$Q
wh-stock-discard-review|$W/stock-discard/review|$Q
wh-stock-discard-material|$W/stock-discard/material|$Q
wh-stock-opname-compliance-summary|$W/stock-opname/compliance/summary|$Q
wh-stock-opname-compliance|$W/stock-opname/compliance|$Q
wh-stock-opname-result-summary|$W/stock-opname/result/summary|$Q
wh-stock-opname-result|$W/stock-opname/result|$Q
wh-stock-opname-materials|$W/stock-opname/materials|$Q
wh-reconciliation-summary-report|$W/reconciliation/summary-report|$Q
wh-reconciliation-entities-report|$W/reconciliation/entities-report|$Q
wh-abnormal-stock-review|$W/abnormal-stock/review|$Q
wh-abnormal-stock-material|$W/abnormal-stock/material|$Q
wh-stock-availability-review|$W/stock-availability/review|$Q
wh-stock-availability-material|$W/stock-availability/material|$Q
wh-asset-inventory-overview|$W/asset-inventory/overview|$Q
wh-asset-inventory-table|$W/asset-inventory/table|$Q
wh-cce-aggregate-capacity|$W/cce/overview/aggregate-capacity-report|$Q
wh-cce-annual|$W/cce/annual|$Q
wh-cce-material|$W/cce/material|$Q
wh-asset-monitoring-device-coldstorage|$W/asset-monitoring-device/coldstorage|$Q
wh-asset-monitoring-device-excursion|$W/asset-monitoring-device/excursion|$Q
main-orders|/main/orders|program_id=${PROGRAM_ID}&page=1&paginate=${PS}
main-orders-counts|/main/orders/counts|program_id=${PROGRAM_ID}
main-transactions|/main/transactions|program_id=${PROGRAM_ID}&page=1&paginate=${PS}
wms-waste-classification|/wms/waste-classification|page=1&limit=${PS}
wms-waste-hierarchy|/wms/waste-hierarchy|page=1&limit=${PS}
wms-entities|/wms/entities/all|page=1&limit=${PS}
wms-dashboard-waste-hierarchy-summary|/wms/dashboard/waste-hierarchy-summary|
LIST
)

# rows: panjang .data (array), atau .data.dataset, atau array di akar; selain itu null.
# sha: hash isi respons tanpa field yang berubah tiap panggilan (last_updated/timestamp).
JQ_ROWS='if (.data|type)=="array" then (.data|length)
  elif ((.data|type)=="object" and (.data.dataset|type)=="array") then (.data.dataset|length)
  elif ((.data|type)=="object" and (.data.data|type)=="array") then (.data.data|length)
  elif type=="array" then length else null end'

: > "$OUT"
n=0; fail=0
while IFS='|' read -r name path query; do
  [[ -z "$name" ]] && continue
  url="$BASE$path"
  [[ -n "$query" ]] && url="$url?$query"
  body="$TMP/body.json"
  res="$(curl -sS -o "$body" -w '%{http_code} %{time_total}' --max-time "$TIMEOUT" \
        -H @"$TMP/headers" "$url" 2>"$TMP/err" || true)"
  status="${res%% *}"; secs="${res##* }"
  [[ "$status" =~ ^[0-9]{3}$ ]] || { status=0; secs=0; }
  ms="$(awk -v s="$secs" 'BEGIN{printf "%d", s*1000}')"
  rows=null; sha=null
  if [[ -s "$body" ]] && jq -e . "$body" >/dev/null 2>&1; then
    rows="$(jq -c "$JQ_ROWS" "$body" 2>/dev/null || echo null)"
    sha="\"$(jq -cS 'del(.. | .last_updated? , .updated_at? , .timestamp?)' "$body" | sha1sum | cut -c1-12)\""
  fi
  jq -cn --arg name "$name" --arg method GET --arg path "$path" \
    --argjson status "$status" --argjson ms "$ms" --argjson rows "${rows:-null}" --argjson sha "$sha" \
    '{name:$name, method:$method, path:$path, status:$status, ms:$ms, rows:$rows, sha:$sha}' >> "$OUT"
  n=$((n+1)); [[ "$status" =~ ^2 ]] || fail=$((fail+1))
  printf '%-48s %3s %6sms rows=%s\n' "$name" "$status" "$ms" "$rows" >&2
done <<< "$ENDPOINTS"

echo "selesai: $n endpoint, $fail non-2xx -> $OUT" >&2
