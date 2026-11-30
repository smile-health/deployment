# Object storage SMILE Health (RustFS, namespace `smile-health-storage`)

S3-compatible storage milik SMILE Health di dalam cluster, menggantikan MinIO 10.10.0.6 untuk
bucket WMS dan backup ClickHouse. Single node, single drive (tanpa redundansi: data di satu
disk kube4, jadi backup berkala ke luar cluster tetap perlu untuk data penting).

| Item | Nilai |
|------|-------|
| Image | `rustfs/rustfs:1.0.7` (Apache-2.0; rilis terbaru saat ini, semua GHSA yang terbit sudah ter-patch di <=1.0.2) |
| Node | kube4 (label `badr.co.id/dedicated=smile-health`, taint `dedicated=smile-health:NoSchedule`) |
| Resource | request 100m / 256Mi, limit 1 CPU / 1Gi |
| Port | 9000 S3, 9001 console (keduanya ClusterIP) |
| Storage | PV `smile-health-rustfs-pv` 20Gi, hostPath `/mnt/smile-health-rustfs` (DirectoryOrCreate) di kube4, Retain |
| Health | `GET /health` (9000), console `GET /rustfs/console/health` (9001) |
| Bucket | `smile-health-wms`, `smile-health-backup` (privat) |
| User | `wms` -> rw `smile-health-wms` saja; `chbackup` -> rw `smile-health-backup` saja |

Protokol alternatif FTP, FTPS, WebDAV, SFTP dimatikan eksplisit lewat env
(`RUSTFS_FTP_ENABLE`, `RUSTFS_FTPS_ENABLE`, `RUSTFS_WEBDAV_ENABLE`, `RUSTFS_SFTP_ENABLE` = `false`)
karena ada advisory bypass bucket policy lewat protokol itu. Hanya port 9000 dan 9001 yang listen.

## Init: kenapa `rc`, bukan `mc`

Image `minio/mc` tidak bisa lagi di-pull dan Chainguard `minio-client` tanpa shell. Image RustFS
sudah membawa CLI-nya sendiri, `/usr/bin/rc` (kompatibel gaya mc: `alias`, `bucket create`,
`admin user add`, `admin policy create/attach`). Job `rustfs-init` memakai image yang sama dan
memanggil `rc` dalam satu container shell, jadi tidak perlu image klien ketiga. Alur dan
uji akses per key sudah dicoba pada container RustFS 1.0.7 lokal.

## Isi folder

```
kustomization.yaml   namespace, pv, service, networkpolicy, statefulset, job-init + ConfigMap init.sh
init/init.sh         skrip bucket + user + policy (dipakai Job rustfs-init)
secret.example.yaml  contoh Secret (kosong, TIDAK ikut kustomization)
```

## Urutan apply

Semua langkah menulis ke cluster; jalankan manual oleh operator.

1. Siapkan Secret `rustfs-credentials` dari `secret.example.yaml` (isi di luar repo; nilai acak kuat).
   ```bash
   kubectl apply -f namespace.yaml
   kubectl apply -f /path/aman/rustfs-secrets.yaml
   ```
2. Apply semuanya (direktori `/mnt/smile-health-rustfs` di kube4 dibuat otomatis oleh hostPath
   `DirectoryOrCreate`; kepemilikan diatur initContainer `fix-perms` ke UID/GID 10001):
   ```bash
   kubectl apply -k k8s/smile-health-storage
   kubectl -n smile-health-storage rollout status sts/rustfs
   kubectl -n smile-health-storage wait --for=condition=complete job/rustfs-init --timeout=300s
   ```
3. Pasang key ke pemakai: `wms-secret` (WMS) dan Secret `clickhouse-backup-s3` (backup ClickHouse).

Preview tanpa menulis: `kubectl apply --dry-run=client -k k8s/smile-health-storage`.
Kalau `init/init.sh` berubah: apply, hapus Job lama (`kubectl -n smile-health-storage delete job rustfs-init`), apply lagi.

## Verifikasi

Pakai `rc` dari dalam pod rustfs (port-forward juga bisa: `kubectl -n smile-health-storage port-forward svc/rustfs 9000:9000`).
Isi key lewat variabel shell, jangan ditulis ke file atau riwayat bersama.

```bash
EXEC="kubectl -n smile-health-storage exec -i rustfs-0 -c rustfs --"

# health
$EXEC curl -fsS http://127.0.0.1:9000/health
$EXEC curl -fsS http://127.0.0.1:9001/rustfs/console/health

# root: daftar bucket
$EXEC sh -c 'export HOME=/tmp; rc alias set r http://127.0.0.1:9000 "$RUSTFS_ACCESS_KEY" "$RUSTFS_SECRET_KEY" >/dev/null && rc bucket list r'

# key wms: put/get di smile-health-wms (harus berhasil)
$EXEC sh -c "export HOME=/tmp; rc alias set w http://127.0.0.1:9000 '$WMS_ACCESS_KEY' '$WMS_SECRET_KEY' >/dev/null && echo hello > /tmp/t && rc put /tmp/t w/smile-health-wms/t.txt && rc object show w/smile-health-wms/t.txt"

# NEGATIF: key wms tidak boleh baca/tulis smile-health-backup (harus AccessDenied 403)
$EXEC sh -c "export HOME=/tmp; rc alias set w http://127.0.0.1:9000 '$WMS_ACCESS_KEY' '$WMS_SECRET_KEY' >/dev/null; rc object list w/smile-health-backup/; rc put /tmp/t w/smile-health-backup/x.txt"

# key chbackup: put/get di smile-health-backup (berhasil), NEGATIF baca smile-health-wms (AccessDenied)
$EXEC sh -c "export HOME=/tmp; rc alias set c http://127.0.0.1:9000 '$CHBACKUP_ACCESS_KEY' '$CHBACKUP_SECRET_KEY' >/dev/null && rc put /tmp/t c/smile-health-backup/t.txt && rc object list c/smile-health-backup/; rc object show c/smile-health-wms/t.txt"

# bersihkan objek uji
$EXEC sh -c 'export HOME=/tmp; rc alias set r http://127.0.0.1:9000 "$RUSTFS_ACCESS_KEY" "$RUSTFS_SECRET_KEY" >/dev/null; rc rm r/smile-health-wms/t.txt; rc rm r/smile-health-backup/t.txt'
```

Console: `kubectl -n smile-health-storage port-forward svc/rustfs 9001:9001`, buka `http://localhost:9001`.
Console hanya untuk admin (root key); jangan diekspos lewat Ingress/VirtualService.

Akses S3 dari namespace lain: endpoint `http://rustfs.smile-health-storage.svc.cluster.local:9000`,
path-style (`forcePathStyle` / `S3_FORCE_PATH_STYLE=true`), region bebas (mis. `us-east-1`).

## Rotasi key

Ubah nilai di Secret `rustfs-credentials`, hapus Job lama, apply Job lagi (user dibuat ulang dengan
secret baru), lalu perbarui `wms-secret` dan `clickhouse-backup-s3`. Ganti root key: ubah Secret lalu
`kubectl -n smile-health-storage rollout restart sts/rustfs`.

## Rollback

1. Kembalikan pemakai ke MinIO lama (WMS: `ops/rollback-smile-health-olap.sh wms`; backup ClickHouse: ubah `clickhouse-backup-s3`).
2. Hentikan RustFS tanpa kehilangan data: `kubectl -n smile-health-storage scale sts/rustfs --replicas=0`.
3. Hapus workload: `ops/rollback-smile-health-olap.sh storage --apply` (atau `kubectl delete ns smile-health-storage`).
   PV memakai `Retain`, jadi data tetap di `/mnt/smile-health-rustfs` pada kube4.
4. Bersih total (hanya bila benar-benar tidak dibutuhkan): `kubectl delete pv smile-health-rustfs-pv`,
   lalu hapus `/mnt/smile-health-rustfs` di kube4 oleh admin node.
5. Pakai ulang PV `Released`: `kubectl patch pv smile-health-rustfs-pv --type=json -p='[{"op":"remove","path":"/spec/claimRef/uid"}]'`.
