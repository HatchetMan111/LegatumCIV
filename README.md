# Legatum – Proxmox LXC Installer

Civ-artiges 4X-Strategiespiel ([samcorcos/legatum](https://github.com/samcorcos/legatum), MIT-Lizenz) als
eigenständig betriebener LXC-Container auf Proxmox VE – im Stil der
[Proxmox VE Community Scripts](https://community-scripts.github.io/ProxmoxVE).

- **Was es ist:** Hex-Map-Strategiespiel: Städte gründen, 9 Zeitalter / 45 Technologien erforschen,
  Armeen aufstellen, um Siegpunkte spielen. Eine Partie dauert 3–6 Stunden. Spielerisch identisch zur
  offiziellen Seite playlegatum.com.
- **Läuft komplett lokal:** statisches Hosting (nginx) der React/Vite-UI mit der Rust-WASM-Engine.
  Kein Spielserver, keine Cloud, keine API-Keys, **keine Telemetrie** (der Self-Build lädt nichts hoch,
  anders als die offizielle Browser-Version).
- **Modus:** Solo gegen 1–7 KI-Reiche. Multiplayer ist bewusst deaktiviert (`LEGATUM_RELAY_URL=none`):
  er bräuchte einen Cloudflare-Worker-Relay (siehe unten).

## Installation (Einzeiler auf dem Proxmox-Host, root)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LegatumCIV/main/install/legatum.sh)"
```

Das Script:

1. nimmt die nächste freie **CT-ID** (überschreibbar mit `CTID=123` vor dem Befehl),
2. erstellt einen unprivilegierten Debian-13-LXC `legatum`
   (Standard: 2 vCPU, 3072 MB RAM, 12 GB Disk, DHCP an `vmbr0`, `onboot: 1`),
3. installiert nginx + Node 22 + Rust 1.98.1/wasm32 + wasm-pack **im Container**,
4. klont den Upstream auf einen **gepinnten Commit** und baut WASM-Engine + Web-UI
   (`LEGATUM_RELAY_URL=none` ⇒ Multiplayer raus, kein Upload-Worker),
5. deployt das Ergebnis nach `/var/www/legatum` und konfiguriert nginx (Port **8480**,
   CSP/Security-Header aus dem Build, `application/wasm`-MIME, GZIP, Cache-Regeln),
6. setzt nginx reboot-sicher (`systemctl enable`, `Restart=always`, `After=network-online.target`,
   CT `onboot: 1`),
7. verifiziert selbst: `systemctl is-active nginx`, HTTP-Check auf `localhost:8480`,
   Content-Type-Check eines WASM-Assets, dann Ausgabe der finalen URL mit CT-IP.

**Dauer:** ~10–25 Minuten (der WASM-Build läuft im Container; danach läuft der CT als
reiner Dateiserver mit < 100 MB RAM).

### Erwartete Ausgabe (Ende)

```
───────────────────────────────────────────────────────────
✔ Legatum installiert
  CT-ID      : 104 (legatum)
  IP         : 192.168.178.120
  URL        : http://192.168.178.120:8480
  Upstream   : https://github.com/samcorcos/legatum @ 8815b75…
  Modus      : Solo gegen 1–7 KI-Reiche (Multiplayer deaktiviert)
  CT-Log     : pct exec 104 -- tail -f /var/log/legatum-install.log
  Host-Log   : /var/log/legatum-install.log
───────────────────────────────────────────────────────────
```

Danach einfach im Browser (Laptop/Desktop, Chrome empfohlen – keine Smartphones) öffnen und spielen.

## Variablen (als Env-Prefix vor dem Einzeiler)

| Variable | Default | Bedeutung |
|---|---|---|
| `CTID` | nächste freie | Container-ID |
| `PORT` | `8480` | Web-UI-Port |
| `CORES` | `2` | vCPUs (Build nutzt alle) |
| `RAM_MB` | `4096` | RAM in MB – bewusst groß wegen des Builds im CT (2 rustc-Prozesse à ~2 GB); bei <4 GB RAM baut der Payload automatisch seriell; bestehende CTs werden im Update-Modus automatisch hochgesetzt |
| `DISK_GB` | `12` | rootfs (Toolchain + Quellcode bleiben für Updates liegen) |
| `STORAGE` | `local-lvm` | Proxmox-Storage |
| `BRIDGE` | `vmbr0` | Netz-Bridge |
| `LEGATUM_VERSION` | gepinnter Commit | Upstream-Ref (`main`, Tag oder SHA) |
| `LEGATUM_WEBP` | `1` | `0` = PNG statt WebP (schnellerer Build) |
| `LEGATUM_WASM_NO_OPT` | `1` | `0` = wasm-opt laufen lassen (kleineres WASM, mehr RAM) |
| `FORCE_BUILD` | `0` | `1` = Neubau erzwingen, auch bei unveränderter Version |
| `LEGATUM_UNINSTALL` | `0` | `1` = CT stoppen und löschen (Bestätigung, oder `LEGATUM_YES=1`) |
| `LEGATUM_DRY_RUN` | `0` | `1` = Testlauf: zeigt alle Schritte, ändert nichts |
| `LEGATUM_DEBUG` | `0` | `1` = `bash -x` (vollständige Fehlerkette) |

Beispiele:

```bash
# eigene CT-ID und Port:
CTID=150 PORT=8500 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LegatumCIV/main/install/legatum.sh)"

# Testlauf ohne Änderungen:
LEGATUM_DRY_RUN=1 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LegatumCIV/main/install/legatum.sh)"

# Deinstallation:
LEGATUM_UNINSTALL=1 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LegatumCIV/main/install/legatum.sh)"
```

## Update

Einfach den Install-Einzeiler **erneut** ausführen – das Script erkennt den bestehenden
`legatum`-Container am Hostnamen und läuft im Update-Modus: Quellcode aktualisieren,
neu bauen (nur wenn sich die Version geändert hat), deployen, nginx neu laden.

## Deinstallation

```bash
LEGATUM_UNINSTALL=1 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LegatumCIV/main/install/legatum.sh)"
```

oder manuell: `pct stop <CTID> && pct destroy <CTID> --purge`

## Fehlerdiagnose

- Bei jedem Fehler gibt das Script die **komplette Fehlerkette** aus (fehlgeschlagener Befehl,
  Zeile, Exit-Code, die letzten 50 Logzeilen).
- Vollprotokolle: Host `/var/log/legatum-install.log`, im CT `/var/log/legatum-install.log`
  (`pct exec <CTID> -- tail -n 200 /var/log/legatum-install.log`).
- Alles sehr gesprächig: `LEGATUM_DEBUG=1` vor den Einzeiler setzen.

## Warum kein Multiplayer?

Legatums Online-Modus läuft im Browser-Tab des Host-Spielers und verbindet sich über einen
Cloudflare-Worker-„Relay“ (Durable Objects), der nur Lobby listet und Bytes durchreicht. Das ist
kein „Server im LXC“ und läuft nicht auf Proxmox. Wer trotzdem Online-Partien will:

1. Fork des Upstreams, eigenen Relay deployen (läuft auf dem Cloudflare **Free Plan** – der
   Upstream nutzt absichtlich die Free-Plan-taugliche SQLite-Variante der Durable Objects),
2. `LEGATUM_RELAY_URL=https://<eigene-relay-url>` beim Bau setzen — dazu im Installer
   `install/ct-setup.sh` die Zeile `LEGATUM_RELAY_URL=none` anpassen.

Wichtig: Host **und** Gäste brauchen denselben Build (gleiche Build-ID, Regeln- und Protokoll-Version)
und dieselbe eingebackene Relay-URL – der lokale Build und playlegatum.com sind nicht miteinander
kompatibel.

## Lizenz / Credits

- Spiel: [samcorcos/legatum](https://github.com/samcorcos/legatum) (MIT; eigene Lizenzen für
  KI-generierte Art/Musik/3D-Assets – siehe Upstream-Repo)
- Installer: für die lokale Selbsthost-Nutzung gebaut, ohne Verbindung zum Upstream-Autor
