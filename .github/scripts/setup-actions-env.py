#!/usr/bin/env python3
"""Isi secrets, variables, dan environment GitHub Actions untuk Antrian Photobox.

Dipakai sekali saat setup pipeline di .github/workflows/. Script ini idempotent:
membuat yang belum ada dan menimpa yang sudah ada dengan nilai yang sama.

Kebutuhan:
  - Python 3.8+
  - PyNaCl (pip install pynacl), dipakai untuk enkripsi sealed box secrets
  - Token GitHub (fine-grained PAT) dengan izin repo:
      Actions  : Secrets (read/write) dan Variables (read/write)
      Admin    : Administration (read/write) untuk environment
      Contents : Read (membaca public key & daftar repo)

Contoh:
  GITHUB_TOKEN=github_pat_xxx python .github/scripts/setup-actions-env.py
  python .github/scripts/setup-actions-env.py --token github_pat_xxx --db-pass RAHASIA

Nilai awal diambil dari ~/.ssh/id_ed25519 dan .env.production lokal; semua bisa
di-override lewat argumen. Tidak ada nilai secret yang dicetak ke layar.
"""
import argparse
import base64
import json
import os
import sys
import urllib.error
import urllib.request

API_URL = "https://api.github.com"

# Variables non-rahasia.
VARIABLES = {
    "APP_DIR": "/var/www/monobox/antrian-photobox",
    "APP_NAME": "antrian-photobox",
    "APP_PORT": "3000",
    "DOMAIN": "antrian.photobox.monoframe.id",
    "SSL_EMAIL": "rosuliman874@gmail.com",
    "NODE_VERSION": "20",
}


def request(method, path, token, payload=None):
    """Kirim satu request ke REST API GitHub dan kembalikan JSON hasilnya."""
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(
        f"{API_URL}{path}",
        data=data,
        method=method,
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "User-Agent": "antrian-photobox-setup",
            "Content-Type": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(req) as response:
            body = response.read().decode()
            return json.loads(body) if body else None
    except urllib.error.HTTPError as error:
        detail = error.read().decode(errors="replace")
        if error.code in (403, 404):
            raise SystemExit(
                f"GAGAL {method} {path}: HTTP {error.code}. "
                "Token tidak punya izin yang dibutuhkan (lihat docstring script ini).\n"
                f"Detail: {detail}"
            ) from error
        raise SystemExit(f"GAGAL {method} {path}: HTTP {error.code} {detail}") from error


def read_env_file(path):
    """Baca KEY=VALUE sederhana dari file .env; tanda kutip tunggal/ganda dibuang."""
    values = {}
    if not os.path.exists(path):
        return values
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            value = value.strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            values[key.strip()] = value
    return values


def set_variables(repo, token):
    """Buat/perbarui semua repository variables (POST bila baru, PATCH bila sudah ada)."""
    listing = request("GET", f"/repos/{repo}/actions/variables", token) or {}
    existing = {item["name"] for item in listing.get("variables", [])}
    for name, value in VARIABLES.items():
        payload = {"name": name, "value": value}
        if name in existing:
            request("PATCH", f"/repos/{repo}/actions/variables/{name}", token, payload)
        else:
            request("POST", f"/repos/{repo}/actions/variables", token, payload)
        print(f"  variable {name} = {value}")


def set_secrets(repo, token, secrets):
    """Enkripsi lalu simpan semua secrets dengan public key repo."""
    from nacl.public import PublicKey, SealedBox

    key_info = request("GET", f"/repos/{repo}/actions/secrets/public-key", token)
    sealed_box = SealedBox(PublicKey(base64.b64decode(key_info["key"])))
    for name, value in secrets.items():
        if not value:
            print(f"  LEWATI secret {name}: nilainya kosong")
            continue
        encrypted = base64.b64encode(sealed_box.encrypt(value.encode())).decode()
        request("PUT", f"/repos/{repo}/actions/secrets/{name}", token,
                {"encrypted_value": encrypted, "key_id": key_info["key_id"]})
        print(f"  secret {name} tersimpan")


def ensure_environment(repo, token, name="production"):
    """Buat environment production bila belum ada (tanpa protection rules)."""
    request("PUT", f"/repos/{repo}/environments/{name}", token, {"wait_timer": 0})
    print(f"  environment {name} siap")


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--token", default=os.environ.get("GITHUB_TOKEN"),
                        help="token GitHub (default: env GITHUB_TOKEN)")
    parser.add_argument("--repo", default="Iman874/antrian-photobox",
                        help="owner/nama repo (default: Iman874/antrian-photobox)")
    parser.add_argument("--ssh-key", default=os.path.expanduser("~/.ssh/id_ed25519"),
                        help="private key SSH untuk deploy (default: ~/.ssh/id_ed25519)")
    parser.add_argument("--env-file", default=".env.production",
                        help="sumber nilai DB_* (default: .env.production)")
    parser.add_argument("--ssh-host", default="103.123.62.39")
    parser.add_argument("--ssh-user", default="root")
    parser.add_argument("--ssh-port", default="22")
    parser.add_argument("--db-pass", default=None,
                        help="override DB_PASS (default: baca dari --env-file)")
    args = parser.parse_args()

    if not args.token:
        raise SystemExit("Token kosong. Isi env GITHUB_TOKEN atau pakai --token.")
    if not os.path.exists(args.ssh_key):
        raise SystemExit(f"Private key SSH tidak ditemukan: {args.ssh_key}")

    with open(args.ssh_key, encoding="utf-8") as handle:
        ssh_private_key = handle.read()

    env_values = read_env_file(args.env_file)
    secrets = {
        "SSH_HOST": args.ssh_host,
        "SSH_USER": args.ssh_user,
        "SSH_PORT": args.ssh_port,
        "SSH_PRIVATE_KEY": ssh_private_key,
        "DB_HOST": env_values.get("DB_HOST", "localhost"),
        "DB_PORT": env_values.get("DB_PORT", "3306"),
        "DB_USER": env_values.get("DB_USER", ""),
        "DB_PASS": args.db_pass if args.db_pass is not None else env_values.get("DB_PASS", ""),
        "DB_NAME": env_values.get("DB_NAME", ""),
    }

    print(f"Repo: {args.repo}")
    print("Variables:")
    set_variables(args.repo, args.token)
    print("Secrets:")
    set_secrets(args.repo, args.token, secrets)
    print("Environment:")
    ensure_environment(args.repo, args.token)
    print("Selesai. Cek di Settings > Secrets and variables > Actions.")


if __name__ == "__main__":
    sys.exit(main())
