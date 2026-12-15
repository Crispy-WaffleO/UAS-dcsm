#!/bin/bash
# backup-local.sh — Backup e-commerce (4 DB + bucket gambar) ke LOKAL VM ini.
# Target: VM tempat skrip dijalankan (localhost), BUKAN remote megan.
# Digunakan untuk pengujian backup/restore secara mandiri:
#   backup lokal -> (simulasi perubahan tidak sah) -> restore lokal.
#
# Layout tujuan: $HOME/backup-local/
#   dumps/        -> pg_dump gzip per database
#   images/<ts>/  -> objek gambar diunduh dari SeaweedFS S3 (:8333)
#   manifests/    -> file SHA-256 + metadata setiap backup
#   logs/         -> log eksekusi
set -euo pipefail

BASE_DIR="$HOME/backup-local"
DUMP_DIR="$BASE_DIR/dumps"
IMG_DIR="$BASE_DIR/images"
MANIFEST_DIR="$BASE_DIR/manifests"
LOGDIR="$BASE_DIR/logs"
TS=$(date -u +%Y%m%dT%H%M%SZ)

mkdir -p "$DUMP_DIR" "$IMG_DIR/$TS" "$MANIFEST_DIR" "$LOGDIR"
LOG="$LOGDIR/backup-local.log"
exec >>"$LOG" 2>&1

echo "=== backup-local start $TS (target: VM ini / localhost) ==="

# --- Konfigurasi S3 (SeaweedFS S3 gateway di dalam cluster, reachable via kube-proxy) ---
# Semua 5 objek gambar produk berada di sini (bukan MicroCeph :8080 yang hanya punya 2).
# Bisa di-override via env variabel sebelum menjalankan skrip.
S3_ENDPOINT="${S3_ENDPOINT:-http://10.43.139.187:8333}"
S3_BUCKET="${S3_BUCKET:-product-images}"
S3_ACCESS_KEY_ID="${S3_ACCESS_KEY_ID:-ecomm-access-key-001}"
S3_SECRET_ACCESS_KEY="${S3_SECRET_ACCESS_KEY:-ecomm-secret-key-001}"
export S3_ENDPOINT S3_BUCKET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY

KUBECTL="sudo -n kubectl"
NS="ecomm"

# ---------- 1. Dump 4 database ----------
declare -A DBS=( [user-db-0]=user_db [product-db-0]=product_db [cart-db-0]=cart_db [order-db-0]=order_db )
for pod in "${!DBS[@]}"; do
  db="${DBS[$pod]}"
  echo "dumping $db (pod $pod) ..."
  $KUBECTL exec -n "$NS" "$pod" -- pg_dump -U postgres -d "$db" | gzip -c > "$DUMP_DIR/$db-$TS.sql.gz"
  echo "  -> $DUMP_DIR/$db-$TS.sql.gz ($(stat -c %s "$DUMP_DIR/$db-$TS.sql.gz") bytes)"
done

# ---------- 2. Unduh seluruh objek gambar dari S3 lokal ----------
echo "unduh gambar dari $S3_ENDPOINT/$S3_BUCKET -> $IMG_DIR/$TS ..."
python3 - "$IMG_DIR/$TS" "$S3_ENDPOINT" "$S3_BUCKET" "$S3_ACCESS_KEY_ID" "$S3_SECRET_ACCESS_KEY" <<'PYEOF'
import boto3, os, sys
from botocore.client import Config
dest, endpoint, bucket, ak, sk = sys.argv[1:6]
s3 = boto3.client('s3', endpoint_url=endpoint,
    aws_access_key_id=ak, aws_secret_access_key=sk,
    region_name='default', config=Config(s3={'addressing_style': 'path'}))
os.makedirs(dest, exist_ok=True)
n = 0
paginator = s3.get_paginator('list_objects_v2')
for page in paginator.paginate(Bucket=bucket):
    for o in page.get('Contents', []):
        key = o['Key']
        if key.endswith('/'):
            continue
        local = os.path.join(dest, key)
        os.makedirs(os.path.dirname(local), exist_ok=True)
        s3.download_file(bucket, key, local)
        n += 1
        print(f'  unduh {key} ({o["Size"]} bytes)')
print(f'total {n} objek diunduh')
PYEOF

# ---------- 3. Buat manifest SHA-256 ----------
MANIFEST="$MANIFEST_DIR/manifest-$TS.txt"
echo "buat manifest SHA-256 -> $MANIFEST"
(
  echo "backup-local manifest"
  echo "timestamp=$TS"
  echo "target=localhost (VM ini)"
  echo "s3_endpoint=$S3_ENDPOINT"
  echo "s3_bucket=$S3_BUCKET"
  echo "---"
  cd "$BASE_DIR"
  find dumps images/$TS -type f 2>/dev/null | sort | while read -r f; do
    h=$(sha256sum "$f" | awk '{print $1}')
    echo "$h  $f"
  done
) > "$MANIFEST"
cat "$MANIFEST"

# Salinan bernama latest untuk kemudahan restore (tanpa argumen)
cp "$MANIFEST" "$MANIFEST_DIR/manifest-latest.txt"
# Tandai backup terakhir yang sukses
echo "$TS" > "$BASE_DIR/.backup-local.last-ok"

echo "=== backup-local OK $TS ==="
echo "Hasil snapshot: $BASE_DIR/snap-$TS (logis: dumps + images/$TS)"
echo "Manifest: $MANIFEST (disalin juga ke manifest-latest.txt)"
