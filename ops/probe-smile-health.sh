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
#   PROBE_PROGRAM_ID  override id program untuk header x-program-id. Default: dibaca dari
#                   respons /core/account/profile (.programs[]), pilih key "immunization",
#                   kalau tidak ada pakai program pertama. Frontend juga begitu: program
#                   dipilih user, lalu id-nya dikirim sebagai header x-program-id.
#   PROBE_PROGRAM_KEY  key program yang dicari di profile (default immunization)
#   PROBE_FROM/TO   default: 12 bulan terakhir s/d hari ini (YYYY-MM-DD)
#   PROBE_PAGE_SIZE default 10 (backend hanya menerima 10/25/50/100)
#   PROBE_TIMEOUT   default 90 detik per request
# Catatan: modul /warehouse-report/cce tidak ada di image warehouse live, jadi tidak diprobe.
# Password tidak pernah dicetak atau dilewatkan lewat argumen proses.
set -euo pipefail

OUT="${1:?usage: probe-smile-health.sh <out.jsonl>}"
BASE="${BASE:-https://smile-health.badr.co.id}"
BASE="${BASE%/}"
PROGRAM_KEY="${PROBE_PROGRAM_KEY:-immunization}"
FROM="${PROBE_FROM:-$(date -d '12 months ago' +%F)}"
TO="${PROBE_TO:-$(date +%F)}"
PS="${PROBE_PAGE_SIZE:-10}"
TIMEOUT="${PROBE_TIMEOUT:-90}"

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
# Token berumur pendek dan request warehouse bisa lama, jadi login diulang bila dapat 401/403.
# Authorization ditulis ke file supaya tidak muncul di daftar proses.
do_login() {
  # lewat env, bukan --arg, supaya password tidak tampil di argumen proses
  PROBE_USER="$PROBE_USER" PROBE_PASS="$PROBE_PASS" jq -rn \
    '"username=\(env.PROBE_USER|@uri)&password=\(env.PROBE_PASS|@uri)&fcm_token="' > "$TMP/login.body"
  local code
  code="$(curl -sS -o "$TMP/login.json" -w '%{http_code}' --max-time 60 \
    -X POST "$BASE/auth/login" \
    -H 'Content-Type: application/x-www-form-urlencoded' -H 'Device-Type: web' \
    --data @"$TMP/login.body")"
  rm -f "$TMP/login.body"
  if [[ "$code" != "200" ]]; then
    echo "login gagal: HTTP $code" >&2
    return 1
  fi
  local token
  token="$(jq -r '.authDetails.access_token // empty' "$TMP/login.json")"
  rm -f "$TMP/login.json"
  [[ -n "$token" ]] || { echo "login OK tapi access_token kosong" >&2; return 1; }
  printf 'Authorization: Bearer %s\n' "$token" > "$TMP/auth"
}
do_login || exit 1
# Header Authorization lewat file supaya tidak muncul di daftar proses.
# Header sama seperti packages/ui/src/lib/axios.ts: Authorization, x-program-id, device-type,
# timezone, accept-language.
TZ_NAME="${PROBE_TIMEZONE:-Asia/Jakarta}"
{
  printf 'Device-Type: web\n'
  printf 'Timezone: %s\n' "$TZ_NAME"
  printf 'Accept-Language: en\n'
} > "$TMP/headers"

# Program id: env override, atau dari profile (frontend menyimpan program pilihan user lalu
# mengirim id-nya sebagai x-program-id).
curl -sS -o "$TMP/profile.json" --max-time 60 -H @"$TMP/auth" -H @"$TMP/headers" "$BASE/core/account/profile" || true
PROGRAM_ID="${PROBE_PROGRAM_ID:-}"
if [[ -z "$PROGRAM_ID" ]]; then
  PROGRAM_ID="$(jq -r --arg k "$PROGRAM_KEY" \
    '(.programs // []) as $p | (($p | map(select(.key==$k)) | .[0]) // $p[0]).id // empty' \
    "$TMP/profile.json" 2>/dev/null || true)"
fi
rm -f "$TMP/profile.json"
[[ -n "$PROGRAM_ID" ]] || { echo "program id tidak ditemukan di profile; set PROBE_PROGRAM_ID" >&2; exit 1; }
printf 'x-program-id: %s\n' "$PROGRAM_ID" >> "$TMP/headers"
echo "program id: $PROGRAM_ID, rentang: $FROM s/d $TO" >&2

# Parameter per keluarga modul (skema zod di warehouse-service):
#  - QueryParamsSchema bersama: from/to (YYYY-MM-DD), page, paginate (10/25/50/100).
#    program_id TIDAK boleh dikirim di query (z.number() menolak string -> 422); program lewat header.
#  - monitoring/transaction: information_type (0/1) dan material_level_id wajib.
#  - consumption-supply, order-response, stock-discard, stock-inventory: period day|week|month.
#  - reconciliation: start_date/end_date.
#  - asset-monitoring-device: period daily|monthly|annual.
BASEQ="from=${FROM}&to=${TO}&page=1&paginate=${PS}"
# endpoint /material memilih kolom material_id berdasarkan material_level_id (3 = varian KFA)
Q="${BASEQ}&period=month&material_level_id=3"
QTX="${BASEQ}&information_type=1&material_level_id=3"
QREC="${BASEQ}&start_date=${FROM}&end_date=${TO}"
QASSET="${BASEQ}&period=monthly"
QMAIN="page=1&paginate=${PS}"
W="/warehouse-report"

# name|path|query
ENDPOINTS=$(cat <<LIST
profile|/core/account/profile|
wh-monitoring-transaction-chart|$W/monitoring/transaction/chart|$QTX
wh-monitoring-transaction-big-number|$W/monitoring/transaction/big-number|$QTX
wh-monitoring-transaction-province|$W/monitoring/transaction/province|$QTX
wh-monitoring-transaction-regency|$W/monitoring/transaction/regency|$QTX
wh-monitoring-transaction-entity|$W/monitoring/transaction/entity|$QTX
wh-monitoring-transaction-material|$W/monitoring/transaction/material|$QTX
wh-monitoring-transaction-reason|$W/monitoring/transaction/reason|$QTX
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
wh-stock-opname-compliance-summary|$W/stock-opname/compliance/summary|$BASEQ
wh-stock-opname-compliance|$W/stock-opname/compliance|$BASEQ
wh-stock-opname-result-summary|$W/stock-opname/result/summary|$BASEQ
wh-stock-opname-result|$W/stock-opname/result|$BASEQ
wh-stock-opname-materials|$W/stock-opname/materials|$BASEQ
wh-reconciliation-summary-report|$W/reconciliation/summary-report|$QREC
wh-reconciliation-entities-report|$W/reconciliation/entities-report|$QREC
wh-abnormal-stock-review|$W/abnormal-stock/review|$Q
wh-abnormal-stock-material|$W/abnormal-stock/material|$Q
wh-stock-availability-review|$W/stock-availability/review|$Q
wh-stock-availability-material|$W/stock-availability/material|$Q
wh-asset-inventory-overview|$W/asset-inventory/overview|$BASEQ
wh-asset-inventory-table|$W/asset-inventory/table|$BASEQ
wh-asset-monitoring-device-coldstorage|$W/asset-monitoring-device/coldstorage|$QASSET
wh-asset-monitoring-device-excursion|$W/asset-monitoring-device/excursion|$QASSET
main-orders|/main/orders|$QMAIN
main-orders-counts|/main/orders/counts|
main-transactions|/main/transactions|$QMAIN
wms-waste-classification|/wms/waste-classification|page=1&limit=${PS}
wms-waste-hierarchy|/wms/waste-hierarchy|page=1&limit=${PS}&level=1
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
  : > "$body"
  res="$(curl -sS -o "$body" -w '%{http_code} %{time_total}' --max-time "$TIMEOUT" \
        -H @"$TMP/auth" -H @"$TMP/headers" "$url" 2>"$TMP/err" || true)"
  if [[ "${res%% *}" == "401" || "${res%% *}" == "403" ]] && do_login; then
    res="$(curl -sS -o "$body" -w '%{http_code} %{time_total}' --max-time "$TIMEOUT" \
          -H @"$TMP/auth" -H @"$TMP/headers" "$url" 2>"$TMP/err" || true)"
  fi
  status="${res%% *}"; secs="${res##* }"
  [[ "$status" =~ ^[0-9]{3}$ ]] || { status=0; secs=0; }
  ms="$(awk -v s="$secs" 'BEGIN{printf "%d", s*1000}')"
  rows=null; sha=null
  if [[ -s "$body" ]] && jq -e . "$body" >/dev/null 2>&1; then
    rows="$(jq -c "$JQ_ROWS" "$body" 2>/dev/null || echo null)"
    sha="\"$(jq -cS 'del(.. | .last_updated? , .updated_at? , .timestamp?)' "$body" | sha1sum | cut -c1-12)\""
  fi
  err=""
  if [[ ! "$status" =~ ^2 && -s "$body" ]]; then
    err="$(jq -r '(.message // .error // .errors // .) | if type=="string" then . else tojson end' "$body" 2>/dev/null \
      || head -c 200 "$body")"
    err="$(printf '%s' "$err" | tr '\n\r' '  ' | cut -c1-120)"
  fi
  jq -cn --arg name "$name" --arg method GET --arg path "$path" \
    --argjson status "$status" --argjson ms "$ms" --argjson rows "${rows:-null}" --argjson sha "$sha" --arg err "$err" \
    '{name:$name, method:$method, path:$path, status:$status, ms:$ms, rows:$rows, sha:$sha} + (if $err=="" then {} else {err:$err} end)' >> "$OUT"
  n=$((n+1)); [[ "$status" =~ ^2 ]] || fail=$((fail+1))
  printf '%-48s %3s %6sms rows=%s\n' "$name" "$status" "$ms" "$rows" >&2
done <<< "$ENDPOINTS"

echo "selesai: $n endpoint, $fail non-2xx -> $OUT" >&2
