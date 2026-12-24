#!/usr/bin/env bash
# Dijalankan DI SERVER oleh workflow GitHub Actions (.github/workflows/deploy.yml)
# setelah rsync kode selesai. Tugasnya: pasang dependency produksi, pastikan
# autostart reboot, reload PM2, lalu memastikan aplikasi menjawab HTTP 200.
#
# Urutan penting: autostart dan urutan start terhadap database dipasang SEBELUM
# aplikasi start. pm2 startup memicu churn pada daemon PM2 (enable unit systemd,
# kadang restart daemon), sehingga menjalankannya setelah aplikasi hidup
# memperpendek jendela kesehatan aplikasi.
#
# Variabel lingkungan:
#   APP_DIR   (wajib) folder aplikasi di server
#   APP_NAME  (opsional) nama proses PM2, default antrian-photobox
#   APP_PORT  (opsional) port aplikasi, default 3000
#   HEALTH_TIMEOUT (opsional) detik menunggu aplikasi sehat, default 90
#
# Kode keluar: 0 sukses dan sehat, 1 dependency/PM2 gagal atau aplikasi tidak sehat.
set -euo pipefail

APP_DIR="${APP_DIR:?APP_DIR wajib diisi}"
APP_NAME="${APP_NAME:-antrian-photobox}"
APP_PORT="${APP_PORT:-3000}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-90}"

# Shell non-interaktif SSH sering tidak memuat PATH lengkap milik root
# (pm2 biasanya dipasang lewat nvm di ~/.nvm).
export PATH="$PATH:/usr/local/bin:/usr/bin:/bin:$HOME/.nvm/current/bin"
if ! command -v pm2 >/dev/null; then
    for candidate in "$HOME"/.nvm/versions/node/*/bin; do
        [ -x "$candidate/pm2" ] && export PATH="$candidate:$PATH"
    done
fi
command -v pm2 >/dev/null || { echo "[deploy] GAGAL: pm2 tidak ditemukan di PATH" >&2; exit 1; }
command -v npm >/dev/null || { echo "[deploy] GAGAL: npm tidak ditemukan di PATH" >&2; exit 1; }

PM2_USER=$(id -un)
PM2_UNIT="pm2-$PM2_USER"

# Memasang unit systemd pm2 lewat `pm2 startup`.
#
# Perilaku pm2 7.x yang terukur di server: saat dijalankan sebagai root, pm2
# menulis unit dan menjalankan `systemctl enable` SENDIRI, lalu tidak mencetak
# baris `sudo` apa pun. Saat dijalankan sebagai non-root, pm2 mencetak satu baris
# `sudo ... pm2 startup ...` yang harus dieksekusi manual. Karena itu keluaran
# pm2 tidak boleh di-grep dengan pola tertentu: jalankan perintahnya, lalu
# putuskan lewat `systemctl is-enabled`.
ensure_pm2_autostart() {
    local output startup_cmd
    echo "[deploy] memastikan autostart reboot ($PM2_UNIT)"

    output=$(pm2 startup systemd -u "$PM2_USER" --hp "$HOME" 2>&1 || true)

    if systemctl is-enabled --quiet "$PM2_UNIT" 2>/dev/null; then
        echo "[deploy] $PM2_UNIT enabled"
        return 0
    fi

    # Jalan non-root: eksekusi perintah sudo yang diminta pm2, bila ada.
    startup_cmd=$(printf '%s\n' "$output" | grep -E '^sudo .*pm2 startup' | head -1 || true)
    if [ -n "$startup_cmd" ]; then
        echo "[deploy] menjalankan: ${startup_cmd#sudo }"
        eval "${startup_cmd#sudo }" || true
    fi

    if systemctl is-enabled --quiet "$PM2_UNIT" 2>/dev/null; then
        echo "[deploy] $PM2_UNIT enabled"
        return 0
    fi

    echo "[deploy] GAGAL: $PM2_UNIT belum enabled setelah pm2 startup" >&2
    printf '%s\n' "$output" >&2
    return 1
}

# Mengurutkan pm2-root setelah unit database agar saat boot aplikasi tidak
# start sebelum MySQL/MariaDB siap. Drop-in ditulis ulang tiap deploy sehingga
# tetap ada meski pm2 startup membuat ulang unit.
ensure_database_ordering() {
    local unit units=() dropin_dir
    for unit in mysql.service mariadb.service; do
        if systemctl cat "$unit" >/dev/null 2>&1; then
            units+=("$unit")
        fi
    done

    if [ "${#units[@]}" -eq 0 ]; then
        echo "[deploy] unit mysql/mariadb tidak ditemukan, urutan start $PM2_UNIT dilewati"
        return 0
    fi

    dropin_dir="/etc/systemd/system/${PM2_UNIT}.service.d"
    install -d -m 755 "$dropin_dir"
    cat > "$dropin_dir/10-after-database.conf" <<EOF
# Dipasang deploy-remote.sh: $PM2_UNIT harus mulai setelah database siap
[Unit]
After=${units[*]}
Wants=${units[*]}
EOF
    systemctl daemon-reload
    echo "[deploy] $PM2_UNIT diurutkan setelah: ${units[*]}"
}

health_code() {
    curl -s -o /dev/null -w '%{http_code}' \
        "http://127.0.0.1:$APP_PORT/api/stats/Studio%20Utama" 2>/dev/null || true
}

cd "$APP_DIR"

echo "[deploy] npm ci --omit=dev"
npm ci --omit=dev

ensure_pm2_autostart

if [ "$(id -u)" -eq 0 ]; then
    ensure_database_ordering
else
    echo "[deploy] bukan root: drop-in urutan database untuk $PM2_UNIT tidak dipasang" >&2
fi

echo "[deploy] reload PM2 ($APP_NAME)"
pm2 startOrReload ecosystem.config.js --env production
pm2 save

echo "[deploy] menunggu aplikasi sehat di 127.0.0.1:$APP_PORT (maks ${HEALTH_TIMEOUT}s)"
elapsed=0
while [ "$elapsed" -lt "$HEALTH_TIMEOUT" ]; do
    code=$(health_code)
    if [ "$code" = "200" ]; then
        echo "[deploy] aplikasi sehat: HTTP 200 setelah ${elapsed}s"
        exit 0
    fi
    sleep 2
    elapsed=$((elapsed + 2))
done

echo "[deploy] GAGAL: aplikasi tidak menjawab HTTP 200 setelah ${HEALTH_TIMEOUT}s" >&2
echo "[deploy] diagnostik: status akhir HTTP $(health_code)" >&2
pm2 describe "$APP_NAME" 2>&1 | grep -E 'status|restarts|uptime|exec cwd|script path|error log' >&2 || true
echo "[deploy] 40 baris log terakhir:" >&2
pm2 logs "$APP_NAME" --lines 40 --nostream 2>&1 | tail -40 >&2 || true
exit 1
