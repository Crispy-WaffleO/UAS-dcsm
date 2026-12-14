#!/bin/bash
# TC-03 test manual: integritas file SHA-256 + audit log JSON.
# Alur: upload -> download OK (ALLOW) -> RUSAK objek langsung di MicroCeph
# (overwrite via rclone, meniru akses langsung rados/s3cmd) ->
# download DITOLAK 409 integrity_mismatch + baris INTEGRITY_FAIL di audit log ->
# cleanup.
#
# Butuh: ADMIN_JWT (token admin), APP (default http://192.168.136.137/api/product),
# kubectl akses klaster (kredensial S3 dibaca LIVE dari Secret, tidak di-commit).
# WAJIB bash (printf \xHH).
set -eu
APP="${APP:-http://192.168.136.137/api/product}"
: "${ADMIN_JWT:?isi ADMIN_JWT dengan token JWT admin}"
KUBECTL="sudo -n kubectl"
RCLONE_CFG="$HOME/.config/rclone/rclone.conf"

IMG=/tmp/tc03-orig.png
printf '\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc\xf8\x0f\x00\x00\x01\x01\x00\x05\x18\xd8N\x00\x00\x00\x00IEND\xaeB`\x82' > "$IMG"
ORIG_SHA=$(sha256sum "$IMG" | awk '{print $1}')
echo "orig sha256=$ORIG_SHA"

echo "== 1. buat produk =="
PROD=$(curl -sf -X POST "$APP/products" -H "Authorization: Bearer $ADMIN_JWT" \
  -H 'Content-Type: application/json' -d '{"name":"tc03-integrity","price":1000,"stock":1}')
ID=$(echo "$PROD" | python3 -c "import json,sys; print(json.load(sys.stdin)['id'])")
echo "id=$ID"

echo "== 2. upload gambar =="
UP=$(curl -sf -X POST "$APP/products/$ID/image" -H "Authorization: Bearer $ADMIN_JWT" \
  -F "image=@$IMG;type=image/png")
echo "$UP"
KEY=$(echo "$UP" | python3 -c "import json,sys; print(json.load(sys.stdin)['image_key'])")
DB_SHA=$(echo "$UP" | python3 -c "import json,sys; print(json.load(sys.stdin)['sha256'])")
[ "$DB_SHA" = "$ORIG_SHA" ] || { echo "FATAL: sha respons != sha file" >&2; exit 1; }
echo "key=$KEY (sha tersimpan cocok)"

echo "== 3. download normal -> harus byte-identik (ALLOW) =="
curl -sf "$APP/products/$ID/image" -o /tmp/tc03-dl.png
cmp "$IMG" /tmp/tc03-dl.png && echo "download match OK"

echo "== 4. RUSAK objek langsung di MicroCeph (overwrite 1 byte via rclone) =="
python3 - "$IMG" /tmp/tc03-rusak.bin <<'EOF'
import sys
b = bytearray(open(sys.argv[1],'rb').read()); b[30] ^= 0x01; open(sys.argv[2],'wb').write(b)
EOF
rclone copyto /tmp/tc03-rusak.bin "s3-microceph:product-images/$KEY" --config "$RCLONE_CFG" -q
echo "objek $KEY dioverwrite (1 byte dibalik)"

echo "== 5. download lagi -> harus DITOLAK 409 integrity_mismatch =="
CODE=$(curl -s -o /tmp/tc03-dl2.body -w '%{http_code}' "$APP/products/$ID/image")
cat /tmp/tc03-dl2.body; echo
[ "$CODE" = "409" ] || { echo "FATAL: harap 409, dapat $CODE" >&2; exit 1; }
grep -q integrity_mismatch /tmp/tc03-dl2.body && echo "tampering TERDETEKSI (409) OK"

echo "== 6. audit log -> harus ada INTEGRITY_FAIL untuk key ini =="
$KUBECTL exec -n ecomm product-db-0 -- psql -U postgres -d product_db -c \
  "SELECT ts, username, action, result FROM image_audit_log WHERE object_key = '$KEY' ORDER BY ts;"
HIT=$($KUBECTL exec -n ecomm product-db-0 -- psql -U postgres -d product_db -tA -c \
  "SELECT count(*) FROM image_audit_log WHERE object_key = '$KEY' AND result = 'INTEGRITY_FAIL';")
[ "${HIT// /}" = "1" ] || { echo "FATAL: INTEGRITY_FAIL tidak tercatat (count=$HIT)" >&2; exit 1; }
echo "audit INTEGRITY_FAIL tercatat OK"

echo "== 7. cleanup: hapus gambar (objek rusak ikut terhapus) + hapus produk =="
curl -sf -X DELETE "$APP/products/$ID/image" -H "Authorization: Bearer $ADMIN_JWT" >/dev/null
curl -sf -X DELETE "$APP/products/$ID" -H "Authorization: Bearer $ADMIN_JWT" >/dev/null
rm -f /tmp/tc03-orig.png /tmp/tc03-dl.png /tmp/tc03-dl2.body /tmp/tc03-rusak.bin
echo "TC-03 LULUS: upload/download normal OK, file rusak ditolak + tercatat"
