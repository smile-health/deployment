#!/usr/bin/env bash
# Rollback bertahap SMILE Health OLAP. DEFAULT DRY RUN: hanya mencetak perintah. Tambah --apply untuk menjalankan.
#
# Pemakaian:
#   ops/rollback-smile-health-olap.sh <level> [--apply] [opsi]
#
# Level:
#   secrets   pulihkan CLICKHOUSE_DATABASE_URL / DATAMART_DATABASE_URL di common-secret dan
#             warehouse-secret dari backup, lalu rollout restart main + warehouse
#   wms       VirtualService /wms/ kembali ke smile-health-wms-encore, scale wms-encore ke 1,
#             pulihkan wms-secret dari backup (jika diberikan)
#   pipeline  scale semua deployment di ns smile-health-pipeline ke 0
#   olap      hapus ns smile-health-olap (PV smile-health-clickhouse-pv tetap, Retain)
#   storage   hapus ns smile-health-storage (PV smile-health-rustfs-pv tetap, Retain)
#   all       urutan: pipeline, secrets, wms, olap, storage
#
# Opsi:
#   --apply                      jalankan perintah (default hanya cetak)
#   --secrets-backup FILE        backup common-secret + warehouse-secret (YAML/JSON dari
#                                `kubectl -n smile-health get secret common-secret warehouse-secret -o yaml`)
#   --wms-secret-backup FILE     backup wms-secret (`kubectl -n smile-health get secret wms-secret -o yaml`)
#   --vs-file FILE               manifest VS yang berisi route /wms/ ke wms-encore
#                                (default: salinan sementara dari VS live dengan host diganti)
#
# Env: KUBECTL (default "kubectl"), NS (default smile-health). Nilai secret tidak pernah dicetak.
#
# Catat backup SEBELUM perubahan:
#   kubectl -n smile-health get secret common-secret warehouse-secret wms-secret -o yaml > backup-secrets.yaml
set -euo pipefail

KUBECTL="${KUBECTL:-kubectl}"
NS="${NS:-smile-health}"
PIPELINE_NS="smile-health-pipeline"
OLAP_NS="smile-health-olap"
STORAGE_NS="smile-health-storage"
APPLY=0
LEVEL=""
SECRETS_BACKUP=""
WMS_BACKUP=""
VS_FILE=""

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --secrets-backup) SECRETS_BACKUP="${2:?}"; shift ;;
    --wms-secret-backup) WMS_BACKUP="${2:?}"; shift ;;
    --vs-file) VS_FILE="${2:?}"; shift ;;
    -h|--help) usage 0 ;;
    secrets|wms|pipeline|olap|storage|all) LEVEL="$1" ;;
    *) echo "argumen tidak dikenal: $1" >&2; usage 2 ;;
  esac
  shift
done
[[ -n "$LEVEL" ]] || usage 2

if [[ $APPLY -eq 1 ]]; then echo "MODE: APPLY"; else echo "MODE: DRY RUN (tambah --apply untuk menjalankan)"; fi

# run: cetak perintah, jalankan hanya kalau --apply.
run() {
  printf '+ %s\n' "$*"
  if [[ $APPLY -eq 1 ]]; then "$@"; fi
}

# backup file (YAML atau JSON) -> JSON di stdout
to_json() {
  python3 - "$1" <<'PY'
import json, sys
try:
    import yaml
except ImportError:
    yaml = None
raw = open(sys.argv[1]).read()
try:
    d = json.loads(raw)
except ValueError:
    if yaml is None:
        sys.exit("butuh python3-yaml untuk membaca backup YAML (atau berikan JSON)")
    d = yaml.safe_load(raw)
json.dump(d, sys.stdout)
PY
}

# restore_keys <backup-file> <secret-name> <key>...
# Menyalin nilai (base64) tiap key dari backup ke secret live lewat patch merge. Nilai tidak dicetak.
restore_keys() {
  local file="$1" secret="$2"; shift 2
  [[ -r "$file" ]] || { echo "backup tidak terbaca: $file" >&2; exit 1; }
  local json patch
  json="$(to_json "$file")"
  patch="$(jq -c --arg s "$secret" --args '
      ( if .kind == "List" then .items[] else . end | select(.metadata.name == $s) ) as $sec
      | { data: ( [ $ARGS.positional[] as $k | select($sec.data[$k] != null) | { ($k): $sec.data[$k] } ] | add // {} ) }
    ' <<<"$json" "$@")"
  if [[ -z "$patch" || "$patch" == '{"data":{}}' ]]; then
    echo "! $secret: tidak ada key $* di backup, dilewati" >&2
    return 0
  fi
  printf '+ %s -n %s patch secret %s --type merge -p <data keys: %s; nilai dari backup, tidak ditampilkan>\n' \
    "$KUBECTL" "$NS" "$secret" "$(jq -r '.data|keys|join(",")' <<<"$patch")"
  if [[ $APPLY -eq 1 ]]; then
    "$KUBECTL" -n "$NS" patch secret "$secret" --type merge -p "$patch" >/dev/null
  fi
}

level_pipeline() {
  echo "== pipeline: scale deployment di $PIPELINE_NS ke 0"
  if "$KUBECTL" get ns "$PIPELINE_NS" >/dev/null 2>&1; then
    run "$KUBECTL" -n "$PIPELINE_NS" scale deployment --all --replicas=0
  else
    echo "(ns $PIPELINE_NS tidak ada, dilewati)"
  fi
}

level_secrets() {
  echo "== secrets: pulihkan URL ClickHouse dari backup, restart main + warehouse"
  [[ -n "$SECRETS_BACKUP" ]] || { echo "level secrets butuh --secrets-backup FILE" >&2; exit 2; }
  restore_keys "$SECRETS_BACKUP" common-secret CLICKHOUSE_DATABASE_URL DATAMART_DATABASE_URL
  restore_keys "$SECRETS_BACKUP" warehouse-secret CLICKHOUSE_DATABASE_URL
  run "$KUBECTL" -n "$NS" rollout restart deployment/smile-health-main deployment/smile-health-warehouse
  run "$KUBECTL" -n "$NS" rollout status deployment/smile-health-main --timeout=180s
  run "$KUBECTL" -n "$NS" rollout status deployment/smile-health-warehouse --timeout=180s
}

level_wms() {
  echo "== wms: /wms/ kembali ke wms-encore"
  run "$KUBECTL" -n "$NS" scale deployment/smile-health-wms-encore --replicas=1
  run "$KUBECTL" -n "$NS" rollout status deployment/smile-health-wms-encore --timeout=180s
  if [[ -n "$WMS_BACKUP" ]]; then
    # wms-secret lama berisi key yang sama dengan yang dipakai wms-encore; pulihkan semua key dari backup.
    [[ -r "$WMS_BACKUP" ]] || { echo "backup tidak terbaca: $WMS_BACKUP" >&2; exit 1; }
    local keys
    keys="$(to_json "$WMS_BACKUP" | jq -r '( if .kind=="List" then .items[] else . end | select(.metadata.name=="wms-secret") ) | .data | keys[]')"
    # shellcheck disable=SC2086
    restore_keys "$WMS_BACKUP" wms-secret $keys
  else
    echo "(tanpa --wms-secret-backup: wms-secret tidak diubah)"
  fi
  # Ganti host /wms/ di dua VirtualService (host utama dan host API) ke wms-encore.
  local vs
  for vs in smile-health-vs smile-health-api-vs; do
    if [[ -n "$VS_FILE" ]]; then
      run "$KUBECTL" -n "$NS" apply -f "$VS_FILE"
      break
    fi
    printf '+ %s -n %s get virtualservice %s -o json | <ganti host smile-health-wms -> smile-health-wms-encore pada route prefix /wms/> | %s apply -f -\n' "$KUBECTL" "$NS" "$vs" "$KUBECTL"
    if [[ $APPLY -eq 1 ]]; then
      "$KUBECTL" -n "$NS" get virtualservice "$vs" -o json \
        | jq '(.spec.http[] | select(any(.match[]?; .uri.prefix=="/wms/")) | .route[].destination.host) = "smile-health-wms-encore"
              | del(.metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp, .metadata.generation, .metadata.managedFields)' \
        | "$KUBECTL" apply -f -
    fi
  done
  echo "Catatan: deployment smile-health-wms (MySQL) tidak dihapus; scale ke 0 manual bila perlu:"
  echo "  $KUBECTL -n $NS scale deployment/smile-health-wms --replicas=0"
}

level_olap() {
  echo "== olap: hapus ns $OLAP_NS (PV dipertahankan, Retain)"
  run "$KUBECTL" delete namespace "$OLAP_NS" --wait=true
  cat <<MSG
PV smile-health-clickhouse-pv tetap ada (status Released) beserta data di /mnt/smile-health-clickhouse (kube5).
Pakai ulang: $KUBECTL patch pv smile-health-clickhouse-pv --type=json -p='[{"op":"remove","path":"/spec/claimRef/uid"}]'
Bersih total (MANUAL, hanya bila yakin): $KUBECTL delete pv smile-health-clickhouse-pv, lalu admin node kube5 menghapus /mnt/smile-health-clickhouse.
MSG
}

level_storage() {
  echo "== storage: hapus ns $STORAGE_NS (PV dipertahankan, Retain)"
  echo "PERINGATAN: bucket smile-health-wms dan smile-health-backup ada di storage ini. Pastikan WMS dan backup ClickHouse sudah dialihkan."
  run "$KUBECTL" delete namespace "$STORAGE_NS" --wait=true
  cat <<MSG
PV smile-health-rustfs-pv tetap ada (status Released) beserta data di /mnt/smile-health-rustfs (kube4).
Pakai ulang: $KUBECTL patch pv smile-health-rustfs-pv --type=json -p='[{"op":"remove","path":"/spec/claimRef/uid"}]'
Bersih total (MANUAL, hanya bila yakin): $KUBECTL delete pv smile-health-rustfs-pv, lalu admin node kube4 menghapus /mnt/smile-health-rustfs.
MSG
}

case "$LEVEL" in
  pipeline) level_pipeline ;;
  secrets)  level_secrets ;;
  wms)      level_wms ;;
  olap)     level_olap ;;
  storage)  level_storage ;;
  all)      level_pipeline; level_secrets; level_wms; level_olap; level_storage ;;
esac
echo "selesai (level: $LEVEL, apply=$APPLY)"
