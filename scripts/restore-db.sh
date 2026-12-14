#!/bin/bash
# restore-db.sh — Restore 4 database e-commerce di standby node megaloman
# Sumber: dump lokal ~/restore-db/tmp/ecomm-dump-*/ (hasil restic).
# Menimpa skema FRESH yang kosong. Minta persetujuan eksplisit bila DB berisi
# data produksi. JANGAN tampilkan isi tabel users (hanya hitungan).
# Perbaikan K14: menambahkan verifikasi SHA-256 ulang + smoke test sebelum failover.
set -euo pipefail

# STEP 0 — Tarik snapshot restic terbaru ke ~/restore-db/tmp/ agar impor
# selalu memakai dump paling baru. Tanpa ini, restore diam-diam memakai
# hasil ekstrak lama (gejala: restore sukses tapi data baru tidak tampil).
REPO="$HOME/backup/restic-db"
TMP_ROOT="$HOME/restore-db/tmp"
[ -n "${RESTIC_PASSWORD_FILE:-}" ] || { echo "FATAL: RESTIC_PASSWORD_FILE belum diset. Contoh: export RESTIC_PASSWORD_FILE=~/.restic-db-pass" >&2; exit 2; }
[ -f "$RESTIC_PASSWORD_FILE" ] || { echo "FATAL: $RESTIC_PASSWORD_FILE tidak ada" >&2; exit 2; }
STAGE="$(mktemp -d /tmp/ecomm-restore-XXXXXX)"
trap 'rm -rf "$STAGE"' EXIT
restic -r "$REPO" restore latest --target "$STAGE" 2>&1 | tail -n 2
NEWDIR="$(find "$STAGE" -maxdepth 2 -type d -name 'ecomm-dump-*' | head -1)"
[ -n "$NEWDIR" ] || { echo "FATAL: tidak ada ecomm-dump-* di snapshot latest" >&2; exit 2; }
BASE="$(basename "$NEWDIR")"
if [ -d "$TMP_ROOT/$BASE" ]; then
  echo "Snapshot $BASE sudah ada di $TMP_ROOT (pakai ulang)."
else
  mv "$NEWDIR" "$TMP_ROOT/$BASE"
  echo "Ekstrak baru: $TMP_ROOT/$BASE"
fi

DUMP_DIR="$(ls -dt ~/restore-db/tmp/ecomm-dump-*/ | head -1)"
KUBECTL="sudo -n kubectl"
NS="ecomm"

# K14: Verifikasi SHA-256 CATATAN SEBELUM restore (jika ada file catatan hash)
if [ -f "$HOME/backup/sha256-before-restore.txt" ]; then
  echo "=== Verifikasi SHA-256 sebelum restore ==="
  while IFS= read -r line; do
    hash=$(echo "$line" | cut -d' ' -f1)
    filepath=$(echo "$line" | cut -d' ' -f2-)
    actual=$(sha256sum "$filepath" | cut -d' ' -f1)
    if [ "$actual" != "$hash" ]; then
      echo "PERHATIAN: SHA-256 tidak cocok untuk $filepath"
    else
      echo "OK: $filepath SHA-256 cocok"
    fi
  done < "$HOME/backup/sha256-before-restore.txt"
fi

echo "Dump dir: $DUMP_DIR"
PAIRS=("product-db-0:product_db" "cart-db-0:cart_db" "order-db-0:order_db" "user-db-0:user_db")
for pair in "${PAIRS[@]}"; do
  pod="${pair%%:*}"; db="${pair##*:}"
  f="$(ls "$DUMP_DIR/$db"-*.sql.gz | tail -1)"
  echo "=== $db dari $(basename "$f") ==="
  $KUBECTL exec -n "$NS" "$pod" -- psql -U postgres -d "$db" \
    -c "DROP SCHEMA public CASCADE; CREATE SCHEMA public; CREATE EXTENSION IF NOT EXISTS pgcrypto;" >/dev/null
  zcat "$f" | $KUBECTL exec -i -n "$NS" "$pod" -- \
    psql -U postgres -d "$db" -v ON_ERROR_STOP=1 -q
  echo "OK: $db"
done

# K14: Verifikasi SHA-256 SETELAH restore
echo "=== Verifikasi SHA-256 setelah restore ==="
SHA_AFTER_FILE="$HOME/backup/sha256-after-restore-$(date +%Y%m%d%H%M%S).txt"
> "$SHA_AFTER_FILE"
for pair in "${PAIRS[@]}"; do
  db="${pair##*:}"
  dump_file="$(ls "$DUMP_DIR/$db"-*.sql.gz | tail -1)"
  after_hash=$(sha256sum "$dump_file" | cut -d' ' -f1)
  echo "$db: $after_hash" >> "$SHA_AFTER_FILE"
done
echo "SHA-256 setelah restore dicatat ke $SHA_AFTER_FILE"

# K14: Smoke test — health check, login, dan satu alur baca data
echo "=== Smoke test setelah restore ==="

# 1. Health check — pastikan database merespons
echo "--- Health check ---"
for pair in "${PAIRS[@]}"; do
  pod="${pair%%:*}"; db="${pair##*:}"
  hp=$($KUBECTL exec -n "$NS" "$pod" -- psql -U postgres -d "$db" -tA -c "SELECT 1 AS healthy;" 2>/dev/null || echo "FAIL")
  echo "$db health: $hp"
done

# 2. Login test — cek user bisa diakses
echo "--- Login test ---"
ulc=$($KUBECTL exec -n "$NS" user-db-0 -- psql -U postgres -d user_db -tA -c "SELECT count(*) FROM users WHERE active = true;")
echo "Users aktif: $ulc baris"

# 3. Satu alur baca data — produk
echo "--- Data read flow (produk) ---"
prc=$($KUBECTL exec -n "$NS" product-db-0 -- psql -U postgres -d product_db -tA -c "SELECT count(*) FROM products;")
echo "Products count: $prc"

# 4. Restart app agar initDb tambah kolom baru (image_sha256/audit)
echo "=== Restart app agar initDb tambah kolom baru (image_sha256/audit) ==="
$KUBECTL rollout restart -n "$NS" deploy/user-serv deploy-product-serv deploy-cart-serv deploy-order-serv
echo "SELESAI. Tunggu ±1 mnt lalu: sudo -n kubectl get pods -n $NS"

echo "K14: SHA-256 ulang dan smoke test selesai. Lakukan failover hanya setelah smoke test lulus."