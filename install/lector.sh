#!/usr/bin/env bash
# =============================================================================
#  📚 Lector – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/LectorServer
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin Lector
#  (https://github.com/heuwels/lector): Sprachlern-Reader im LingQ-/Clozemaster-
#  Stil – EPUB/PDF/YouTube importieren, Wörter antippen, SRS, Anki-Sync.
#  Nach dem Vorbild der Proxmox VE Community Scripts.
#
#  Architektur im Container: Docker CE + offizielles Compose von Lector
#  (registry.lector.dev/lector:<version>, Web :3400, API :3457, PWA inklusive).
#  Optional: lokale KI (Ollama, kostenlos) für Übersetzungen/Tutor via --ollama.
#  Extras: automatischer API-Token für das Anki-Addon "Lector Sync", Backup-
#  Funktion + Auto-Backup vor Updates, API_URL-Automatik bei DHCP-IP-Wechsel.
#
#  GitHub-One-Liner und Wartungsbefehle stehen im README.
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="Lector"
APP_SLUG="lector"
UPSTREAM_OWNER="heuwels"
UPSTREAM_REPO="lector"
APP_DIR="/opt/lector"
CT_HOSTNAME="lector"
API_PORT=3457
BACKUP_STORE="/var/backups/lector"
INSTALLER_REF="${LECTOR_INSTALLER_REF:-main}"
if ! [[ "$INSTALLER_REF" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || [[ "$INSTALLER_REF" == *..* ]]; then
    printf 'Ungültige GitHub-Referenz in LECTOR_INSTALLER_REF.\n' >&2
    exit 1
fi
RAW_URL="https://raw.githubusercontent.com/HatchetMan111/LectorServer/${INSTALLER_REF}/install/lector.sh"
ONE_LINER="bash -c 'installer=\$(curl -fsSL \"${RAW_URL}?\$(date +%s)\") && [[ -n \"\$installer\" ]] && LECTOR_INSTALLER_REF=${INSTALLER_REF} bash -c \"\$installer\" -- \"\$@\"' --"

CT_ID="${CTID:-}"
CT_STORAGE="${STORAGE:-}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
CT_ROOTFS_RAW="${DISK:-}"
CT_CORES="${CPU:-2}"
CT_MEMORY_RAW="${RAM:-}"
CT_SWAP="${SWAP:-2048}"
CT_BRIDGE="${BRIDGE:-vmbr0}"
CT_IP="${STATIC_IP:-dhcp}"
CT_GATEWAY="${GATEWAY:-}"
CT_PASSWORD="${CT_PASSWORD:-}"
CT_SSHKEY=""
UNPRIV="${UNPRIV:-1}"

WEB_PORT_RAW="${PORT:-}"
LECTOR_VERSION_RAW="${VERSION:-}"
DICT_LANGS_RAW="${LANGS:-}"
OLLAMA_RAW="${OLLAMA:-0}"
OLLAMA_MODEL_RAW="${OLLAMA_MODEL:-}"

CT_ROOTFS="${CT_ROOTFS_RAW:-12}"
CT_MEMORY="${CT_MEMORY_RAW:-2048}"
WEB_PORT="${WEB_PORT_RAW:-3400}"
LECTOR_VERSION="${LECTOR_VERSION_RAW:-latest}"
DICT_LANGS="${DICT_LANGS_RAW:-it,en}"
OLLAMA_MODEL="${OLLAMA_MODEL_RAW:-llama3.2:3b}"
case "$OLLAMA_RAW" in
    1|true|TRUE|yes|j|J) OLLAMA="1" ;;
    *)                   OLLAMA="0" ;;
esac

RAM_EXPLICIT=false;       [[ -n "$CT_MEMORY_RAW" ]]      && RAM_EXPLICIT=true
DISK_EXPLICIT=false;      [[ -n "$CT_ROOTFS_RAW" ]]      && DISK_EXPLICIT=true
PORT_PINNED=false;        [[ -n "$WEB_PORT_RAW" ]]       && PORT_PINNED=true
VERSION_PINNED=false;     [[ -n "$LECTOR_VERSION_RAW" ]] && VERSION_PINNED=true
LANGS_PINNED=false;       [[ -n "$DICT_LANGS_RAW" ]]     && LANGS_PINNED=true
OLLAMA_MODEL_PINNED=false; [[ -n "$OLLAMA_MODEL_RAW" ]]  && OLLAMA_MODEL_PINNED=true

UPDATE=false
UNINSTALL=false
STATUS_CHECK=false
BACKUP=false
FORCE_RECREATE=false
ASSUME_YES=false
NON_INTERACTIVE=false
BACKUP_DIR="${BACKUP_DIR:-}"

# Werden vor run_inner_setup gesetzt:
INNER_LECTOR_VERSION="latest"
INNER_DICT_LANGS="it,en"
INNER_OLLAMA_ENABLED="0"
INNER_OLLAMA_MODEL=""
INNER_PIN_VERSION="0"
INNER_PORT_PINNED="0"
INNER_LANGS_PINNED="0"

TMP_DIR=""
LOG_FILE=$(mktemp "/tmp/${APP_SLUG}-installer-$(date +%Y%m%d-%H%M%S)-XXXXXXXX.log")

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

exec > >(tee "$LOG_FILE") 2>&1

cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Phase: ${CURRENT_STAGE:-unbekannt}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Setup + Docker):"
        pct exec "$CT_ID" -- bash -c '
            tail -n 40 /var/log/lector-setup.log 2>/dev/null
            echo "--- docker compose ps -a ---"
            docker compose --project-directory /opt/lector ps -a 2>/dev/null || true
            echo "--- docker compose logs (letzte 25 Zeilen) ---"
            docker compose --project-directory /opt/lector logs --tail 25 2>/dev/null || true
            echo "--- journalctl -u lector ---"
            journalctl -u lector --no-pager 2>/dev/null | tail -n 15 || true
            journalctl -u docker --no-pager 2>/dev/null | tail -n 10 || true
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container ${CT_ID} wurde NICHT gelöscht – Inspektion: pct enter ${CT_ID}"
        info "Aufräumen: pct stop ${CT_ID} && pct destroy ${CT_ID} --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
id_in_use() {
    pct status "${1:-}" &>/dev/null || qm status "${1:-}" &>/dev/null
}

find_free_id() {
    local id="" tries=0
    id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' || true)
    [[ "$id" =~ ^[0-9]+$ ]] || id=100
    while id_in_use "$id"; do
        id=$((id + 1))
        tries=$((tries + 1))
        if (( tries > 10000 )); then
            die "Keine freie Container-ID im Bereich ab ${id} gefunden."
        fi
    done
    printf '%s\n' "$id"
}

find_ct_id_by_hostname() {
    local ids
    ids=$(pct list | LC_ALL=C awk -v h="$CT_HOSTNAME" 'NR > 1 && $NF == h {print $1}') || return 1
    if [[ "$ids" == *$'\n'* ]]; then
        err "Mehrere Container heißen '${CT_HOSTNAME}'. Gib die gewünschte --id explizit an."
        return 1
    fi
    printf '%s' "$ids"
}

get_ct_ip() {
    local ct_id="$1"
    if [[ "$CT_IP" != "dhcp" ]]; then
        echo "${CT_IP%%/*}"
        return 0
    fi
    pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
    return 0
}

host_arch() {
    case "$(uname -m 2>/dev/null || echo unbekannt)" in
        x86_64)        echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *)             echo "" ;;
    esac
}

validate_ctid() {
    local id="$1" replace_id="${2:-}"
    [[ "$id" =~ ^[0-9]+$ ]] || { err "CTID muss numerisch sein."; return 1; }
    (( ${#id} <= 9 && 10#$id >= 100 )) || {
        err "CTID muss zwischen 100 und 999999999 liegen."
        return 1
    }
    if [[ "$id" != "$replace_id" ]] && id_in_use "$id"; then
        err "ID $id ist bereits belegt (CT oder VM)."
        return 1
    fi
    return 0
}

generate_root_password() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 8
    else
        od -An -N8 -tx1 /dev/urandom | tr -d ' \n'
    fi
}

resolve_latest_tag() {
    local tag=""
    tag=$(curl -fsSL --max-time 10 \
        "https://api.github.com/repos/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/latest" 2>/dev/null \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
        | tr -d '\r\n' || true)
    printf '%s' "$tag"
}

# PVE 9.1 kennt bei `pct stop` kein --timeout (Parse-Fehler) → ohne Option stoppen.
container_running() {
    local st
    st=$(pct status "${1:-$CT_ID}" 2>/dev/null) || return 1
    [[ "$st" == *running* ]]
}
stop_container() {
    local id="${1:-$CT_ID}" i
    container_running "$id" || return 0
    info "Stoppe Container ${id} …"
    pct stop "$id" >/dev/null 2>&1 || die "Container ${id} konnte nicht gestoppt werden."
    for ((i = 1; i <= 30; i++)); do
        container_running "$id" || return 0
        sleep 1
    done
    die "Container ${id} läuft nach dem Stoppen weiterhin."
}

# ── Interaktion ─────────────────────────────────────────────────────────────
ask() { # <prompt> <default> <zielvariable>
    local prompt=$1 default=$2 __var=$3 answer=""
    if $NON_INTERACTIVE; then
        printf -v "$__var" '%s' "$default"
        return 0
    fi
    if [[ -n "$default" ]]; then
        read -erp "${prompt} [${default}]: " answer
    else
        read -erp "${prompt}: " answer
    fi
    printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # <prompt> <default: y|n>
    local prompt=$1 default=${2:-n} answer="" choices="[j/N]"
    if $NON_INTERACTIVE; then
        [[ "$default" == "y" ]]
        return
    fi
    if [[ "$default" == y ]]; then choices="[J/n]"; fi
    read -r -p "${prompt} ${choices}: " answer
    answer=${answer:-$default}
    [[ "$answer" =~ ^[jJyY]$ ]]
}

# ── Storage: Thin-Pools zuerst, aber nur mit Reserve ────────────────────────
select_storage() {
    CURRENT_STAGE="Storage-Auswahl"
    if [[ -n "$CT_STORAGE" ]]; then
        local st
        st=$(pvesm status --content rootdir 2>/dev/null \
            | LC_ALL=C awk -v s="$CT_STORAGE" 'NR > 1 && $1 == s {print $3; exit}')
        if [[ "$st" != "active" ]]; then
            die "Storage '${CT_STORAGE}' existiert nicht, ist inaktiv oder unterstützt kein rootdir (pvesm status --content rootdir)."
        fi
        warn "Storage '${CT_STORAGE}' explizit vorgegeben – Platz/Reserve selbst geprüft?"
        return 0
    fi

    local -a rows=()
    mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
        NR == 1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
        $3 != "active" { next }
        {
            total = $4; avail = $(NF - 1)
            div = kib ? 1048576 : 1073741824
            printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
        }')

    local thin_pick="" thin_pick_avail="" other_pick="" other_pick_avail=""
    local row name type total_gb avail_gb reserve_gb fits
    for row in "${rows[@]}"; do
        read -r name type total_gb avail_gb <<< "$row"
        case "$type" in
            lvmthin|zfspool|btrfs)
                reserve_gb=$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
                fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" -v r="$reserve_gb" \
                    'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
                if [[ "$fits" == "1" && -z "$thin_pick" ]]; then
                    thin_pick="$name"; thin_pick_avail="$avail_gb"
                fi
                ;;
            dir|lvm)
                fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" \
                    'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
                if [[ "$fits" == "1" && -z "$other_pick" ]]; then
                    other_pick="$name"; other_pick_avail="$avail_gb"
                fi
                ;;
        esac
    done

    if [[ -n "$thin_pick" ]]; then
        CT_STORAGE="$thin_pick"
        info "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
    elif [[ -n "$other_pick" ]]; then
        CT_STORAGE="$other_pick"
        info "Storage automatisch gewählt: ${CT_STORAGE} (${other_pick_avail} GB frei)"
        info "Hinweis: Thin-Pool hatte nicht genug Platz/Reserve – daher ${CT_STORAGE}."
    else
        die "Kein Storage hat genug freien Platz für ${CT_ROOTFS} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve).\n  pvesm status prüfen, aufräumen, kleineres Disk wählen oder --storage setzen."
    fi
}

# ── Template (Arch-bewusst) ────────────────────────────────────────────────
select_template() {
    CURRENT_STAGE="Template"
    info "Aktualisiere Template-Liste (pveam update)"
    pveam update >/dev/null 2>&1 || warn "pveam update fehlgeschlagen – nutze vorhandene Liste"

    local arch tpl
    arch=$(host_arch)
    if [[ -z "$arch" ]]; then
        die "Host-Architektur $(uname -m) wird nicht unterstützt (amd64/arm64 erwartet)."
    fi
    info "Host-Architektur: $(uname -m) → Template-Suffix '${arch}'"

    tpl=$(pveam available --section system 2>/dev/null \
        | LC_ALL=C awk -v a="_${arch}.tar" '$2 ~ /^debian-1[23]-standard_/ && index($2, a) {print $2}' \
        | sort -V | tail -n1)
    if [[ -z "$tpl" ]]; then
        die "Kein debian-12/13-standard-Template für ${arch} gefunden (pveam available --section system)."
    fi
    tpl="${tpl##*/}"

    local tpl_storage="${TEMPLATE_STORAGE:-local}"
    info "Lade Template ${tpl} nach ${tpl_storage}"
    pveam download "$tpl_storage" "$tpl" >/dev/null 2>&1 || true

    TEMPLATE_VOLID=$(pveam list "$tpl_storage" 2>/dev/null | LC_ALL=C awk -v b="$tpl" '
        {
            line = $0
            sub(/^.*\//, "", line)
            sub(/[[:space:]].*$/, "", line)
            if (line == b) { print $1; exit }
        }')
    if [[ -n "$TEMPLATE_VOLID" && "$TEMPLATE_VOLID" != *:* ]]; then
        TEMPLATE_VOLID="${tpl_storage}:vztmpl/${TEMPLATE_VOLID}"
    fi
    if [[ -z "$TEMPLATE_VOLID" ]]; then
        die "Template ${tpl} wurde nicht in '${tpl_storage}' gefunden (pveam list ${tpl_storage})."
    fi

    local base t_arch
    base="${tpl##*/}"
    t_arch="${base%.tar*}"
    t_arch="${t_arch##*_}"
    if [[ "$t_arch" != "$arch" ]]; then
        die "Template '${tpl}' passt nicht zur Host-Architektur ($(uname -m) → ${arch})."
    fi
    ok "Template: ${tpl} (${TEMPLATE_VOLID})"
}

# ── Container anlegen & prüfen ─────────────────────────────────────────────
verify_ct_started() {
    local id="$1" state out=""
    state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" == "running" ]]; then
        ok "Container $id läuft (Status: running)"
        return 0
    fi
    warn "Container $id läuft NICHT (Status: ${state:-unbekannt}) – 'pct create --start 1' hat es nicht gestartet."
    info "Start-Versuch mit vollständiger Fehlerausgabe:"
    out=$(pct start "$id" 2>&1 || true)
    while IFS= read -r line; do
        [[ -n "$line" ]] && echo "    $line"
    done <<< "$out"
    if pct status "$id" 2>/dev/null | grep -q 'status: running'; then
        warn "Container $id läuft nach manuellem pct start – fahre fort."
        return 0
    fi
    die "Container $id startet nicht.\n  pct start sagte: ${out:-<keine Ausgabe>}\n  Häufigste Ursache: Template-Architektur ≠ Host-Architektur ($(uname -m) → $(host_arch || echo unbekannt)) oder fehlende Ressourcen.\n  Manuell prüfen: pct start $id && pct status $id"
}

create_container() {
    CURRENT_STAGE="Container-Erstellung"
    local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
    if [[ "$CT_IP" != "dhcp" && -n "$CT_GATEWAY" ]]; then
        net0+=",gw=${CT_GATEWAY}"
    fi
    net0+=",firewall=0"

    local -a ssh_keys_args=()
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
            info "Lade SSH-Public-Key herunter ..."
            wget -q --tries=3 -O "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
        elif [[ -f "$CT_SSHKEY" ]]; then
            cp "$CT_SSHKEY" "$TMP_DIR/sshkey.pub"
        else
            die "SSH-Key-Datei nicht gefunden: $CT_SSHKEY"
        fi
        [[ -s "$TMP_DIR/sshkey.pub" ]] || die "SSH-Key-Datei ist leer: $CT_SSHKEY"
        ssh_keys_args=(--ssh-public-keys "$TMP_DIR/sshkey.pub")
    fi

    local -a args=(
        "$CT_ID" "$TEMPLATE_VOLID"
        --hostname "$CT_HOSTNAME"
        --cores "$CT_CORES"
        --memory "$CT_MEMORY"
        --swap "$CT_SWAP"
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}"
        --net0 "$net0"
        --unprivileged "$UNPRIV"
        --features "nesting=1,keyctl=1"
        --onboot 1
        --start 1
        --description "Lector - language learning reader (https://github.com/heuwels/lector)"
    )
    [[ -n "$CT_PASSWORD" ]] && args+=(--password "$CT_PASSWORD")
    if [[ ${#ssh_keys_args[@]} -gt 0 ]]; then
        args+=("${ssh_keys_args[@]}")
    fi

    info "Erstelle Container ${CT_ID}: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk auf ${CT_STORAGE}"
    # Proxmox erbt die umask beim Anlegen von Verzeichnissen wie /etc.
    (umask 022; pct create "${args[@]}")
    verify_ct_started "$CT_ID"

    pct set "$CT_ID" --onboot 1 >/dev/null
    local onboot_cfg
    onboot_cfg=$(pct config "$CT_ID" 2>/dev/null | awk -F': ' '/^onboot:/ {print $2; exit}' || true)
    if [[ -n "$onboot_cfg" && "$onboot_cfg" != "1" ]]; then
        pct set "$CT_ID" --onboot 1 >/dev/null || true
        onboot_cfg=$(pct config "$CT_ID" 2>/dev/null | awk -F': ' '/^onboot:/ {print $2; exit}' || true)
    fi
    ok "Container ${CT_ID} erstellt und gestartet (onboot: ${onboot_cfg:-1})"
}

wait_for_ct_network() {
    local id="$1" tries=0 ip=""
    CURRENT_STAGE="Container-Netzwerk"
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if (( tries >= 60 )); then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    local id="$1" ok_count=0 tries=0
    CURRENT_STAGE="DNS-Prüfung"
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts get.docker.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if (( ok_count >= 3 )); then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if (( tries >= 10 )); then
            break
        fi
        sleep 2
    done

    local host_ns ns_list
    host_ns=$(awk '/^nameserver/ && $2 !~ /^127\./ {print $2; exit}' /etc/resolv.conf 2>/dev/null || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    [[ -n "$host_ns" ]] && ns_list="$host_ns $ns_list"
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts get.docker.com >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1"
}

ensure_ct_running() {
    local ct_id="$1" state
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    state="${state#status: }"
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -2; then
        die "Container $ct_id konnte nicht gestartet werden.\n  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    fi
    info "Warte auf Netzwerk des Containers ..."
    local i="" ip=""
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

# ── Datensicherung im Container ────────────────────────────────────────────
lector_data_dir() {
    docker inspect --format '{{range .Mounts}}{{if and (eq .Destination "/app/data") (eq .Type "bind")}}{{.Source}}{{end}}{{end}}' lector
}

write_data_backup() (
    local data_dir="$1" backup_store="$2" prefix="$3" keep="$4"
    local archive partial
    [[ -n "$data_dir" && -d "$data_dir" ]] || return 1
    mkdir -p -- "$backup_store" || return 1
    partial=$(mktemp "$backup_store/.${prefix}-XXXXXXXX") || return 1
    trap 'rm -f -- "$partial"' EXIT
    archive="$backup_store/${prefix}-$(date +%Y%m%d-%H%M%S)-${partial##*-}.tar.gz"
    tar -czf "$partial" -C "$data_dir" . || return 1
    mv -T -- "$partial" "$archive" || return 1
    trap - EXIT

    find "$backup_store" -maxdepth 1 -type f -name "${prefix}-*.tar.gz" -printf '%T@ %p\0' |
        sort -zrn | tail -z -n "+$((keep + 1))" | cut -z -d ' ' -f 2- |
        xargs -0r rm -f -- >&2 || true
    printf '%s\n' "$archive"
)

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
write_inner_script() {
    {
        printf '#!/usr/bin/env bash\n'
        declare -f lector_data_dir write_data_backup
        cat <<'INNEREOF'
# =============================================================================
# Lector In-Container-Setup (idempotent – safe für Update & Re-Run)
# Variablen via env: APP_DIR, LECTOR_VERSION_IN, WEB_PORT_IN, DICT_LANGS_IN,
#                    OLLAMA_ENABLED_IN, OLLAMA_MODEL_IN, CT_IP_IN,
#                    PIN_VERSION_IN, PORT_PINNED_IN, LANGS_PINNED_IN,
#                    BACKUP_STORE_IN, HOST_DNS
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C
if [[ -z "${HARNESS_STATE:-}" ]]; then
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
fi

err(){ echo "✘ $1" >&2; }
ok(){ echo "✔ $1"; }
warn(){ echo "⚠ $1"; }
die(){ err "$1"; exit 1; }

: "${APP_DIR:?APP_DIR fehlt (env)}"
: "${LECTOR_VERSION_IN:=latest}"
: "${WEB_PORT_IN:=3400}"
: "${DICT_LANGS_IN:=it,en}"
: "${OLLAMA_ENABLED_IN:=0}"
: "${OLLAMA_MODEL_IN:=}"
: "${CT_IP_IN:=}"
: "${PIN_VERSION_IN:=0}"
: "${PORT_PINNED_IN:=0}"
: "${LANGS_PINNED_IN:=0}"
: "${BACKUP_STORE_IN:=/var/backups/lector}"

API_PORT=3457
OLLAMA_ACTIVE=0
[[ "$OLLAMA_ENABLED_IN" == "1" ]] && OLLAMA_ACTIVE=1

echo ">>> Basis-Tools sicherstellen (curl, ca-certificates, openssl) ..."
if ! command -v curl >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1 || [[ ! -f /etc/ssl/certs/ca-certificates.crt ]]; then
    apt_ok=0
    for attempt in 1 2 3 4 5; do
        if apt-get update -qq -o Acquire::Retries=3 \
           && apt-get install -y -qq curl ca-certificates openssl; then
            apt_ok=1
            break
        fi
        echo "    apt-Versuch ${attempt}/5 fehlgeschlagen (Lock?) – warte 10 s" >&2
        sleep 10
    done
    [[ "$apt_ok" -eq 1 ]] || die "apt-Installation von curl/ca-certificates/openssl nach 5 Versuchen fehlgeschlagen"
    apt-get check >/dev/null
fi

echo ">>> DNS festnageln (DHCP-DNS des Netzes ist unzuverlässig) ..."
mkdir -p /etc/dhcp/dhclient-enter-hooks.d
printf 'make_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns
{
    echo "domain home.arpa"
    echo "search home.arpa"
    echo "nameserver ${HOST_DNS:-1.1.1.1}"
    echo "nameserver 1.1.1.1"
    echo "nameserver 8.8.8.8"
    echo "nameserver 9.9.9.9"
} > /etc/resolv.conf

echo ">>> Docker installieren / prüfen ..."
if ! command -v docker >/dev/null 2>&1; then
    curl -fsSL --retry 3 "https://get.docker.com" -o /tmp/get-docker.sh
    sh /tmp/get-docker.sh >/dev/null 2>&1 || sh /tmp/get-docker.sh
else
    echo "    Docker bereits vorhanden: $(docker --version 2>/dev/null || echo 'unbekannt')"
fi
if ! docker compose version >/dev/null 2>&1; then
    die "docker compose (v2-Plugin) fehlt – get.docker.com hätte es installieren müssen."
fi
compose_raw="$(docker compose version 2>/dev/null || true)"
if [[ "$compose_raw" =~ ([0-9]+)\.([0-9]+) ]]; then
    c_major="${BASH_REMATCH[1]}"
    c_minor="${BASH_REMATCH[2]}"
    if (( c_major < 2 || (c_major == 2 && c_minor < 24) )); then
        die "Docker Compose ist zu alt (${compose_raw}) – Lector braucht Docker Compose ≥ 2.24."
    fi
fi
systemctl enable docker >/dev/null 2>&1 || true
if ! docker info >/dev/null 2>&1; then
    systemctl start docker
    for _ in $(seq 1 30); do
        if docker info >/dev/null 2>&1; then break; fi
        sleep 1
    done
    docker info >/dev/null 2>&1 || die "Docker-Daemon startet nicht. Debug: journalctl -u docker -e"
fi
ok "Docker bereit: $(docker --version 2>/dev/null | head -n1 || echo unbekannt)"

mkdir -p "$APP_DIR" "$APP_DIR/data"
cd "$APP_DIR"
exec 9>"$APP_DIR/.maintenance.lock"
flock -n 9 || die "Lector wird bereits gewartet (Update oder Backup)."

previous_config=$(mktemp -d)
for file in .env docker-compose.yml; do
    if [[ -f "$file" ]]; then cp -a -- "$file" "$previous_config/"; fi
done
restore_config=1
restart_previous=0
cleanup_update() {
    local status=$? file
    if [[ "$restore_config" == 1 ]]; then
        for file in .env docker-compose.yml; do
            if [[ -f "$previous_config/$file" ]]; then
                mv -f -- "$previous_config/$file" "$APP_DIR/$file" || warn "Konnte $file nicht wiederherstellen."
            else
                rm -f -- "$APP_DIR/$file" || true
            fi
        done
        if [[ "$restart_previous" == 1 ]]; then
            systemctl start lector || warn "Vorheriger Lector-Dienst konnte nicht gestartet werden."
        fi
    fi
    rm -rf -- "$previous_config"
    return "$status"
}
trap cleanup_update EXIT

echo ">>> Compose-Datei schreiben (Lector-Web ${WEB_PORT_IN}, API ${API_PORT}) ..."
cat > "$APP_DIR/docker-compose.yml.new" <<'COMPOSEEOF'
services:
  # Optional local model server. It does not start by default. To start it,
  # run `docker compose --profile ollama up -d`, then pull a model:
  # `docker compose exec ollama ollama pull llama3.1:8b`. Then set
  # LLM_PROVIDER=openai.
  ollama:
    image: ollama/ollama:latest
    profiles: ["ollama"]
    container_name: lector-ollama
    restart: unless-stopped
    volumes:
      - ollama-data:/root/.ollama
    # NVIDIA GPU on Linux: remove the # from the block below. The host needs
    # the NVIDIA Container Toolkit.
    # deploy:
    #   resources:
    #     reservations:
    #       devices:
    #         - driver: nvidia
    #           count: all
    #           capabilities: [gpu]

  lector:
    # Pulled through registry.lector.dev, which counts pulls so we have a rough
    # idea how many installs exist. No IP address is stored — see
    # https://lector.dev/privacy/
    image: registry.lector.dev/lector:${LECTOR_VERSION:-latest}
    # Use this instead if you would rather not be included in rough install
    # statistics gathering. Identical image, pulled straight from GitHub.
    # image: ghcr.io/heuwels/lector:${LECTOR_VERSION:-latest}
    container_name: lector
    restart: unless-stopped
    # Every key in .env also goes to the container. This passes the variables
    # that the list below does not name, for example GOOGLE_CLOUD_API_KEY and
    # the BETTER_AUTH_* values of cloud mode.
    env_file:
      - path: .env
        required: false
    volumes:
      - ${DATA_PATH:-./data}:/app/data
      # On-device dictionaries (#438). The image ships none of them, so this
      # volume must outlive an image pull. Without it every `docker compose
      # pull && up -d` throws the files away and downloads them again.
      #
      # A named volume, not a path under DATA_PATH: the dictionaries are large
      # and re-downloadable, so they stay out of whatever backs up your data
      # directory. Set DICT_DIR=/app/data/dict instead if you would rather keep
      # one directory for everything.
      - lector-dict:/app/dict
    ports:
      - "${WEB_PORT:-3400}:3000"
      # The Hono API is published on a fixed host :3457; the browser is told
      # where to reach it via API_URL below (which carries host + port).
      - "3457:3457"
    environment:
      - NODE_ENV=production
      - DATA_DIR=/app/data
      # Deployment mode — selfhost (default) or cloud. Cloud refuses to boot
      # until accounts/auth ship (#218; seam tracked in #242).
      - LECTOR_MODE=${LECTOR_MODE:-selfhost}
      # Browser-facing API origin — the web app calls Hono directly, so this
      # must be reachable FROM THE BROWSER (the host/port you open the app on),
      # not an internal Docker name. Injected into /__env.js at startup. Unset →
      # falls back to http://localhost:3457 (only correct when browsing locally).
      - API_URL=${API_URL:-}
      - LLM_PROVIDER=${LLM_PROVIDER:-anthropic}
      # OpenAI-compatible backend — points at the bundled ollama service by default.
      - OPENAI_COMPAT_URL=${OPENAI_COMPAT_URL:-http://ollama:11434}
      - OPENAI_COMPAT_MODEL=${OPENAI_COMPAT_MODEL:-llama3.1:8b}
      # Optional model for Simplify only. Empty: the model above.
      - OPENAI_COMPAT_SIMPLIFY_MODEL=${OPENAI_COMPAT_SIMPLIFY_MODEL:-}
      - ANTHROPIC_API_KEY=${ANTHROPIC_API_KEY:-}
      - CLAUDE_OAUTH_TOKEN=${CLAUDE_OAUTH_TOKEN:-}
      # Background word→domain classifier that feeds the fluency radar. The
      # code gate defaults OFF (so tests never fire LLM calls), so deployments
      # must opt in — without this the radar reads "pending classification"
      # forever. Runs on the provider above; set 0 to disable, or point
      # CLASSIFY_LLM_URL at a dedicated OpenAI-compatible endpoint.
      - CLASSIFY_WORKER=${CLASSIFY_WORKER:-1}
      # Your own text-to-speech server (#663): any OpenAI-compatible
      # POST /v1/audio/speech backend, for example Speaches or Kokoro-FastAPI.
      # Unset → Google Cloud TTS, or the browser voice. See .env.example.
      - TTS_URL=${TTS_URL:-}
      - TTS_API_KEY=${TTS_API_KEY:-}
      - TTS_MODEL=${TTS_MODEL:-}
      - TTS_VOICE=${TTS_VOICE:-}
      - TTS_FORMAT=${TTS_FORMAT:-}
      - TTS_SEND_LANGUAGE=${TTS_SEND_LANGUAGE:-}
      # Error tracking + tracing (optional). One DSN covers the API and, via
      # /__env.js, the browser. Point it at Sentry.io, self-hosted Sentry, or
      # GlitchTip. Unset → Sentry stays off.
      - SENTRY_DSN=${SENTRY_DSN:-}
      - SENTRY_TRACES_SAMPLE_RATE=${SENTRY_TRACES_SAMPLE_RATE:-}
      # On-device dictionaries (#438). Unset downloads a dictionary when you
      # add its language in the picker. Name languages to pre-fetch them at
      # boot, or use `all` for every published language.
      - DICT_LANGS=${DICT_LANGS:-}
      # Hidden language packs that the pickers offer on this deployment (#585),
      # as a comma-separated list of codes, for example `en`. Interface only:
      # the API accepts every pack. Injected into /__env.js at startup.
      - LECTOR_PREVIEW_LANGUAGES=${LECTOR_PREVIEW_LANGUAGES:-}
      # Set to 0 to never download. Use it with the `:full` image tag, which
      # bakes every dictionary, for an install with no internet.
      - DICT_FETCH=${DICT_FETCH:-}
      # The API reads the release notes from GitHub for "What's new" and the
      # update notice. Set to 0 to never call GitHub.
      - RELEASE_FETCH=${RELEASE_FETCH:-}
      # Move the dictionaries under your data directory instead of the named
      # volume above. Both paths must agree.
      - DICT_DIR=${DICT_DIR:-/app/dict}
    healthcheck:
      # Checks the web app and the API. The API answers 503 when it cannot
      # open its database or write its data folder (#607).
      test: ["CMD", "node", "-e", "Promise.all(['http://localhost:3000', 'http://localhost:3457/health'].map(u => fetch(u))).then(rs => process.exit(rs.every(r => r.ok) ? 0 : 1)).catch(() => process.exit(1))"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 40s

volumes:
  ollama-data:
  lector-dict:
COMPOSEEOF
if [[ -f "$APP_DIR/docker-compose.yml" ]] && ! cmp -s "$APP_DIR/docker-compose.yml" "$APP_DIR/docker-compose.yml.new"; then
    cp -a "$APP_DIR/docker-compose.yml" "$APP_DIR/docker-compose.yml.bak"
    echo "    bestehende Compose-Datei gesichert: docker-compose.yml.bak"
fi
mv -f "$APP_DIR/docker-compose.yml.new" "$APP_DIR/docker-compose.yml"

echo ">>> .env erzeugen/prüfen (bestehende Konfiguration bleibt bei Update erhalten) ..."
ENV_FILE="$APP_DIR/.env"
FRESH=0
if [[ ! -f "$ENV_FILE" ]]; then
    cat > "$ENV_FILE" <<'ENVBASEEOF'
# Lector Configuration
# Copy to .env and adjust as needed

# Image version. Pin a version, or use 'latest'.
# A pinned version carries no 'v' prefix. Write 3.10.0, not v3.10.0. The git tag
# on GitHub keeps the prefix, and the image tag drops it.
LECTOR_VERSION=latest

# Deployment mode: "selfhost" (default) or "cloud". Leave as-is for a
# self-hosted instance. "cloud" is the future managed offering and refuses to
# boot until accounts/auth ship (heuwels/lector#218; seam tracked in #242) —
# except behind a declared authenticating gateway (LECTOR_CLOUD_GATE=external,
# the canary shape; see deploy/cloud/).
LECTOR_MODE=selfhost

# Host port for the web interface
WEB_PORT=3400

# Browser-facing API origin. The web app (in the user's browser) calls the Hono
# API directly, so set this to the URL the browser uses to reach it: your host
# plus the API's published port (3457) — e.g. http://lector.my-host:3457. Must be
# reachable FROM THE BROWSER, not an internal Docker name. Injected into
# /__env.js at container start. Unset → falls back to http://localhost:3457
# (only correct when browsing from the Docker host itself).
API_URL=http://localhost:3457

# Hidden language packs that the pickers offer on this deployment, as a
# comma-separated list of codes. A hidden pack is not ready for learners yet.
# Set it only on a test deployment. Leave it empty to offer no hidden pack.
LECTOR_PREVIEW_LANGUAGES=

# Persistent data location
DATA_PATH=./data

# On-device dictionaries. The image ships none of them. Lector downloads the
# dictionary for a language when you add that language in the picker, and keeps
# it in the `lector-dict` volume. The download runs in the background, and the
# language works at once because a word with no entry yet goes to the AI lookup.
#
# Name languages here to pre-fetch them at boot instead. Use `all` for every
# published language. Leave it empty to download only what you add.
DICT_LANGS=

# Set to 0 to never download. Pair it with the `:full` image tag,
# which bakes every dictionary, for an install with no internet.
DICT_FETCH=

# The API reads the release notes from GitHub, at most once in six hours. The
# "What's new" dialog shows them after an update, and Settings > About tells you
# about a newer release. Set to 0 to never call GitHub. The dialog then gives a
# link to the releases page.
RELEASE_FETCH=

# Where the dictionaries live inside the container. The default is the
# `lector-dict` volume, which keeps ~2.6 GB of re-downloadable data out of your
# DATA_PATH backups. Set /app/data/dict to keep one directory for everything.
DICT_DIR=/app/dict

# Optional services. Set to `ollama` to start the bundled Ollama model server
# with Lector. Then pull a model with
# `docker compose exec ollama ollama pull llama3.1:8b` and set LLM_PROVIDER=openai.
# Leave it empty to run Lector alone.
COMPOSE_PROFILES=

# LLM provider for translations: "anthropic" (cloud) or "openai" (OpenAI-compatible
# local/self-hosted server — the bundled Ollama service, LM Studio, vLLM, …)
LLM_PROVIDER=anthropic

# Model served by the OpenAI-compatible backend (used when LLM_PROVIDER=openai)
OPENAI_COMPAT_MODEL=llama3.1:8b
# Optional model for `Simplify` only. If it is empty, `Simplify` uses the model above.
# OPENAI_COMPAT_SIMPLIFY_MODEL=

# Anthropic API key (only needed when LLM_PROVIDER=anthropic)
ANTHROPIC_API_KEY=

# Claude OAuth token (Pro/Team plan credits — preferred over API key)
# Obtain via: claude setup-token
CLAUDE_OAUTH_TOKEN=

# Error tracking + tracing (optional, opt-in). Set SENTRY_DSN to your own
# Sentry.io, self-hosted Sentry, or GlitchTip project — one DSN covers the API
# and, via /__env.js, the browser. Unset → Sentry stays completely off.
# (NEXT_PUBLIC_SENTRY_DSN only matters when building your own image; on the
# prebuilt image the DSN is injected at runtime, so set just SENTRY_DSN.)
SENTRY_DSN=
# Trace sampling rate 0–1 (server/API). 0 = errors only, no traces. Default 1.0.
# SENTRY_TRACES_SAMPLE_RATE=

# Cloud analytics only. Leave both unset on a self-hosted install.
# ANALYTICS_FORWARDING_URL is the Umami origin. No path.
# ANALYTICS_WEBSITE_ID is the Umami website UUID for this deployment.
# ANALYTICS_FORWARDING_URL=
# ANALYTICS_WEBSITE_ID=
ENVBASEEOF
    FRESH=1
fi
chmod 600 "$ENV_FILE"

dotenv_get() {
    local key=$1 line
    [[ -f .env ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            "$key"=*) printf '%s' "${line#*=}"; return 0 ;;
        esac
    done < .env
    return 0
}
dotenv_set() {
    local key=$1 value=$2 tmp line updated=false
    tmp=$(mktemp .env.tmp.XXXXXXXX)
    if [[ -f .env ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            case "$line" in
                "$key"=*) printf '%s=%s\n' "$key" "$value"; updated=true ;;
                *) printf '%s\n' "$line" ;;
            esac
        done < .env > "$tmp"
        if [[ "$updated" != "true" ]]; then
            printf '%s=%s\n' "$key" "$value" >> "$tmp"
        fi
    else
        printf '%s=%s\n' "$key" "$value" > "$tmp"
    fi
    mv -f "$tmp" .env
}

if [[ "$FRESH" == "1" ]]; then
    dotenv_set LECTOR_VERSION "$LECTOR_VERSION_IN"
    dotenv_set LECTOR_MODE "selfhost"
    dotenv_set WEB_PORT "$WEB_PORT_IN"
    dotenv_set DATA_PATH "./data"
    dotenv_set DICT_LANGS "$DICT_LANGS_IN"
    [[ -n "$CT_IP_IN" ]] && dotenv_set API_URL "http://${CT_IP_IN}:${API_PORT}"
else
    if [[ "$PIN_VERSION_IN" == "1" ]]; then
        dotenv_set LECTOR_VERSION "$LECTOR_VERSION_IN"
    fi
    if [[ "$PORT_PINNED_IN" == "1" ]]; then
        dotenv_set WEB_PORT "$WEB_PORT_IN"
    fi
    if [[ "$LANGS_PINNED_IN" == "1" ]]; then
        dotenv_set DICT_LANGS "$DICT_LANGS_IN"
    fi
    [[ -n "$(dotenv_get DATA_PATH)" ]] || dotenv_set DATA_PATH "./data"
    if [[ -z "$(dotenv_get API_URL)" ]]; then
        [[ -n "$CT_IP_IN" ]] && dotenv_set API_URL "http://${CT_IP_IN}:${API_PORT}"
    fi
fi
chmod 600 .env

# Lokale KI (Ollama): Flag aktiv ODER bereits in .env konfiguriert (Update).
if [[ "$OLLAMA_ACTIVE" != "1" ]]; then
    cur_profiles="$(dotenv_get COMPOSE_PROFILES)"
    case ",$cur_profiles," in
        *,ollama,*) OLLAMA_ACTIVE=1 ;;
    esac
fi
if [[ "$OLLAMA_ACTIVE" == "1" ]]; then
    dotenv_set COMPOSE_PROFILES "ollama"
    dotenv_set LLM_PROVIDER "openai"
    if [[ -n "$OLLAMA_MODEL_IN" ]]; then
        dotenv_set OPENAI_COMPAT_MODEL "$OLLAMA_MODEL_IN"
    fi
    if [[ -z "$(dotenv_get OPENAI_COMPAT_MODEL)" ]]; then
        dotenv_set OPENAI_COMPAT_MODEL "llama3.2:3b"
    fi
    echo "    Lokale KI (Ollama) aktiv, Modell: $(dotenv_get OPENAI_COMPAT_MODEL)"
fi

echo ">>> API_URL-Automatik + systemd-Unit schreiben ..."
cat > "$APP_DIR/refresh-api-url.sh" <<'RAPIEOF'
#!/usr/bin/env bash
# Aktualisiert API_URL in .env, wenn sich die CT-IP ändert (DHCP).
# Wird von systemd als ExecStartPre vor `docker compose up` aufgerufen.
# Nur automatisch verwaltete Werte (http://<IPv4>:<port>) werden angepasst;
# ein eigener HTTPS-/Hostname-Wert (z. B. Reverse-Proxy) bleibt unangetastet.
set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE="${LECTOR_ENV_FILE:-$APP_DIR/.env}"
[[ -f "$ENV_FILE" ]] || exit 0

IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
[[ -n "$IP" ]] || exit 0

current="$(sed -n 's/^API_URL=//p' "$ENV_FILE" | tail -n 1 | tr -d '\r')"
if [[ -z "$current" ]] || [[ "$current" =~ ^http://[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$ ]]; then
    new_url="http://${IP}:3457"
    [[ "$current" == "$new_url" ]] && exit 0
    tmp="$ENV_FILE.tmp.$$"
    awk -v new="$new_url" 'BEGIN{done=0} /^API_URL=/{print "API_URL=" new; done=1; next} {print} END{if(!done) print "API_URL=" new}' "$ENV_FILE" > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$ENV_FILE"
    echo "API_URL aktualisiert: $new_url"
fi
RAPIEOF
chmod 755 "$APP_DIR/refresh-api-url.sh"

cat > /etc/systemd/system/lector.service <<'UNITEOF'
[Unit]
Description=Lector - language learning reader (Docker Compose)
Wants=network-online.target
After=network-online.target docker.service
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=/opt/lector
ExecStartPre=/opt/lector/refresh-api-url.sh
ExecStart=/usr/bin/docker compose --project-directory /opt/lector up --remove-orphans
ExecStop=/usr/bin/docker compose --project-directory /opt/lector stop
Restart=always
RestartSec=15
TimeoutStopSec=90

[Install]
WantedBy=multi-user.target
UNITEOF
echo ">>> Datenverzeichnis vorbereiten (UID 1001, wie im Lector-Image) ..."
mkdir -p "$APP_DIR/data"
if chown -R 1001:1001 "$APP_DIR/data" 2>/dev/null; then
    echo "    data/ gehört 1001:1001"
else
    warn "chown 1001:1001 nicht möglich – Lector-Image nutzt ggf. andere Rechte"
fi

echo ">>> Compose-Konfiguration validieren ..."
docker compose --project-directory "$APP_DIR" config -q || die "docker compose config meldet Fehler (Compose-Datei/.env prüfen).\n  Debug: cd $APP_DIR && docker compose config"

echo ">>> Images ziehen ..."
pull_ok=0
for attempt in 1 2 3; do
    if docker compose --project-directory "$APP_DIR" pull; then
        pull_ok=1
        break
    fi
    echo "    Pull-Versuch ${attempt}/3 fehlgeschlagen – warte 10 s und retry ..."
    sleep 10
done
if [[ "$pull_ok" -ne 1 ]]; then
    die "docker compose pull nach 3 Versuchen fehlgeschlagen.\n  Debug: cd $APP_DIR && docker compose pull"
fi
ok "Images gepullt"

if systemctl is-active --quiet lector; then
    restart_previous=1
    systemctl stop lector
fi
if [[ "$FRESH" != "1" ]]; then
    echo ">>> Auto-Backup der Daten vor dem Update ..."
    [[ "$(docker inspect --format '{{.State.Running}}' lector 2>/dev/null || true)" != true ]] ||
        die "Lector schreibt noch in das Datenverzeichnis. Stoppe den Docker-Container vor dem Update."
    data_dir=$(lector_data_dir 2>/dev/null || true)
    if [[ -z "$data_dir" ]] && ! docker inspect lector >/dev/null 2>&1; then
        # A setup retry may have data but no Docker container yet.
        data_dir=$(dotenv_get DATA_PATH)
        if [[ "$data_dir" == ./* ]]; then data_dir="$APP_DIR/${data_dir#./}"; fi
    fi
    bk_file=$(write_data_backup "$data_dir" "$BACKUP_STORE_IN" pre-update 5) ||
        die "Auto-Backup fehlgeschlagen. Das Update wurde abgebrochen."
    echo "    Auto-Backup: $bk_file"
fi

echo ">>> Stack über systemd starten (lector.service) ..."
systemctl daemon-reload
systemctl enable lector
systemctl start lector
restore_config=0

echo ">>> Warte auf Healthcheck (API http://127.0.0.1:${API_PORT}/health) ..."
HEALTH_OK=""
api_resp=""
for _ in $(seq 1 90); do
    api_resp=$(curl -sS --max-time 3 "http://127.0.0.1:${API_PORT}/health" 2>/dev/null || true)
    if [[ "$api_resp" == *'"ok":true'* ]]; then
        HEALTH_OK=1
        break
    fi
    sleep 2
done
if [[ "$HEALTH_OK" != "1" ]]; then
    die "API-Healthcheck antwortet nicht mit \"ok\":true (letzte Antwort: ${api_resp:-keine}).\n  Debug: cd $APP_DIR && docker compose ps -a && docker compose logs --tail 60 lector"
fi
ok "API-Healthcheck OK"

ui_code="000"
for _ in $(seq 1 60); do
    ui_code=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' "http://127.0.0.1:${WEB_PORT_IN}/" || true)
    if [[ "$ui_code" =~ ^[23][0-9][0-9]$ ]]; then break; fi
    sleep 2
done
if ! [[ "$ui_code" =~ ^[23][0-9][0-9]$ ]]; then
    die "Web-UI antwortet nicht (HTTP ${ui_code:-keiner} auf Port ${WEB_PORT_IN}).\n  Debug: cd $APP_DIR && docker compose logs --tail 60 lector"
fi
ok "Web-UI antwortet (HTTP ${ui_code})"

envjs="$(curl -sS --max-time 5 "http://127.0.0.1:${WEB_PORT_IN}/__env.js" 2>/dev/null || true)"
if [[ -n "$envjs" ]]; then
    ok "__env.js ausgeliefert"
else
    warn "__env.js leer – API_URL-Prüfung übersprungen"
fi

for path in /manifest.webmanifest /sw.js /icons/icon-192.png /icons/icon-512.png /icons/icon-maskable-192.png /icons/icon-maskable-512.png; do
    pcode=$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "http://127.0.0.1:${WEB_PORT_IN}${path}" || true)
    if [[ "$pcode" != "200" ]]; then
        die "PWA-Datei ${path} liefert HTTP ${pcode:-keiner} (Lector-Image/Route prüfen)."
    fi
done
ok "PWA-Bausteine erreichbar (manifest.webmanifest, sw.js, Icons 192/512/maskable)"

if [[ "$OLLAMA_ACTIVE" == "1" ]]; then
    model="$(dotenv_get OPENAI_COMPAT_MODEL)"
    [[ -n "$model" ]] || model="llama3.2:3b"
    echo ">>> Warte auf Ollama-Container ..."
    ollama_ok=""
    for _ in $(seq 1 60); do
        ps_out="$(docker compose --project-directory "$APP_DIR" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)"
        if [[ "$ps_out" == *"ollama running"* ]]; then
            ollama_ok=1
            break
        fi
        sleep 2
    done
    if [[ "$ollama_ok" != "1" ]]; then
        die "Ollama-Container läuft nicht (Profil ollama).\n  Debug: cd $APP_DIR && docker compose ps -a"
    fi
    echo ">>> Lade lokales KI-Modell ${model} (kann einige Minuten dauern) ..."
    model_ok=0
    for attempt in 1 2 3; do
        if timeout 1200 docker compose --project-directory "$APP_DIR" exec -T ollama ollama pull "$model"; then
            model_ok=1
            break
        fi
        echo "    Modell-Pull ${attempt}/3 fehlgeschlagen – warte 10 s ..."
        sleep 10
    done
    if [[ "$model_ok" -ne 1 ]]; then
        die "Ollama-Modell '${model}' konnte nicht geladen werden.\n  Debug: cd $APP_DIR && docker compose exec ollama ollama pull ${model}"
    fi
    ok "Ollama-Modell ${model} geladen"
fi

echo ">>> Anki-API-Token für Lector Sync bereitstellen ..."
if [[ ! -s "$APP_DIR/anki-token.txt" ]]; then
    tok_resp="$(curl -sS --max-time 10 -X POST "http://127.0.0.1:${API_PORT}/api/tokens" \
        -H 'Content-Type: application/json' \
        -d '{"name":"Anki Sync (Installer)","scopes":["anki:read","anki:write"]}' 2>/dev/null || true)"
    tok="$(printf '%s' "$tok_resp" | sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
    if [[ -n "$tok" ]]; then
        printf '%s\n' "$tok" > "$APP_DIR/anki-token.txt"
        chmod 600 "$APP_DIR/anki-token.txt"
        ok "Anki-API-Token erzeugt (Scope anki:read/anki:write)"
    else
        warn "Anki-API-Token konnte nicht automatisch erzeugt werden – später in der UI unter Settings → API Tokens anlegen."
    fi
else
    ok "Anki-API-Token bereits vorhanden ($APP_DIR/anki-token.txt)"
fi

echo ">>> Aufräumen ..."
rm -f /tmp/get-docker.sh
echo ">>> Setup abgeschlossen."
INNEREOF
    } > "$TMP_DIR/setup-inner.sh"
}

run_inner_setup() {
    local ct_id="$1"
    header "⚙️  Installiere Lector im Container $ct_id"
    local host_dns=""
    host_dns=$(awk '/^nameserver/ && $2 !~ /^127\./ {print $2; exit}' /etc/resolv.conf 2>/dev/null || true)
    local ct_ip=""
    ct_ip=$(get_ct_ip "$ct_id")
    write_inner_script
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
    pct exec "$ct_id" -- env \
        APP_DIR="$APP_DIR" \
        LECTOR_VERSION_IN="$INNER_LECTOR_VERSION" \
        WEB_PORT_IN="$WEB_PORT" \
        DICT_LANGS_IN="$INNER_DICT_LANGS" \
        OLLAMA_ENABLED_IN="$INNER_OLLAMA_ENABLED" \
        OLLAMA_MODEL_IN="$INNER_OLLAMA_MODEL" \
        CT_IP_IN="$ct_ip" \
        PIN_VERSION_IN="$INNER_PIN_VERSION" \
        PORT_PINNED_IN="$INNER_PORT_PINNED" \
        LANGS_PINNED_IN="$INNER_LANGS_PINNED" \
        BACKUP_STORE_IN="$BACKUP_STORE" \
        HOST_DNS="${host_dns:-1.1.1.1}" \
        bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/lector-setup.log'
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code="" ct_ip="" api_url="" envjs="" profiles="" ps_out="" missing="" svc=""

    header "✅ Verifikation"

    while true; do
        if pct exec "$ct_id" -- systemctl is-active --quiet lector 2>/dev/null; then
            ok "Service lector läuft (systemctl is-active)"
            break
        fi
        tries=$((tries + 1))
        if (( tries >= 45 )); then
            die "Service lector läuft nicht.\n  Debug: pct exec $ct_id -- journalctl -u lector -e && pct exec $ct_id -- systemctl status lector"
        fi
        sleep 2
    done

    profiles=$(pct exec "$ct_id" -- sed -n 's/^COMPOSE_PROFILES=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    local services="lector"
    case ",$profiles," in
        *,ollama,*) services="lector ollama" ;;
    esac

    tries=0
    while true; do
        ps_out=$(pct exec "$ct_id" -- docker compose --project-directory "$APP_DIR" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
        missing=""
        for svc in $services; do
            if [[ "$ps_out" != *"$svc "* ]]; then
                missing+="${svc} "
            fi
        done
        if [[ -z "$missing" ]]; then
            break
        fi
        tries=$((tries + 1))
        if (( tries >= 30 )); then
            die "Compose-Services fehlen oder sind nicht hochgekommen: ${missing}\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR ps -a\n  Logs:  pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 50"
        fi
        sleep 2
    done
    ok "Compose-Services laufen (${services})"

    tries=0
    local in_ct_ok=""
    while true; do
        in_ct_ok=$(pct exec "$ct_id" -- curl -sS --max-time 3 "http://127.0.0.1:${API_PORT}/health" 2>/dev/null || true)
        if [[ "$in_ct_ok" == *'"ok":true'* ]]; then
            ok "API-Healthcheck im CT OK (http://127.0.0.1:${API_PORT}/health)"
            break
        fi
        tries=$((tries + 1))
        if (( tries >= 30 )); then
            die "API-Healthcheck antwortet nicht mit ok:true (letzte Antwort: ${in_ct_ok:-keine}).\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 50"
        fi
        sleep 2
    done

    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -z "$ct_ip" ]]; then
        warn "Container hat keine IP – Host-Erreichbarkeitscheck übersprungen."
        return 0
    fi

    api_url=$(pct exec "$ct_id" -- sed -n 's/^API_URL=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    local api_ok=""
    for _ in $(seq 1 15); do
        api_ok=$(curl -sS --max-time 5 "http://${ct_ip}:${API_PORT}/health" 2>/dev/null || true)
        if [[ "$api_ok" == *'"ok":true'* ]]; then break; fi
        sleep 1
    done
    if [[ "$api_ok" == *'"ok":true'* ]]; then
        ok "Vom Host erreichbar: http://${ct_ip}:${API_PORT}/health (API ok:true)"
    else
        warn "API im CT OK, aber vom Proxmox-Host nicht erreichbar (http://${ct_ip}:${API_PORT}/health)."
        info "Prüfe CT-Firewall (pct config $ct_id | grep -E 'net0|firewall') und Bridge-Setup."
    fi

    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ct_ip}:${WEB_PORT}/" 2>/dev/null || true)
    if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
        ok "Web-UI erreichbar: http://${ct_ip}:${WEB_PORT}/ (HTTP ${code})"
    else
        warn "Web-UI vom Host nicht erreichbar (HTTP ${code:-000} auf http://${ct_ip}:${WEB_PORT}/)."
    fi

    for svc in /manifest.webmanifest /sw.js /icons/icon-192.png /icons/icon-512.png; do
        code=$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "http://${ct_ip}:${WEB_PORT}${svc}" 2>/dev/null || true)
        if [[ "$code" == "200" ]]; then
            ok "PWA-Datei ${svc} → HTTP 200"
        else
            warn "PWA-Datei ${svc} → HTTP ${code:-000}"
        fi
    done

    envjs=$(curl -sS --max-time 5 "http://${ct_ip}:${WEB_PORT}/__env.js" 2>/dev/null || true)
    if [[ -n "$api_url" && "$envjs" == *"$api_url"* ]]; then
        ok "__env.js liefert API_URL=${api_url}"
    else
        warn "__env.js enthält die erwartete API_URL (${api_url:-?}) nicht – bitte Browser-Konsole prüfen."
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    local mode="${1:-install}"
    header "📚  ${APP_NAME} ist bereit!"

    local ct_ip="" version_inst="" port_inst="" api_url="" profiles="" model="" token=""
    ct_ip=$(get_ct_ip "$CT_ID")
    [[ -n "$ct_ip" ]] || ct_ip="<IP-ADRESSE>"
    version_inst=$(pct exec "$CT_ID" -- sed -n 's/^LECTOR_VERSION=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    port_inst=$(pct exec "$CT_ID" -- sed -n 's/^WEB_PORT=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    api_url=$(pct exec "$CT_ID" -- sed -n 's/^API_URL=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    profiles=$(pct exec "$CT_ID" -- sed -n 's/^COMPOSE_PROFILES=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    model=$(pct exec "$CT_ID" -- sed -n 's/^OPENAI_COMPAT_MODEL=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    token=$(pct exec "$CT_ID" -- cat "$APP_DIR/anki-token.txt" 2>/dev/null | tr -d '\r\n' || true)
    [[ -n "$port_inst" ]] || port_inst="$WEB_PORT"
    [[ -n "$api_url" ]] || api_url="http://${ct_ip}:${API_PORT}"

    local version_display="$version_inst"
    if [[ -z "$version_inst" || "$version_inst" == "latest" || "$version_inst" == "full" ]]; then
        local tag=""
        tag=$(resolve_latest_tag || true)
        version_display="${version_inst:-latest}${tag:+ (aktuell ${tag})}"
    fi

    local rootfs storage_info disk_info
    rootfs=$(pct config "$CT_ID" 2>/dev/null | LC_ALL=C awk -F': ' '/^rootfs/ {print $2; exit}' || true)
    storage_info="${CT_STORAGE:-}"
    [[ -z "$storage_info" && -n "$rootfs" ]] && storage_info="${rootfs%%:*}"
    disk_info=$(printf '%s\n' "$rootfs" | sed -n 's/.*size=\([^,]*\).*/\1/p' || true)
    [[ -n "$disk_info" ]] || disk_info="${CT_ROOTFS}G"

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  📚 Web-UI:      http://${ct_ip}:${port_inst}${NC}"
    echo -e "  ${GREEN}  🔌 API:         ${api_url}  (Health: /health)${NC}"
    echo -e "  ${GREEN}  📱 PWA:         „Zum Home-Bildschirm“ über Browser (HTTPS/localhost für Offline)${NC}"
    echo -e "  ${GREEN}  🐚 Konsole:     pct enter ${CT_ID}${NC}"
    if [[ -n "$CT_PASSWORD" && "$mode" == "install" ]]; then
        echo -e "  ${GREEN}  🔑 Root-PW:     ${CT_PASSWORD}${NC}"
    fi
    echo -e "  ${GREEN}  📦 Version:     ${version_display}  (Installer v${INSTALLER_VERSION})${NC}"
    echo -e "  ${GREEN}  💾 Ressourcen:  ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${disk_info} Disk (${storage_info:-auto})${NC}"
    if [[ ",$profiles," == *,ollama,* ]]; then
        echo -e "  ${GREEN}  🧠 Lokale KI:   Ollama aktiv (Modell ${model:-llama3.2:3b}) – kostenlos, CPU ggf. langsam${NC}"
    else
        echo -e "  ${GREEN}  🧠 Lokale KI:   aus (kostenlose KI: ${ONE_LINER} --update --ollama)${NC}"
    fi
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Anki / AnkiDroid (Lector Sync):${NC}"
    echo "  Addon-Code in Anki: 1098736891 („Lector Sync“)"
    echo "  api_url im Addon:   ${api_url}"
    if [[ "$mode" == "install" && -n "$token" ]]; then
        echo -e "  ${GREEN}api_token (einmalig): ${token}${NC}"
    elif [[ -n "$token" ]]; then
        echo "  api_token:          vorhanden (im CT: ${APP_DIR}/anki-token.txt)"
    else
        echo "  api_token:          in der UI unter Settings → API Tokens anlegen (Scope anki)"
    fi
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Backup:    ${ONE_LINER} --backup"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Logs:      pct exec ${CT_ID} -- docker compose --project-directory ${APP_DIR} logs -f"
    echo ""
    echo -e "  ${CYAN}Hinweise:${NC}"
    echo "  • Selfhost-Modus = ein Nutzer ohne Login (LECTOR_MODE=selfhost) → nur im LAN betreiben."
    echo "  • Oberfläche ist Englisch/Spanisch. Deutsch als Glossensprache braucht KI (--ollama);"
    echo "    On-Device-Wörterbücher liefern derzeit nur englische Bedeutungen."
    echo "  • Daten (SQLite + Bücher) liegen in ${APP_DIR}/data – vor --update wird automatisch"
    echo "    nach ${BACKUP_STORE} gesichert; --backup kopiert ein tar.gz auf den Host."
    if [[ "$CT_IP" == "dhcp" ]]; then
        warn "CT hat DHCP – empfohlen: DHCP-Reservierung im Router oder --ip bei der Installation."
    fi
}

# ── Install ────────────────────────────────────────────────────────────────
apply_ollama_defaults() {
    if [[ "$OLLAMA" == "1" ]]; then
        if ! $RAM_EXPLICIT; then CT_MEMORY=6144; fi
        if ! $DISK_EXPLICIT; then CT_ROOTFS=20; fi
        info "Lokale KI (Ollama) aktiviert – Ressourcen angepasst: ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk."
    fi
}

do_install() {
    header "📚 Installiere ${APP_NAME} (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"
    CURRENT_STAGE="Vorbereitung"

    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    local existing="" replace_id=""
    if $FORCE_RECREATE && [[ -n "$CT_ID" ]] && id_in_use "$CT_ID"; then
        resolve_existing_ctid
        existing="$CT_ID"
    else
        existing=$(find_ct_id_by_hostname) || die "Container für '${CT_HOSTNAME}' nicht eindeutig ermittelt."
    fi
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            [[ -z "$CT_ID" || "$CT_ID" == "$existing" ]] ||
                die "Container '$CT_HOSTNAME' hat ID $existing. Prüfe --id vor dem Ersetzen."
            replace_id="$existing"
        else
            die "Container $existing mit Hostname '$CT_HOSTNAME' existiert bereits.\n  Update:  ${ONE_LINER} --update\n  Neu aufsetzen:  ${ONE_LINER} --force"
        fi
    fi

    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi
    if ! validate_ctid "$CT_ID" "$replace_id"; then
        exit 1
    fi

    apply_ollama_defaults

    # Interaktive Abfragen (Defaults in Klammern).
    if ! $NON_INTERACTIVE; then
        local input=""
        ask "Container-ID" "$CT_ID" input
        while ! validate_ctid "$input" "$replace_id"; do
            ask "Container-ID" "$CT_ID" input
        done
        CT_ID="$input"
        if [[ "$OLLAMA" != "1" ]]; then
            if ask_yes_no "Lokale KI (Ollama, kostenlos) aktivieren? (~6 GB RAM, 20 GB Disk; CPU-Modell langsam)" n; then
                OLLAMA="1"
                apply_ollama_defaults
            fi
        fi
        if [[ "$OLLAMA" == "1" ]] && ! $OLLAMA_MODEL_PINNED; then
            ask "Ollama-Modell" "$OLLAMA_MODEL" OLLAMA_MODEL
        fi
        ask "CPU-Kerne" "$CT_CORES" CT_CORES
        ask "RAM in MB" "$CT_MEMORY" CT_MEMORY
        ask "Disk in GB" "$CT_ROOTFS" CT_ROOTFS
        if ask_yes_no "Unprivileged Container (empfohlen)?" y; then
            UNPRIV=1
        else
            UNPRIV=0
            warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn nötig."
        fi
        local ip_default="$CT_IP"
        [[ "$ip_default" == "dhcp" ]] && ip_default=""
        ask "Statische IP (CIDR, leer = DHCP)" "$ip_default" CT_IP
        if [[ -z "$CT_IP" || "$CT_IP" == "null" ]]; then
            CT_IP="dhcp"
        fi
        if [[ "$CT_IP" != "dhcp" ]]; then
            ask "Gateway" "$CT_GATEWAY" CT_GATEWAY
        fi
        local password_input=""
        read -rs -p "Root-Passwort für den Container (leer = Vorgabe oder generieren): " password_input
        printf '\n'
        CT_PASSWORD="${password_input:-$CT_PASSWORD}"
    fi

    if ! [[ "$CT_CORES" =~ ^[0-9]+$ ]] || (( CT_CORES < 1 || CT_CORES > 128 )); then
        die "Ungültige CPU-Kernzahl: '$CT_CORES' (1–128 erwartet)"
    fi
    if ! [[ "$CT_MEMORY" =~ ^[0-9]+$ ]] || (( CT_MEMORY < 512 || CT_MEMORY > 1048576 )); then
        die "Ungültiger RAM-Wert: '$CT_MEMORY' MB (mind. 512 MB)"
    fi
    if ! [[ "$CT_SWAP" =~ ^[0-9]+$ ]]; then
        die "Ungültiger Swap-Wert: '$CT_SWAP' MB"
    fi
    if ! [[ "$CT_ROOTFS" =~ ^[0-9]+$ ]] || (( CT_ROOTFS < 4 || CT_ROOTFS > 4096 )); then
        die "Ungültige Disk-Größe: '$CT_ROOTFS' GB (4–4096 erwartet)"
    fi
    if [[ "$UNPRIV" != "0" && "$UNPRIV" != "1" ]]; then
        die "UNPRIV muss 0 oder 1 sein."
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(generate_root_password)
    fi
    if [[ "$WEB_PORT" == "$API_PORT" ]]; then
        die "Web-Port ${WEB_PORT} ist der feste API-Port – bitte --port anders wählen."
    fi

    INNER_LECTOR_VERSION="$LECTOR_VERSION"
    INNER_DICT_LANGS="$DICT_LANGS"
    INNER_OLLAMA_ENABLED="$OLLAMA"
    INNER_OLLAMA_MODEL="$OLLAMA_MODEL"
    INNER_PIN_VERSION="1"
    INNER_PORT_PINNED="1"
    INNER_LANGS_PINNED="1"

    select_storage
    select_template
    if [[ -n "$replace_id" ]]; then
        if ! $ASSUME_YES; then
            warn "Container $replace_id ($CT_HOSTNAME) wird mitsamt seinen Daten gelöscht."
            ask_yes_no "Container $replace_id wirklich ersetzen?" n || die "Abgebrochen. Für --force ohne Rückfrage zusätzlich --yes angeben."
        fi
        validate_ctid "$CT_ID" "$replace_id" || exit 1
        stop_container "$replace_id"
        pct destroy "$replace_id" --purge
    fi
    validate_ctid "$CT_ID" || exit 1
    create_container
    wait_for_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"
    run_inner_setup "$CT_ID"
    verify_installation "$CT_ID"
    print_summary install
}

# ── Update ─────────────────────────────────────────────────────────────────
resolve_existing_ctid() {
    if [[ -n "$CT_ID" ]]; then
        pct status "$CT_ID" &>/dev/null || die "Container ${CT_ID} wurde nicht gefunden. Prüfe --id."
        local config
        config=$(pct config "$CT_ID") || die "Konfiguration von Container ${CT_ID} konnte nicht gelesen werden."
        if ! awk -v hostname="$CT_HOSTNAME" '$1 == "hostname:" && $2 == hostname {found=1} END {exit !found}' <<< "$config"; then
            die "Container ${CT_ID} hat nicht den erwarteten Hostnamen '${CT_HOSTNAME}'. Prüfe --id und --hostname."
        fi
        return 0
    fi
    local id=""
    id=$(find_ct_id_by_hostname) || die "Container für '${CT_HOSTNAME}' nicht eindeutig ermittelt."
    if [[ -n "$id" ]]; then
        CT_ID="$id"
        info "Container ${CT_ID} (${CT_HOSTNAME}) automatisch gefunden"
        return 0
    fi
    return 1
}

do_update() {
    header "🔄 Update ${APP_NAME}"

    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    if ! resolve_existing_ctid; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Erst installieren:  ${ONE_LINER}"
    fi

    ensure_ct_running "$CT_ID"

    local existing_ver="" existing_port="" existing_model="" existing_profiles=""
    existing_ver=$(pct exec "$CT_ID" -- sed -n 's/^LECTOR_VERSION=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    existing_port=$(pct exec "$CT_ID" -- sed -n 's/^WEB_PORT=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    existing_model=$(pct exec "$CT_ID" -- sed -n 's/^OPENAI_COMPAT_MODEL=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    existing_profiles=$(pct exec "$CT_ID" -- sed -n 's/^COMPOSE_PROFILES=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)

    if ! $PORT_PINNED && [[ "$existing_port" =~ ^[0-9]+$ ]] && (( existing_port >= 1 && existing_port <= 65535 )); then
        WEB_PORT="$existing_port"
    fi
    if [[ "$WEB_PORT" == "$API_PORT" ]]; then
        die "Web-Port ${WEB_PORT} ist der feste API-Port – bitte --port anders wählen."
    fi

    if $VERSION_PINNED; then
        INNER_LECTOR_VERSION="$LECTOR_VERSION"
        INNER_PIN_VERSION="1"
    else
        INNER_LECTOR_VERSION="${existing_ver:-latest}"
        INNER_PIN_VERSION="0"
    fi
    if $PORT_PINNED; then INNER_PORT_PINNED="1"; else INNER_PORT_PINNED="0"; fi
    INNER_DICT_LANGS="$DICT_LANGS"
    if $LANGS_PINNED; then INNER_LANGS_PINNED="1"; else INNER_LANGS_PINNED="0"; fi
    INNER_OLLAMA_ENABLED="$OLLAMA"
    if $OLLAMA_MODEL_PINNED; then
        INNER_OLLAMA_MODEL="$OLLAMA_MODEL"
    elif [[ ",$existing_profiles," == *,ollama,* ]]; then
        INNER_OLLAMA_MODEL="$existing_model"
    else
        INNER_OLLAMA_MODEL="$OLLAMA_MODEL"
    fi

    info "Zielversion: ${INNER_LECTOR_VERSION} | Web-Port: ${WEB_PORT} (Secrets/.env & Daten bleiben erhalten)"

    run_inner_setup "$CT_ID"
    verify_installation "$CT_ID"
    ok "Update abgeschlossen – Daten (data/), Wörterbücher (Volume) und .env blieben erhalten."
    print_summary update
}

# ── Backup ─────────────────────────────────────────────────────────────────
do_backup() {
    header "💾 Backup ${APP_NAME}"

    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    if ! resolve_existing_ctid; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
    fi
    ensure_ct_running "$CT_ID"

    local local_dir out remote temp_dir backup_script
    local_dir="${BACKUP_DIR:-$PWD}"
    mkdir -p "$local_dir" || die "Backup-Zielverzeichnis '$local_dir' nicht anlegbar."
    backup_script=$(declare -f lector_data_dir write_data_backup)
    # shellcheck disable=SC2016
    if ! remote=$(pct exec "$CT_ID" -- bash -c "$backup_script"'
        set -euo pipefail
        cd "$1"
        exec 9>.maintenance.lock
        flock -n 9 || { echo "Lector wird bereits gewartet." >&2; exit 1; }
        data_dir=$(lector_data_dir)
        if systemctl is-active --quiet lector; then
            trap '\''status=$?; systemctl start lector >&2 || exit 1; exit "$status"'\'' EXIT
            systemctl stop lector
        fi
        if [[ "$(docker inspect --format "{{.State.Running}}" lector)" != false ]]; then
            echo "Lector schreibt noch in das Datenverzeichnis." >&2
            exit 1
        fi
        write_data_backup "$data_dir" "$2" lector 10
    ' bash "$APP_DIR" "$BACKUP_STORE"); then
        die "Backup im Container fehlgeschlagen. Prüfe Docker-Mount, Speicherplatz und Lector-Dienst."
    fi

    out="$local_dir/lector-backup-${CT_ID}-${remote##*/lector-}"
    temp_dir=$(mktemp -d "$local_dir/.lector-backup-XXXXXXXX")
    if ! pct pull "$CT_ID" "$remote" "$temp_dir/archive.tar.gz"; then
        rm -rf -- "$temp_dir"
        die "Kopieren des Backups auf den Host fehlgeschlagen (pct pull).\n  Im CT liegt es unter: $remote"
    fi
    chmod 600 "$temp_dir/archive.tar.gz"
    mv -T -- "$temp_dir/archive.tar.gz" "$out"
    rmdir -- "$temp_dir"

    local size=""
    size=$(du -h "$out" 2>/dev/null | awk '{print $1}' || true)
    ok "Backup erstellt: ${out}${size:+ (${size})}"
    info "Im Container: ${remote} (die letzten 10 Backups werden behalten)"
    info "Restore: Archiv bei gestopptem Dienst in ein leeres Lector-Datenverzeichnis entpacken (siehe README)."
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere ${APP_NAME}"

    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    if ! resolve_existing_ctid; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi

    warn "Container $CT_ID ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "ALLE Daten gehen verloren: Lernfortschritt, Bibliothek, Wörterbücher, Backups im CT."
    if ! $ASSUME_YES; then
        if $NON_INTERACTIVE; then die "Für --uninstall ohne Rückfrage zusätzlich --yes angeben."; fi
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    stop_container
    pct destroy "$CT_ID" --purge
    ok "Container $CT_ID entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status ${APP_NAME}"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if ! resolve_existing_ctid; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi

    pct list 2>/dev/null | awk -v id="$CT_ID" '$1 == id {print "Container:  " $1 " (" $2 ") – " $NF}'

    local state
    state=$(pct status "$CT_ID" 2>/dev/null | sed 's/^status: //' || true)
    if [[ "$state" != "running" ]]; then
        warn "Container $CT_ID ist nicht gestartet (${state:-unbekannt}) – Service/Stack/Web-UI ohne Start nicht prüfbar."
        info "Starten:    pct start $CT_ID"
        return 0
    fi

    if pct exec "$CT_ID" -- systemctl is-active --quiet lector 2>/dev/null; then
        ok "Service:   lector läuft (systemctl is-active)"
    else
        err "Service:   lector läuft NICHT"
        info "Logs:      pct exec $CT_ID -- journalctl -u lector -e"
    fi

    local ps_out="" profiles="" env_ver="" env_port="" api_url="" model="" image=""
    ps_out=$(pct exec "$CT_ID" -- docker compose --project-directory "$APP_DIR" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    if [[ -n "$ps_out" ]]; then
        info "Stack:     $(echo "$ps_out" | tr '\n' ' ' | sed 's/ $//')"
    else
        warn "Stack:     docker compose ps lieferte nichts (Stack noch nie gestartet?)"
    fi

    env_ver=$(pct exec "$CT_ID" -- sed -n 's/^LECTOR_VERSION=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    env_port=$(pct exec "$CT_ID" -- sed -n 's/^WEB_PORT=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    api_url=$(pct exec "$CT_ID" -- sed -n 's/^API_URL=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    profiles=$(pct exec "$CT_ID" -- sed -n 's/^COMPOSE_PROFILES=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    model=$(pct exec "$CT_ID" -- sed -n 's/^OPENAI_COMPAT_MODEL=//p' "$APP_DIR/.env" 2>/dev/null | tr -d '\r\n' || true)
    image=$(pct exec "$CT_ID" -- docker inspect --format '{{.Config.Image}}' lector 2>/dev/null | tr -d '\r\n' || true)
    [[ -n "$env_port" ]] || env_port="$WEB_PORT"
    [[ -n "$api_url" ]] || api_url="http://$(get_ct_ip "$CT_ID"):${API_PORT}"

    info "Version:   ${env_ver:-unbekannt}${image:+ (Image: ${image})} | Web-Port: ${env_port}"
    info "API-URL:   ${api_url}"

    if [[ ",$profiles," == *,ollama,* ]]; then
        ok "Lokale KI: Ollama aktiv (Modell ${model:-unbekannt})"
    else
        info "Lokale KI: aus (--update --ollama aktiviert kostenloses Ollama)"
    fi

    local ct_ip="" code="" health=""
    ct_ip=$(get_ct_ip "$CT_ID")
    if [[ -n "$ct_ip" ]]; then
        health=$(curl -sS --max-time 5 "http://${ct_ip}:${API_PORT}/health" 2>/dev/null || true)
        if [[ "$health" == *'"ok":true'* ]]; then
            ok "API-Health: http://${ct_ip}:${API_PORT}/health (ok:true)"
        else
            warn "API-Health: HTTP-Antwort ${health:-keine} von http://${ct_ip}:${API_PORT}/health"
        fi
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ct_ip}:${env_port}/" 2>/dev/null || true)
        if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
            ok "Web-UI:    http://${ct_ip}:${env_port}/ (HTTP ${code})"
        else
            warn "Web-UI:    HTTP ${code:-000} von http://${ct_ip}:${env_port}/"
        fi
    else
        warn "Container hat keine IP (läuft er?)."
    fi

    if pct exec "$CT_ID" -- test -s "$APP_DIR/anki-token.txt" 2>/dev/null; then
        ok "Anki-Token: vorhanden (${APP_DIR}/anki-token.txt)"
    else
        info "Anki-Token: keiner – in der UI unter Settings → API Tokens anlegen"
    fi

    local data_size="" backup_count=""
    data_size=$(pct exec "$CT_ID" -- du -sh "$APP_DIR/data" 2>/dev/null | awk '{print $1}' || true)
    backup_count=$(pct exec "$CT_ID" -- bash -c 'ls -1 /var/backups/lector/*.tar.gz 2>/dev/null | wc -l' 2>/dev/null | tr -d ' \r\n' || true)
    info "Daten:     ${data_size:-unbekannt} in ${APP_DIR}/data | Backups im CT: ${backup_count:-0}"
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    local -a args=("$@")
    if [[ "$0" == -* && "$0" != "--" ]]; then
        args=("$0" "${args[@]}")
    fi
    local i=0 arg=""
    while (( i < ${#args[@]} )); do
        arg="${args[$i]}"
        case "$arg" in
            --id|--hostname|--storage|--template-storage|--rootfs|--disk|--cores|--memory|--ram|--swap|--bridge|--ip|--gateway|--password|--sshkey|--port|--version|--langs|--ollama-model|--backup-dir)
                [[ -n "${args[i+1]:-}" && "${args[i+1]}" != --* ]] || die "Für $arg fehlt ein Wert."
                ;;
        esac
        case "$arg" in
            ""|"--"|"\""|"'")  i=$((i + 1)) ;;
            --id)              CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)        CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)         CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --template-storage) TEMPLATE_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs|--disk)   CT_ROOTFS="${args[$((i+1))]:-}"; DISK_EXPLICIT=true; i=$((i+2)) ;;
            --cores)           CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory|--ram)    CT_MEMORY="${args[$((i+1))]:-}"; RAM_EXPLICIT=true; i=$((i+2)) ;;
            --swap)            CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)          CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)              CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)         CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)        CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)          CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)            WEB_PORT="${args[$((i+1))]:-}"; PORT_PINNED=true; i=$((i+2)) ;;
            --version)         LECTOR_VERSION="${args[$((i+1))]:-}"; VERSION_PINNED=true; i=$((i+2)) ;;
            --langs)           DICT_LANGS="${args[$((i+1))]:-}"; LANGS_PINNED=true; i=$((i+2)) ;;
            --ollama)          OLLAMA="1"; i=$((i+1)) ;;
            --ollama-model)    OLLAMA_MODEL="${args[$((i+1))]:-}"; OLLAMA_MODEL_PINNED=true; i=$((i+2)) ;;
            --backup)          BACKUP=true; i=$((i+1)) ;;
            --backup-dir)      BACKUP_DIR="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --force)           FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)          ASSUME_YES=true; i=$((i+1)) ;;
            --update)          UPDATE=true; i=$((i+1)) ;;
            --uninstall)       UNINSTALL=true; i=$((i+1)) ;;
            --status)          STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)           set -x; i=$((i+1)) ;;
            --non-interactive) NON_INTERACTIVE=true; i=$((i+1)) ;;
            --help|-h)         print_help; exit 0 ;;
            *) die "Unbekannte Option: ${arg}  (--help zeigt alle Optionen)" ;;
        esac
    done
    local mode_count=0 mode
    for mode in "$UPDATE" "$UNINSTALL" "$STATUS_CHECK" "$BACKUP" "$FORCE_RECREATE"; do
        if [[ "$mode" == true ]]; then (( mode_count += 1 )); fi
    done
    (( mode_count <= 1 )) || die "Bitte nur einen Betriebsmodus angeben."
    if [[ -n "$CT_ID" ]]; then
        if ! [[ "$CT_ID" =~ ^[0-9]{3,9}$ ]] || (( 10#$CT_ID < 100 )); then
            die "Ungültige CT-ID: '$CT_ID' (100–999999999 erwartet)"
        fi
        CT_ID=$((10#$CT_ID))
    fi

    # führendes v bei gepinnter Version entfernen (Image-Tag ohne v)
    if [[ "$LECTOR_VERSION" =~ ^v[0-9] ]]; then
        LECTOR_VERSION="${LECTOR_VERSION#v}"
    fi

    if ! [[ "$WEB_PORT" =~ ^[0-9]+$ ]] || (( WEB_PORT < 1 || WEB_PORT > 65535 )); then
        die "Ungültiger Port: '$WEB_PORT' (1–65535 erwartet, z. B. --port 3400)"
    fi
    if ! [[ "$LECTOR_VERSION" =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]]; then
        die "Ungültige Versionsangabe: '$LECTOR_VERSION' (erwartet z. B. 3.21.1 oder latest)"
    fi
    if ! [[ "$DICT_LANGS" =~ ^all$|^[a-z]{2,4}(,[a-z]{2,4})*$ ]]; then
        die "Ungültige Sprachliste: '$DICT_LANGS' (erwartet z. B. it,en oder all)"
    fi
    if ! [[ "$OLLAMA_MODEL" =~ ^[A-Za-z0-9][A-Za-z0-9._:/-]*$ ]]; then
        die "Ungültiger Ollama-Modellname: '$OLLAMA_MODEL'"
    fi
    if [[ -n "$CT_HOSTNAME" ]] && ! [[ "$CT_HOSTNAME" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
        die "Ungültiger Hostname: '$CT_HOSTNAME' (lowercase, nur a-z0-9-)"
    fi
}

print_help() {
    cat <<EOF
📚 Lector – Proxmox-Installer (Sprachlern-Reader: LingQ-/Clozemaster-Alternative)

Installation:   ${ONE_LINER}

Optionen (hinter dem abschließenden -- anhängen, z. B. -- --id 130):
  --id ID            Container-ID (Default: nächste freie ab pvesh nextid)
  --hostname NAME    Container-Hostname (Default: lector)
  --storage NAME     Storage für rootfs (Default: automatisch, Thin-Pool mit Reserve)
  --template-storage NAME  Storage für Templates (Default: local)
  --rootfs GB        Disk-Größe (Default: 12; mit --ollama: 20)
  --cores N          vCPUs (Default: 2)
  --memory MB        RAM (Default: 2048; mit --ollama: 6144)
  --swap MB          Swap (Default: 2048)
  --bridge BR        Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR          Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW       Gateway für statische IP
  --password PW      Root-Passwort (Default: automatisch generiert)
  --sshkey PFAD      Public-Key-Datei oder URL – ssh-key-Login als root im CT
  --port PORT        Web-UI-Port (Default: 3400; API bleibt 3457)
  --version V        Lector-Image-Tag (Default: latest; z. B. 3.21.1)
  --langs LISTE      Wörterbücher vorladen (Default: it,en; z. B. de,it,en oder all)
  --ollama           Lokale KI (Ollama) aktivieren – kostenlos, Modell wird gepullt
  --ollama-model M   Ollama-Modell (Default: llama3.2:3b)
  --backup           Eingebundene Lector-Daten als tar.gz sichern (+ --backup-dir PFAD)
  --force            Vorhandenen Container nach Bestätigung löschen und neu anlegen
  --yes / -y         Rückfragen überspringen
  --non-interactive  Keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  --update           Lector im bestehenden Container aktualisieren (.env/Daten bleiben)
  --uninstall        Container stoppen und löschen (ALLE Daten gehen verloren!)
  --status           Status anzeigen
  --debug            Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --backup / --uninstall / --status / --debug
  Env:    CTID CPU RAM DISK SWAP STATIC_IP GATEWAY STORAGE TEMPLATE_STORAGE CT_PASSWORD
          PORT VERSION LANGS OLLAMA OLLAMA_MODEL BACKUP_DIR UNPRIV BRIDGE
EOF
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"
TMP_DIR=$(mktemp -d)

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $BACKUP; then
    do_backup
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi
