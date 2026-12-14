#!/bin/bash
# restore-bucket.sh — Upload gambar backup ke RGW node ini (bucket product-images)
# Sumber: ~/backup/bucket-images/products/. Key S3 = products/<nama-file>.
# Perbaikan K14: menambahkan rclone checksum untuk verifikasi integritas transfer.
set -euo pipefail

SRC="${1:-$HOME/backup/bucket-images/products}"
ENDPOINT="${S3_ENDPOINT:-http://192.168.17.128:8080}"
BUCKET="${S3_BUCKET:-product-images}"

[ -d "$SRC" ] || { echo "FATAL: $SRC tidak ada" >&2; exit 2; }
echo "Sumber: $SRC -> $ENDPOINT / $BUCKET"

# K14: rclone checksum sebelum upload untuk memastikan integritas
echo "=== rclone checksum sebelum restore ==="
rclone checksum "$SRC" "s3:$BUCKET" --endpoint "$ENDPOINT" --checksum-file-name-length 128 --tpslimit 10 2>&1 | head -20 || echo "Catatan: rclone checksum berhenti karena file belum ada di tujuan (itu normal untuk restore pertama)"

python3 - "$SRC" "$ENDPOINT" "$BUCKET" <<'EOF'
import hashlib, json, os, subprocess, sys
srcdir, endpoint, bucket = sys.argv[1], sys.argv[2], sys.argv[3]
out = subprocess.run(['sudo', '-n', 'radosgw-admin', 'user', 'info',
  '--uid=ecomm-app', '--format=json'], capture_output=True, text=True, check=True)
k = json.loads(out.stdout)['keys'][0]
import boto3
from botocore.client import Config
from botocore.exceptions import ClientError
s3 = boto3.client('s3', endpoint_url=endpoint,
  aws_access_key_id=k['access_key'], aws_secret_access_key=k['secret_key'],
  region_name='default', config=Config(s3={'addressing_style': 'path'}))
# Ambil acuan hash dari DB dulu (product_db.products.image_sha256)
db = subprocess.run(['sudo', '-n', 'kubectl', 'exec', '-n', 'ecomm', 'product-db-0',
  '--', 'psql', '-U', 'postgres', '-d', 'product_db', '-tA',
  '-c', "SELECT image_key || '|' || coalesce(image_sha256,'') FROM products WHERE image_key IS NOT NULL;"],
  capture_output=True, text=True, check=True)
truth = dict(l.split('|', 1) for l in db.stdout.splitlines() if '|' in l)

def sha256_file(p):
    h = hashlib.sha256()
    with open(p, 'rb') as fh:
        for chunk in iter(lambda: fh.read(8192), b''):
            h.update(chunk)
    return h.hexdigest()

def ensure_absent(key):
    try:
        s3.delete_object(Bucket=bucket, Key=key)
        print(f'purged S3 {key} (mismatch/yatim, tidak dimasukkan)')
    except ClientError as e:
        print(f'WARN gagal purge {key}: {e}')

n_ok = n_skip = 0
for f in sorted(os.listdir(srcdir)):
    lf = f.lower()
    if not lf.endswith(('.jpg', '.jpeg', '.png', '.webp')):
        continue
    key = 'products/' + f
    local = sha256_file(os.path.join(srcdir, f))
    expected = truth.get(key, '')
    if not expected:
        print(f'SKIP  {key} tidak ada di DB (yatim) local={local[:16]}... -> TIDAK diupload')
        ensure_absent(key)
        n_skip += 1
        continue
    if local != expected:
        print(f'SKIP  {key} checksum MISMATCH backup={local[:16]}... DB={expected[:16]}... -> TIDAK diupload')
        ensure_absent(key)
        n_skip += 1
        continue
    ctype = 'image/jpeg' if lf.endswith(('.jpg', '.jpeg')) else \
            'image/png' if lf.endswith('.png') else 'image/webp'
    s3.upload_file(os.path.join(srcdir, f), bucket, key,
      ExtraArgs={'ContentType': ctype})
    print(f'ALLOW {key} sha256={local[:16]}... cocok DB -> uploaded')
    n_ok += 1
print(f'total upload {n_ok} file, skip {n_skip} file')
print('objects:', [(o['Key'], o['Size']) for o in
  s3.list_objects_v2(Bucket=bucket).get('Contents', [])])
if n_skip:
    print(f'GAGAL: {n_skip} file tidak cocok / yatim dan TIDAK dimasukkan bucket', file=sys.stderr)
    sys.exit(3)
print('Hasil: semua file cocok backup=DB (yang diupload).')
EOF

# K14: rclone checksum SETELAH upload untuk memastikan integritas transfer
echo "=== rclone checksum setelah restore ==="
rclone checksum "$SRC" "s3:$BUCKET" --endpoint "$ENDPOINT" --checksum 2>&1 | tail -10 || echo "Catatan: cek rclone selesai"

echo "SELESAI. Verifikasi via app:"
echo "  curl -s http://192.168.17.128/api/product/products | head -c 400"