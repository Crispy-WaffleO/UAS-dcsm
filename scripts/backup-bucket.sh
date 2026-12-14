#!/bin/bash
# Sync bucket product-images (SeaweedFS S3) -> remote megan via SFTP
# LANGSUNG antar-remote rclone (streaming via RAM, TANPA staging di disk lokal).
# K13: rclone lsf pre-inventory + rclone check --download post-verifikasi integritas.
set -euo pipefail

ENV_FILE="$HOME/.backup-env"
[ -f "$ENV_FILE" ] || { echo "FATAL: $ENV_FILE tidak ada" >&2; exit 2; }
# shellcheck disable=SC1090
source "$ENV_FILE"

LOGDIR="/var/log/backup-ecomm"; mkdir -p "$LOGDIR"
LOG="$LOGDIR/backup-bucket.log"
LAST_OK="$LOGDIR/.backup-bucket.last-ok"
exec >>"$LOG" 2>&1

echo "=== backup-bucket start $(date -u +%FT%TZ) ==="

# Toleransi offline: megan mati = SKIP (exit 0), bukan gagal.
if ! timeout 10 ssh -i "$BACKUP_SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 \
    -o StrictHostKeyChecking=yes -p "$BKPORT" "${BKUSER}@${BKIP}" true; then
  echo "megan offline, skip backup-bucket $(date -u +%FT%TZ) (remote ${BKUSER}@${BKIP} tak terjangkau)" >&2
  exit 0
fi

AVAIL_KB=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)
if [ "$AVAIL_KB" -lt 1048576 ]; then
  echo "FATAL: MemAvailable < 1Gi, backup dibatalkan" >&2
  exit 3
fi

# K13: Pre-backup inventory sumber SeaweedFS S3
echo "=== Pre-backup inventory (sumber: SeaweedFS S3) ==="
PRE_COUNT=$(rclone lsf "s3-seaweedfs:product-images" 2>/dev/null | wc -l)
echo "objek sumber: $PRE_COUNT"

# Sync bucket SeaweedFS S3 -> megan via SFTP (streaming via RAM, TANPA staging di disk)
echo "=== rclone sync SeaweedFS S3 -> megan SFTP ==="
rclone sync "s3-seaweedfs:product-images" "sftp-megan:${BK_BUCKET_DIR}" \
  --sftp-host="$BKIP" --sftp-user="$BKUSER" --sftp-port="$BKPORT" \
  --sftp-key-file="$BACKUP_SSH_KEY" \
  --sftp-known-hosts-file="$HOME/.ssh/known_hosts" \
  --timeout=30s --contimeout=15s --retries=2 --low-level-retries=2 \
  --stats=30s --stats-log-level=NOTICE

# K13: Post-backup integritas verifikasi (rclone check --download: unduka dan bandingkan konten)
echo "=== Post-backup verifikasi integritas (rclone check --download) ==="
rclone check --download "s3-seaweedfs:product-images" "sftp-megan:${BK_BUCKET_DIR}" \
  --sftp-host="$BKIP" --sftp-user="$BKUSER" --sftp-port="$BKPORT" \
  --sftp-key-file="$BACKUP_SSH_KEY" \
  --sftp-known-hosts-file="$HOME/.ssh/known_hosts" \
  --timeout=30s --contimeout=15s --retries=2 --low-level-retries=2 \
  2>&1 || {
  echo "FATAL: integritas tidak cocok antara sumber dan tujuan!" >&2
  exit 6
}
echo "VERIFIKASI OK: semua objek cocok antara sumber SeaweedFS dan tujuan megan"

POST_COUNT=$(rclone lsf "sftp-megan:${BK_BUCKET_DIR}" \
  --sftp-host="$BKIP" --sftp-user="$BKUSER" --sftp-port="$BKPORT" \
  --sftp-key-file="$BACKUP_SSH_KEY" \
  --sftp-known-hosts-file="$HOME/.ssh/known_hosts" \
  2>/dev/null | wc -l)
echo "objek tujuan: $POST_COUNT"

date -u +%FT%TZ > "$LAST_OK"
echo "=== backup-bucket OK $(cat "$LAST_OK") (last-ok tercatat di $LAST_OK) ==="
