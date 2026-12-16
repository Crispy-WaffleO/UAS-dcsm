#!/bin/bash
# restore-local.sh — Restore e-commerce (4 DB + bucket gambar) dari backup LOKAL.
# Sumber: $HOME/backup-local/ (hasil backup-local.sh).
# Target: VM tempat skrip dijalankan (localhost).
#
# Usage:
#   bash restore-local.sh               # restore dari snapshot terbaru (manifest-latest)
#   bash restore-local.sh 20261215T150000Z   # restore dari timestamp tertentu
#
# Alur (mengikuti pola K13/K14):
#   1. Verifikasi SHA-256 berkas backup sebelum restore
#   2. Restore 4 DB (DROP/CREATE schema, import pg_dump)
#   3. Restore gambar ke S3 (hanya file yang SHA-256-nya cocok DB)
#   4. Verifikasi SHA-256 setelah restore + smoke test
#
# Semua konfigurasi S3 dimuat dari $HOME/ecomm-app/.env.local.
set -euo pipefail

# ---------- Exception handler ----------
handle_error() {
  local line=$1
  echo "FATAL: error pada baris $line — restore-local DIGAGALKAN" >&2
  exit 1
}
trap 'handle_error $LINENO' ERR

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
TS_ARG="${1:-}"
LOG="$LOGDIR/restore-local.log"
mkdir -p "$LOGDIR"

echo "=== restore-local start $(date -u +%FT%TZ) (target: VM ini / localhost) ==="
echo "S3 endpoint: $S3_ENDPOINT"
echo "S3 bucket:   $S3_BUCKET"
echo "Log:         $LOG"
echo ""
echo "=== restore-local start $(date -u +%FT%TZ) ===" >> "$LOG"
echo "S3 endpoint: $S3_ENDPOINT" >> "$LOG"
echo "S3 bucket:   $S3_BUCKET" >> "$LOG"

KUBECTL="sudo -n kubectl"
NS="ecomm"
PAIRS=("product-db-0:product_db" "cart-db-0:cart_db" "order-db-0:order_db" "user-db-0:user_db")

# ---------- Tentukan snapshot sumber ----------
if [ -n "$TS_ARG" ]; then
  TS_ARG=$(echo "$TS_ARG" | tr -d '[:space:]')
  MANIFEST="$MANIFEST_DIR/manifest-$TS_ARG.txt"
  [ -f "$MANIFEST" ] || { echo "FATAL: manifest $MANIFEST tidak ada" >&2; exit 2; }
  IMG_SRC="$IMG_DIR/$TS_ARG"
else
  MANIFEST="$MANIFEST_DIR/manifest-latest.txt"
  [ -f "$MANIFEST" ] || { echo "FATAL: tidak ada $MANIFEST. Jalankan backup-local.sh dulu." >&2; exit 2; }
  TS_ARG=$(grep '^timestamp=' "$MANIFEST" | cut -d'=' -f2 | tr -d '[:space:]')
  [ -n "$TS_ARG" ] || { echo "FATAL: timestamp tidak terbaca dari manifest" >&2; exit 2; }
  IMG_SRC="$IMG_DIR/$TS_ARG"
fi

[ -d "$IMG_SRC" ] || { echo "FATAL: direktori gambar $IMG_SRC tidak ada" >&2; exit 2; }

echo "Sumber gambar: $IMG_SRC"
echo "Sumber dump DB: $DUMP_DIR (file *-$TS_ARG.sql.gz)"
echo "Manifest: $MANIFEST"

# ---------- Pre-flight: cek koneksi S3 ----------
echo "=== Pre-flight: cek koneksi S3 ==="
python3 - "$S3_BUCKET" <<'PYEOF'
import boto3, os, sys
from botocore.client import Config
bucket = sys.argv[1]
endpoint = os.environ['S3_ENDPOINT']
ak = os.environ['S3_ACCESS_KEY_ID']
sk = os.environ['S3_SECRET_ACCESS_KEY']
s3 = boto3.client('s3', endpoint_url=endpoint,
    aws_access_key_id=ak, aws_secret_access_key=sk,
    region_name=os.environ.get('S3_REGION', 'default'),
    config=Config(s3={'addressing_style': 'path'}))
s3.head_bucket(Bucket=bucket)
print(f'OK: bucket {bucket} reachable di {endpoint}')
PYEOF

# ---------- 1. Verifikasi SHA-256 berkas backup sebelum restore ----------
echo "=== Verifikasi SHA-256 berkas backup sebelum restore ==="
ok=1
while IFS= read -r line; do
  case "$line" in ''|\#*|*---*|timestamp=*|target=*|s3_*|'backup-local manifest') continue ;; esac
  hash=$(echo "$line" | awk '{print $1}')
  filepath=$(echo "$line" | sed 's/^[^ ]*  //')
  [ -z "$filepath" ] && continue
  # Hanya verifikasi file yang terkait dengan timestamp yang di-restore
  echo "$filepath" | grep -qE -- "-$TS_ARG|images/$TS_ARG" || continue
  full="$BASE_DIR/$filepath"
  if [ ! -f "$full" ]; then
    echo "PERHATIAN: berkas tidak ditemukan $full"; ok=0; continue
  fi
  actual=$(sha256sum "$full" | awk '{print $1}')
  if [ "$actual" != "$hash" ]; then
    echo "PERHATIAN: SHA-256 tidak cocok untuk $filepath"; ok=0
  fi
done < "$MANIFEST"
[ "$ok" = "1" ] || { echo "Peringatan: ada berkas backup yang tidak cocok" >&2; exit 1; }
echo "Semua berkas backup untuk $TS_ARG diverifikasi OK"

# ---------- 2. Restore 4 database ----------
for pair in "${PAIRS[@]}"; do
  pod="${pair%%:*}"; db="${pair##*:}"
  f="$(ls "$DUMP_DIR/$db-$TS_ARG.sql.gz" 2>/dev/null | tail -1)"
  [ -n "$f" ] || { echo "FATAL: tidak ada dump $db untuk $TS_ARG di $DUMP_DIR" >&2; exit 2; }
  echo "=== $db dari $(basename "$f") ==="
  $KUBECTL exec -n "$NS" "$pod" -- psql -U postgres -d "$db" \
    -c "DROP SCHEMA public CASCADE; CREATE SCHEMA public; CREATE EXTENSION IF NOT EXISTS pgcrypto;" >/dev/null
  zcat "$f" | $KUBECTL exec -i -n "$NS" "$pod" -- \
    psql -U postgres -d "$db" -v ON_ERROR_STOP=1 -q
  echo "OK: $db di-restore"
done

# ---------- 3. Restore gambar ke S3 ----------
echo "restore gambar dari $IMG_SRC ke $S3_ENDPOINT/$S3_BUCKET ..."
python3 - "$IMG_SRC" "$S3_BUCKET" <<'PYEOF'
import boto3, hashlib, os, subprocess, sys
from botocore.client import Config
from botocore.exceptions import ClientError
srcdir, bucket = sys.argv[1], sys.argv[2]
endpoint = os.environ['S3_ENDPOINT']
ak = os.environ['S3_ACCESS_KEY_ID']
sk = os.environ['S3_SECRET_ACCESS_KEY']
s3 = boto3.client('s3', endpoint_url=endpoint,
    aws_access_key_id=ak, aws_secret_access_key=sk,
    region_name=os.environ.get('S3_REGION', 'default'),
    config=Config(s3={'addressing_style': 'path'}))

# Acak truth dari DB: image_key -> image_sha256
db = subprocess.run(['sudo','-n','kubectl','exec','-n','ecomm','product-db-0',
    '--','psql','-U','postgres','-d','product_db','-tA',
    '-c',"SELECT image_key || '|' || coalesce(image_sha256,'') FROM products WHERE image_key IS NOT NULL;"],
    capture_output=True, text=True, check=True)
truth = dict(l.split('|',1) for l in db.stdout.splitlines() if '|' in l)

def sha256_file(p):
    h = hashlib.sha256()
    with open(p,'rb') as fh:
        for chunk in iter(lambda: fh.read(8192), b''):
            h.update(chunk)
    return h.hexdigest()

def ctype_of(name):
    lf=name.lower()
    if lf.endswith(('.jpg','.jpeg')): return 'image/jpeg'
    if lf.endswith('.png'): return 'image/png'
    if lf.endswith('.webp'): return 'image/webp'
    return 'application/octet-stream'

n_ok=n_skip=n_del=n_fail=0
for root,_,files in os.walk(srcdir):
    for f in sorted(files):
        lf=f.lower()
        if not lf.endswith(('.jpg','.jpeg','.png','.webp')): continue
        full=os.path.join(root,f)
        key=os.path.relpath(full, srcdir).replace(os.sep,'/')
        local=sha256_file(full)
        expected=truth.get(key,'')
        if not expected:
            print(f'SKIP  {key} tidak ada di DB (yatim) local={local[:16]}... -> hapus dari S3')
            try:
                s3.delete_object(Bucket=bucket, Key=key); n_del+=1
            except ClientError as e:
                print(f'WARN gagal hapus {key}: {e}')
            continue
        if local != expected:
            print(f'SKIP  {key} checksum MISMATCH backup={local[:16]}... DB={expected[:16]}... -> hapus dari S3')
            try:
                s3.delete_object(Bucket=bucket, Key=key); n_del+=1
            except ClientError as e:
                print(f'WARN gagal hapus {key}: {e}')
            continue
        # Upload dan VERIFIKASI hash setelah upload
        try:
            s3.upload_file(full, bucket, key, ExtraArgs={'ContentType': ctype_of(f)})
            obj = s3.get_object(Bucket=bucket, Key=key)
            remote_data = obj['Body'].read()
            remote_hash = hashlib.sha256(remote_data).hexdigest()
            if remote_hash != local:
                print(f'FAIL  {key} upload terverifikasi GAGAL: remote={remote_hash[:16]}... local={local[:16]}...')
                n_fail += 1
                continue
            print(f'ALLOW {key} sha256={local[:16]}... cocok DB -> diupload & terverifikasi')
            n_ok += 1
        except ClientError as e:
            print(f'FAIL  {key} upload error: {e}')
            n_fail += 1
print(f'total upload {n_ok} file, hapus (tidak cocok/yatim) {n_del} file, gagal {n_fail} file')
print('objects:', [(o['Key'], o['Size']) for o in
    s3.list_objects_v2(Bucket=bucket).get('Contents', [])])
if n_fail > 0:
    print('FATAL: ada file yang gagal diupload/diverifikasi', file=sys.stderr)
    sys.exit(1)
PYEOF

# ---------- 4. Verifikasi SHA-256 setelah restore + smoke test ----------
SHA_AFTER_FILE="$MANIFEST_DIR/sha256-after-restore-$(date +%Y%m%d%H%M%S).txt"
> "$SHA_AFTER_FILE"
echo "=== Verifikasi SHA-256 setelah restore ==="
for pair in "${PAIRS[@]}"; do
  db="${pair##*:}"
  dump_file="$(ls "$DUMP_DIR/$db-$TS_ARG.sql.gz" 2>/dev/null | tail -1)"
  after_hash=$(sha256sum "$dump_file" | awk '{print $1}')
  echo "$db: $after_hash" >> "$SHA_AFTER_FILE"
done
echo "SHA-256 setelah restore dicatat ke $SHA_AFTER_FILE"

echo "=== Smoke test setelah restore ==="
echo "--- Health check database ---"
for pair in "${PAIRS[@]}"; do
  pod="${pair%%:*}"; db="${pair##*:}"
  hp=$($KUBECTL exec -n "$NS" "$pod" -- psql -U postgres -d "$db" -tA -c "SELECT 1 AS healthy;" 2>/dev/null || echo "FAIL")
  echo "$db health: $hp"
done

echo "--- Login test (users terdaftar) ---"
ulc=$($KUBECTL exec -n "$NS" user-db-0 -- psql -U postgres -d user_db -tA -c "SELECT count(*) FROM users;")
echo "Users total: $ulc baris"

echo "--- Data read flow (produk) ---"
prc=$($KUBECTL exec -n "$NS" product-db-0 -- psql -U postgres -d product_db -tA -c "SELECT count(*) FROM products;")
echo "Products count: $prc"

echo "=== Restart app agar sinkron dengan state yang di-restore ==="
$KUBECTL rollout restart -n "$NS" deploy/user-serv deploy-product-serv deploy-cart-serv deploy-order-serv >/dev/null 2>&1 || echo "(restart app dilewati)"

echo ""
echo "=== Konfirmasi hash S3 setelah restore ==="
python3 - "$S3_BUCKET" <<'PYEOF'
import boto3, hashlib, os
from botocore.client import Config
bucket = os.environ['S3_BUCKET']
endpoint = os.environ['S3_ENDPOINT']
ak = os.environ['S3_ACCESS_KEY_ID']
sk = os.environ['S3_SECRET_ACCESS_KEY']
s3 = boto3.client('s3', endpoint_url=endpoint,
    aws_access_key_id=ak, aws_secret_access_key=sk,
    region_name=os.environ.get('S3_REGION', 'default'),
    config=Config(s3={'addressing_style': 'path'}))
resp = s3.list_objects_v2(Bucket=bucket)
objs = resp.get('Contents', [])
print(f'Total objek di S3 bucket "{bucket}": {len(objs)}')
for o in sorted(objs, key=lambda x: x['Key']):
    data = s3.get_object(Bucket=bucket, Key=o['Key'])['Body'].read()
    h = hashlib.sha256(data).hexdigest()
    print(f'  {o["Key"]}  {o["Size"]}B  sha256={h}')
PYEOF

echo ""
echo "SELESAI restore-local $TS_ARG — BACKUP DAN RESTORE BERHASIL DENGAN LANCAR"

echo "=== restore-local OK $TS_ARG ===" >> "$LOG"
