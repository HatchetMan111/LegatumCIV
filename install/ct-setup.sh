#!/usr/bin/env bash
# Legatum – In-Container-Setup.
# Wird vom Host-Installer (legatum.sh) mit @@TOKEN@@-Platzhaltern versehen,
# per "pct push" in den Container gebracht und dort ausgeführt.
# Läuft in einem Debian-LXC als root. Startet neu => idempotent (Marker-Datei).

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
# pct exec liefert ein minimales Environment — PATH und HOME explizit setzen,
# damit Tools in /usr/local/bin (wasm-pack) und ~/.cargo/bin (cargo) gefunden werden
export HOME="${HOME:-/root}"
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${HOME}/.cargo/bin"

PORT="@@PORT@@"
VERSION="@@VERSION@@"
WEBP="@@WEBP@@"
NO_OPT="@@NO_OPT@@"
CORES="@@CORES@@"
FORCE_BUILD="${FORCE_BUILD:-0}"
SRC="/opt/legatum/src"
WEB="/var/www/legatum"
LOG="/var/log/legatum-install.log"
LEGATUM_GIT="https://github.com/samcorcos/legatum"
WASM_PACK_VER="0.15.0"
WASM_PACK_URL="https://github.com/rustwasm/wasm-pack/releases/download/v${WASM_PACK_VER}/wasm-pack-v${WASM_PACK_VER}-x86_64-unknown-linux-musl.tar.gz"
# Fallback-CSP (Upstream _headers, Relay-Anteil entfernt) – genutzt, falls _headers fehlt
CSP_FALLBACK="default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; connect-src 'self' blob:; object-src 'none'; base-uri 'self'; form-action 'none'; frame-ancestors 'none'"

# Volle Fehlerkette: Log-Datei + bei Fehler Befehl/Zeile/Exit-Code + Log-Auszug
exec > >(tee -a "$LOG") 2>&1
ct_err() {
    local rc=$?
    echo
    echo "=== FEHLER: Exit-Code $rc, Zeile ${BASH_LINENO[0]:-?}: $BASH_COMMAND ==="
    echo "--- letzte 40 Zeilen von $LOG ---"
    tail -n 40 "$LOG" || true
    exit "$rc"
}
trap ct_err ERR

msg() { printf '\n\033[1;36m▶ %s\033[0m\n' "$*"; }

msg "1/8 Systempakete (nginx, git, curl, rsync, build-essential für den WASM-Build)"
apt-get update -qq
apt-get install -y --no-install-recommends nginx git curl ca-certificates rsync build-essential

msg "2/8 Node.js 22"
if ! command -v node >/dev/null 2>&1 || [ "$(node -v | grep -oP '^v\K[0-9]+' | head -1)" -lt 22 ]; then
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash - >/dev/null
    apt-get install -y nodejs
fi
node -v

msg "3/8 Rust-Toolchain 1.98.1 (rustup) + wasm32-Target"
if ! command -v cargo >/dev/null 2>&1; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal \
        --default-toolchain 1.98.1 --target wasm32-unknown-unknown --no-modify-path
fi
if [ -f "$HOME/.cargo/env" ]; then
    . "$HOME/.cargo/env"
fi
cargo --version

msg "4/8 wasm-pack ${WASM_PACK_VER}"
if ! command -v wasm-pack >/dev/null 2>&1; then
    # Download in Datei (statt Pipe): Größe + Archiv-Integrität sind prüfbar
    curl -fsSL "$WASM_PACK_URL" -o /tmp/wasm-pack.tgz
    echo "wasm-pack-Tarball: $(wc -c < /tmp/wasm-pack.tgz) Bytes"
    tar tzf /tmp/wasm-pack.tgz >/dev/null
    tar xzf /tmp/wasm-pack.tgz -C /usr/local/bin --strip-components=1
    rm -f /tmp/wasm-pack.tgz
    hash -r
fi
wasm-pack --version

msg "5/8 Legatum-Quellcode auschecken ($VERSION)"
if [ ! -d "$SRC/.git" ]; then
    git clone "$LEGATUM_GIT" "$SRC"
fi
cd "$SRC"
git fetch --all --prune -q
git checkout --force "$VERSION"

build_needed=1
if [ -f "$WEB/.legatum-ref" ] && [ "$(cat "$WEB/.legatum-ref")" = "$VERSION" ] \
   && [ -f "$WEB/index.html" ] && [ "$FORCE_BUILD" != "1" ]; then
    build_needed=0
fi

if [ "$build_needed" = "1" ]; then
    # RAM-abhängige Parallelität: jeder rustc-Prozess kann ~2 GB fassen (SIGKILL=OOM-Gefahr);
    # bei <4 GB RAM seriell bauen, sonst alle Kerne nutzen
    mem_mb="$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo)"
    build_jobs="$CORES"
    [ "$mem_mb" -ge 4096 ] || build_jobs=1
    msg "6/8 WASM-Engine bauen (RAM ${mem_mb} MB → ${build_jobs} Job(s), ~10–25 min)..."
    free -m | head -2
    CARGO_BUILD_JOBS="$build_jobs" LEGATUM_WASM_NO_OPT="$NO_OPT" scripts/build-wasm.sh
    msg "     Web-UI bauen (Vite, Relay=none, WebP=$WEBP)..."
    LEGATUM_RELAY_URL=none LEGATUM_WEBP="$WEBP" scripts/build-web.sh --skip-wasm
    msg "     Deploy nach $WEB"
    mkdir -p "$WEB"
    rsync -a --delete "$SRC/app/dist/" "$WEB/"
    echo "$VERSION" > "$WEB/.legatum-ref"
else
    msg "6/8 Build übersprungen – Version $VERSION bereits deployed (FORCE_BUILD=1 erzwingt Neubau)"
fi

msg "7/8 nginx konfigurieren (Port $PORT)"
# CSP aus dem gebauten dist/_headers übernehmen (Build mit Relay=none hat den Relay-Teil entfernt)
CSP="$(grep -m1 '^ *Content-Security-Policy:' "$WEB/_headers" 2>/dev/null | sed 's/^ *//' || true)"
[ -n "$CSP" ] || CSP="$CSP_FALLBACK"

# MIME: Debian-13-mime.types enthält application/wasm + image/webp bereits.
# Kein eigener types-Block im Server: der würde die komplette MIME-Tabelle
# ersetzen, und include INNERHALB von types scheitert an Debians
# "types {"-Wrapper (unexpected "{"). Für ältere Dateien hier ergänzen:
if ! grep -q 'application/wasm' /etc/nginx/mime.types; then
    sed -i '/^types {/a\    application/wasm wasm;' /etc/nginx/mime.types
fi
if ! grep -q 'image/webp' /etc/nginx/mime.types; then
    sed -i '/^types {/a\    image/webp webp;' /etc/nginx/mime.types
fi

cat > /etc/nginx/sites-available/legatum <<NGINX
server {
    listen ${PORT} default_server;
    listen [::]:${PORT} default_server;
    server_name _;

    root ${WEB};
    index index.html;

    gzip on;
    gzip_vary on;
    gzip_comp_level 5;
    gzip_types text/plain text/css application/javascript application/json application/wasm image/svg+xml;

    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "DENY" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Cross-Origin-Opener-Policy "same-origin" always;
    add_header Permissions-Policy "camera=(), microphone=(), geolocation=(), payment=(), usb=()" always;
    add_header Content-Security-Policy "${CSP}" always;

    location / {
        try_files \$uri \$uri/ /index.html;
    }
    location ~ (^|/)(_headers|\.legatum-ref)\$ {
        return 404;
    }
    location = /index.html {
        expires -1;
    }
    location = /versions.json {
        expires -1;
    }
    location /assets/ {
        expires 31536000;
        log_not_found off;
    }
}
NGINX

ln -sf /etc/nginx/sites-available/legatum /etc/nginx/sites-enabled/legatum
rm -f /etc/nginx/sites-enabled/default
nginx -t

# Firewall nur öffnen, wenn aktiv (Debian-CT: standardmäßig keine; Locale-unabhängig)
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: act'; then
    ufw allow "$PORT"/tcp comment 'legatum web ui' || true
fi

# systemd: nginx reboot-sicher (Restart=always, nach network-online)
mkdir -p /etc/systemd/system/nginx.service.d
cat > /etc/systemd/system/nginx.service.d/legatum.conf <<UNIT
[Unit]
Wants=network-online.target
After=network-online.target

[Service]
Restart=always
RestartSec=3
UNIT
systemctl daemon-reload
systemctl enable --now nginx
systemctl restart nginx

msg "8/8 Verifikation"
systemctl is-active nginx
curl -sf -o /dev/null "http://127.0.0.1:${PORT}/" || { echo "✗ HTTP-Check auf Port ${PORT} fehlgeschlagen" >&2; exit 1; }
echo "HTTP :${PORT}/ → OK"
wasm_asset="$(find "$WEB/assets" -name '*.wasm' -printf '%f\n' 2>/dev/null | head -1 || true)"
if [ -n "$wasm_asset" ]; then
    ctype="$(curl -sI "http://127.0.0.1:${PORT}/assets/${wasm_asset}" | tr -d '\r' | grep -i '^content-type:' || true)"
    echo "WASM : ${ctype:-kein Content-Type}"
    echo "$ctype" | grep -qi 'application/wasm' || { echo "✗ WASM-MIME stimmt nicht: $ctype" >&2; exit 1; }
fi
ctip="$(hostname -I | awk '{print $1}')"
echo
echo "───────────────────────────────────────────────────────"
echo "  Legatum installiert – URL: http://${ctip}:${PORT}"
echo "  Solo gegen 1–7 KI-Reiche (Multiplayer deaktiviert)"
echo "  Log: $LOG"
echo "───────────────────────────────────────────────────────"
apt-get clean
