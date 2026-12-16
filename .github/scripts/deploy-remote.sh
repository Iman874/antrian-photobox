#!/usr/bin/env bash
# Dijalankan DI SERVER oleh workflow GitHub Actions (.github/workflows/deploy.yml)
# setelah rsync kode selesai. Tugasnya: pasang dependency produksi, reload PM2,
# lalu memastikan aplikasi benar-benar menjawab HTTP 200.
#
# Variabel lingkungan:
#   APP_DIR   (wajib) folder aplikasi di server
#   APP_NAME  (opsional) nama proses PM2, default antrian-photobox
#   APP_PORT  (opsional) port aplikasi, default 3000
#
# Kode keluar: 0 sukses dan sehat, 1 dependency/PM2 gagal atau aplikasi tidak sehat.
set -euo pipefail

APP_DIR="${APP_DIR:?APP_DIR wajib diisi}"
APP_NAME="${APP_NAME:-antrian-photobox}"
APP_PORT="${APP_PORT:-3000}"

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

cd "$APP_DIR"

echo "[deploy] npm ci --omit=dev"
npm ci --omit=dev

echo "[deploy] reload PM2 ($APP_NAME)"
pm2 startOrReload ecosystem.config.js --env production
pm2 save

# Autostart setelah reboot. pm2 startup menulis unit systemd dan hanya perlu
# dipasang sekali, tetapi menjalankannya tiap deploy aman (idempotent): pm2
# mendeteksi unit yang sudah benar lalu tidak menulis ulang. Tanpa ini server
# yang reboot membuat aplikasi mati sampai ada yang login dan start manual.
echo "[deploy] memastikan autostart systemd (pm2 startup)"
startup_cmd=$(pm2 startup systemd -u "$(id -un)" --hp "$HOME" 2>&1 | grep -E '^sudo (env PATH=.* )?[^ ]*pm2 startup' | head -1 || true)
if [ -n "$startup_cmd" ]; then
    echo "[deploy] menjalankan perintah startup: $startup_cmd"
    eval "${startup_cmd#sudo }" || { echo "[deploy] GAGAL: pm2 startup gagal dijalankan" >&2; exit 1; }
else
    echo "[deploy] unit systemd pm2 sudah benar"
fi
service_name="pm2-$(id -un)"
if systemctl is-enabled --quiet "$service_name" 2>/dev/null; then
    echo "[deploy] $service_name enabled"
else
    echo "[deploy] peringatan: $service_name tidak enabled, autostart reboot tidak aktif" >&2
fi

echo "[deploy] menunggu aplikasi sehat di 127.0.0.1:$APP_PORT"
for _ in $(seq 1 30); do
    code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$APP_PORT/api/stats/Studio%20Utama" || true)
    if [ "$code" = "200" ]; then
        echo "[deploy] aplikasi sehat: HTTP 200"
        exit 0
    fi
    sleep 2
done

echo "[deploy] GAGAL: aplikasi tidak menjawab HTTP 200 setelah 60 detik" >&2
pm2 logs "$APP_NAME" --lines 40 --nostream || true
exit 1
