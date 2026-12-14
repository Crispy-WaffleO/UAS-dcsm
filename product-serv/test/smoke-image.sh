#!/bin/bash
# Smoke test upload/download gambar via aplikasi (dijalankan manual Tahap 5/7).
# WAJIB bash: printf \xHH untuk membuat PNG 1x1 biner (/bin/sh= dash tak mendukung \x).
# Butuh: JWT admin di $ADMIN_JWT, base URL di $APP (default http://192.168.136.137/api/product).
set -eu
APP="${APP:-http://192.168.136.137/api/product}"
: "${ADMIN_JWT:?isi ADMIN_JWT dengan token JWT admin}"

# PNG 1x1 piksel (68 byte)
IMG=/tmp/smoke.png
printf '\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc\xf8\x0f\x00\x00\x01\x01\x00\x05\x18\xd8N\x00\x00\x00\x00IEND\xaeB`\x82' > "$IMG"

echo "== buat produk =="
PROD=$(curl -sf -X POST "$APP/products" -H "Authorization: Bearer $ADMIN_JWT" \
  -H 'Content-Type: application/json' \
  -d '{"name":"smoke-img","price":1000,"stock":1}')
ID=$(echo "$PROD" | python3 -c "import json,sys; print(json.load(sys.stdin)['id'])")
echo "id=$ID"

echo "== upload gambar =="
curl -sf -X POST "$APP/products/$ID/image" -H "Authorization: Bearer $ADMIN_JWT" \
  -F "image=@$IMG;type=image/png"
echo "upload OK"

echo "== download via aplikasi =="
curl -sf -D /tmp/smoke.hdr "$APP/products/$ID/image" -o /tmp/smoke.out
grep -qi 'content-type: image/png' /tmp/smoke.hdr
grep -qi 'cache-control: public' /tmp/smoke.hdr
cmp "$IMG" /tmp/smoke.out && echo "download match + header cache OK"

echo "== conditional GET (304) =="
ETAG=$(grep -i '^etag:' /tmp/smoke.hdr | tr -d '\r' | awk '{print $2}')
CODE=$(curl -s -o /dev/null -w '%{http_code}' -H "If-None-Match: $ETAG" "$APP/products/$ID/image")
[ "$CODE" = "304" ] && echo "304 OK"

echo "== hapus gambar =="
curl -sf -X DELETE "$APP/products/$ID/image" -H "Authorization: Bearer $ADMIN_JWT"
echo "delete OK"
echo "SMOKE LULUS"
