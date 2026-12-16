#!/usr/bin/env bash
# Membuat database dan user MySQL/MariaDB dari nilai .env di server.
# Dijalankan workflow GitHub Actions sebelum aplikasi start.
#
# Idempotent: CREATE DATABASE/USER IF NOT EXISTS, GRANT bisa diulang, lalu
# ALTER USER menyamakan password bila .env berubah. Skema tabel TIDAK dibuat di
# sini - itu tugas initDB() aplikasi (src/config/db.js) saat start.
#
# Variabel lingkungan:
#   APP_DIR   (wajib) folder aplikasi yang berisi .env
#
# Kode keluar: 0 DB+user siap, 1 gagal.
set -euo pipefail

APP_DIR="${APP_DIR:?APP_DIR wajib diisi}"
ENV_FILE="$APP_DIR/.env"

[ -f "$ENV_FILE" ] || { echo "[db] GAGAL: $ENV_FILE tidak ada" >&2; exit 1; }

# Baca hanya nilai yang dipakai; nilai yang dikutip dibuka kutipnya.
read_env() {
    sed -n "s/^$1=//p" "$ENV_FILE" | tail -1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

DB_HOST=$(read_env DB_HOST)
DB_PORT=$(read_env DB_PORT)
DB_USER=$(read_env DB_USER)
DB_PASS=$(read_env DB_PASS)
DB_NAME=$(read_env DB_NAME)
DB_HOST="${DB_HOST:-localhost}"
DB_PORT="${DB_PORT:-3306}"

[ -n "$DB_USER" ] && [ -n "$DB_NAME" ] || { echo "[db] GAGAL: DB_USER/DB_NAME kosong di .env" >&2; exit 1; }

# Koneksi admin: socket root tanpa password bila tersedia, kalau tidak lewat TCP root.
admin_mysql() {
    if mysql --protocol=socket -u root -e 'SELECT 1' >/dev/null 2>&1; then
        mysql --protocol=socket -u root "$@"
    elif [ -n "${MYSQL_ROOT_PASSWORD:-}" ]; then
        MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql --protocol=tcp -h "$DB_HOST" -P "$DB_PORT" -u root "$@"
    else
        echo "[db] GAGAL: tidak bisa login sebagai root MySQL (socket ditolak, MYSQL_ROOT_PASSWORD kosong)" >&2
        return 1
    fi
}

# Password di-escape untuk literal SQL (backslash dan kutip tunggal).
escaped_pass=$(printf '%s' "$DB_PASS" | sed -e 's/\\/\\\\/g' -e "s/'/''/g")

echo "[db] membuat database $DB_NAME bila belum ada"
admin_mysql <<SQL
CREATE DATABASE IF NOT EXISTS \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '$DB_USER'@'localhost' IDENTIFIED BY '$escaped_pass';
CREATE USER IF NOT EXISTS '$DB_USER'@'127.0.0.1' IDENTIFIED BY '$escaped_pass';
ALTER USER '$DB_USER'@'localhost' IDENTIFIED BY '$escaped_pass';
ALTER USER '$DB_USER'@'127.0.0.1' IDENTIFIED BY '$escaped_pass';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'localhost';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'127.0.0.1';
FLUSH PRIVILEGES;
SQL

echo "[db] menguji login aplikasi sebagai $DB_USER"
MYSQL_PWD="$DB_PASS" mysql --protocol=tcp -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -D "$DB_NAME" \
    -e 'SELECT 1' >/dev/null
echo "[db] database dan user siap"
