#!/usr/bin/env bash
# Memasang prasyarat runtime di server: Node.js LTS, PM2, rsync, nginx, certbot.
# Dijalankan workflow GitHub Actions sebelum deploy, atau manual di server.
#
# Idempotent: paket yang sudah memenuhi syarat dilewati. Tidak menyentuh firewall,
# database, maupun vhost nginx yang sudah ada.
#
# Variabel lingkungan:
#   NODE_MAJOR  (opsional) versi mayor Node.js, default 20
#
# Kode keluar: 0 semua prasyarat siap, 1 ada yang gagal dipasang.
set -euo pipefail

NODE_MAJOR="${NODE_MAJOR:-20}"
export PATH="$PATH:/usr/local/bin:/usr/bin:/bin:/snap/bin"

changed=0

missing_pkgs=()
for pkg in curl ca-certificates rsync nginx certbot python3-certbot-nginx; do
    dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed" || missing_pkgs+=("$pkg")
done

if [ "${#missing_pkgs[@]}" -gt 0 ]; then
    echo "[setup] memasang paket: ${missing_pkgs[*]}"
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing_pkgs[@]}"
    changed=1
fi

node_ok=0
if command -v node >/dev/null; then
    current=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
    if [ "$current" -ge "$NODE_MAJOR" ]; then
        node_ok=1
        echo "[setup] Node.js $(node -v) sudah memenuhi"
    fi
fi

if [ "$node_ok" -eq 0 ]; then
    echo "[setup] memasang Node.js $NODE_MAJOR dari NodeSource"
    curl -fsSL "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" | bash -
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nodejs
    changed=1
fi

if ! command -v pm2 >/dev/null; then
    echo "[setup] memasang PM2 global"
    npm install -g pm2
    changed=1
else
    echo "[setup] PM2 $(pm2 -v 2>/dev/null || echo '?') sudah ada"
fi

if [ "$changed" -eq 1 ]; then
    echo "[setup] menyegarkan cache systemd (paket baru)"
    systemctl daemon-reload || true
fi

echo "[setup] versi akhir:"
printf '  node   %s\n' "$(node -v)"
printf '  npm    %s\n' "$(npm -v)"
printf '  pm2    %s\n' "$(pm2 -v 2>/dev/null || echo '?')"
printf '  rsync  %s\n' "$(rsync --version | head -1)"
printf '  nginx  %s\n' "$(nginx -v 2>&1)"
printf '  certbot %s\n' "$(certbot --version 2>&1)"
