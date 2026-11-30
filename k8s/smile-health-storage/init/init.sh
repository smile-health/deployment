set -eu
export HOME=/tmp
rc="/usr/bin/rc --no-progress"
EP="${RUSTFS_ENDPOINT}"
i=0
until $rc alias set root "$EP" "$RUSTFS_ROOT_USER" "$RUSTFS_ROOT_PASSWORD" >/dev/null 2>&1 && $rc bucket list root >/dev/null 2>&1; do
  i=$((i+1)); [ "$i" -gt 60 ] && { echo "rustfs tidak siap"; exit 1; }
  echo "menunggu rustfs..."; sleep 3
done

mkpolicy() { # nama "bucket1 bucket2 ..." file
  b="" o=""
  for x in $2; do
    b="$b${b:+,}\"arn:aws:s3:::$x\""
    o="$o${o:+,}\"arn:aws:s3:::$x/*\""
  done
  cat > "$3" <<POL
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["s3:ListBucket","s3:GetBucketLocation","s3:ListBucketMultipartUploads"],"Resource":[$b]},
 {"Effect":"Allow","Action":["s3:GetObject","s3:PutObject","s3:DeleteObject","s3:AbortMultipartUpload","s3:ListMultipartUploadParts"],"Resource":[$o]}
]}
POL
}

ensure_user() { # user secret policy bucket
  mkpolicy "$3" "$4" "/tmp/$3.json"
  for x in $4; do $rc bucket create -p "root/$x"; done
  if $rc admin policy info root "$3" >/dev/null 2>&1; then
    $rc admin policy remove root "$3" >/dev/null 2>&1 || true
  fi
  $rc admin policy create root "$3" "/tmp/$3.json"
  if $rc admin user info root "$1" >/dev/null 2>&1; then
    $rc admin user remove root "$1"
  fi
  $rc admin user add root "$1" "$2"
  $rc admin policy attach root "$3" --user "$1"
}

ensure_user "$WMS_ACCESS_KEY" "$WMS_SECRET_KEY" wms-rw smile-health-wms
ensure_user "$CHBACKUP_ACCESS_KEY" "$CHBACKUP_SECRET_KEY" chbackup-rw smile-health-backup
# Export Excel core/main/warehouse. smile-health-export = export baru; smile-platform = salinan
# export lama SMILE Health dari MinIO bersama (download_url di export_histories menyimpan nama bucket).
ensure_user "$EXPORT_ACCESS_KEY" "$EXPORT_SECRET_KEY" export-rw "smile-health-export smile-platform"
echo "init selesai"
$rc bucket list root
