#!/usr/bin/env bash
set -Eeuo pipefail

REPO_DIR="${WISATA_REPO_DIR:-/opt/wisata/repo}"
DEPLOY_DIR="/opt/wisata/server"
BIN="/opt/wisata/wisata-api"
SERVICE="wisata-api"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Jalankan skrip ini sebagai root." >&2
  exit 1
fi
if [[ ! -d "$REPO_DIR/.git" ]]; then
  echo "Checkout Git tidak ditemukan: $REPO_DIR" >&2
  exit 1
fi
if [[ ! -d "$DEPLOY_DIR/build/web" ]]; then
  echo "Web aktif tidak ditemukan; deploy dibatalkan agar file web tidak hilang." >&2
  exit 1
fi
command -v dart >/dev/null
command -v curl >/dev/null

git -C "$REPO_DIR" pull --ff-only
git -C "$REPO_DIR" status --short --branch

cd "$REPO_DIR/server"
dart pub get
dart analyze
dart compile exe main.dart -o "$BIN.next"

stamp="$(date -u +%Y%m%d%H%M%S)"
bin_backup="$BIN.previous-$stamp"
web_backup="$DEPLOY_DIR/build/web.previous-$stamp"
web_stage="$DEPLOY_DIR/build/web.next-$stamp"

install -d -m 0755 "$DEPLOY_DIR/build" "$web_stage"
cp -a "$REPO_DIR/deploy/web/." "$web_stage/"
for file in main.dart store.dart camera_logic.dart camera_ai_logic.dart mysql_persistence.dart pubspec.yaml schema.sql; do
  install -m 0644 "$REPO_DIR/server/$file" "$DEPLOY_DIR/$file"
done
cp -p "$BIN" "$bin_backup"

systemctl stop "$SERVICE"
mv -f "$BIN.next" "$BIN"
mv "$DEPLOY_DIR/build/web" "$web_backup"
mv "$web_stage" "$DEPLOY_DIR/build/web"

restore_previous() {
  systemctl stop "$SERVICE" || true
  cp -p "$bin_backup" "$BIN"
  if [[ -d "$web_backup" ]]; then
    failed_web="$DEPLOY_DIR/build/web.failed-$stamp"
    if [[ -d "$DEPLOY_DIR/build/web" ]]; then
      mv "$DEPLOY_DIR/build/web" "$failed_web"
    fi
    mv "$web_backup" "$DEPLOY_DIR/build/web"
  fi
  systemctl start "$SERVICE" || true
}

if ! systemctl start "$SERVICE"; then
  echo "Service gagal start; memulihkan binary dan web sebelumnya." >&2
  restore_previous
  exit 1
fi

healthy=0
for _ in $(seq 1 30); do
  if curl --fail --silent --max-time 2 http://127.0.0.1:8787/api/status >/dev/null; then
    healthy=1
    break
  fi
  sleep 1
done

if [[ "$healthy" -ne 1 ]]; then
  echo "Health check lokal gagal; memulihkan binary dan web sebelumnya." >&2
  restore_previous
  exit 1
fi

echo "API lokal aktif: $(curl --fail --silent http://127.0.0.1:8787/api/status)"
echo "Web dan binary terbaru aktif. Cadangan: $bin_backup dan $web_backup"

# This request must hit the VIGI route and be rejected only because the token
# is deliberately invalid. It creates no camera data.
public_code="$(curl --silent --output /dev/null --write-out '%{http_code}' \
  --max-time 10 --request POST \
  --header 'Content-Type: application/json' \
  --data '{}' \
  'https://nusabiz.web.id/api/camera/alarm/invalid-token' || true)"
if [[ "$public_code" == "403" ]]; then
  echo "Route alarm publik aktif (token uji ditolak sesuai harapan)."
else
  echo "Perhatian: route alarm publik membalas HTTP ${public_code:-gagal}; periksa Cloudflare Tunnel." >&2
fi
