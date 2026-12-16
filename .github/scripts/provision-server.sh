#!/usr/bin/env bash
# Memasang prasyarat runtime di server: Node.js, npm, PM2, rsync.
# Dijalankan workflow GitHub Actions sebelum deploy, atau manual di server.
#
# Node dipasang dari tarball resmi nodejs.org ke /usr/local, BUKAN lewat apt.
# Alasan (terukur di server 103.123.62.39, 2026-12-17): apt/NodeSource macet
# permanen saat unpack paket nodejs (dpkg-deb zombie, /proc/<pid>/io tidak
# bergerak) sehingga paket nodejs distro tertinggal half-installed.
#
# nginx dan certbot sengaja TIDAK dipasang di sini; keduanya sudah ada di server
# dan vhost-nya diurus provision-https.sh. Bila belum ada, apt dipakai dengan
# needrestart dimatikan.
#
# Idempotent. Kode keluar: 0 siap, 1 gagal.
set -euo pipefail

NODE_MAJOR="${NODE_MAJOR:-20}"
MIN_NODE_MAJOR=18
export PATH="/usr/local/bin:$PATH:/usr/bin:/bin:/snap/bin"

node_major() {
    command -v node >/dev/null || { echo 0; return; }
    node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0
}

install_node_tarball() {
    local arch narch version url
    arch=$(uname -m)
    case "$arch" in
        x86_64)  narch=x64 ;;
        aarch64) narch=arm64 ;;
        *) echo "[setup] GAGAL: arsitektur tidak didukung: $arch" >&2; return 1 ;;
    esac

    # SHASUMS256.txt memuat nama berkas yang sudah final per rilis.
    version=$(curl -fsSL "https://nodejs.org/dist/latest-v${NODE_MAJOR}.x/SHASUMS256.txt" \
        | grep -o "node-v[0-9.]*-linux-${narch}\.tar\.xz" | head -1)
    [ -n "$version" ] || { echo "[setup] GAGAL: tidak menemukan tarball Node ${NODE_MAJOR}.x untuk $narch" >&2; return 1; }

    url="https://nodejs.org/dist/latest-v${NODE_MAJOR}.x/$version"
    echo "[setup] mengunduh $url"
    curl -fsSL "$url" -o /tmp/nodejs.tar.xz
    tar -xJf /tmp/nodejs.tar.xz -C /usr/local --strip-components=1 \
        --exclude='CHANGELOG.md' --exclude='LICENSE' --exclude='README.md'
    rm -f /tmp/nodejs.tar.xz
    hash -r
}

if [ "$(node_major)" -lt "$MIN_NODE_MAJOR" ]; then
    install_node_tarball
fi

if ! command -v npm >/dev/null; then
    echo "[setup] GAGAL: npm tidak ada setelah pemasangan Node" >&2
    exit 1
fi

if [ "$(node_major)" -lt "$MIN_NODE_MAJOR" ]; then
    echo "[setup] GAGAL: Node.js $(node -v 2>/dev/null || echo 'tidak ada') di bawah v$MIN_NODE_MAJOR" >&2
    exit 1
fi

if ! command -v pm2 >/dev/null; then
    echo "[setup] memasang PM2 global"
    npm install -g pm2
else
    echo "[setup] PM2 $(pm2 -v 2>/dev/null || echo '?') sudah ada"
fi

# Log PM2 tumbuh tanpa batas bila rotate tidak diatur. 10 MB per berkas dan
# 5 arsip cukup untuk aplikasi ini dan mencegah disk penuh di box bersama.
if ! pm2 ls 2>/dev/null | grep -q pm2-logrotate; then
    echo "[setup] memasang pm2-logrotate"
    pm2 install pm2-logrotate >/dev/null
    pm2 set pm2-logrotate:max_size 10M >/dev/null
    pm2 set pm2-logrotate:retain 5 >/dev/null
    pm2 set pm2-logrotate:compress true >/dev/null
else
    echo "[setup] pm2-logrotate sudah terpasang"
fi

# Paket yang tidak bisa dihindari lewat apt. needrestart dimatikan karena memindai
# ulang seluruh service di box bersama (nginx + php-fpm) dan lambat.
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_SUSPEND=1
APT_OPTS=(-y -qq -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
if ! command -v rsync >/dev/null; then
    echo "[setup] memasang rsync"
    apt-get update -qq
    apt-get install "${APT_OPTS[@]}" rsync
fi

# Klien mysql dipakai langkah pembuatan database di workflow. Server DB sendiri
# dipasang hanya bila belum ada: box bersama bisa sudah menjalankan MySQL/MariaDB
# untuk aplikasi lain (mis. backend_v4), dan purge di sana akan mematikan layanan
# yang tidak ada hubungannya dengan antrian.
mysql_server_present() {
    systemctl list-unit-files --type=service 2>/dev/null \
        | grep -qE '^(mysql|mariadb)\.service' && return 0
    command -v mysqld >/dev/null || command -v mariadbd >/dev/null
}

if ! mysql_server_present; then
    echo "[setup] MySQL/MariaDB belum ada, memasang mariadb-server"
    apt-get update -qq
    apt-get install "${APT_OPTS[@]}" mariadb-server
    systemctl enable --now mariadb 2>/dev/null || systemctl enable --now mysql
else
    echo "[setup] MySQL/MariaDB sudah terpasang, tidak disentuh"
fi

if ! command -v mysql >/dev/null; then
    echo "[setup] memasang klien mysql"
    apt-get update -qq
    apt-get install "${APT_OPTS[@]}" default-mysql-client || apt-get install "${APT_OPTS[@]}" mysql-client
fi

echo "[setup] versi akhir:"
printf '  node   %s\n' "$(node -v)"
printf '  npm    %s\n' "$(npm -v)"
printf '  pm2    %s\n' "$(pm2 -v 2>/dev/null || echo '?')"
printf '  rsync  %s\n' "$(rsync --version | head -1)"
