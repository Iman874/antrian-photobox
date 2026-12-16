#!/usr/bin/env bash
# Provision vhost nginx dan sertifikat HTTPS Let's Encrypt untuk Antrian Photobox.
# Dijalankan oleh workflow GitHub Actions setelah aplikasi sehat, atau manual di server.
#
# Idempotent: vhost hanya ditulis bila belum ada, sertifikat hanya diterbitkan bila
# belum ada. Aman dijalankan berulang tanpa menyentuh vhost lain di box yang sama.
#
# Variabel lingkungan:
#   DOMAIN     (wajib) domain publik, contoh antrian.photobox.monoframe.id
#   APP_PORT   (opsional) port aplikasi, default 3000
#   SSL_EMAIL  (opsional) email pendaftaran certbot; tanpa email memakai email-less account
#
# Kode keluar: 0 vhost+HTTPS siap, 1 gagal (konflik server_name, nginx gagal, atau HTTPS tidak sehat).
set -euo pipefail

DOMAIN="${DOMAIN:?DOMAIN wajib diisi}"
APP_PORT="${APP_PORT:-3000}"
SSL_EMAIL="${SSL_EMAIL:-}"

export PATH="$PATH:/usr/local/bin:/usr/bin:/bin:/snap/bin"

NGINX_SITE="/etc/nginx/sites-available/$DOMAIN"
NGINX_LINK="/etc/nginx/sites-enabled/$DOMAIN"
CERT="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"

changed=0

if ! command -v nginx >/dev/null; then
    echo "[https] nginx belum terpasang, memasang nginx + certbot"
    apt-get update -qq
    apt-get install -y -qq nginx certbot python3-certbot-nginx
    changed=1
fi

# Vhost lain dengan server_name sama membuat nginx menolak reload
# (conflicting server name). Periksa sebelum menulis apa pun.
conflict=$(grep -rlF "$DOMAIN" /etc/nginx/sites-enabled /etc/nginx/conf.d 2>/dev/null \
    | grep -vF "$NGINX_SITE" || true)
if [ -n "$conflict" ]; then
    echo "[https] GAGAL: $DOMAIN sudah dirujuk berkas nginx lain: $conflict" >&2
    echo "[https] Hapus/ubah vhost itu dulu; skrip ini tidak menimpa vhost lain." >&2
    exit 1
fi

if [ ! -f "$NGINX_SITE" ]; then
    echo "[https] menulis vhost $NGINX_SITE"
    cat > "$NGINX_SITE" <<NGINX
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    access_log /var/log/nginx/$DOMAIN.access.log;
    error_log  /var/log/nginx/$DOMAIN.error.log;

    location / {
        proxy_pass http://127.0.0.1:$APP_PORT;
        proxy_http_version 1.1;

        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        # SSE: pola WebSocket (Connection upgrade) tidak dipakai di sini
        proxy_set_header Connection '';
        proxy_buffering off;
        proxy_cache off;
        chunked_transfer_encoding on;
        gzip off;

        # Lebih panjang dari heartbeat 30 detik di src/services/sse.js
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
    }
}
NGINX
    changed=1
fi

if [ ! -e "$NGINX_LINK" ]; then
    ln -s "$NGINX_SITE" "$NGINX_LINK"
    changed=1
fi

if [ "$changed" -eq 1 ]; then
    echo "[https] nginx -t lalu reload"
    nginx -t
    systemctl reload nginx
fi

if [ ! -f "$CERT" ] || ! grep -q 'listen 443' "$NGINX_SITE" 2>/dev/null; then
    # Dua kondisi: belum ada sertifikat (terbitkan baru), atau sertifikat sudah ada
    # tapi vhost baru dibuat ulang tanpa blok 443 (certbot memasangnya ke vhost).
    echo "[https] memasang/menyegarkan sertifikat untuk $DOMAIN"
    certbot_args=(--nginx -d "$DOMAIN" --non-interactive --agree-tos --redirect)
    if [ -n "$SSL_EMAIL" ]; then
        certbot_args+=(-m "$SSL_EMAIL")
    else
        certbot_args+=(--register-unsafely-without-email)
    fi
    certbot "${certbot_args[@]}"
else
    echo "[https] sertifikat dan blok 443 sudah ada: $CERT"
fi

systemctl is-enabled --quiet certbot.timer 2>/dev/null \
    || systemctl enable --now certbot.timer 2>/dev/null \
    || echo "[https] peringatan: certbot.timer tidak bisa diaktifkan"

code=$(curl -s -o /dev/null -w '%{http_code}' "https://$DOMAIN/" || true)
echo "[https] https://$DOMAIN -> HTTP $code"
case "$code" in
    200|301|302) ;;
    *) echo "[https] GAGAL: HTTPS $DOMAIN tidak sehat (HTTP $code)" >&2; exit 1 ;;
esac
