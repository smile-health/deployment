# ops/: skrip operasional SMILE Health OLAP

Semua skrip bash `set -euo pipefail`, tanpa secret di dalamnya. Kredensial dibaca dari environment
atau dari file yang ditunjuk argumen.

| Skrip | Fungsi | Menulis ke cluster/DB? |
|-------|--------|------------------------|
| `probe-smile-health.sh` | login API lalu GET daftar endpoint tetap, hasil JSON lines | Tidak (hanya GET + login) |
| `probe-diff.sh` | bandingkan dua hasil probe (before/after) | Tidak |
| `reconcile-olap.sh` | bandingkan jumlah baris dan SUM qty MySQL vs ClickHouse `raw_*` | Tidak (SELECT saja) |
| `rollback-smile-health-olap.sh` | rollback bertahap; default dry run | Hanya dengan `--apply` |

## probe-smile-health.sh

```bash
BASE=https://smile-health.badr.co.id PROBE_USER=... PROBE_PASS=... ops/probe-smile-health.sh before.jsonl
# atau: PROBE_CRED_FILE=/path/creds (baris 1 user, baris 2 password)
```

Login: `POST $BASE/auth/login` (form-urlencoded, header `Device-Type: web`), token dari `authDetails.access_token`.
Output satu baris per endpoint: `{name, method, path, status, ms, rows, sha}`. `rows` = panjang `data` (atau
`data.dataset`), `sha` = hash isi respons (tanpa `last_updated`/`updated_at`/`timestamp`).
Parameter dapat diubah lewat `PROGRAM_ID`, `PROBE_FROM`, `PROBE_TO`, `PROBE_PAGE_SIZE`, `PROBE_TIMEOUT`.
Pakai host `smile-health.badr.co.id` (punya semua prefix). Host `smile-health-api.badr.co.id` tidak punya
route `/warehouse-report/`, jadi endpoint warehouse akan salah rute di sana.

Daftar endpoint: `/core/account/profile`; `/warehouse-report/` monitoring/transaction (chart, big-number, province,
regency, entity, material, reason), consumption-supply, order-response, stock-discard, stock-opname,
reconciliation, abnormal-stock, stock-availability, asset-inventory, cce, asset-monitoring-device;
`/main/orders`, `/main/orders/counts`, `/main/transactions`; `/wms/waste-classification`, `/wms/waste-hierarchy`,
`/wms/entities/all`, `/wms/dashboard/waste-hierarchy-summary`.

Alur before/after perubahan: jalankan probe sebelum, ubah, jalankan lagi, lalu
`ops/probe-diff.sh before.jsonl after.jsonl` (flag STATUS, ROWS, SLOW, BODY, NEW, GONE).

## reconcile-olap.sh

```bash
MYSQL_USER=... MYSQL_PASS=... CH_USER=app_ro CH_PASS=... ops/reconcile-olap.sh
```

Membuka `kubectl port-forward` ke `svc/mysql` (ns smile-health) dan `svc/clickhouse` (ns smile-health-olap),
menjalankan klien mysql lewat Docker dan ClickHouse lewat curl. Membandingkan `ws_transactions` (change_qty),
`ws_stocks` (qty), `ws_orders`, `ws_stock_opnames` (actual_qty), `entities` terhadap `raw_<tabel>` (`FINAL`),
dibatasi `updated_at <= CUTOFF` (default: `max(updated_at)` ClickHouse per tabel). Exit 1 bila ada FAIL.
Nama tabel `raw_*` dan kolom `updated_at` diasumsikan dari konvensi pipeline; ubah `RAW_PREFIX` bila beda.

## rollback-smile-health-olap.sh

```bash
ops/rollback-smile-health-olap.sh <secrets|wms|pipeline|olap|storage|all> [--apply] \
  [--secrets-backup backup-secrets.yaml] [--wms-secret-backup wms-secret.yaml] [--vs-file vs.yml]
```

Tanpa `--apply` hanya mencetak perintah (dry run). Ambil backup secret SEBELUM mengubah:
`kubectl -n smile-health get secret common-secret warehouse-secret wms-secret -o yaml > backup-secrets.yaml`
(file berisi secret, simpan di luar repo). Nilai secret tidak pernah dicetak. Level `olap` dan `storage`
menghapus namespace saja; PV `Retain` tetap, dan skrip mencetak langkah pembersihan manual.
