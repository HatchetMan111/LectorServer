# 📚 Lector – Proxmox-Installer

Ein-Klick-Installer für [Lector](https://github.com/heuwels/lector) (AGPL-3.0) auf Proxmox VE –
im Stil der [Proxmox VE Community Scripts](https://community-scripts.org).

**Lector** ist eine Self-Hosted-Sprachlern-App im Stil von **LingQ / Clozemaster**: EPUB, PDF und
YouTube-Videos importieren, Wörter beim Lesen antippen, Übersetzungen/Bedeutungen speichern,
mit Spaced Repetition (Cloze-Karten) üben und mit **Anki / AnkiDroid** synchronisieren.
Die Oberfläche ist eine Web-App mit **PWA** („Zum Home-Bildschirm hinzufügen“) – keine App-Store-App nötig.

![Vorschaubild der Web-UI von Lector](docs/preview.png)

<details>
<summary>Mobile Ansicht (390×844)</summary>

![Mobile Ansicht der Lector-Web-UI](docs/preview-mobile.png)

</details>

## 🚀 Installation (Einzeiler auf dem Proxmox-Host als root)

Der Einzeiler lädt den Installer vom Wartungsbranch `codex/lector-maintenance-ui` und bricht
bei einem fehlgeschlagenen Download ab. Nach dem Aufruf kannst du die Vorgaben mit Enter
übernehmen. Warte auf die Zusammenfassung und öffne dann die dort ausgegebene Web-URL.
Voraussetzungen sind ein Proxmox-Host mit Bash, `curl`, Internetzugang und ausreichend Speicher.

```bash
bash -c 'installer=$(curl -fsSL "https://raw.githubusercontent.com/HatchetMan111/LectorServer/codex/lector-maintenance-ui/install/lector.sh?$(date +%s)") && [[ -n "$installer" ]] && LECTOR_INSTALLER_REF=codex/lector-maintenance-ui bash -c "$installer" -- "$@"' --
```

Das Script:

- erstellt einen **unprivilegierten Debian-13-LXC** (`lector`, Default **2 vCPU / 2048 MB RAM / 12 GB Disk**,
  `nesting=1,keyctl=1`, `onboot=1`, DHCP, nächste freie CT-ID ab `pvesh get /cluster/nextid`)
- wählt **Storage automatisch** (Thin-Pool nur mit Reserve, sonst `dir`/`lvm`) und **Template arch-bewusst**
  (`amd64`/`arm64`)
- installiert **Docker CE** + Compose (≥ 2.24) und startet die offiziellen Lector-Images über
  `docker compose` in `/opt/lector` (Web **:3400**, API **:3457**, kein Build im CT)
- lädt **Italienisch- und Englisch-Wörterbücher** beim ersten Start vor (`DICT_LANGS=it,en`)
- richtet **systemd** ein (`lector.service`, `Restart=always`, `ExecStartPre` aktualisiert `API_URL`)
- hält `API_URL` bei **DHCP-IP-Wechsel automatisch aktuell** (nur bei automatisch verwalteten
  `http://<IP>:3457`-Werten; ein eigener HTTPS-/Domain-Wert bleibt unangetastet)
- erzeugt automatisch einen **Anki-API-Token** (`anki:read`, `anki:write`) für das Addon *Lector Sync*
  und zeigt ihn einmalig in der Zusammenfassung
- optional **`--ollama`**: startet zusätzlich **Ollama** als kostenlose lokale KI
  (Standardmodell `llama3.2:3b`, CPU-freundlich) – für Übersetzungen/Tutor ohne API-Kosten
- sichert bei `--update` die Daten automatisch vorher nach `/var/backups/lector/`
- **verifiziert sich selbst**: Service, Compose-Services, API-Healthcheck (`"ok":true`), Web-UI,
  `/__env.js` mit korrekter `API_URL`, PWA-Dateien (Manifest, Service Worker, Icons) – im CT und vom Host

Am Ende werden Web-URL, API-URL, Anki-Token, Version und Ressourcen ausgegeben.

- **Web-UI:** `http://<CT-IP>:3400`
- **API:** `http://<CT-IP>:3457` (Health: `/health`)

### Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| Standard (ohne KI) | 2 | 2048 MB | 12 GB |
| Mit `--ollama` (lokale KI, Modell `llama3.2:3b`) | 2 | 6144 MB | 20 GB |

Die Standardinstallation wurde auch mit `--rootfs 7` live geprüft. Die 12 GB aus der
Standardvorgabe lassen mehr Platz für Bücher, Wörterbücher und vorübergehend benötigte
Image-Layer beim Update. Lege für Ollama und sein Modell rund 5–10 GB zusätzlich ein. Bei
`--ollama` hebt der Installer die Ressourcen automatisch an, sofern du `--memory` oder
`--rootfs` nicht selbst gesetzt hast.

### Installation und Wartung mit Optionen

Hänge Optionen an den Einzeiler hinter dem abschließenden `--` an. Für mehrere Befehle
kannst du dir in derselben Bash-Sitzung diese Funktion definieren:

```bash
lector_installer() {
  bash -c 'installer=$(curl -fsSL "https://raw.githubusercontent.com/HatchetMan111/LectorServer/codex/lector-maintenance-ui/install/lector.sh?$(date +%s)") && [[ -n "$installer" ]] && LECTOR_INSTALLER_REF=codex/lector-maintenance-ui bash -c "$installer" -- "$@"' -- "$@"
}

# Neuinstallation ohne Rückfragen
lector_installer --non-interactive

# Wartung eines vorhandenen Lector-CT
lector_installer --status
lector_installer --backup --backup-dir /root/lector-backups
lector_installer --update
```

Zum Entfernen nutze `lector_installer --uninstall`. Der Installer fragt vor dem Löschen
des Containers samt Daten nach einer Bestätigung.

| Option | Bedeutung |
|---|---|
| `--id ID` | Bei Installation standardmäßig die nächste freie ID. Für Wartungsbefehle muss der CT zur angegebenen ID auch den erwarteten Hostnamen haben. |
| `--hostname NAME` | Container-Hostname (Default: `lector`) |
| `--storage NAME` | Storage für rootfs (Default: automatisch, Thin-Pool mit Reserve) |
| `--template-storage NAME` | Storage für Templates (Default: `local`) |
| `--rootfs GB` | Disk-Größe (Default: 12; mit `--ollama`: 20) |
| `--cores N` | vCPUs (Default: 2) |
| `--memory MB` | RAM (Default: 2048; mit `--ollama`: 6144) |
| `--swap MB` | Swap (Default: 2048) |
| `--bridge BR` | Netzwerk-Bridge (Default: `vmbr0`) |
| `--ip CIDR` / `--gateway GW` | Statische IP statt DHCP |
| `--password PW` | Root-Passwort des CT (Default: automatisch generiert) |
| `--sshkey PFAD` | Public-Key-Datei oder URL für SSH-Login als root |
| `--port PORT` | Web-UI-Port (Default: 3400; API bleibt fest 3457) |
| `--version V` | Lector-Image-Tag (Default: `latest`; z. B. `3.21.1`; `full` = alle Wörterbücher im Image) |
| `--langs LISTE` | Wörterbücher vorladen (Default: `it,en`; z. B. `de,it,en` oder `all`) |
| `--ollama` | Lokale KI (Ollama) aktivieren – kostenlos, Modell wird gepullt |
| `--ollama-model M` | Ollama-Modell (Default: `llama3.2:3b`) |
| `--backup` | Das eingebundene Datenverzeichnis sichern und das Archiv auf den Host kopieren (`--backup-dir PFAD`) |
| `--force` | Vorhandenen Container nach den Vorprüfungen und einer Bestätigung ersetzen. Ohne Rückfrage zusätzlich `--yes` angeben. |
| `--yes` / `-y` | Rückfragen überspringen |
| `--non-interactive` | Keine Rückfragen, Defaults + Umgebungsvariablen verwenden |
| `--update` | Lector im bestehenden Container aktualisieren (`.env`, Daten, Wörterbücher bleiben) |
| `--uninstall` | Container stoppen und löschen (ALLE Daten gehen verloren!) |
| `--status` | Status anzeigen |
| `--debug` | Vollständiges `bash -x`-Trace |

Nicht-interaktiv per Umgebungsvariablen: `CTID CPU RAM DISK SWAP STATIC_IP GATEWAY STORAGE
TEMPLATE_STORAGE CT_PASSWORD PORT VERSION LANGS OLLAMA OLLAMA_MODEL BACKUP_DIR UNPRIV BRIDGE`.
Bei einem bereits vorhandenen Lector-CT verweist der Installationsaufruf auf `--update`.
Dieses aktualisiert Image und Compose-Konfiguration und erhält `.env`, Daten und Wörterbücher.

## 🧩 Ideen aus den anderen Sprachlern-Apps (direkt eingebaut)

Lector deckt den Kern ab; die wichtigsten Punkte aus den anderen Open-Source-Optionen sind hier
direkt mitgedacht:

| Idee / Vorbild | Umsetzung in diesem Projekt |
|---|---|
| **Anki / AnkiDroid** (Vokabeln mit SRS, native App) | Lector exportiert/synct Karten per Addon **Lector Sync** (AnkiWeb-Code `1098736891`) und schickt Anki-Review-Stände zurück. Der Installer legt automatisch einen **API-Token nur mit `anki:read`/`anki:write`** an und druckt `api_url` + Token in der Zusammenfassung. AnkiDroid bekommt die Karten über Anki Desktop/AnkiWeb (Addons laufen nur auf Desktop). Für selbstgehostetes Anki-Sync statt AnkiWeb gibt es das Community-Script `anki-sync-server`. |
| **FreeLingo** (KI-Tutor, A1–C2) | **`--ollama`** bringt eine kostenlose lokale KI mit (Übersetzungen seltener Wörter, Phrasen, Tutor/Chat, Journal-Korrektur). Wichtig für **Deutsch als Glossensprache**, weil Lectors On-Device-Wörterbücher derzeit nur englische Bedeutungen liefern. |
| **Lute / LWT** (Reading-First, Wörterbücher) | Lector ist selbst Reading-First (Reader, Wortstatus, Cloze-SRS). Der Installer lädt mit `DICT_LANGS=it,en` die Wörterbücher für Italienisch und Englisch beim ersten Start vor. |
| **LingKuma** (Lesen/Hören mobil) | Die Web-UI ist eine **PWA** (Manifest + Service Worker + Offline-Cache der App-Shell). Lector importiert EPUB/PDF/YouTube und ist am Handy per Browser nutzbar („Zum Home-Bildschirm“). |
| **Backups / Datensicherheit** | `--backup` sichert das eingebundene Lector-Datenverzeichnis mit kurzer Dienstunterbrechung und kopiert das Archiv auf den Host. `--update` sichert die Daten vor dem Neustart nach `/var/backups/lector/` (die letzten 10 manuellen bzw. 5 automatischen Backups bleiben im CT). |

## 📱 Anki / AnkiDroid einrichten (Lector Sync)

1. In Anki Desktop: **Tools → Add-ons → Get Add-ons** → Code **`1098736891`** eingeben („Lector Sync“), neu starten.
   (AnkiDroid/AnkiMobile können keine Addons ausführen – dort kommen die Karten über AnkiWeb/Anki-Sync an.)
2. **Tools → Add-ons → Lector Sync → Config** öffnen und eintragen:
   - `api_url`: `http://<CT-IP>:3457` (steht in der Installer-Zusammenfassung)
   - `api_token`: der automatisch erzeugte Token aus der Installer-Zusammenfassung
     (liegt außerdem im CT unter `/opt/lector/anki-token.txt`; neu anlegen jederzeit in Lector unter
     **Settings → API Tokens**, Scope nur `anki:read` + `anki:write`)
3. Anki neu starten oder **Tools → Lector: Sync now**. In Lector unter **Anki Settings** ggf. den
   Transport von AnkiConnect (Legacy, nur lokal) auf das **Lector Sync Add-on** umstellen.
4. Karten landen in `Lector::<Sprache>`; selbst angelegte Karten auf den Notiztypen
   *Lector* / *Lector Cloze* mit Tag `lector` werden beim nächsten Sync in Lector übernommen.

## 🧠 Lokale KI (Ollama) / Deutsch als Erklärungssprache

Lector ist im Selfhost-Modus standardmäßig **komplett kostenlos ohne KI** nutzbar:
Die On-Device-Wörterbücher (Wiktionary/Wikipedia) übersetzen Wörter ins **Englische**.
Für **Deutsch als Glossensprache** (= Sprache der Bedeutungen/Übersetzungen) gibt es derzeit kein
On-Device-Wörterbuch-Paket – dafür braucht Lector ein LLM. Kostenlos geht das mit **`--ollama`**:

```bash
lector_installer --ollama
lector_installer --ollama --ollama-model llama3.1:8b
```

- In der UI unter **Settings → Languages**: *Meanings in* auf **Deutsch** stellen und als Lernsprache
  Italienisch oder Englisch wählen.
- CPU-Inferenz ist spürbar langsamer (Größenordnung ~10 s pro seltenem Wort); Wörter aus dem
  Wörterbuch kommen weiterhin sofort.
- Alternativ (kostenpflichtig) in `/opt/lector/.env` `ANTHROPIC_API_KEY=…` setzen oder
  `LLM_PROVIDER=openai` mit eigenem OpenAI-kompatiblen Server (OpenRouter, LM Studio, vLLM …) –
  danach `--update`.
- Ollama lässt sich auch nachträglich aktivieren: `--update --ollama`.

## 💾 Backup & Restore

Das Backup umfasst SQLite-Datenbank und importierte Medien im eingebundenen Lector-Datenverzeichnis
(standardmäßig `/opt/lector/data`, anpassbar über `DATA_PATH`). Der Installer hält den Dienst während
des Packens an, damit SQLite und die zugehörigen Dateien einen gemeinsamen Stand haben. Für ein
vollständiges CT-Backup mit `.env`, Token-Datei und Wörterbuch-Volume verwende `vzdump`.

```bash
# Backup in das aktuelle Verzeichnis oder in ein eigenes Zielverzeichnis
lector_installer --backup
lector_installer --backup --backup-dir /root/lector-backups

# Restore im Container mit Standard-Datenpfad
pct exec <CTID> -- systemctl stop lector
pct exec <CTID> -- mv /opt/lector/data /opt/lector/data-before-restore
pct exec <CTID> -- install -d -o 1001 -g 1001 /opt/lector/data
pct exec <CTID> -- tar -xzf /var/backups/lector/<Archiv>.tar.gz -C /opt/lector/data
pct exec <CTID> -- systemctl start lector
```

Bei geändertem `DATA_PATH` verwende diesen Pfad beim Restore. Liegt das Archiv nur auf dem Host,
kopiere es vorher mit `pct push` in den CT. Prüfe danach, ob Bibliothek und Lernfortschritt sichtbar sind.

`--update` lädt erst die Images und erstellt dann ein `pre-update-*.tar.gz` im CT. Scheitert der
Download oder das Backup, bricht das Update ab und stellt die vorherige `.env` und Compose-Datei wieder her.
Für ein Backup des ganzen Containers verwende `vzdump <CTID> --mode snapshot`.

## 🔐 Sicherheit & Grenzen

- **Selfhost-Modus = ein Nutzer ohne Login** (`LECTOR_MODE=selfhost`, Standard von Lector). Die UI ist
  damit im **LAN offen** – nicht ins Internet Stellen, ohne einen authentifizierenden Reverse-Proxy
  davorzusetzen. Lector unterstützt optional Accounts/OIDC (siehe Upstream-Doku), das ist hier nicht vorkonfiguriert.
- Die CT-Firewall ist aus (`firewall=0` am net0) wie bei den Community-Scripts üblich – Zugriff also
  nur so weit einschränken, wie das Netz es hergibt.
- Keine Secrets im Repo; `.env` liegt im CT mit `chmod 600`, der Anki-Token mit `chmod 600` in `/opt/lector/anki-token.txt`.
- Upstream-Image: `registry.lector.dev/lector` (zählt Pulls, speichert keine IP) – alternativ identisches
  Image von `ghcr.io/heuwels/lector` in `/opt/lector/docker-compose.yml` aktivierbar.

## 📱 PWA / Offline / HTTPS

- Lector bringt Manifest, Icons (192/512/maskable), Service Worker und Offline-Cache der App-Shell
  bereits im Image mit; der Installer prüft `/manifest.webmanifest`, `/sw.js` und die Icons per HTTP.
- Im LAN per `http://<CT-IP>:3400` funktionieren UI, Manifest und iOS-Web-Clip. **Service Worker,
  Chrome-Install-Prompt und Offline** brauchen einen **Secure Context** – also `https://`
  (Reverse-Proxy) oder `localhost`. Für Handy-Offline daher z. B. Tailscale/HTTPS-Proxy nutzen
  (Upstream-Doku: `https://lector.dev/docs/self-hosting/`).
- Getestet wurde der Service Worker über einen SSH-Tunnel auf `localhost` (siehe Live-Test).

## 🧰 Stolpersteine / Diagnose

| Problem | Ursache / Lösung |
|---|---|
| UI lädt, aber Wortabfragen schlagen fehl / „API nicht erreichbar“ | Die Browser-App ruft die API direkt auf `http://<CT-IP>:3457` auf. Bei falscher/geänderter IP `API_URL` in `/opt/lector/.env` prüfen (die Automatik aktualisiert nur `http://<IP>:3457`). Andere Ports/firewalls freigeben. |
| Weiße Seite nach Update | Browser-Cache/Service-Worker: Hard-Reload; `docker compose --project-directory /opt/lector logs --tail 60 lector` |
| `EACCES permission denied` auf `/app/data` | `pct exec <CTID> -- chown -R 1001:1001 /opt/lector/data && pct exec <CTID> -- systemctl restart lector` |
| Deutsch als Glossensprache liefert keine Wörterbuch-Treffer | Erwartet: On-Device-Wörterbücher sind englisch. KI aktivieren (`--update --ollama`) oder Glossensprache Englisch. |
| Ollama antwortet langsam | CPU-Inferenz; kleineres Modell (`llama3.2:3b`) oder GPU (im LXC nicht per Passthrough; VM nötig). |
| Kein Login / jeder im LAN kann alles | Selfhost-Modus ist Single-User ohne Auth. Für Mehrbenutzer: Lector Cloud-Modus + OIDC laut Upstream-Doku. |
| DHCP-IP ändert sich | Installer aktualisiert `API_URL` beim Start automatisch; trotzdem DHCP-Reservierung empfehlen oder `--ip` setzen. |
| Docker Compose zu alt | Lector braucht Compose ≥ 2.24; `get.docker.com` installiert aktuelles Docker CE. |

Logs: `pct exec <CTID> -- docker compose --project-directory /opt/lector logs -f`
bzw. `pct exec <CTID> -- journalctl -u lector -e`. Installer-Log auf dem Host: `/tmp/lector-installer-*.log`.

## 🧪 Tests / Verifikation

**Mock-PVE-Harness (ohne Proxmox-Host, gemockte pct/pvesm/pveam/qm/Docker/systemd-Umgebung):**

```bash
bash harness/run.sh
```

Getestet u. a.: `--help`, Fehler bei ungültigen Optionen, `$0`-Fallback/`--`-Trenner, freie CT-ID
auch bei VM-Kollision, `--force`, End-to-End-Install (nacktes Debian: apt + Docker-Bootstrap),
Compose/.env-Inhalt, systemd-Unit, PWA-/Health-/Anki-Token-Prüfungen, Storage-Auto-Wahl
(Thin/Reserve/Bytes/inaktiv/voll), Arch-Filter (amd64/arm64), Fehlerpfade (pct create, spawn fail,
Healthcheck, Ollama-Pull, compose config), `refresh-api-url` (IP-Wechsel + HTTPS-Schutz),
`--update` (Erhalt von `.env`/Daten/Token, Auto-Backup, gestoppter CT, Port/Version/Langs, Ollama),
`--backup`, `--uninstall` mit/ohne Bestätigung, `--status` (laufend/gestoppt).

**UI-/PWA-Check (Playwright):**

```bash
python3 harness/ui_check.py --base http://<CT-IP>:3400 --localhost-base http://localhost:3400 --save-previews docs
```

Prüft Mobile 320–430 px (kein horizontales Scrollen, Inputs ≥ 16 px, Touch-Ziele ≥ 40 px),
Desktop/Tablet 768–1920 px, PWA-Manifest/Icons, Service Worker + Offline-Reload (localhost),
Browser-Konsole und erzeugt `docs/preview.png` + `docs/preview-mobile.png`.

### Mobile UI

Der [Lector-Quellcode-Patch](patches/lector-mobile-ui.patch) vergrößert den Lector-Link, die
Sprachauswahl und die Onboarding-Auswahlfelder auf mindestens 40 × 40 px. Er berücksichtigt die
iPhone-Sicherheitsabstände und setzt die PWA-Metadaten `viewport-fit` und `theme-color`. Der Patch
basiert auf [Lector `v3.21.1`](https://github.com/heuwels/lector/tree/v3.21.1)
und wird im Lector-Quellcheckout mit `git apply /pfad/zu/lector-mobile-ui.patch` angewendet.
Die Änderungen sind nach einem Build aus diesem Quellcode verfügbar. Der One-Liner lädt das
veröffentlichte Lector-Image. Beim Standard-Image meldet der UI-Check bekannte kleinere Touch-Ziele
in Kopfzeile und Onboarding sowie fehlende PWA-Metadaten als Hinweise. `--strict-ui` wertet
diese Hinweise als Fehler und eignet sich für einen Build mit dem Patch.

Für den speichersparenden Betrieb lässt sich der Next.js-Standalone-Build zusammen mit
`.next/static` über eine `docker-compose.override.yml` in das Image derselben Lector-Version
einbinden. Der Test-CT hat den Build über `/app/.next` und `/app/server.js` eingebunden. Bei einem
Versionswechsel müssen das Basis-Image und der dazu gebaute UI-Stand zusammen aktualisiert werden.

GitHub Actions prüft Shell- und Python-Syntax sowie den Mock-Installer bei Pushes und Pull Requests
im Job `installer-checks`. Proxmox-Live-Tests und Produktionsfreigaben erfolgen separat für den
jeweils geprüften Commit.

### Live-Test auf ProxSmartHome

**Veröffentlichter README-Einzeiler am 2026-12-31 auf Proxmox VE geprüft.**
Der Installer aus [Commit `619896f`](https://github.com/HatchetMan111/LectorServer/commit/619896ff5d99e60af76ae9df6b906bab0cfddf09)
wurde von GitHub geladen und vor dem Test per SHA-256 abgeglichen.

- Interaktive Neuinstallation mit Enter-Vorgaben, restriktiver Shell-`umask 077` und dem
  offiziellen Image `latest`. Für den separaten Test-CT wurden Name, ID und `--rootfs 7`
  gesetzt. Der Paketdienst konnte DNS auflösen und die Installation endete mit Exit 0.
- `--status`, Reboot, `--update`, `--backup` und die bestätigte Deinstallation waren
  erfolgreich. Beim Update blieben `.env` und Anki-Token bytegleich. Das entpackte Backup
  enthielt die Testdatei, und die SQLite-Datenbank bestand den Integritätscheck.
- Playwright prüfte die UI von 320 bis 1920 px sowie Manifest, Service Worker und den
  Offline-Reload über einen lokalen Tunnel. Ergebnis beim Standard-Image sind 56 bestandene
  Checks, 0 Fehler und 8 bekannte Upstream-Hinweise.
- GitHub Actions prüfte den Stand mit 249 Mock-Checks.

**Wartungsbranch am 2026-12-30 auf Proxmox VE geprüft.** Der Installer aus Commit `3e067e1`
wurde direkt von GitHub geladen und per SHA-256 geprüft. Der temporäre, unprivilegierte
Test-CT lief mit 2 vCPU, 1536 MB RAM und 7 GiB.

- Die Neuinstallation mit Lector 3.21.1 war erfolgreich. Nach dem CT-Reboot lief der
  Dienst wieder und Web-UI und API antworteten.
- `--update` und `--backup` liefen mit Exit 0 durch. `.env`, Anki-Token und
  Compose-Override blieben beim Update bytegleich. Das Host-Archiv war lesbar,
  hatte Modus 600 und enthielt die vor dem Update angelegte Testdatei. Beim ersten
  Durchlauf war auch der SQLite-Integritätscheck der extrahierten Datenbank erfolgreich.
- Der UI-Build aus Commit `4aaa618` bestand alle 64 Playwright-Prüfungen im strikten Modus.
  Geprüft wurden 320–1920 px, Touch-Ziele, Manifest, Service Worker und der Offline-Reload
  der App-Shell über einen SSH-Tunnel.
- GitHub Actions führt zusätzlich die 244 Mock-Prüfungen des Installers aus.

**Real auf Proxmox VE 9.1.1 getestet (2026-12-27, ProxSmartHome 10.120.1.11, Installer-Commit `8ad7395`):**

- Install über den veröffentlichten One-Liner (`raw.githubusercontent.com/HatchetMan111/LectorServer/main/install/lector.sh`,
  HTTP 200) mit `-- --non-interactive --rootfs 7` → **Exit 0**.
  *(7 GB statt Default 12 GB, weil der Host auf `local` nur ~7,8 GB frei hatte und `local-lvm` unter der
  Reserve-Schwelle lag; die App belegt ~4,1 GB. Der Default bleibt 12 GB.)*
- CT **127 `lector`** @ **10.120.1.194**, Web :3400, API :3457, `unprivileged: 1`, `onboot: 1`,
  `features: nesting=1,keyctl=1`, Storage `local` (7 GB), 2 vCPU / 2048 MB RAM
- `systemctl is-active lector` = `active`; Compose: `lector running healthy`;
  `GET /health` = `{"ok":true,"mode":"selfhost"}`; Web-UI HTTP 200;
  `/__env.js` liefert `API_URL=http://10.120.1.194:3457`
- PWA-Dateien `/manifest.webmanifest`, `/sw.js`, Icons 192/512/maskable → HTTP 200
- Anki-Token automatisch erzeugt (`anki:read`/`anki:write`, `chmod 600` in `/opt/lector/anki-token.txt`)
- **Reboot-Test** (`pct reboot 127`): Service wieder `active`, Web HTTP 200, API-Health `ok:true`,
  IP unverändert, `onboot: 1`
- **Update-Test** (`--update` über denselben veröffentlichten One-Liner): **Exit 0**; `.env` vor/nach
  byte-identisch (SHA-256), `data/` erhalten (1,8 MB), Anki-Token erhalten, Auto-Backup
  `pre-update-*.tar.gz` in `/var/backups/lector/` erstellt, Service + Health + Web grün
- **Status-Test** (`--status`): Exit 0; Service, Stack, Version, API-URL, Health, Web-UI,
  Anki-Token und Daten werden korrekt angezeigt
- **Backup-Test** (`--backup --backup-dir /root/lector-backups`): Exit 0;
  `lector-backup-127-20261227-222033.tar.gz` (84 KB) auf dem Host, gültiges tar.gz
  (`lector.db`, `lector.db-wal`, `books/`, `audio/`)
- **UI-Check (Playwright, `harness/ui_check.py`):** **57 bestanden, 0 fehlgeschlagen, 8 Upstream-Hinweise** –
  Mobile 320/360/375/390/414/430 px ohne horizontales Scrollen/Überläufer, Inputs ≥ 16 px;
  Desktop/Tablet 768/1024/1280/1440/1920 px ohne Überläufer, `:focus-visible` sichtbar;
  Browser-Konsole ohne JS-Fehler/404
- **PWA / Service Worker / Offline (SSH-Tunnel `localhost:3400`):** Service Worker bereit;
  Offline-Reload zeigt die App-Shell (keine leere Seite)
- **Bekannte Upstream-Hinweise (bewusst nicht gepatcht, kein Blocker):** zwei Header-Controls
  (Brand-Link „Lector“ 28 px, Sprachwechsler 24 px) sind kleiner als 40 px Touch-Ziel;
  `viewport-fit=cover` und `<meta name="theme-color">` fehlen im HTML (Manifest `theme_color`
  `#b45309` ist gesetzt). Alles andere Mobile/Desktop/PWA grün.
- **Hinweis:** Live ohne `--ollama` getestet (kostenloser Standardmodus ohne KI). Der Ollama-Pfad
  ist im Mock-Harness abgedeckt (Profil, Ressourcen, Modell-Pull, Fehlerfall), nicht live auf dem Host.
- **Vorschaubilder:** `docs/preview.png` (1440×900, Reader mit italienischer Starter-Lektion) und
  `docs/preview-mobile.png` (390×844) – echte Live-UI, keine personenbezogenen Daten.

## 📄 Lizenz

Der Installer steht unter der **MIT-Lizenz** (siehe [LICENSE](LICENSE)).
Lector selbst ist **AGPL-3.0** (Copyright © Luke Boyle) – Details im [Upstream-Repo](https://github.com/heuwels/lector).
