#!/bin/bash
# ubah-gambar-tidak-sah.sh — Simulasi perubahan data gambar tidak sah di S3.
#
# Langkah 2 dalam alur uji backup/restore lokal:
#   1. backup-local.sh              (tangkap state baik)
#   2. ubah-gambar-tidak-sah.sh     (timpa objek S3 dengan isi test_gambar.jpg)
#   3. restore-local.sh             (kembalikan ke state sebelum perubahan)
#
# Perubahan: objek S3 di-overwrite dengan isi file test_gambar.jpg, kunci S3
# tetap sama. Hash S3 menjadi berbeda dengan image_sha256 di DB -> integritas rusak.
#
# Semua konfigurasi S3 dimuat dari $HOME/ecomm-app/.env.local.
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

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TEST_IMAGE="$SCRIPT_DIR/test_gambar.jpg"
STATE_FILE="/tmp/ecomm-ubah-tidak-sah-state.txt"
NS="ecomm"

[ -f "$TEST_IMAGE" ] || { echo "FATAL: $TEST_IMAGE tidak ada" >&2; exit 2; }

echo "=== ubah-gambar-tidak-sah start $(date -u +%FT%TZ) ==="
echo "File pengganti: $TEST_IMAGE"
echo "Bucket: $S3_BUCKET di $S3_ENDPOINT"

python3 - "$TEST_IMAGE" "$S3_BUCKET" "$STATE_FILE" <<'PYEOF'
import boto3, hashlib, os, subprocess, sys
from botocore.client import Config
test_image, bucket, state_file = sys.argv[1], sys.argv[2], sys.argv[3]
endpoint = os.environ['S3_ENDPOINT']
ak = os.environ['S3_ACCESS_KEY_ID']
sk = os.environ['S3_SECRET_ACCESS_KEY']
s3 = boto3.client('s3', endpoint_url=endpoint,
    aws_access_key_id=ak, aws_secret_access_key=sk,
    region_name=os.environ.get('S3_REGION', 'default'),
    config=Config(s3={'addressing_style': 'path'}))

# Daftar kunci objek yang SEBENARNYA ada di S3
s3_keys = set()
paginator = s3.get_paginator('list_objects_v2')
for page in paginator.paginate(Bucket=bucket):
    for o in page.get('Contents', []):
        k = o['Key']
        if not k.endswith('/'):
            s3_keys.add(k)
if not s3_keys:
    print('FATAL: bucket S3 kosong'); sys.exit(1)

# Ambil semua produk dengan image_key dari DB, pilih yang kunci-nya ada di S3
db = subprocess.run(['sudo','-n','kubectl','exec','-n','ecomm','product-db-0',
    '--','psql','-U','postgres','-d','product_db','-tA',
    "-c","SELECT id, name, image_key, image_sha256 FROM products WHERE image_key IS NOT NULL;"],
    capture_output=True, text=True, check=True)
pid = pname = key = dbhash = None
for row in db.stdout.splitlines():
    if '|' not in row:
        continue
    parts = row.split('|', 3)
    if parts[2] in s3_keys:
        pid, pname, key, dbhash = parts
        break
if key is None:
    print('FATAL: tidak ada produk dengan image yang tersedia di S3'); sys.exit(1)

print(f'Target produk: id={pid} nama={pname} kunci={key}')
print(f'Hash DB (asli):       {dbhash}')

# Hash objek S3 saat ini (sebelum diubah)
obj = s3.get_object(Bucket=bucket, Key=key)
before_bytes = obj['Body'].read()
before_hash = hashlib.sha256(before_bytes).hexdigest()
print(f'Hash S3 (sebelum):    {before_hash} ({len(before_bytes)} bytes)')

# Baca isi test_gambar.jpg dan timpa objek S3 (kunci sama, isi berbeda)
with open(test_image, 'rb') as fh:
    new_content = fh.read()
s3.put_object(Bucket=bucket, Key=key, Body=new_content, ContentType='image/jpeg')

# Verifikasi setelah timpa
after_obj = s3.get_object(Bucket=bucket, Key=key)
after_bytes = after_obj['Body'].read()
after_hash = hashlib.sha256(after_bytes).hexdigest()
test_hash = hashlib.sha256(new_content).hexdigest()
print(f'Hash S3 (sesudah timpa): {after_hash} ({len(after_bytes)} bytes)')
print(f'Hash test_gambar.jpg:    {test_hash}')

if after_hash == dbhash:
    print('PERINGATAN: hash S3 masih sama dengan DB (perubahan tidak terdeteksi)')
else:
    print('BERHASIL: hash S3 != hash DB -> data gambar tidak sah terkonfirmasi')

with open(state_file, 'w') as f:
    f.write(f'image_key={key}\n')
    f.write(f'produk_id={pid}\n')
    f.write(f'produk_nama={pname}\n')
    f.write(f'db_hash_asli={dbhash}\n')
    f.write(f's3_hash_sebelum={before_hash}\n')
    f.write(f's3_hash_sesudah={after_hash}\n')
    f.write(f'test_gambar_hash={test_hash}\n')
print(f'State disimpan ke {state_file}')
PYEOF

echo "=== ubah-gambar-tidak-sah selesai ==="
echo "Selanjutnya jalankan: bash restore-local.sh"
