#!/usr/bin/env bash
# Rekonsiliasi MySQL (dev_smile_health) vs ClickHouse (olap_smile_health.raw_*): jumlah baris dan
# SUM kolom qty untuk 5 tabel kunci. Hasil: tabel PASS/FAIL, exit 1 bila ada FAIL.
#
# Cara kerja: kubectl port-forward ke MySQL dan ClickHouse (HTTP 8123). MySQL diquery lewat klien
# mysql dalam Docker (--network host), ClickHouse lewat curl HTTP. Tidak menulis apa pun ke
# database (hanya SELECT). Kredensial hanya dari environment dan tidak muncul di argumen proses.
#
# Env wajib:
#   MYSQL_USER, MYSQL_PASS         user baca MySQL (mis. devel)
#   CH_USER, CH_PASS               user ClickHouse dengan SELECT di olap_smile_health (app_ro atau pipeline_rw)
# Env opsional:
#   KUBECTL=kubectl  NS=smile-health  OLAP_NS=smile-health-olap
#   MYSQL_DB=dev_smile_health  CH_DB=olap_smile_health
#   MYSQL_LOCAL_PORT=13306  CH_LOCAL_PORT=18123
#   MYSQL_IMAGE=mysql:8.4
#   RAW_PREFIX=raw_            awalan tabel ClickHouse (raw_ws_transactions, ...)
#   TOLERANCE_PCT=0            toleransi selisih relatif (%) pada SUM; jumlah baris harus persis sama
#   CUTOFF="YYYY-MM-DD HH:MM:SS"  hanya bandingkan baris dengan updated_at <= CUTOFF. Default: waktu
#                                 updated_at terbaru di ClickHouse per tabel (proxy "run pipeline terakhir"),
#                                 sehingga baris MySQL yang lebih baru dari itu tidak dihitung.
# Catatan: tabel MySQL dan ClickHouse harus punya kolom updated_at. Hard delete di MySQL setelah
# run pipeline akan tampil sebagai selisih.
set -euo pipefail

KUBECTL="${KUBECTL:-kubectl}"
NS="${NS:-smile-health}"
OLAP_NS="${OLAP_NS:-smile-health-olap}"
MYSQL_DB="${MYSQL_DB:-dev_smile_health}"
CH_DB="${CH_DB:-olap_smile_health}"
MYSQL_LOCAL_PORT="${MYSQL_LOCAL_PORT:-13306}"
CH_LOCAL_PORT="${CH_LOCAL_PORT:-18123}"
MYSQL_IMAGE="${MYSQL_IMAGE:-mysql:8.4}"
RAW_PREFIX="${RAW_PREFIX:-raw_}"
TOLERANCE_PCT="${TOLERANCE_PCT:-0}"

: "${MYSQL_USER:?set MYSQL_USER}"; : "${MYSQL_PASS:?set MYSQL_PASS}"
: "${CH_USER:?set CH_USER}"; : "${CH_PASS:?set CH_PASS}"
for c in docker curl awk; do command -v "$c" >/dev/null || { echo "$c diperlukan" >&2; exit 2; }; done

# tabel | kolom SUM (kosong = hanya hitung baris)
TABLES=(
  "ws_transactions|change_qty"
  "ws_stocks|qty"
  "ws_orders|"
  "ws_stock_opnames|actual_qty"
  "entities|"
)

PIDS=()
cleanup() { for p in "${PIDS[@]:-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null || true; done; }
trap cleanup EXIT

"$KUBECTL" -n "$NS" port-forward svc/mysql "${MYSQL_LOCAL_PORT}:3306" >/dev/null 2>&1 & PIDS+=("$!")
"$KUBECTL" -n "$OLAP_NS" port-forward svc/clickhouse "${CH_LOCAL_PORT}:8123" >/dev/null 2>&1 & PIDS+=("$!")

wait_port() { local port=$1 i=0; until (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; do i=$((i+1)); [[ $i -gt 30 ]] && { echo "port-forward $port tidak siap" >&2; exit 1; }; sleep 1; done; }
wait_port "$MYSQL_LOCAL_PORT"; wait_port "$CH_LOCAL_PORT"

# Password lewat env (MYSQL_PWD) dan config curl via stdin, bukan argumen proses.
mysql_q() {
  docker run --rm --network host -e MYSQL_PWD="$MYSQL_PASS" "$MYSQL_IMAGE" \
    mysql -h 127.0.0.1 -P "$MYSQL_LOCAL_PORT" -u "$MYSQL_USER" -N -B "$MYSQL_DB" -e "$1" 2>/dev/null
}
ch_q() {
  printf 'user = "%s:%s"\n' "$CH_USER" "$CH_PASS" | \
    curl -sS --fail --max-time 120 -K - --data-binary "$1" \
      "http://127.0.0.1:${CH_LOCAL_PORT}/?database=${CH_DB}&default_format=TabSeparated"
}

fmt_ok() { [[ "$1" == "$2" ]] && echo PASS || echo FAIL; }

printf '%-20s %-20s %12s %12s %20s %20s %s\n' TABLE CUTOFF MYSQL_ROWS CH_ROWS MYSQL_SUM CH_SUM RESULT
FAILED=0
for spec in "${TABLES[@]}"; do
  tbl="${spec%%|*}"; col="${spec##*|}"
  raw="${RAW_PREFIX}${tbl}"

  cutoff="${CUTOFF:-}"
  if [[ -z "$cutoff" ]]; then
    cutoff="$(ch_q "SELECT toString(max(updated_at)) FROM ${raw} FINAL" 2>/dev/null || true)"
  fi
  if [[ -z "$cutoff" || "$cutoff" == "1970-01-01 00:00:00" ]]; then
    printf '%-20s %-20s %12s %12s %20s %20s %s\n' "$tbl" "-" "-" "-" "-" "-" "FAIL (tabel $raw kosong/tidak ada)"
    FAILED=$((FAILED+1)); continue
  fi

  sel_my="COUNT(*)"; sel_ch="count()"
  if [[ -n "$col" ]]; then
    sel_my="COUNT(*), COALESCE(SUM(${col}),0)"
    sel_ch="count(), toString(sum(${col}))"
  fi
  my="$(mysql_q "SELECT ${sel_my} FROM ${tbl} WHERE updated_at <= '${cutoff}'" | tr '\t' ' ')"
  ch="$(ch_q "SELECT ${sel_ch} FROM ${raw} FINAL WHERE updated_at <= '${cutoff}'" | tr '\t' ' ')"
  my_rows="${my%% *}"; ch_rows="${ch%% *}"
  my_sum="-"; ch_sum="-"
  if [[ -n "$col" ]]; then my_sum="${my#* }"; ch_sum="${ch#* }"; fi

  res=PASS
  [[ "$my_rows" == "$ch_rows" ]] || res="FAIL (baris)"
  if [[ -n "$col" && "$res" == PASS ]]; then
    res="$(awk -v a="$my_sum" -v b="$ch_sum" -v t="$TOLERANCE_PCT" 'BEGIN{
      d=a-b; if(d<0)d=-d; base=(a<0?-a:a); lim=base*t/100;
      if (d<=lim || (base==0 && d==0)) print "PASS"; else print "FAIL (sum)" }')"
  fi
  [[ "$res" == PASS ]] || FAILED=$((FAILED+1))
  printf '%-20s %-20s %12s %12s %20s %20s %s\n' "$tbl" "$cutoff" "$my_rows" "$ch_rows" "$my_sum" "$ch_sum" "$res"
done

echo
if [[ $FAILED -eq 0 ]]; then echo "HASIL: semua PASS"; else echo "HASIL: $FAILED tabel FAIL"; exit 1; fi
