#!/bin/bash
# generate-secret.sh — buat/refresh K8s Secret per-node dari template.
#
# Sumber nilai: .env.local di root repo (DI LUAR GIT, permission 600).
# Tiap node (VM ini, megan) punya .env.local SENDIRI berisi kredensial
# MicroCeph lokalnya. Template yang di-commit TIDAK mengandung nilai asli.
#
# Pakai:  cp-contoh-di-docs/secrets.md  ->  .env.local (chmod 600)
#         bash scripts/generate-secret.sh [--dry-run]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="$REPO_ROOT/.env.local"
KUBECTL="sudo -n kubectl"

[ -f "$ENV_FILE" ] || {
  echo "FATAL: $ENV_FILE tidak ada. Lihat docs/secrets.md bagian 'Pertama kali'." >&2
  exit 2
}
PERM=$(stat -c %a "$ENV_FILE")
[ "$PERM" = "600" ] || echo "WARN: permission $ENV_FILE = $PERM (disarankan 600)" >&2

# shellcheck disable=SC1090
set -a; source "$ENV_FILE"; set +a

for v in S3_ENDPOINT S3_BUCKET S3_REGION S3_ACCESS_KEY S3_SECRET_KEY DB_PASSWORD JWT_SECRET RABBITMQ_USER RABBITMQ_PASS AMQP_URL; do
  [ -n "${!v:-}" ] || { echo "FATAL: $v kosong di $ENV_FILE" >&2; exit 2; }
done
# Tolak nilai yang masih placeholder (lupa diisi)
for v in S3_ENDPOINT S3_BUCKET S3_REGION S3_ACCESS_KEY S3_SECRET_KEY DB_PASSWORD JWT_SECRET RABBITMQ_USER RABBITMQ_PASS AMQP_URL; do
  case "${!v}" in *__*__) echo "FATAL: $v masih placeholder di $ENV_FILE" >&2; exit 2;; esac
done

render() { # render <template> — penggantian literal via python3 (aman untuk & | / di kredensial)
  python3 - "$1" <<'EOF'
import os, sys
tpl = open(sys.argv[1]).read()
mapping = {
    "__S3_ACCESS_KEY__": os.environ["S3_ACCESS_KEY"],
    "__S3_SECRET_KEY__": os.environ["S3_SECRET_KEY"],
    "__S3_ENDPOINT__": os.environ["S3_ENDPOINT"],
    "__S3_BUCKET__": os.environ["S3_BUCKET"],
    "__S3_REGION__": os.environ["S3_REGION"],
    "__DB_PASSWORD__": os.environ["DB_PASSWORD"],
    "__JWT_SECRET__": os.environ["JWT_SECRET"],
    "__RABBITMQ_USER__": os.environ["RABBITMQ_USER"],
    "__RABBITMQ_PASS__": os.environ["RABBITMQ_PASS"],
    "__AMQP_URL__": os.environ["AMQP_URL"],
}
for k, v in mapping.items():
    tpl = tpl.replace(k, v)
leftover = [l for l in tpl.splitlines() if "__S3_" in l or "__DB_" in l or "__JWT_" in l or "__RABBIT_" in l or "__AMQP_" in l]
if leftover:
    sys.stderr.write("FATAL: placeholder tak terganti: %s\n" % leftover)
    sys.exit(3)
sys.stdout.write(tpl)
EOF
}

DRY="${1:-}"
if [ "$DRY" = "--dry-run" ]; then
  echo "--- product-s3 (dry-run, nilai sensitif disamarkan) ---"
  render "$REPO_ROOT/k3s/secrets/product-s3.template.yaml" \
    | sed -E 's/^(\s*(AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY):).*/\1 <redacted>/'
  echo "--- postgres-auth (dry-run) ---"
  render "$REPO_ROOT/k3s/secrets/postgres.template.yaml" \
    | sed -E 's/^(\s*POSTGRES_PASSWORD:).*/\1 <redacted>/'
  echo "--- jwt-secret (dry-run, nilai sensitif disamarkan) ---"
  render "$REPO_ROOT/k3s/secrets/jwt-secret.template.yaml" \
    | sed -E 's/^(\s*JWT_SECRET:).*/\1 <redacted>/'
  echo "--- rabbitmq-auth (dry-run, nilai sensitif disamarkan) ---"
  render "$REPO_ROOT/k3s/secrets/rabbitmq.template.yaml" \
    | sed -E 's/^(\s*(RABBITMQ_DEFAULT_USER|RABBITMQ_DEFAULT_PASS|AMQP_URL):).*/\1 <redacted>/'
  echo "(dry-run: tidak ada yang di-apply)"
  exit 0
fi

$KUBECTL get namespace ecomm >/dev/null 2>&1 \
  || $KUBECTL apply -f "$REPO_ROOT/k3s/namespace.yaml"

render "$REPO_ROOT/k3s/secrets/product-s3.template.yaml" | $KUBECTL apply -f -
render "$REPO_ROOT/k3s/secrets/postgres.template.yaml" | $KUBECTL apply -f -
render "$REPO_ROOT/k3s/secrets/jwt-secret.template.yaml" | $KUBECTL apply -f -
render "$REPO_ROOT/k3s/secrets/rabbitmq.template.yaml" | $KUBECTL apply -f -

echo "Secret terpasang (panjang byte, nilai disembunyikan):"
$KUBECTL describe secret -n ecomm product-s3 | grep -E '^(Name|Namespace)' || true
$KUBECTL get secret -n ecomm product-s3 postgres-auth -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null || \
  $KUBECTL get secret -n ecomm product-s3 postgres-auth
echo "OK: secret per-node aktif. Mulai ulang Deployment bila baru pertama kali (lihat docs/secrets.md)."
