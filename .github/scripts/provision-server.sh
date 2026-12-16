#!/usr/bin/env bash
# Memasang prasyarat runtime di server: Node.js, npm, PM2, rsync, nginx, certbot.
# Dijalankan workflow GitHub Actions sebelum deploy, atau manual di server.
#
# Idempotent: bagian yang sudah memenuhi syarat dilewati. Tidak menyentuh firewall,
# database, maupun vhost nginx yang sudah ada.
#
# Strategi Node: coba NodeSource (memberi npm sekaligus). Bila gagal, pakai paket
# distro `nodejs` + `npm`. Aplikasi ini hanya butuh Node >= 18 (lihat AGENTS.md).
#
# Variabel lingkungan:
#   NODE_MAJOR  (opsional) versi mayor yang diinginkan, default 20
#
# Kode keluar: 0 semua prasyarat siap, 1 ada yang gagal dipasang.
set -euo pipefail

NODE_MAJOR="${NODE_MAJOR:-20}"
MIN_NODE_MAJOR=18
export PATH="$PATH:/usr/local/bin:/usr/bin:/bin:/snap/bin"
export DEBIAN_FRONTEND=noninteractive
# needrestart di Ubuntu memindai ulang seluruh service setelah apt dan di box
# bersama (nginx + php-fpm backend_v4) langkah itu butuh menit. Deploy tidak butuh
# itu; service penting direstart eksplisit oleh langkah lain.
export NEEDRESTART_SUSPEND=1
APT_OPTS=(-y -qq -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

node_major() {
    command -v node >/dev/null || { echo 0; return; }
    node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0
}

# Paket dasar sistem. Dipasang sekaligus agar apt hanya menghitung sekali.
base_pkgs=()
for pkg in curl ca-certificates gnupg rsync nginx certbot python3-certbot-nginx; do
    dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed" || base_pkgs+=("$pkg")
done
if [ "${#base_pkgs[@]}" -gt 0 ]; then
    echo "[setup] memasang paket dasar: ${base_pkgs[*]}"
    apt-get update -qq
    apt-get install "${APT_OPTS[@]}" "${base_pkgs[@]}"
fi

if [ "$(node_major)" -lt "$NODE_MAJOR" ]; then
    echo "[setup] mencoba NodeSource untuk Node.js $NODE_MAJOR"
    if curl -fsSL "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" -o /tmp/nodesource_setup.sh \
        && bash /tmp/nodesource_setup.sh \
        && apt-get install "${APT_OPTS[@]}" nodejs; then
        echo "[setup] NodeSource terpasang"
    else
        echo "[setup] NodeSource gagal, memakai paket distro"
        apt-get install "${APT_OPTS[@]}" nodejs npm
    fi
fi

# npm kadang tidak ikut paket nodejs (mis. saat node dipasang sebelum NodeSource).
if ! command -v npm >/dev/null; then
    echo "[setup] npm belum ada, memasang paket npm"
    apt-get install "${APT_OPTS[@]}" npm
fi

if [ "$(node_major)" -lt "$MIN_NODE_MAJOR" ]; then
    echo "[setup] GAGAL: Node.js $(node -v 2>/dev/null || echo 'tidak ada') di bawah batas minimum v$MIN_NODE_MAJOR" >&2
    exit 1
fi

if ! command -v pm2 >/dev/null; then
    echo "[setup] memasang PM2 global"
    npm install -g pm2
else
    echo "[setup] PM2 $(pm2 -v 2>/dev/null || echo '?') sudah ada"
fi

echo "[setup] versi akhir:"
printf '  node    %s\n' "$(node -v)"
printf '  npm     %s\n' "$(npm -v)"
printf '  pm2     %s\n' "$(pm2 -v 2>/dev/null || echo '?')"
printf '  rsync   %s\n' "$(rsync --version | head -1)"
printf '  nginx   %s\n' "$(nginx -v 2>&1)"
printf '  certbot %s\n' "$(certbot --version 2>&1)"
