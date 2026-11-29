# ClickHouse untuk SMILE Health (namespace `smile-health-olap`)

ClickHouse single-node (embedded Keeper, 1 shard x 1 replica) untuk demo SMILE Health di cluster
RKE2 Badr. Dipakai oleh pipeline (data-pipeline-batch / Dagster) untuk menulis dan oleh service
`main` + `warehouse-service` untuk membaca. Arsitektur lengkap: `docs/smile-health-olap.md`.

| Item | Nilai |
|------|-------|
| Image | `clickhouse/clickhouse-server:25.8.33.6` (LTS 25.8), `altinity/clickhouse-backup:2.8.3` |
| Node | kube5 (label `badr.co.id/dedicated=smile-health`, taint `dedicated=smile-health:NoSchedule`) |
| Resource | request 400m / 2Gi, limit 2 CPU / 3Gi |
| Port | 8123 http, 9000 native, 9181 keeper (internal), 9009 interserver |
| Storage | PV `smile-health-clickhouse-pv` 8Gi, hostPath `/mnt/smile-health-clickhouse` (DirectoryOrCreate) di kube5, Retain |
| Akses | Service ClusterIP `clickhouse` saja. Tanpa Ingress/VirtualService |
| Database | `olap_smile_health` (pipeline), `olap_smile_health_slave` (tabel list milik main) |

## Isi folder

```
kustomization.yaml          namespace, pv, service, networkpolicy, statefulset, job-init, cronjob-backup + 3 ConfigMap
config/config.d/*.xml       server, keeper + zookeeper + distributed_ddl, remote_servers + macros
config/users.d/10-users.xml user, profile, grants (password sha256 dari env)
init/*.sql                  CREATE DATABASE + tabel slave (dijalankan Job clickhouse-init)
secret.example.yaml         contoh Secret (kosong, TIDAK ikut kustomization)
```

## Pendekatan user dan password

User dan grants didefinisikan di XML `users.d` (bukan SQL). Password berupa
`password_sha256_hex from_env="..."`, nilainya datang dari Secret `clickhouse-credentials` lewat
`envFrom`. Keuntungannya state user selalu sama dengan Git, tidak hilang walau PVC di-reset.
Konsekuensinya user XML bersifat read-only (tidak bisa diubah via `ALTER USER`); ubah di file lalu restart pod.

| User | Hak |
|------|-----|
| `default` | hanya `::1` / `127.0.0.1` (dalam pod) |
| `pipeline_rw` | `ALL` pada `olap_smile_health.*` (termasuk DDL), `CLUSTER` (untuk `ON CLUSTER`), baca beberapa tabel `system.*` metadata |
| `app_ro` | `SELECT` pada `olap_smile_health.*` dan `olap_smile_health_slave.*`, `INSERT` pada `olap_smile_health_slave.ws_transaction_lists` dan `ws_order_lists` |
| `backup` | `SELECT, INSERT, ALTER, CREATE, DROP, SHOW, TRUNCATE` + `SYSTEM SYNC/RESTORE REPLICA` pada `*.*` (untuk clickhouse-backup) |
| `ch_admin` | `ALL` pada `*.*`; hanya untuk Job init dan breakglass |

Catatan: skrip `apps/main/src/scripts/clickhouse/sync-order-list.ts` memakai `ALTER TABLE ... UPDATE`.
`app_ro` sengaja tidak punya hak `ALTER`; skrip itu perlu dijalankan sebagai `ch_admin` bila dipakai.

## Urutan apply

Semua langkah di bawah menulis ke cluster. Jalankan manual oleh operator, bukan dari CI.

1. Pastikan RustFS sudah jalan (`k8s/smile-health-storage`) dan Secret `clickhouse-backup-s3` berisi key `chbackup`.
2. Buat namespace dan Secret (isi dari `secret.example.yaml`, jangan commit):
   ```bash
   kubectl apply -f namespace.yaml
   # edit salinan secret.example.yaml di luar repo, lalu:
   kubectl apply -f /path/aman/clickhouse-secrets.yaml
   ```
   Hash: `echo -n 'PASSWORD' | sha256sum | cut -d' ' -f1`.
3. Apply semuanya:
   ```bash
   kubectl apply -k k8s/smile-health-olap
   kubectl -n smile-health-olap rollout status sts/clickhouse
   kubectl -n smile-health-olap wait --for=condition=complete job/clickhouse-init --timeout=300s
   ```
4. Verifikasi (bagian "Verifikasi").

Preview tanpa menulis: `kubectl kustomize k8s/smile-health-olap` atau
`kubectl apply --dry-run=client -k k8s/smile-health-olap`.

ConfigMap dibuat tanpa suffix hash. Kalau mengubah file di `config/`, setelah apply jalankan
`kubectl -n smile-health-olap rollout restart sts/clickhouse`. Kalau mengubah `init/*.sql`,
hapus Job lama dulu: `kubectl -n smile-health-olap delete job clickhouse-init` lalu apply lagi.

## Direktori data di kube5

PV memakai `hostPath` dengan `type: DirectoryOrCreate`, jadi `/mnt/smile-health-clickhouse` dibuat
otomatis di kube5 dan tidak ada langkah manual. initContainer `fix-perms` (busybox, root, hanya
`chown -R 101:101` + `chmod 750`) mengatur kepemilikan; container ClickHouse tetap non-root (UID 101).

## Verifikasi

```bash
CH="kubectl -n smile-health-olap exec clickhouse-0 -- clickhouse-client --user ch_admin --password $CH_ADMIN_PASSWORD -q"

$CH "SELECT * FROM system.clusters WHERE cluster='smile_health' FORMAT Vertical"   # 1 baris, is_local=1
$CH "SELECT name FROM system.zookeeper WHERE path='/'"                              # keeper, clickhouse
$CH "SELECT getMacro('replica'), getMacro('shard'), getMacro('cluster')"            # clickhouse-0, 01, smile_health
$CH "SHOW TABLES FROM olap_smile_health_slave"                                      # ws_order_lists, ws_transaction_lists

# Uji DDL ON CLUSTER dengan ReplicatedReplacingMergeTree di database scratch
$CH "CREATE DATABASE scratch ON CLUSTER smile_health"
$CH "CREATE TABLE scratch.t ON CLUSTER smile_health (id UInt64, v DateTime) ENGINE=ReplicatedReplacingMergeTree('/clickhouse/tables/{shard}/scratch/t','{replica}',v) ORDER BY id"
$CH "INSERT INTO scratch.t VALUES (1, now()), (1, now())"
$CH "SELECT count() FROM scratch.t FINAL"                                           # 1
$CH "DROP DATABASE scratch ON CLUSTER smile_health SYNC"

# Akses dari namespace lain (harus berhasil dari smile-health, gagal dari namespace lain)
kubectl -n smile-health run chk --rm -it --image=curlimages/curl:8.11.1 --restart=Never \
  --overrides='{"spec":{"tolerations":[{"key":"dedicated","operator":"Equal","value":"smile-health","effect":"NoSchedule"}]}}' \
  -- curl -s http://clickhouse.smile-health-olap.svc.cluster.local:8123/ping                # Ok.
```

Backup manual (di luar jadwal):
```bash
kubectl -n smile-health-olap create job --from=cronjob/clickhouse-backup backup-manual-$(date +%s)
kubectl -n smile-health-olap logs -f job/<nama-job>
```

Restore (kalau perlu): jalankan pod dengan image `altinity/clickhouse-backup` yang memasang PVC yang sama
dan env yang sama dengan CronJob, lalu `clickhouse-backup restore_remote <nama>`. Latih dulu di
database scratch sebelum dibutuhkan.

## Backup

CronJob `clickhouse-backup`, 19:30 UTC = 02:30 WIB, memanggil `clickhouse-backup create_remote`
ke bucket RustFS `smile-health-backup` (prefix `clickhouse/smile-health-olap`, endpoint
`http://rustfs.smile-health-storage.svc.cluster.local:9000`, path-style, key user `chbackup`), menyimpan 7 backup remote
(`BACKUPS_TO_KEEP_REMOTE=7`) dan 1 backup lokal. Pod CronJob memasang PVC `data-clickhouse-0`
(RWO; aman karena berjalan di node yang sama, kube5) agar bisa membaca hasil `FREEZE`.
Kredensial dari Secret `clickhouse-backup-s3`.

## Rollback

Dari yang paling ringan:

1. Matikan pemakai: skala pipeline ke 0 dan balikkan secret aplikasi (lihat `ops/rollback-smile-health-olap.sh`).
2. Hentikan ClickHouse tanpa menghapus data: `kubectl -n smile-health-olap scale sts/clickhouse --replicas=0`.
3. Hapus workload: `kubectl delete -k k8s/smile-health-olap`. PV memakai `Retain`, jadi data tetap
   di `/mnt/smile-health-clickhouse` dan PV masuk status `Released`.
4. Hapus bersih (hanya kalau benar-benar tidak dibutuhkan): `kubectl delete pv smile-health-clickhouse-pv`,
   lalu hapus `/mnt/smile-health-clickhouse` di kube5 (admin node).
5. Untuk memakai ulang PV yang `Released`: `kubectl patch pv smile-health-clickhouse-pv --type=json -p='[{"op":"remove","path":"/spec/claimRef/uid"}]'`
   (claimRef bernama sudah ada di manifest, jadi PVC `data-clickhouse-0` akan mengikat lagi).
