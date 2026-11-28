#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════════════
#  Legatum – Proxmox VE Installer (Community-Scripts-Stil)
#
#  Installiert das Civ-artige 4X-Strategiespiel Legatum (samcorcos/legatum,
#  MIT) als LXC-Container: statischer nginx-Host der Web-UI (Rust→WASM-Engine,
#  React/Vite-Frontend). Solo gegen 1–7 KI-Reiche, komplett lokal.
#
#  Einzeiler auf dem Proxmox-Host (root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LegatumCIV/main/install/legatum.sh)"
#
#  Update:        Einzeiler erneut ausführen (idempotent)
#  Deinstallation: LEGATUM_UNINSTALL=1 bash -c "$(wget -qLO - .../install/legatum.sh)"
#  Debug:         LEGATUM_DEBUG=1 vor den Einzeiler setzen (bash -x)
#  Testlauf:      LEGATUM_DRY_RUN=1 vor den Einzeiler setzen (nichts wird ausgeführt)
#
#  Hinweis Ressourcen: Der WASM-Build läuft im Container (Rust 1.98.1,
#  ~10–25 min, bis zu 2 rustc-Prozesse à ~2 GB). Danach läuft der CT als
#  reiner nginx-Dateiserver mit <100 MB RAM. Standard-RAM ist daher bewusst
#  4 GB; bei weniger RAM baut der Payload automatisch seriell (1 Job).
#  Bestehende CTs werden im Update-Modus automatisch hochgesetzt.
# ═══════════════════════════════════════════════════════════════════════════
set -euo pipefail

# ── Variablen (per Env überschreibbar) ─────────────────────────────────────
APP="legatum"
APP_TITLE="Legatum"
GH_REPO="HatchetMan111/LegatumCIV"
RAW_BASE="https://raw.githubusercontent.com/${GH_REPO}/main"
UPSTREAM_GIT="https://github.com/samcorcos/legatum"
# Pin des Upstream-Mains für reproduzierbare Builds (2026-11-27);
# LEGATUM_VERSION=main oder eine andere SHA/Tag-Ref überschreibt.
UPSTREAM_PIN="8815b7516c3475a8bc3f66c7967965283ac303e3"
VERSION="${LEGATUM_VERSION:-$UPSTREAM_PIN}"

CTID="${CTID:-}"                 # leer → nächste freie ID
HN="$APP"                        # Containername/Hostname
PORT="${PORT:-8480}"             # Web-UI-Port
CORES="${CORES:-2}"              # vCPUs (Build nutzt alle)
RAM_MB="${RAM_MB:-4096}"         # RAM in MB (Build: 2 rustc-Prozesse à ~2 GB; danach <100 MB)
DISK_GB="${DISK_GB:-12}"         # rootfs in GB (Toolchain + Quellcode bleiben für Updates)
STORAGE="${STORAGE:-local-lvm}"  # Proxmox-Storage für rootfs
BRIDGE="${BRIDGE:-vmbr0}"        # Netzwerk-Bridge
SWAP_MB="${SWAP_MB:-1024}"

LEGATUM_WEBP="${LEGATUM_WEBP:-1}"       # 0 = PNG statt WebP (schnellerer Build, größere Ladezeit)
LEGATUM_WASM_NO_OPT="${LEGATUM_WASM_NO_OPT:-1}"  # 1 = wasm-opt überspringen (weniger RAM, leicht größeres WASM)
FORCE_BUILD="${FORCE_BUILD:-0}"         # 1 = Neubau erzwingen, auch wenn Version unverändert
LEGATUM_LOCAL_CT_SCRIPT="${LEGATUM_LOCAL_CT_SCRIPT:-}"  # lokales ct-setup.sh statt GitHub-Fetch (Test)

DRY_RUN="${LEGATUM_DRY_RUN:-0}"
DEBUG="${LEGATUM_DEBUG:-0}"
UNINSTALL="${LEGATUM_UNINSTALL:-0}"
YES="${LEGATUM_YES:-0}"
HOST_LOG="${LEGATUM_LOG:-/var/log/legatum-install.log}"
CT_LOG="/var/log/legatum-install.log"
CT_PAYLOAD="/root/legatum-ct-setup.sh"

# ── Helpers ────────────────────────────────────────────────────────────────
C_G=$'\033[1;32m'; C_Y=$'\033[1;33m'; C_R=$'\033[1;31m'; C_B=$'\033[1;36m'; C_0=$'\033[0m'
msg()  { printf "${C_B}▶%s %s\n" "$C_0" "$*"; }
ok()   { printf "${C_G}✔%s %s\n" "$C_0" "$*"; }
warn() { printf "${C_Y}⚠%s %s\n" "$C_0" "$*"; }
die()  { printf "${C_R}✗ FEHLER:%s %s\n" "$C_0" "$*" >&2; exit 1; }

run() {  # alle verändernden Befehle durch diesen Wrapper (Dry-Run druckt nur)
    if [ "$DRY_RUN" = "1" ]; then
        printf '  [dry-run] %s\n' "$*"
    else
        "$@"
    fi
}

err_trap() {
    local rc=$?
    printf "${C_R}✗ FEHLER:%s Exit-Code %s in Zeile %s: %s\n" "$C_0" "$rc" "${BASH_LINENO[0]:-?}" "${BASH_COMMAND:-?}" >&2
    [ -f "$HOST_LOG" ] && {
        echo "--- letzte 50 Zeilen des Installationslogs ($HOST_LOG) ---" >&2
        tail -n 50 "$HOST_LOG" >&2 || true
    }
    echo "Vollständige Fehlerkette ansehen : cat $HOST_LOG" >&2
    echo "Debug-Durchlauf (bash -x)       : LEGATUM_DEBUG=1 bash -c \"\$(wget -qLO - $RAW_BASE/install/legatum.sh)\"" >&2
    exit "$rc"
}
trap err_trap ERR
[ "$DEBUG" = "1" ] && set -x

# ── Dry-Run-fähige Abfragen (liefern Mock-Werte im Dry-Run) ────────────────
next_ctid() {
    if [ "$DRY_RUN" = "1" ]; then echo 999; else pvesh get /cluster/nextid; fi
}
ctid_free() {  # $1 = ID → 0 wenn frei
    local id=$1
    if [ "$DRY_RUN" = "1" ]; then return 0; fi
    if pct status "$id" >/dev/null 2>&1; then return 1; fi
    if qm status "$id" >/dev/null 2>&1; then return 1; fi
    return 0
}
pick_template() {
    if [ "$DRY_RUN" = "1" ]; then echo "debian-13-standard_13.1-2_amd64.tar.zst"; return; fi
    local tpl
    tpl="$(pveam available --section system | awk '{print $2}' | grep -E '^debian-1[23]-standard_.*_amd64\.tar\.(zst|gz)$' | sort -V | grep 'debian-13' | tail -1)"
    [ -n "$tpl" ] || tpl="$(pveam available --section system | awk '{print $2}' | grep -E '^debian-12-standard_.*_amd64\.tar\.(zst|gz)$' | sort -V | tail -1)"
    [ -n "$tpl" ] || die "kein Debian-12/13-Standard-Template gefunden (pveam available --section system)"
    echo "$tpl"
}
template_downloaded() {
    if [ "$DRY_RUN" = "1" ]; then return 1; fi
    # Templates liegen (unabhängig vom rootfs-Storage) auf dem vztmpl-Storage "local"
    pveam list local 2>/dev/null | grep -q "$1"
}
find_ct_by_hostname() {  # CTID eines bestehenden $APP-Containers oder leer
    if [ "$DRY_RUN" = "1" ]; then return 1; fi
    local id
    while read -r id; do
        [ -n "$id" ] || continue
        if pct config "$id" 2>/dev/null | grep -qE "^hostname: ${HN}\$"; then echo "$id"; return 0; fi
    done < <(pct list 2>/dev/null | awk 'NR>1 {print $1}')
    return 1
}
ct_ip() {
    if [ "$DRY_RUN" = "1" ]; then echo "192.168.178.<ct-ip>"; return; fi
    pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}'
}
http_ok() {  # $1 = URL → 0 wenn erreichbar
    if [ "$DRY_RUN" = "1" ]; then return 0; fi
    curl -sf -o /dev/null --max-time 10 "$1"
}

# ═══════════════════════════════════════════════════════════════════════════
#  Hauptprogramm
# ═══════════════════════════════════════════════════════════════════════════

# Log (nicht im Dry-Run) — ab hier landet ALLE Ausgabe auch in $HOST_LOG
if [ "$DRY_RUN" != "1" ]; then
    touch "$HOST_LOG" 2>/dev/null || HOST_LOG=/tmp/legatum-install.log
    exec > >(tee -a "$HOST_LOG") 2>&1
fi

echo "═══════════════════════════════════════════════════════════════"
echo "  $APP_TITLE – Proxmox LXC Installer (Repo: $GH_REPO)"
[ "$DRY_RUN" = "1" ] && echo "  *** DRY-RUN: es wird nichts ausgeführt ***"
echo "═══════════════════════════════════════════════════════════════"

# ── Deinstallations-Modus ──────────────────────────────────────────────────
if [ "$UNINSTALL" = "1" ]; then
    if [ "$EUID" -ne 0 ] && [ "$DRY_RUN" != "1" ]; then die "bitte als root ausführen"; fi
    existing_ct="$(find_ct_by_hostname || true)"
    [ -n "$existing_ct" ] || die "kein CT mit Hostname '$HN' gefunden – nichts zu deinstallieren"
    if [ "$YES" != "1" ]; then
        printf "${C_Y}CT %s (%s) stoppen und LÖSCHEN? Alle Daten gehen verloren! [y/N] %s" "$existing_ct" "$HN" "$C_0"
        read -r answer
        [ "${answer:-n}" = "y" ] || die "Abgebrochen"
    fi
    msg "stoppe und lösche CT $existing_ct ($HN)"
    run pct stop "$existing_ct" || true
    run pct destroy "$existing_ct" --purge
    ok "$APP_TITLE deinstalliert (CT $existing_ct gelöscht)"
    exit 0
fi

# ── Preflight ──────────────────────────────────────────────────────────────
if [ "$EUID" -ne 0 ]; then
    [ "$DRY_RUN" = "1" ] && warn "nicht root – Dry-Run zeigt nur die Vorschau" || die "bitte als root ausführen (Proxmox-Host)"
fi
[ "$DRY_RUN" = "1" ] || {
    command -v pct  >/dev/null 2>&1 || die "pct nicht gefunden – bitte auf dem Proxmox-Host ausführen"
    command -v pvesh >/dev/null 2>&1 || die "pvesh nicht gefunden – bitte auf dem Proxmox-Host ausführen"
    command -v pveam >/dev/null 2>&1 || die "pveam nicht gefunden – bitte auf dem Proxmox-Host ausführen"
    command -v curl  >/dev/null 2>&1 || die "curl nicht gefunden"
    curl -sfI --max-time 15 https://github.com >/dev/null 2>&1 \
        || die "kein Internetzugriff – Installation benötigt Download von github.com/nodesource/rustup"
}

msg "1/7 CT-ID ermitteln"
if [ -n "$CTID" ]; then
    ctid_free "$CTID" || die "CT-ID $CTID ist bereits belegt (CT oder VM)"
    ok "gewählte CT-ID: $CTID"
else
    CTID="$(next_ctid)"
    ok "nächste freie CT-ID: $CTID"
fi

msg "2/7 Debian-Template"
run pveam update
TEMPLATE="$(pick_template)"
if template_downloaded "$TEMPLATE"; then
    ok "Template vorhanden: $TEMPLATE"
else
    msg "lade Template: $TEMPLATE"
    run pveam download local "$TEMPLATE"
fi

msg "3/7 Container anlegen"
existing_ct="$(find_ct_by_hostname || true)"
if [ -n "$existing_ct" ]; then
    CTID="$existing_ct"
    ok "bestehender CT gefunden: $CTID ($HN) – Update-Modus"
    # Selbstheilung: Ressourcen anheben, wenn der bestehende CT zu klein ist
    # (z. B. OOM-Fix: alter Standard 3 GB/512 MB → 4 GB/1 GB für den Build)
    cur_mem="$(pct config "$CTID" | awk '/^memory:/ {print $2}')"
    cur_swap="$(pct config "$CTID" | awk '/^swap:/ {print $2}')"
    if [ "${cur_mem:-0}" -lt "$RAM_MB" ] || [ "${cur_swap:-0}" -lt "$SWAP_MB" ]; then
        msg "hebe Ressourcen an: RAM ${cur_mem:-?} → ${RAM_MB} MB, Swap ${cur_swap:-?} → ${SWAP_MB} MB"
        run pct set "$CTID" --memory "$RAM_MB" --swap "$SWAP_MB"
        run pct reboot "$CTID"
    fi
else
    msg "erstelle CT $CTID ('$HN'): ${CORES} vCPU / ${RAM_MB} MB RAM / ${DISK_GB} GB @ $STORAGE"
    run pct create "$CTID" "local:vztmpl/$TEMPLATE" \
        --hostname "$HN" \
        --description "$APP_TITLE – Civ-artiges 4X-Strategiespiel (statisch, nginx, Port $PORT)" \
        --cores "$CORES" \
        --memory "$RAM_MB" \
        --swap "$SWAP_MB" \
        --rootfs "${STORAGE}:${DISK_GB}" \
        --net0 "name=eth0,bridge=${BRIDGE},ip=dhcp,firewall=0" \
        --unprivileged 1 \
        --onboot 1 \
        --tags "$APP" \
        --start 1
    ok "CT $CTID erstellt"
fi

if [ "$DRY_RUN" != "1" ]; then
    pct status "$CTID" 2>/dev/null | grep -q "status: running" || run pct start "$CTID"
    msg "warte auf Netzwerk im CT"
    ip=""
    for _ in $(seq 1 45); do
        ip="$(ct_ip)"
        [ -n "$ip" ] && break
        sleep 2
    done
    [ -n "$ip" ] || die "CT hat nach 90 s keine IP bekommen (DHCP auf $BRIDGE prüfen)"
    ok "CT-IP: $ip"
fi

msg "4/7 Setup-Skript in den Container bringen"
if [ -n "$LEGATUM_LOCAL_CT_SCRIPT" ]; then
    cp "$LEGATUM_LOCAL_CT_SCRIPT" /tmp/legatum-ct-setup.sh
    ok "lokales Setup-Skript: $LEGATUM_LOCAL_CT_SCRIPT"
else
    # harmloser GET – auch im Dry-Run, damit das generierte Skript zur Einsicht entsteht
    curl -fsSL "$RAW_BASE/install/ct-setup.sh" -o /tmp/legatum-ct-setup.sh
fi
sed -i \
    -e "s|@@PORT@@|$PORT|g" \
    -e "s|@@VERSION@@|$VERSION|g" \
    -e "s|@@WEBP@@|$LEGATUM_WEBP|g" \
    -e "s|@@NO_OPT@@|$LEGATUM_WASM_NO_OPT|g" \
    -e "s|@@CORES@@|$CORES|g" \
    /tmp/legatum-ct-setup.sh
if [ "$DRY_RUN" = "1" ]; then
    ok "generiertes Setup-Skript liegt zur Einsicht in /tmp/legatum-ct-setup.sh"
else
    run pct push "$CTID" /tmp/legatum-ct-setup.sh "$CT_PAYLOAD"
fi

msg "5/7 Installation im Container ausführen (WASM-Build dauert ~10–25 min)"
if [ "$DRY_RUN" = "1" ]; then
    printf '  [dry-run] pct exec %s -- env FORCE_BUILD=%s bash %s\n' "$CTID" "$FORCE_BUILD" "$CT_PAYLOAD"
else
    pct exec "$CTID" -- env FORCE_BUILD="$FORCE_BUILD" bash "$CT_PAYLOAD"
fi

msg "6/7 Verifikation vom Host"
IP="$(ct_ip)"
FINAL_URL="http://${IP}:${PORT}"
if http_ok "$FINAL_URL/"; then
    ok "Web-UI erreichbar: $FINAL_URL"
else
    die "Web-UI nicht erreichbar unter $FINAL_URL – CT-Log ansehen: pct exec $CTID -- tail -n 100 $CT_LOG"
fi

msg "7/7 Zusammenfassung"
echo "───────────────────────────────────────────────────────────"
ok "$APP_TITLE installiert"
echo "  CT-ID      : $CTID ($HN)"
[ "$DRY_RUN" != "1" ] && echo "  IP         : $IP"
echo "  URL        : $FINAL_URL"
echo "  Upstream   : $UPSTREAM_GIT @ $VERSION"
echo "  Modus      : Solo gegen 1–7 KI-Reiche (Multiplayer deaktiviert)"
echo "  CT-Log     : pct exec $CTID -- tail -f $CT_LOG"
[ "$DRY_RUN" != "1" ] && echo "  Host-Log   : $HOST_LOG"
echo
echo "  Update         : Einzeiler erneut ausführen"
echo "  Neubau erzwingen: FORCE_BUILD=1 vor den Einzeiler"
echo "  Deinstallation : LEGATUM_UNINSTALL=1 bash -c \"\$(wget -qLO - $RAW_BASE/install/legatum.sh)\""
echo "───────────────────────────────────────────────────────────"
