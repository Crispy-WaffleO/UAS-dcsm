#!/bin/bash
# test-backup-restore-local.sh — Uji panjang backup/restore target VM ini (localhost).
#
# Skenario:
#   1. Jalankan backup-local.sh        -> tangkap state BAIK (sebelum perubahan)
#   2. Simulasi perubahan data gambar tidak sah
#      (timpa objek S3 produk dengan bytes berbeda, kunci S3 sama -> DB hash menjadi tidak cocok)
#   3. Konfirmasi integritas rusak     -> hash S3 != hash DB (data gambar tidak sah)
#   4. Jalankan restore-local.sh       -> pulihkan DB + gambar dari backup lokal
#   5. Verifikasi pulih                -> hash S3 == hash DB lagi, state kembali seperti sebelum
#
# Tidak ada remote SSH/SFTP; semua proses terjadi di VM ini.
# Konfigurasi S3 dimuat dari $HOME/ecomm-app/.env.local.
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
NS="ecomm"
STATE_FILE="/tmp/ecomm-test-unauthorized.txt"

echo "============================================================"
echo "UJI BACKUP/RESTORE LOKAL (target VM ini)"
echo "============================================================"

# ---------- Langkah 1: backup state baik ----------
echo ""
echo ">>> [1/5] Backup state baik (sebelum perubahan tidak sah) ..."
bash "$SCRIPT_DIR/backup-local.sh"

# ---------- Langkah 2: simulasi perubahan data gambar tidak sah ----------
echo ""
echo ">>> [2/5] Simulasi perubahan data gambar tidak sah ..."
python3 - "$STATE_FILE" "$S3_BUCKET" <<'PYEOF'
import boto3, hashlib, os, subprocess, sys
from botocore.client import Config
state_file, bucket = sys.argv[1], sys.argv[2]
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
print(f'Hash DB (sebelum): {dbhash}')

# Hash objek S3 saat ini (sebelum dirubah)
obj = s3.get_object(Bucket=bucket, Key=key)
before_bytes = obj['Body'].read()
before_hash = hashlib.sha256(before_bytes).hexdigest()
print(f'Hash S3 (sebelum): {before_hash} ({len(before_bytes)} bytes)')

# Timpa dengan bytes BERBEDA (simulasi data gambar tidak sah, kunci S3 sama)
bad_content = b'INVALID_IMAGE_DATA_TIDAH_SAH_' + bytes(range(256)) * 4
s3.put_object(Bucket=bucket, Key=key, Body=bad_content, ContentType='image/jpeg')
now_obj = s3.get_object(Bucket=bucket, Key=key)
now_bytes = now_obj['Body'].read()
now_hash = hashlib.sha256(now_bytes).hexdigest()
print(f'Hash S3 (sesudah timpa tidak sah): {now_hash} ({len(now_bytes)} bytes)')

with open(state_file, 'w') as f:
    f.write(f'image_key={key}\n')
    f.write(f'db_hash_expected={dbhash}\n')
    f.write(f's3_hash_before={before_hash}\n')
    f.write(f's3_hash_after_tamper={now_hash}\n')
print('Simulasi selesai: objek S3 telah ditimpa dengan data tidak sah (kunci sama).')
PYEOF

# ---------- Langkah 3: konfirmasi integritas rusak ----------
echo ""
echo ">>> [3/5] Konfirmasi integritas rusak (hash S3 vs hash DB) ..."
python3 - "$STATE_FILE" "$S3_BUCKET" <<'PYEOF'
import hashlib, sys
import boto3
from botocore.client import Config
state_file, bucket = sys.argv[1], sys.argv[2]
kv = dict(l.split('=', 1) for l in open(state_file).read().splitlines() if '=' in l)
key = kv['image_key']
dbhash = kv['db_hash_expected']
endpoint = os.environ['S3_ENDPOINT']
ak = os.environ['S3_ACCESS_KEY_ID']
sk = os.environ['S3_SECRET_ACCESS_KEY']
s3 = boto3.client('s3', endpoint_url=endpoint,
    aws_access_key_id=ak, aws_secret_access_key=sk,
    region_name=os.environ.get('S3_REGION', 'default'),
    config=Config(s3={'addressing_style': 'path'}))
obj = s3.get_object(Bucket=bucket, Key=key)
now = hashlib.sha256(obj['Body'].read()).hexdigest()
print(f'Kunci: {key}')
print(f'Hash DB (asli)          : {dbhash}')
print(f'Hash S3 (sekarang, rusak): {now}')
if now == dbhash:
    print('GAGAL uji: hash S3 masih cocok DB (perubahan tidak sah tidak terdeteksi)')
    sys.exit(1)
print('TERDETEKSI: hash S3 != hash DB -> data gambar tidak sah terkonfirmasi')
PYEOF

# ---------- Langkah 4: restore dari backup lokal ----------
echo ""
echo ">>> [4/5] Restore dari backup lokal ..."
bash "$SCRIPT_DIR/restore-local.sh"

# ---------- Langkah 5: verifikasi pulih ----------
echo ""
echo ">>> [5/5] Verifikasi pulih (state kembali seperti sebelum perubahan) ..."
python3 - "$STATE_FILE" "$S3_BUCKET" <<'PYEOF'
import hashlib, subprocess, sys
import boto3
from botocore.client import Config
state_file, bucket = sys.argv[1], sys.argv[2]
kv = dict(l.split('=', 1) for l in open(state_file).read().splitlines() if '=' in l)
key = kv['image_key']
dbhash_expected = kv['db_hash_expected']
endpoint = os.environ['S3_ENDPOINT']
ak = os.environ['S3_ACCESS_KEY_ID']
sk = os.environ['S3_SECRET_ACCESS_KEY']
s3 = boto3.client('s3', endpoint_url=endpoint,
    aws_access_key_id=ak, aws_secret_access_key=sk,
    region_name=os.environ.get('S3_REGION', 'default'),
    config=Config(s3={'addressing_style': 'path'}))
# Hash DB sekarang (sesudah restore)
db = subprocess.run(['sudo','-n','kubectl','exec','-n','ecomm','product-db-0',
    '--','psql','-U','postgres','-d','product_db','-tA',
    "-c", f"SELECT image_sha256 FROM products WHERE image_key = '{key}';"],
    capture_output=True, text=True, check=True)
dbhash_now = db.stdout.strip()
# Hash S3 sekarang (sesudah restore)
obj = s3.get_object(Bucket=bucket, Key=key)
s3hash_now = hashlib.sha256(obj['Body'].read()).hexdigest()
print(f'Kunci: {key}')
print(f'Hash DB (sekarang, sesudah restore): {dbhash_now}')
print(f'Hash S3 (sekarang, sesudah restore): {s3hash_now}')
print(f'Hash DB asli (sebelum perubahan)   : {dbhash_expected}')
ok = (dbhash_now == dbhash_expected) and (s3hash_now == dbhash_expected) and (s3hash_now == dbhash_now)
print('HASIL:', 'PULIH (OK)' if ok else 'BELUM PULIH (GAGAL)')
if not ok:
    sys.exit(1)
PYEOF

echo ""
echo "============================================================"
echo "UJI SELESAI: backup -> perubahan tidak sah -> restore berhasil"
echo "State VM ini telah pulih ke kondisi sebelum perubahan tidak sah."
echo "============================================================"
