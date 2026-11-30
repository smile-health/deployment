# SMILE Health OLAP: ClickHouse, pipeline, dan object storage

Dokumen ini menjelaskan komponen analitik dan penyimpanan tambahan untuk demo SMILE Health di
cluster RKE2 Badr. Manifest ada di `k8s/`, values Helm di `helm/`, skrip operasional di `ops/`.

## Arsitektur

```
MySQL (ns smile-health, dev_smile_health)
   |  data-pipeline-batch (Dagster, ns smile-health-pipeline), batch terjadwal
   v
ClickHouse (ns smile-health-olap, olap_smile_health: raw_* dan datamart)
   ^                     ^
   | baca (DATAMART_..., | baca/tulis list (CLICKHOUSE_DATABASE_URL -> olap_smile_health_slave)
   |  warehouse-service)  |  main
   +---------- service smile-health (warehouse, main) ----------+

WMS (smile-health-wms, MySQL dev_smile_health_wms) --S3--> RustFS (ns smile-health-storage, bucket smile-health-wms)
ClickHouse backup (CronJob 02:30 WIB) ------------S3-----> RustFS (bucket smile-health-backup)
```

Aliran data: pipeline membaca MySQL, menulis ke `olap_smile_health` dengan user `pipeline_rw`
(DDL `ON CLUSTER smile_health` dengan `ReplicatedReplacingMergeTree`). `warehouse-service` membaca
`olap_smile_health` lewat `warehouse-secret.CLICKHOUSE_DATABASE_URL`. `main` memakai
`common-secret.CLICKHOUSE_DATABASE_URL` (database `olap_smile_health_slave`, tabel
`ws_transaction_lists` dan `ws_order_lists` yang juga ditulis aplikasi) dan
`common-secret.DATAMART_DATABASE_URL` (`olap_smile_health`). Keduanya memakai user `app_ro`.

## Namespace dan penjadwalan

| Namespace | Isi | Node |
|-----------|-----|------|
| `smile-health` | service aplikasi (core, auth, main, warehouse, wms, frontend, ...), MySQL, Redis, RabbitMQ | kube4/kube5 |
| `smile-health-olap` | StatefulSet ClickHouse 25.8 (+ Keeper embedded), Job init, CronJob backup | kube5 |
| `smile-health-storage` | StatefulSet RustFS 1.0.7, Job init | kube4 |
| `smile-health-pipeline` | Dagster / data-pipeline-batch (manifest di repo terpisah) | kube4/kube5 |

kube4 dan kube5 berlabel `badr.co.id/dedicated=smile-health` dan ber-taint
`dedicated=smile-health:NoSchedule`. Setiap workload baru wajib punya toleration
`{key: dedicated, operator: Equal, value: smile-health, effect: NoSchedule}` dan required nodeAffinity ke label itu.
Chart `smile-app-0.1.0-patched` mendukung `tolerations` dan `affinity`, jadi nilai itu sekarang ada di semua file
`helm/**/*-dev-onprem.yaml` dan `helm/frontend/*` (sebelumnya hanya patch BA-990 yang hilang tiap `helm upgrade`).
Penyimpanan: hanya StorageClass `local-storage` (tanpa provisioner). PV baru memakai `hostPath` +
`DirectoryOrCreate` dengan nodeAffinity ke satu node, `Retain`; initContainer `fix-perms` mengatur owner.

## Database dan user ClickHouse

| Database | Isi |
|----------|-----|
| `olap_smile_health` | tabel raw_* dan datamart, ditulis pipeline, dibaca aplikasi |
| `olap_smile_health_slave` | `ws_transaction_lists`, `ws_order_lists` (ReplicatedReplacingMergeTree, diisi aplikasi) |

| User | Hak |
|------|-----|
| `pipeline_rw` | ALL di `olap_smile_health.*`, CLUSTER, baca metadata system |
| `app_ro` | SELECT di dua database, INSERT di dua tabel list slave |
| `backup` | hak untuk clickhouse-backup (FREEZE, SELECT, DDL) |
| `ch_admin` | breakglass dan Job init |
| `default` | hanya localhost dalam pod |

User didefinisikan di XML `users.d` dengan password SHA256 dari Secret (lihat `k8s/smile-health-olap/README.md`).

## Object storage (RustFS)

`k8s/smile-health-storage`: RustFS single node/single drive di kube4, bucket privat `smile-health-wms` dan
`smile-health-backup`. Dua user terpisah: `wms` (rw hanya `smile-health-wms`) dan `chbackup` (rw hanya
`smile-health-backup`). Endpoint internal `http://rustfs.smile-health-storage.svc.cluster.local:9000`,
path-style. FTP/FTPS/WebDAV/SFTP dimatikan. Console 9001 hanya via port-forward. Tidak ada redundansi disk;
backup penting perlu salinan di luar kube4. Menggantikan MinIO 10.10.0.6 untuk dua bucket ini.

## Eksposur

Satu-satunya yang terbuka ke luar adalah `dagster-smile-health.badr.co.id`, di belakang oauth2-proxy.
ClickHouse dan RustFS hanya ClusterIP, tanpa Ingress/VirtualService. NetworkPolicy default-deny pada
`smile-health-olap` (izin dari `smile-health`, `smile-health-pipeline`, dan ns sendiri) dan
`smile-health-storage` (S3 dari `smile-health`, `smile-health-olap`, `smile-health-pipeline`, dan ns sendiri).
Route `/wms/` di VirtualService (`helm/backend/virtualservice/`) menuju `smile-health-wms` (MySQL); rollback ke
`smile-health-wms-encore` ada di komentar file dan di `ops/rollback-smile-health-olap.sh wms`.

## Urutan penerapan

1. `k8s/smile-health-storage` (Secret, apply, tunggu Job init, verifikasi key per bucket).
2. `k8s/smile-health-olap` (Secret, apply, tunggu Job init, verifikasi cluster/Keeper).
3. Secret aplikasi: `wms-secret`, dan key ClickHouse di `common-secret`/`warehouse-secret` (`helm/secrets.example.sh`, `docs/02-secrets-reference.md`).
4. `helm/smile-health-deploy.sh wms` lalu `vs` (probe kesehatan WMS dipasang lewat `kubectl patch`, karena chart tidak merender probe).
5. Pipeline Dagster mengisi `olap_smile_health`; cek dengan `ops/reconcile-olap.sh`.
6. Bandingkan perilaku API sebelum/sesudah: `ops/probe-smile-health.sh` + `ops/probe-diff.sh`.

## Runbook

| Gejala | Cek | Tindakan |
|--------|-----|----------|
| Pod ClickHouse/RustFS Pending | `kubectl describe pod`; node kube5/kube4 Ready, taint/label, PV Bound | PV `Released` setelah hapus ns: hapus `claimRef.uid` (lihat README tiap folder) |
| ClickHouse CrashLoop | `kubectl logs`; Secret `clickhouse-credentials` lengkap (6 key), hash SHA256 benar | perbaiki Secret, `rollout restart sts/clickhouse` |
| `ON CLUSTER` timeout | `system.zookeeper` path `/`, `system.clusters` | pastikan Keeper (9181) hidup; restart pod |
| Aplikasi tak bisa konek ClickHouse | NetworkPolicy, URL (password URL-encoded), user `app_ro` | cek dari pod `smile-health`: `curl .../ping` |
| Backup gagal | `kubectl -n smile-health-olap logs job/<job>`; key `chbackup` valid, bucket ada | jalankan ulang Job init RustFS, job manual dari CronJob |
| WMS error upload | `AWS_ENDPOINT`/`S3_BUCKET`/key di `wms-secret`; key `wms` | tes put/get dengan key itu (README storage) |
| Perlu mundur | `ops/rollback-smile-health-olap.sh <level>` (dry run dulu) | lalu `--apply` |
