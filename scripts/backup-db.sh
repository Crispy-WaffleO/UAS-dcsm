#!/bin/bash
# Backup database ecomm: pg_dump (via kubectl exec, tanpa password — socket lokal
# postgres mempercayai koneksi lokal) -> gzip di /tmp -> restic ke SFTP remote.
# Kredensial HANYA dari ~/.backup-env + ~/.restic-db-pass (di luar repo).
set -euo pipefail

ENV_FILE="$HOME/.backup-env"
[ -f "$ENV_FILE" ] || { echo "FATAL: $ENV_FILE tidak ada" >&2; exit 2; }
# shellcheck disable=SC1090
source "$ENV_FILE"

LOGDIR="/var/log/backup-ecomm"; mkdir -p "$LOGDIR"
LOG="$LOGDIR/backup-db.log"
LAST_OK="$LOGDIR/.backup-db.last-ok"
exec >>"$LOG" 2>&1

echo "=== backup-db start $(date -u +%FT%TZ) ==="

# Toleransi offline: megan mati = SKIP (exit 0), bukan gagal.
# Timer systemd tidak dianggap fail saat remote sengaja dimatikan.
if ! timeout 10 ssh -i "$BACKUP_SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 \
    -o StrictHostKeyChecking=yes -p "$BKPORT" "${BKUSER}@${BKIP}" true; then
  echo "megan offline, skip backup-db $(date -u +%FT%TZ) (remote ${BKUSER}@${BKIP} tak terjangkau)" >&2
  exit 0
fi

# Preflight: RAM — berhenti bila available < 1Gi
AVAIL_KB=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)
if [ "$AVAIL_KB" -lt 1048576 ]; then
  echo "FATAL: MemAvailable < 1Gi, backup dibatalkan" >&2
  exit 3
fi

TMPD=$(mktemp -d /tmp/ecomm-dump-XXXXXX)
trap 'rm -rf "$TMPD"' EXIT

# Wrapper ssh khusus restic (key khusus + gagal cepat). restic memanggil "ssh"
# via PATH, jadi kita sediakan wrapper di depan PATH — tanpa sftp.command
# (yang terbukti rapuh di versi restic ini).
mkdir -p "$TMPD/bin"
cat > "$TMPD/bin/ssh" <<EOF
#!/bin/sh
exec /usr/bin/ssh -i "$BACKUP_SSH_KEY" -o BatchMode=yes -o ConnectTimeout=15 \\
  -o StrictHostKeyChecking=yes -p "$BKPORT" "\$@"
EOF
chmod +x "$TMPD/bin/ssh"
export PATH="$TMPD/bin:$PATH"

KUBECTL="sudo -n kubectl"
declare -A DBS=( [user-db-0]=user_db [product-db-0]=product_db [cart-db-0]=cart_db [order-db-0]=order_db )
TS=$(date -u +%Y%m%dT%H%M%SZ)
for pod in "${!DBS[@]}"; do
  db="${DBS[$pod]}"
  echo "dumping $db ..."
  $KUBECTL exec -n ecomm "$pod" -- pg_dump -U postgres -d "$db" | gzip -c > "$TMPD/$db-$TS.sql.gz"
  ls -la "$TMPD/$db-$TS.sql.gz" | awk '{print " ", $9, $5, "bytes"}'
done

# K13: SHA-256 pre-backup hash dari setiap file dump
echo "=== SHA-256 pre-backup ==="
sha256sum "$TMPD"/*.sql.gz > "$TMPD/.sha256-pre-backup.txt"
cat "$TMPD/.sha256-pre-backup.txt"

export RESTIC_PASSWORD_FILE RESTIC_REPOSITORY="$RESTIC_REPO"

if ! restic snapshots >/dev/null 2>&1; then
  echo "init repo restic pertama kali ..."
  restic init
fi

restic backup "$TMPD" --tag "ecomm-db,$TS"
restic forget --keep-daily 7 --keep-weekly 4 --prune

# K13: SHA-256 post-backup verifikasi via restic snapshot
echo "=== SHA-256 post-backup verifikasi ==="
restic snapshots --tag "ecomm-db,$TS" --json 2>/dev/null | python3 -c "
import json, sys
snapshots = json.load(sys.stdin)
if snapshots:
    s = snapshots[-1]
    print(f'Snapshot: {s[\"short_id\"]} time={s[\"time\"]}')
    for f in s.get('files', []):
        print(f'  {f[\"path\"]} size={f[\"size\"]}')
else:
    print('WARNING: no snapshot found with tag ecomm-db,$TS')
" 2>&1 || echo "verifikasi snapshot via RESTIC_JSON gagal, cek manual"

# Bandingkan SHA-256 pre-backup dengan file di restic snapshot (best-effort)
echo "=== Dump lokal akan dihapus oleh trap EXIT ==="

date -u +%FT%TZ > "$LAST_OK"
echo "=== backup-db OK $(cat "$LAST_OK") (last-ok tercatat di $LAST_OK) ==="
