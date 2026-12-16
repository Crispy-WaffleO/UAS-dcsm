#!/bin/bash
# backup-local.sh — Backup e-commerce (4 DB + bucket gambar) ke LOKAL VM ini.
# Target: VM tempat skrip dijalankan (localhost), BUKAN remote megan.
# Digunakan untuk pengujian backup/restore secara mandiri:
#   backup lokal -> (simulasi perubahan tidak sah) -> restore lokal.
#
# Semua konfigurasi S3 dimuat dari $HOME/ecomm-app/.env.local.
# Tidak ada nilai default yang dikodekan secara langsung dalam skrip ini.
set -euo pipefail

ENV_FILE="$HOME/ecomm-app/.env.local"
[ -f "$ENV_FILE" ] || { echo "FATAL: $ENV_FILE tidak ada" >&2; exit 2; }
# shellcheck disable=SC1090
source "$ENV_FILE"

# Validasi variabel wajib dari .env.local
for v in S3_ENDPOINT S3_BUCKET S3_ACCESS_KEY S3_SECRET_KEY; do
  [ -n "${!v:-}" ] || { echo "FATAL: variabel $v tidak diatur di $ENV_FILE" >&2; exit 2; }
done

# Ekspor ke environment agar dibaca oleh python (boto3)
export S3_ENDPOINT S3_BUCKET S3_REGION="${S3_REGION:-default}"
export S3_ACCESS_KEY_ID="$S3_ACCESS_KEY"
export S3_SECRET_ACCESS_KEY="$S3_SECRET_KEY"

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

# ---------- 2. Unduh seluruh objek gambar dari S3 ----------
echo "unduh gambar dari $S3_ENDPOINT/$S3_BUCKET -> $IMG_DIR/$TS ..."
python3 - "$IMG_DIR/$TS" "$S3_BUCKET" <<'PYEOF'
import boto3, os, sys
from botocore.client import Config
dest, bucket = sys.argv[1], sys.argv[2]
endpoint = os.environ['S3_ENDPOINT']
ak = os.environ['S3_ACCESS_KEY_ID']
sk = os.environ['S3_SECRET_ACCESS_KEY']
s3 = boto3.client('s3', endpoint_url=endpoint,
    aws_access_key_id=ak, aws_secret_access_key=sk,
    region_name=os.environ.get('S3_REGION', 'default'),
    config=Config(s3={'addressing_style': 'path'}))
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
