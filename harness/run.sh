#!/usr/bin/env bash
# =============================================================================
#  🧪 LectorServer – Mock-PVE-Harness
#  Testet install/lector.sh End-to-End gegen eine gemockte Proxmox-/Docker-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/pvesm/pveam/pvesh/qm/curl/wget/docker/systemctl/ip/hostname/getent als Mocks
#   - Inner-Script läuft ECHT (Pfade auf Mock-Root umgeschrieben, Docker/systemctl gemockt)
#   - inkl. Bootstrap (nacktes Debian: kein curl, kein docker), Ollama-Pfad,
#     Auto-Backup/--backup, Anki-Token, refresh-api-url, Update/Uninstall/Status
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$SCRIPT_DIR/install/lector.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }
README_ONE_LINER=$(awk '/^bash -c .*curl -fsSL/ {print; exit}' "$SCRIPT_DIR/README.md")
[[ -n "$README_ONE_LINER" ]] || { echo "✘ Installer-Einzeiler fehlt im README"; exit 1; }

MK=$(mktemp -d /tmp/lector-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"
HOSTBIN="$MK/bin-host"
INNERBIN="$MK/bin-inner"
CASES="$MK/cases"
mkdir -p "$HS" "$HS/templates" "$HOSTBIN" "$INNERBIN" "$CASES" \
    "$MK/etc/systemd/system" "$MK/etc/dhcp" "$MK/opt" "$MK/root" \
    "$MK/var/log" "$MK/var/backups" "$MK/tmp"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""
CT_IP="10.120.5.42"

pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }

t()    { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); }
assert_exit() {
    local want="$1" got="$2"
    if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"; else fail "exit=$got, erwartet $want"; fi
}
assert_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
    else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
    else pass "Ausgabe enthält nicht: $1"; fi
}
assert_file() {
    if [[ -f "$1" ]]; then pass "Datei: ${1#"$MK"}"; else fail "Datei fehlt: ${1#"$MK"}"; fi
}
assert_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"
    else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_fregex() {
    if [[ -f "$1" ]] && /bin/grep -qE -- "$2" "$1"; then pass "$(basename "$1") matcht: $2"
    else fail "$(basename "$1") matcht NICHT: $2"; fi
}
assert_no_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"
    else pass "$(basename "$1") enthält nicht: $2"; fi
}
assert_calls() {
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"; else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_docker() {
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/docker_calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Docker-Calls ≥$want: $needle (ist $got)"; else fail "Docker-Calls <$want: $needle (ist $got)"; fi
}

realbin() {
    local p
    p=$(env -i /bin/sh -c "command -v $1" 2>/dev/null || true)
    case "$p" in
        /*) printf '%s\n' "$p" ;;
        "") echo "✘ real binary fehlt: $1"; exit 1 ;;
        *) printf '/usr/bin/%s\n' "$1" ;;
    esac
}
link_real() {
    local dest="$1"; shift
    local b
    for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id hostname find base64 wc ln chown test cmp du
ln -sf "$MK/mock-curl"  "$HOSTBIN/curl"
ln -sf "$MK/mock-wget"  "$HOSTBIN/wget"
ln -sf "$MK/mock-pct"   "$HOSTBIN/pct"
ln -sf "$MK/mock-pveam" "$HOSTBIN/pveam"
ln -sf "$MK/mock-pvesm" "$HOSTBIN/pvesm"
ln -sf "$MK/mock-pvesh" "$HOSTBIN/pvesh"
ln -sf "$MK/mock-qm"    "$HOSTBIN/qm"
ln -sf "$MK/mock-uname" "$HOSTBIN/uname"
ln -sf "$MK/mock-sleep" "$HOSTBIN/sleep"

link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
    mkdir chmod dirname basename sort uniq printf ls touch readlink stat uname \
    tee openssl wc ln base64 find chown test cmp tar gzip timeout date mktemp flock xargs
ln -sf "$MK/mock-aptget"    "$INNERBIN/apt-get"
ln -sf "$MK/mock-systemctl" "$INNERBIN/systemctl"
ln -sf "$MK/mock-ip"        "$INNERBIN/ip"
ln -sf "$MK/mock-hostname"  "$INNERBIN/hostname"
ln -sf "$MK/mock-getent"    "$INNERBIN/getent"
ln -sf "$MK/mock-sleep"     "$INNERBIN/sleep"
ln -sf "$MK/mock-journalctl" "$INNERBIN/journalctl"

seed_inner_tools() {
    ln -sf "$MK/mock-curl"   "$INNERBIN/curl"
    ln -sf "$MK/mock-docker" "$INNERBIN/docker"
}
unseed_inner_tools() { rm -f "$INNERBIN/curl" "$INNERBIN/docker"; }

# ══════════════════════════ Mock-Binaries ══════════════════════════════════
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$MK/mock-journalctl" <<'EOF'
#!/usr/bin/env bash
echo "mock-journalctl: $*"
exit 0
EOF
cat > "$MK/mock-uname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
/bin/cat "$HS/host_arch" 2>/dev/null || echo "x86_64"
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
if [[ $# -gt 0 ]]; then shift; fi
if [[ $# -gt 0 ]]; then shift; fi

case "$cmd" in
    list)
        printf 'VMID       Status     Lock Name\n'
        [[ -s "$HS/ct_list" ]] && /bin/cat "$HS/ct_list"
        exit 0 ;;
    status)
        f="$HS/ct_${id}.status"
        [[ -f "$f" ]] || exit 2
        echo "status: $(/bin/cat "$f")"; exit 0 ;;
    create)
        echo "pct create $id $*" >> "$HS/calls.log"
        if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="$1"; shift
        tmpl_base="${tmpl##*/}"
        if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
            echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
        fi
        { echo "TEMPLATE=$tmpl"; echo "ARGS=$*"; echo "UMASK=$(umask)"; } > "$HS/ct_${id}.create"
        hostname="ct-$id"; prev=""
        for a in "$@"; do
            if [[ "$prev" == "--hostname" ]]; then hostname="$a"; fi
            prev="$a"
        done
        if [[ -f "$HS/create_spawn_fail" ]]; then
            echo "sync_wait: 34 An error occurred in another process (expected sequence number 7)" >&2
            echo "$id stopped $hostname" >> "$HS/ct_list"
            echo "stopped" > "$HS/ct_${id}.status"
            echo "$hostname" > "$HS/ct_${id}.hostname"
            exit 0
        fi
        echo "$id running $hostname" >> "$HS/ct_list"
        echo "running" > "$HS/ct_${id}.status"
        echo "$hostname" > "$HS/ct_${id}.hostname"
        exit 0 ;;
    start)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        if [[ -f "$HS/create_spawn_fail" ]]; then
            echo "sync_wait: 34 An error occurred in another process (expected sequence number 7)" >&2
            exit 1
        fi
        echo "running" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id running $(/bin/cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    stop)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "stopped" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id stopped $(/bin/cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    destroy)
        /bin/sed -i "/^$id /d" "$HS/ct_list"
        rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}.hostname "$HS/ct_${id}.onboot
        exit 0 ;;
    set)
        exit 0 ;;
    config)
        args=$(/bin/cat "$HS/ct_${id}.create" 2>/dev/null | /bin/sed -n 's/^ARGS=//p' || true)
        hostname=$(/bin/cat "$HS/ct_${id}.hostname" 2>/dev/null || echo "ct-$id")
        onboot=$(/bin/cat "$HS/ct_${id}.onboot" 2>/dev/null || echo 1)
        rootfs=$(/bin/printf '%s\n' "$args" | /bin/sed -n 's/.*--rootfs \([^ ]*\).*/\1/p')
        echo "hostname: $hostname"
        echo "onboot: $onboot"
        echo "unprivileged: 1"
        echo "rootfs: ${rootfs:-local-lvm:vm-${id}-disk-0},size=12G"
        exit 0 ;;
    push)
        src="$1"; dst="$2"; shift 2
        mkdir -p "$MK$(/usr/bin/dirname "$dst")"
        /bin/sed -e "s|/tmp/|$MK/tmp/|g" -e "s|/etc/|$MK/etc/|g" "$src" > "$MK$dst"
        exit 0 ;;
    pull)
        remote="$1"; localf="$2"
        remote="${remote#"$MK"}"
        [[ ! -f "$HS/pct_pull_fail" ]] || exit 1
        [[ -f "$MK$remote" ]] || { echo "mock: $remote nicht gefunden" >&2; exit 2; }
        /bin/cp -a "$MK$remote" "$localf"
        exit 0 ;;
    exec)
        [[ "${1:-}" == "--" ]] && shift
        envs=()
        if [[ "${1:-}" == "env" ]]; then
            shift
            while [[ "${1:-}" == *=* && "${1:-}" != -* ]]; do envs+=("$1"); shift; done
        fi
        if [[ ! -f "$HS/ct_${id}.status" || "$(/bin/cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
            echo "mock: CT $id läuft nicht" >&2
            echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
            exit 255
        fi
        if [[ -f "$HS/exec_fail" ]]; then echo "mock: exec erzwingt Fehler" >&2; exit 255; fi
        INNERBIN="$MK/bin-inner"
        rewrite_path() {
            local a="$1"
            a="${a//\/opt\/lector/$MK/opt/lector}"
            a="${a//\/var\/backups/$MK/var/backups}"
            a="${a//\/var\/log/$MK/var/log}"
            a="${a//\/root\//$MK/root/}"
            a="${a//\/etc\//$MK/etc/}"
            printf '%s' "$a"
        }
        newargs=()
        for a in "$@"; do newargs+=("$(rewrite_path "$a")"); done
        newenvs=()
        for a in ${envs[@]+"${envs[@]}"}; do newenvs+=("$(rewrite_path "$a")"); done
        exec env -i PATH="$INNERBIN" \
            HARNESS_STATE="$HS" MKROOT="$MK" \
            HOME=/root TERM=dumb LANG=C.UTF-8 \
            ${newenvs[@]+"${newenvs[@]}"} \
            "${newargs[@]}"
        ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
ARCH=$(/bin/cat "$HS/host_arch" 2>/dev/null || echo "x86_64")
case "${1:-}" in
    list)
        if [[ -f "$HS/template_downloaded" && ! -f "$HS/pveam_empty" ]]; then
            if [[ "$ARCH" == "aarch64" ]]; then
                echo "local:vztmpl/debian-13-standard_13.9-1_arm64.tar.zst  123.93MB"
            else
                echo "local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst  123.93MB"
                echo "local:vztmpl/debian-13-standard_13.9-1_arm64.tar.zst  123.93MB"
            fi
        fi
        exit 0 ;;
    available)
        if [[ ! -f "$HS/pveam_empty" ]]; then
            if [[ "$ARCH" == "aarch64" ]]; then
                echo "system          debian-13-standard_13.9-1_arm64.tar.zst  123.93MB"
            else
                echo "system          debian-13-standard_13.6-1_amd64.tar.zst  123.93MB"
                echo "system          debian-13-standard_13.9-1_arm64.tar.zst  123.93MB"
            fi
        fi
        exit 0 ;;
    update)   exit 0 ;;
    download)
        mkdir -p "$HS/templates"
        if [[ "$ARCH" == "aarch64" ]]; then
            touch "$HS/templates/debian-13-standard_13.9-1_arm64.tar.zst"
        else
            touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
        fi
        touch "$HS/template_downloaded"
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
mode=$(/bin/cat "$HS/pvesm_mode" 2>/dev/null || echo "thin")
case "$mode" in
    thin)
        echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
        echo "local             dir     active        71126168        45890448        21576968   64.52%"
        echo "local-lvm     lvmthin     active       165195776        20000000       145195776   12.00%" ;;
    tight)
        echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
        echo "local             dir     active        71126168        45890448        21576968   64.52%"
        echo "local-lvm     lvmthin     active       165195776       152508740        12687035   92.32%" ;;
    full)
        echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
        echo "local             dir     active        71126168        70000000         1126168   98.42%"
        echo "local-lvm     lvmthin     active       165195776       164000000         1195776   99.28%" ;;
    bytes)
        echo "Name             Type     Status     Total (bytes)      Used (bytes) Available (bytes)        %"
        echo "local-lvm     lvmthin     active    165195776000      20000000000    145195776000   12.00%"
        echo "local             dir     active     71126168000      45890448000     25235720000   64.52%" ;;
    inactive)
        echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
        echo "backup             pbs   inactive     0                0                0         0.00%"
        echo "local              dir     active     71126168        45890448        21576968    64.52%"
        echo "local-lvm      lvmthin   inactive    165195776       129810840        35384935    78.58%" ;;
    *) echo "local             dir     active        71126168        45890448        21576968   64.52%" ;;
esac
EOF

cat > "$MK/mock-pvesh" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesh $*" >> "$HS/calls.log"
if [[ "${1:-} ${2:-}" == "get /cluster/nextid" ]]; then
    id=$(/bin/cat "$HS/nextid" 2>/dev/null || echo 125)
    echo "\"$id\""; exit 0
fi
exit 0
EOF

cat > "$MK/mock-qm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
cmd="${1:-}"; id="${2:-}"
case "$cmd" in
    status) if [[ -f "$HS/vm_${id}" ]]; then echo "status: stopped"; exit 0; fi; exit 2 ;;
    list) echo "VMID       NAME"; for f in "$HS"/vm_*; do [[ -e "$f" ]] || continue; echo "${f##*vm_}  vm-${f##*vm_}"; done; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-wget" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
url=""; outfile=""; prev=""
for a in "$@"; do
    if [[ "$prev" == "-O" ]]; then outfile="$a"; prev=""; continue; fi
    case "$a" in -O) prev="-O" ;; http://*|https://*) url="$a" ;; esac
done
echo "wget $*" >> "$HS/calls.log" 2>/dev/null || true
if [[ -n "$outfile" ]]; then echo "mock-wget-content" > "$outfile"; else echo "mock-wget-content"; fi
exit 0
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
outfile=""; wfmt=""; method="GET"; data=""; url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) outfile="${2:-}"; shift 2 ;;
        -w) wfmt="${2:-}"; shift 2 ;;
        -X) method="${2:-}"; shift 2 ;;
        -d|--data|--data-raw|--data-binary) data="${2:-}"; shift 2 ;;
        --max-time|--connect-timeout|--retry|--retry-delay|-H|--header|-u|--user) shift 2 ;;
        http://*|https://*) url="$1"; shift ;;
        *) shift ;;
    esac
done
echo "curl $method $url" >> "$HS/calls.log" 2>/dev/null || true

case "$url" in
    https://raw.githubusercontent.com/HatchetMan111/LectorServer/*/install/lector.sh\?*)
        [[ ! -f "$HS/installer_download_fail" ]] || exit 22
        cat "${MOCK_INSTALLER_SOURCE:?}"
        exit $? ;;
    https://api.github.com/repos/heuwels/lector/releases/latest)
        if [[ -f "$HS/gh_api_fail" ]]; then exit 22; fi
        tag=$(/bin/cat "$HS/latest_tag" 2>/dev/null || echo "v3.21.1")
        printf '{"tag_name":"%s"}\n' "$tag"; exit 0 ;;
    https://get.docker.com)
        [[ -n "$outfile" ]] || { echo "curl mock: get.docker.com ohne -o" >&2; exit 1; }
        cat > "$outfile" <<'STUB'
#!/usr/bin/env bash
ln -sf "$MKROOT/mock-docker" "$MKROOT/bin-inner/docker" 2>/dev/null
exit 0
STUB
        chmod +x "$outfile"; exit 0 ;;
esac

if [[ -n "$wfmt" ]]; then
    if [[ -f "$HS/fail_web" ]]; then printf '000'; exit 7; fi
    printf '200'; exit 0
fi
case "$url" in
    *"/health")
        if [[ -f "$HS/fail_health" ]]; then echo '{"ok":false}'; else echo '{"ok":true,"mode":"selfhost"}'; fi
        exit 0 ;;
    *"/__env.js")
        api_env="${MOCK_API_URL:-}"
        [[ -n "$api_env" ]] || api_env="http://$(/bin/cat "$HS/ct_api_ip" 2>/dev/null || echo 10.120.5.42):3457"
        printf 'window.__ENV__ = {"API_URL":"%s"};\n' "$api_env"; exit 0 ;;
    *"/api/tokens")
        if [[ -f "$HS/token_fail" ]]; then echo '{"error":"nope"}'; exit 0; fi
        echo '{"id":"tok-1","name":"Anki Sync (Installer)","token":"ltr_MOCKTOKEN123","scopes":["anki:read","anki:write"]}'
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "docker $*" >> "$HS/docker_calls.log"
sub="${1:-}"
env_profiles() {
    /bin/grep -s '^COMPOSE_PROFILES=' "$MK/opt/lector/.env" 2>/dev/null | /bin/sed 's/^COMPOSE_PROFILES=//' || true
}
case "$sub" in
    --version|-v) echo "Docker version 27.5.1, build mock"; exit 0 ;;
    info) exit 0 ;;
    inspect)
        case "$*" in
            *'.State.Running'*) [[ -f "$HS/stack_up" ]] && echo true || echo false; exit 0 ;;
            *'.Mounts'*)
                path=$(/bin/sed -n 's/^DATA_PATH=//p' "$MK/opt/lector/.env")
                if [[ "$path" == /* ]]; then printf '%s\n' "$path"; else printf '%s\n' "$MK/opt/lector/${path#./}"; fi
                exit 0 ;;
        esac
        ver=$(/bin/sed -n 's/^LECTOR_VERSION=//p' "$MK/opt/lector/.env" 2>/dev/null | tail -n1 || true)
        echo "registry.lector.dev/lector:${ver:-latest}"; exit 0 ;;
    compose)
        shift
        action=""
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --project-directory|--profile|-f|--file|--format|-p|--project-name) shift 2 ;;
                --*) shift ;;
                *) action="$1"; break ;;
            esac
        done
        case "$action" in
            version) echo "Docker Compose version v2.39.2"; exit 0 ;;
            config) [[ -f "$HS/docker_config_fail" ]] && exit 1; exit 0 ;;
            pull)   [[ -f "$HS/pull_fail" ]] && exit 1; exit 0 ;;
            up)     touch "$HS/stack_up"; exit 0 ;;
            stop|down|kill) rm -f "$HS/stack_up"; exit 0 ;;
            ps)
                [[ -f "$HS/ps_empty" ]] && exit 0
                if [[ -f "$HS/stack_up" ]]; then
                    [[ -f "$HS/app_down" ]] && printf 'lector restarting\n' || printf 'lector running\n'
                    case ",$(env_profiles)," in *,ollama,*) printf 'ollama running\n' ;; esac
                fi
                exit 0 ;;
            exec)
                if [[ "$*" == *"ollama pull"* ]]; then
                    [[ -f "$HS/ollama_pull_fail" ]] && exit 1
                    echo "success"
                fi
                exit 0 ;;
            logs) echo "mock-compose-log-line"; exit 0 ;;
            *) exit 0 ;;
        esac ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "systemctl $*" >> "$HS/calls.log"
unitdir="$MK/etc/systemd/system"
sub="${1:-}"
case "$sub" in
    daemon-reload) exit 0 ;;
    enable) mkdir -p "$unitdir"; echo "${2:-}" >> "$HS/enabled_units"; exit 0 ;;
    start|restart)
        svc="${2:-}"
        if [[ "$svc" == "lector" ]]; then
            [[ -f "$unitdir/lector.service" ]] || { echo "mock: lector.service fehlt" >&2; exit 1; }
            touch "$HS/lector_active" "$HS/stack_up"
        elif [[ "$svc" == "docker" ]]; then
            touch "$HS/docker_active"
        fi
        exit 0 ;;
    stop)
        svc="${2:-}"
        if [[ "$svc" == "lector" ]]; then rm -f "$HS/lector_active" "$HS/stack_up"; else rm -f "$HS/docker_active"; fi
        exit 0 ;;
    is-active)
        svc=""
        for a in "$@"; do
            case "$a" in is-active|--quiet|-q) ;; *) svc="$a" ;; esac
        done
        [[ "$svc" == "lector" && -f "$HS/lector_active" ]] && exit 0
        [[ "$svc" == "docker" && -f "$HS/docker_active" ]] && exit 0
        exit 3 ;;
    status) echo "mock: ${2:-} active-ish"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
printf '2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq state UP\n'
printf '    inet %s/24 scope global eth0\n' "$IP"
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
if [[ "${1:-}" == "-I" ]]; then printf '%s 2601:db8::1 \n' "$IP"; exit 0; fi
echo "lector"
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
mode="ok"; [[ -f "$HS/getent_mode" ]] && mode=$(/bin/sed -n 's/^getent_mode=//p' "$HS/getent_mode")
case "$mode" in
    fail) exit 2 ;;
    flaky) n=$(cat "$HS/getent_count" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$HS/getent_count"; [[ $((n % 4)) -eq 0 ]] && exit 2; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
INNERBIN_DIR="$MK/bin-inner"
echo "apt-get $*" >> "$HS/calls.log"
if [[ "${1:-}" == "install" ]]; then
    for a in "$@"; do
        if [[ "$a" == "curl" && ! -e "$INNERBIN_DIR/curl" ]]; then ln -sf "$MK/mock-curl" "$INNERBIN_DIR/curl"; fi
        if [[ "$a" == docker* && ! -e "$INNERBIN_DIR/docker" ]]; then ln -sf "$MK/mock-docker" "$INNERBIN_DIR/docker"; fi
    done
fi
exit 0
EOF

chmod +x "$MK"/mock-* "$HOSTBIN"/* "$INNERBIN"/* 2>/dev/null

# ── Runner ─────────────────────────────────────────────────────────────────
reset_state() {
    rm -rf "$HS" "${MK:?}/etc" "$MK/opt" "$MK/root" "$MK/var/log" "$MK/var/backups" "$MK/tmp"
    mkdir -p "$HS" "$HS/templates" "$MK/etc/systemd/system" "$MK/etc/dhcp" \
        "$MK/opt" "$MK/root" "$MK/var/log" "$MK/var/backups" "$MK/tmp"
    echo "$CT_IP" > "$HS/ct_ip"
    echo "$CT_IP" > "$HS/ct_api_ip"
    : > "$HS/ct_list"
    echo "getent_mode=ok" > "$HS/getent_mode"
    echo "x86_64" > "$HS/host_arch"
    echo "thin" > "$HS/pvesm_mode"
    echo "125" > "$HS/nextid"
    echo "v3.21.1" > "$HS/latest_tag"
    unseed_inner_tools
}
run_installer() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" --non-interactive > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_stdin() {
    local input="$1"; shift
    ( printf '%s\n' "$input" | unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_devnull() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_bash_c() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash -c "$(cat "$SCRIPT")" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_readme_installer() {
    ( umask 077
      unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" MOCK_INSTALLER_SOURCE="$SCRIPT" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash -c "$README_ONE_LINER \"\$@\"" -- "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
seed_ct() {
    reset_state
    echo "200 running lector" > "$HS/ct_list"
    echo "running" > "$HS/ct_200.status"
    echo "lector" > "$HS/ct_200.hostname"
    echo "1" > "$HS/ct_200.onboot"
    cat > "$HS/ct_200.create" <<'CREATE'
TEMPLATE=local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst
ARGS=--hostname lector --cores 2 --memory 2048 --swap 2048 --rootfs local-lvm:12 --net0 name=eth0,bridge=vmbr0,ip=dhcp,firewall=0 --unprivileged 1 --features nesting=1,keyctl=1 --onboot 1 --start 1
CREATE
    mkdir -p "$MK/opt/lector/data" "$MK/etc/systemd/system" "$MK/var/log" "$MK/var/backups/lector"
    cp "$SCRIPT_DIR/deploy/lector.service" "$MK/etc/systemd/system/lector.service"
    seed_inner_tools
    touch "$HS/stack_up" "$HS/lector_active" "$HS/template_downloaded"
    touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
    echo "seed-data" > "$MK/opt/lector/data/lector.db"
    cat > "$MK/opt/lector/.env" <<'ENVSEED'
LECTOR_VERSION=3.20.0
LECTOR_MODE=selfhost
WEB_PORT=3400
API_URL=https://lector.example.org:3457
DATA_PATH=./data
DICT_LANGS=fr
COMPOSE_PROFILES=
LLM_PROVIDER=anthropic
ANTHROPIC_API_KEY=sk-ant-custom-keepme
OPENAI_COMPAT_MODEL=llama3.1:8b
ENVSEED
    chmod 600 "$MK/opt/lector/.env"
    cat > "$MK/opt/lector/docker-compose.yml" <<'COMPSEED'
services:
  lector:
    image: registry.lector.dev/lector:${LECTOR_VERSION:-latest}
COMPSEED
    printf 'ltr_SEEDEDTOKEN\n' > "$MK/opt/lector/anki-token.txt"
    chmod 600 "$MK/opt/lector/anki-token.txt"
    rm -f "$HS/ct_list"; echo "200 running lector" > "$HS/ct_list"
}

ENV_PATH="$MK/opt/lector/.env"
COMPOSE_PATH="$MK/opt/lector/docker-compose.yml"
UNIT_PATH="$MK/etc/systemd/system/lector.service"
TOKEN_PATH="$MK/opt/lector/anki-token.txt"

echo "════════════════════════════════════════════════════════════"
echo " 🧪 LectorServer Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Grundlagen ════════════════
t "--help"
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "Lector – Proxmox-Installer"
assert_out "--update"
assert_out "--ollama"
assert_out "--backup"

t "README-Einzeiler in Shell mit umask 077"
reset_state
ec=$(run_readme_installer --non-interactive --id 190); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_190.create" "UMASK=0022"
assert_out "$README_ONE_LINER"

t "README-Einzeiler mit HTTP-Fehler endet vor dem Installer"
reset_state
touch "$HS/installer_download_fail"
ec=$(run_readme_installer --non-interactive --id 190); assert_exit 22 "$ec"
assert_no_out "Installiere Lector"

t "unbekannte Option"
ec=$(run_installer --schnulli); assert_exit 1 "$ec"
assert_out "Unbekannte Option: --schnulli"

t "--port ungültig"
ec=$(run_installer --port abc); assert_exit 1 "$ec"
assert_out "Ungültiger Port: 'abc'"

t "--version ungültig (Sonderzeichen)"
ec=$(run_installer --version "1.2.3 rm -rf"); assert_exit 1 "$ec"
assert_out "Ungültige Versionsangabe"

t "--langs ungültig"
ec=$(run_installer --langs "it;rm"); assert_exit 1 "$ec"
assert_out "Ungültige Sprachliste"

t "--ollama-model ungültig"
ec=$(run_installer --ollama-model "x y"); assert_exit 1 "$ec"
assert_out "Ungültiger Ollama-Modellname"

t "\$0-Fallback (bash -c-Muster: Option als \$0)"
reset_state
ec=$(run_bash_c "--status"); assert_exit 0 "$ec"
assert_out "Status Lector"
assert_out "Kein Container mit Hostname 'lector' gefunden"

t "One-Liner-Form mit -- Trenner"
reset_state
ec=$(run_bash_c "--" "--status"); assert_exit 0 "$ec"
assert_out "Status Lector"

t "nächste freie CT-ID: Kollision mit VM 125 → 126"
reset_state
touch "$HS/vm_125"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Nächste freie CT-ID: 126"
assert_fcontains "$HS/ct_126.create" "hostname lector"

t "bestehender Container → die() mit Update-Hinweis"
reset_state
echo "200 running lector" > "$HS/ct_list"
echo "running" > "$HS/ct_200.status"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "existiert bereits"
assert_out "--update"

t "Install --force: bestehender CT wird gelöscht und neu angelegt"
seed_ct
ec=$(run_installer --force --yes); assert_exit 0 "$ec"
assert_calls 1 "pct destroy 200 --purge"
assert_fcontains "$HS/ct_125.create" "hostname lector"

t "Install --force ohne Bestätigung erhält bestehenden CT"
seed_ct
ec=$(run_installer --force); assert_exit 1 "$ec"
assert_out "zusätzlich --yes"
assert_file "$HS/ct_200.status"

t "Install --force mit ungültiger Konfiguration erhält bestehenden CT"
seed_ct
ec=$(run_installer --force --yes --disk 2); assert_exit 1 "$ec"
assert_file "$HS/ct_200.status"

t "Wartungsmodus mit falscher ID fällt nicht auf Standard-CT zurück"
seed_ct
ec=$(run_installer --uninstall --yes --id 201); assert_exit 1 "$ec"
assert_out "Container 201 wurde nicht gefunden"
assert_file "$HS/ct_200.status"

t "Wartungsmodus mit fremdem Hostnamen verweigert das Löschen"
seed_ct
echo "201 running anderes-projekt" >> "$HS/ct_list"
echo "running" > "$HS/ct_201.status"
echo "anderes-projekt" > "$HS/ct_201.hostname"
ec=$(run_installer --uninstall --yes --id 201); assert_exit 1 "$ec"
assert_out "erwarteten Hostnamen"
assert_file "$HS/ct_201.status"

t "Mehrdeutige Hostnamen erfordern eine explizite CT-ID"
seed_ct
echo "201 running lector" >> "$HS/ct_list"
echo "running" > "$HS/ct_201.status"
ec=$(run_installer --uninstall --yes); assert_exit 1 "$ec"
assert_out "Mehrere Container"
assert_file "$HS/ct_200.status"
assert_file "$HS/ct_201.status"

t "Wartungsmodus mit widersprüchlichen Optionen bricht ab"
seed_ct
ec=$(run_installer --status --uninstall --yes); assert_exit 1 "$ec"
assert_out "nur einen Betriebsmodus"
assert_file "$HS/ct_200.status"

# ════════════════ B. Install End-to-End ════════════════
t "Install End-to-End (nacktes Debian: curl+docker bootstrappen)"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Container-IP: $CT_IP"
assert_out "DNS im Container funktioniert (3x bestätigt)"
assert_out "debian-13-standard_13.6-1_amd64"
assert_out "Service lector läuft (systemctl is-active)"
assert_out "Compose-Services laufen (lector)"
assert_out "API-Healthcheck im CT OK"
assert_out "Vom Host erreichbar: http://$CT_IP:3457/health"
assert_out "Web-UI erreichbar: http://$CT_IP:3400/"
assert_out "PWA-Datei /manifest.webmanifest → HTTP 200"
assert_out "PWA-Datei /sw.js → HTTP 200"
assert_out "__env.js liefert API_URL=http://$CT_IP:3457"
assert_out "Anki-API-Token erzeugt"
assert_out "Lector ist bereit!"
assert_out "http://$CT_IP:3400"
assert_out "ltr_MOCKTOKEN123"
assert_out "1098736891"
assert_out "Status:    bash -c"
assert_fcontains "$HS/ct_125.create" "unprivileged 1"
assert_fcontains "$HS/ct_125.create" "nesting=1,keyctl=1"
assert_fcontains "$HS/ct_125.create" "onboot 1"
assert_fcontains "$HS/ct_125.create" "memory 2048"
assert_fcontains "$HS/ct_125.create" "swap 2048"
assert_fregex "$HS/ct_125.create" "rootfs local-lvm:12"
assert_calls 1 "apt-get install"
assert_calls 1 "https://get.docker.com"
assert_docker 1 "compose --project-directory $MK/opt/lector pull"
assert_calls 1 "systemctl start lector"

t "Compose-Datei: Image, Ports, Volumes, Healthcheck"
assert_fcontains "$COMPOSE_PATH" "image: registry.lector.dev/lector:\${LECTOR_VERSION:-latest}"
# shellcheck disable=SC2016
assert_fcontains "$COMPOSE_PATH" '${WEB_PORT:-3400}:3000'
assert_fcontains "$COMPOSE_PATH" '"3457:3457"'
# shellcheck disable=SC2016
assert_fcontains "$COMPOSE_PATH" '${DATA_PATH:-./data}:/app/data'
assert_fcontains "$COMPOSE_PATH" "lector-dict:/app/dict"
assert_fcontains "$COMPOSE_PATH" "profiles: [\"ollama\"]"
assert_fcontains "$COMPOSE_PATH" "http://localhost:3457/health"
assert_fcontains "$COMPOSE_PATH" "env_file:"
assert_no_fcontains "$COMPOSE_PATH" "ports:\n      - \"3457:3457\"\n      - \"3457"

t ".env vollständig (selfhost, API_URL, DICT_LANGS)"
assert_fcontains "$ENV_PATH" "LECTOR_VERSION=latest"
assert_fcontains "$ENV_PATH" "LECTOR_MODE=selfhost"
assert_fcontains "$ENV_PATH" "WEB_PORT=3400"
assert_fcontains "$ENV_PATH" "API_URL=http://$CT_IP:3457"
assert_fcontains "$ENV_PATH" "DATA_PATH=./data"
assert_fcontains "$ENV_PATH" "DICT_LANGS=it,en"
env_mode=$(/bin/stat -c '%a' "$ENV_PATH" 2>/dev/null || echo "?")
if [[ "$env_mode" == "600" ]]; then pass ".env chmod 600"; else fail ".env chmod 600 (ist $env_mode)"; fi

t "systemd-Unit + Refresh-Script + Anki-Token"
assert_file "$UNIT_PATH"
assert_fcontains "$UNIT_PATH" "Restart=always"
assert_fcontains "$UNIT_PATH" "RestartSec=15"
assert_fcontains "$UNIT_PATH" "ExecStartPre=/opt/lector/refresh-api-url.sh"
assert_fcontains "$UNIT_PATH" "ExecStart=/usr/bin/docker compose --project-directory /opt/lector up --remove-orphans"
assert_fcontains "$UNIT_PATH" "After=network-online.target docker.service"
assert_fcontains "$UNIT_PATH" "WantedBy=multi-user.target"
assert_file "$MK/opt/lector/refresh-api-url.sh"
assert_fcontains "$MK/opt/lector/refresh-api-url.sh" "API_URL="
assert_file "$TOKEN_PATH"
assert_fcontains "$TOKEN_PATH" "ltr_MOCKTOKEN123"
tok_mode=$(/bin/stat -c '%a' "$TOKEN_PATH" 2>/dev/null || echo "?")
if [[ "$tok_mode" == "600" ]]; then pass "anki-token.txt chmod 600"; else fail "anki-token.txt chmod 600 (ist $tok_mode)"; fi
assert_calls 1 "POST http://127.0.0.1:3457/api/tokens"

t "Install mit --port 4545"
reset_state
ec=$(run_installer --port 4545); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "WEB_PORT=4545"
assert_out "http://$CT_IP:4545"

t "Install mit --port 3457 (API-Konflikt) → Fehler"
reset_state
ec=$(run_installer --port 3457); assert_exit 1 "$ec"
assert_out "API-Port"

t "Install mit --version 3.20.0"
reset_state
ec=$(run_installer --version 3.20.0); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "LECTOR_VERSION=3.20.0"
assert_out "Version:     3.20.0"

t "Install mit --version v3.19.0 (führendes v wird entfernt)"
reset_state
ec=$(run_installer --version v3.19.0); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "LECTOR_VERSION=3.19.0"

t "Install mit --langs de,it"
reset_state
ec=$(run_installer --langs de,it); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "DICT_LANGS=de,it"

t "Install mit --ollama (Defaults RAM 6144, Disk 20, Modell-Pull)"
reset_state
ec=$(run_installer --ollama); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_125.create" "memory 6144"
assert_fregex "$HS/ct_125.create" "rootfs local-lvm:20"
assert_fcontains "$ENV_PATH" "COMPOSE_PROFILES=ollama"
assert_fcontains "$ENV_PATH" "LLM_PROVIDER=openai"
assert_fcontains "$ENV_PATH" "OPENAI_COMPAT_MODEL=llama3.2:3b"
assert_docker 1 "exec -T ollama ollama pull llama3.2:3b"
assert_out "Ollama-Modell llama3.2:3b geladen"
assert_out "Ollama aktiv (Modell llama3.2:3b)"
assert_out "Compose-Services laufen (lector ollama)"

t "Install mit --ollama + expliziten Ressourcen (werden nicht überschrieben)"
reset_state
ec=$(run_installer --ollama --memory 4096 --rootfs 30); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_125.create" "memory 4096"
assert_fregex "$HS/ct_125.create" "rootfs local-lvm:30"

t "Install mit --ollama --ollama-model llama3.1:8b"
reset_state
ec=$(run_installer --ollama --ollama-model llama3.1:8b); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "OPENAI_COMPAT_MODEL=llama3.1:8b"
assert_docker 1 "ollama pull llama3.1:8b"

t "Install mit statischer IP (--ip/--gateway)"
reset_state
ec=$(run_installer --ip 192.168.50.20/24 --gateway 192.168.50.1); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_125.create" "ip=192.168.50.20/24,gw=192.168.50.1"

t "Install: NOT_FOUND-API-Fallback beim Release-Tag (Summary)"
reset_state
touch "$HS/gh_api_fail"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Version:     latest"

t "Install: Anki-Token-Fehler → Warnung, aber kein Abbruch"
reset_state
touch "$HS/token_fail"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Anki-API-Token konnte nicht automatisch erzeugt werden"
assert_out "Lector ist bereit!"

# ════════════════ C. Storage / Template ════════════════
t "Storage: gesunder Thin-Pool → local-lvm"
reset_state; echo "thin" > "$HS/pvesm_mode"
ec=$(run_installer); assert_exit 0 "$ec"
assert_fregex "$HS/ct_125.create" "rootfs local-lvm:12"

t "Storage: Thin-Pool ohne Reserve → Fallback local (dir)"
reset_state; echo "tight" > "$HS/pvesm_mode"
ec=$(run_installer); assert_exit 0 "$ec"
assert_fregex "$HS/ct_125.create" "rootfs local:12"
assert_out "Thin-Pool hatte nicht genug Platz/Reserve"

t "Storage: PVE-Bytes-Format (kein KiB-Header)"
reset_state; echo "bytes" > "$HS/pvesm_mode"
ec=$(run_installer); assert_exit 0 "$ec"
assert_fregex "$HS/ct_125.create" "rootfs local-lvm:12"

t "Storage: inaktive Storages werden übersprungen"
reset_state; echo "inactive" > "$HS/pvesm_mode"
ec=$(run_installer); assert_exit 0 "$ec"
assert_fregex "$HS/ct_125.create" "rootfs local:12"

t "Storage: alles voll → Abbruch vor pct create"
reset_state; echo "full" > "$HS/pvesm_mode"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Kein Storage hat genug freien Platz"
assert_no_out "Erstelle Container"

t "Storage: explizit --storage ungültig → Fehler"
reset_state
ec=$(run_installer --storage gibtsnicht); assert_exit 1 "$ec"
assert_out "existiert nicht"

t "Arch-Filter: amd64-Host ignoriert neueres arm64-Template"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "debian-13-standard_13.6-1_amd64"

t "Arch-Filter: arm64-Host bekommt arm64-Template"
reset_state; echo "aarch64" > "$HS/host_arch"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "debian-13-standard_13.9-1_arm64"

# ════════════════ D. Fehlerpfade ════════════════
t "verify_ct_started: Exit-0-Täuschung (spawn fail) → die()"
reset_state; touch "$HS/create_spawn_fail"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Container 125 startet nicht"

t "Install: pct create schlägt fehl → Fehlerkette + Phase"
reset_state; touch "$HS/create_fail"
ec=$(run_installer); assert_exit 255 "$ec"
assert_out "Installationsfehler"
assert_out "Phase: Container-Erstellung"
assert_out "--debug"

t "Install: Healthcheck schlägt fehl → die()"
reset_state; touch "$HS/fail_health"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "API-Healthcheck antwortet nicht mit"

t "Install: Ollama-Pull schlägt fehl → die()"
reset_state; touch "$HS/ollama_pull_fail"
ec=$(run_installer --ollama); assert_exit 1 "$ec"
assert_out "Ollama-Modell 'llama3.2:3b' konnte nicht geladen werden"

t "Install: docker compose config schlägt fehl → die()"
reset_state; touch "$HS/docker_config_fail"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "docker compose config meldet Fehler"

# ════════════════ E. Refresh-API-URL ════════════════
t "refresh-api-url: IP-Wechsel aktualisiert http://<ip>:3457"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "API_URL=http://$CT_IP:3457"
echo "10.120.5.99" > "$HS/ct_ip"
( unshare -rm env -i PATH="$HOSTBIN:$INNERBIN" HARNESS_STATE="$HS" HOME=/root \
    pct exec 125 -- /opt/lector/refresh-api-url.sh > "$CUR_DIR/refresh.log" 2>&1 )
assert_fcontains "$ENV_PATH" "API_URL=http://10.120.5.99:3457"

t "refresh-api-url: eigener HTTPS-Wert bleibt unangetastet"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
/bin/sed -i 's|^API_URL=.*|API_URL=https://lector.example.org|' "$ENV_PATH"
echo "10.120.5.99" > "$HS/ct_ip"
( unshare -rm env -i PATH="$HOSTBIN:$INNERBIN" HARNESS_STATE="$HS" HOME=/root \
    pct exec 125 -- /opt/lector/refresh-api-url.sh > "$CUR_DIR/refresh.log" 2>&1 )
assert_fcontains "$ENV_PATH" "API_URL=https://lector.example.org"

# ════════════════ F. Update ════════════════
t "--update: .env (API_URL, Key, DICT_LANGS), Daten & Token bleiben erhalten"
seed_ct
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "LECTOR_VERSION=3.20.0"
assert_fcontains "$ENV_PATH" "API_URL=https://lector.example.org:3457"
assert_fcontains "$ENV_PATH" "ANTHROPIC_API_KEY=sk-ant-custom-keepme"
assert_fcontains "$ENV_PATH" "DICT_LANGS=fr"
assert_fcontains "$TOKEN_PATH" "ltr_SEEDEDTOKEN"
assert_file "$MK/opt/lector/data/lector.db"
assert_docker 1 "compose --project-directory $MK/opt/lector pull"
assert_out "Update abgeschlossen"

t "--update: Auto-Backup vor Update wird erstellt"
bk=$(find "$MK/var/backups/lector" -maxdepth 1 -name 'pre-update-*.tar.gz' -print -quit)
if [[ -n "$bk" ]]; then pass "Auto-Backup vorhanden: $(basename "$bk")"; else fail "Auto-Backup fehlt in $MK/var/backups/lector"; fi
if [[ -n "$bk" ]] && /bin/tar -tzf "$bk" >/dev/null 2>&1; then pass "Auto-Backup ist gültiges tar.gz"; else fail "Auto-Backup nicht lesbar"; fi

t "--update auf gestopptem CT → startet ihn selbst"
seed_ct
echo "stopped" > "$HS/ct_200.status"
/bin/sed -i 's|^200 .*|200 stopped lector|' "$HS/ct_list"
rm -f "$HS/lector_active" "$HS/stack_up"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_out "Container 200 läuft nicht"
assert_out "Update abgeschlossen"

t "--update --port 4600 überschreibt Port in .env + Summary"
seed_ct
ec=$(run_installer --update --port 4600); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "WEB_PORT=4600"
assert_out "http://$CT_IP:4600"

t "--update: fehlgeschlagener Download erhält Dienst und Konfiguration"
seed_ct
cp "$ENV_PATH" "$CUR_DIR/original.env"
cp "$COMPOSE_PATH" "$CUR_DIR/original.yml"
touch "$HS/pull_fail"
ec=$(run_installer --update --port 4600); assert_exit 1 "$ec"
assert_file "$HS/lector_active"
if cmp -s "$ENV_PATH" "$CUR_DIR/original.env" && cmp -s "$COMPOSE_PATH" "$CUR_DIR/original.yml"; then
    pass "Vorherige Konfiguration wiederhergestellt"
else
    fail "Fehlerhafter Download hat die Konfiguration geändert"
fi

t "--update: fehlgeschlagenes Auto-Backup startet den Dienst wieder"
seed_ct
rm -d "$MK/var/backups/lector"
touch "$MK/var/backups/lector"
ec=$(run_installer --update --port 4600); assert_exit 1 "$ec"
assert_out "Auto-Backup fehlgeschlagen"
assert_file "$HS/lector_active"
assert_fcontains "$ENV_PATH" "WEB_PORT=3400"

t "--update --version 3.22.0 setzt Image-Pin"
seed_ct
ec=$(run_installer --update --version 3.22.0); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "LECTOR_VERSION=3.22.0"

t "--update --langs de,it ändert DICT_LANGS"
seed_ct
ec=$(run_installer --update --langs de,it); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "DICT_LANGS=de,it"

t "--update: bestehende Ollama-Konfiguration bleibt erhalten (Modell-Pull)"
seed_ct
/bin/sed -i 's|^COMPOSE_PROFILES=.*|COMPOSE_PROFILES=ollama|; s|^LLM_PROVIDER=.*|LLM_PROVIDER=openai|; s|^OPENAI_COMPAT_MODEL=.*|OPENAI_COMPAT_MODEL=llama3.1:8b|' "$ENV_PATH"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "COMPOSE_PROFILES=ollama"
assert_docker 1 "ollama pull llama3.1:8b"
assert_out "Compose-Services laufen (lector ollama)"

t "--update: Compose-Datei wird aktualisiert, alte gesichert"
seed_ct
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_fcontains "$COMPOSE_PATH" "registry.lector.dev/lector:\${LECTOR_VERSION:-latest}"
assert_file "$MK/opt/lector/docker-compose.yml.bak"

t "--update ohne CT → die() mit Install-Hinweis"
reset_state
ec=$(run_installer --update); assert_exit 1 "$ec"
assert_out "Kein Container mit Hostname 'lector' gefunden"

# ════════════════ G. Backup ════════════════
t "--backup: tar.gz auf dem Host"
seed_ct
ec=$(run_installer --backup --backup-dir "$CUR_DIR/bk"); assert_exit 0 "$ec"
outf=$(find "$CUR_DIR/bk" -maxdepth 1 -name 'lector-backup-200-*.tar.gz' -print -quit)
if [[ -n "$outf" ]]; then pass "Backup-Datei auf Host: $(basename "$outf")"; else fail "Backup-Datei fehlt in $CUR_DIR/bk"; fi
if [[ -n "$outf" ]] && /bin/tar -tzf "$outf" >/dev/null 2>&1; then pass "Host-Backup ist gültiges tar.gz"; else fail "Host-Backup nicht lesbar"; fi
assert_out "Backup erstellt"

t "--backup: benutzerdefinierter Datenspeicher und Dienstneustart"
seed_ct
mkdir -p "$MK/opt/lector/custom"
mv "$MK/opt/lector/data/lector.db" "$MK/opt/lector/custom/lector.db"
sed -i 's|^DATA_PATH=.*|DATA_PATH=./custom|' "$ENV_PATH"
ec=$(run_installer --backup --backup-dir "$CUR_DIR/bk"); assert_exit 0 "$ec"
outf=$(find "$CUR_DIR/bk" -maxdepth 1 -name 'lector-backup-200-*.tar.gz' -print -quit)
if [[ -n "$outf" ]] && [[ $(/bin/tar -xOzf "$outf" ./lector.db) == seed-data ]]; then
    pass "Archiv enthält Daten aus dem eingebundenen Verzeichnis"
else
    fail "Archiv enthält nicht die eingebundene Datenbank"
fi
assert_calls 1 "systemctl stop lector"
assert_file "$HS/lector_active"

t "--backup: fehlgeschlagene Übertragung hinterlässt kein Teilarchiv"
seed_ct
touch "$HS/pct_pull_fail"
ec=$(run_installer --backup --backup-dir "$CUR_DIR/bk"); assert_exit 1 "$ec"
if [[ -z $(ls -A "$CUR_DIR/bk") ]]; then pass "Host-Verzeichnis bleibt leer"; else fail "Teilarchiv verblieben"; fi
assert_file "$HS/lector_active"

t "--backup ohne CT → die()"
reset_state
ec=$(run_installer --backup); assert_exit 1 "$ec"
assert_out "Kein Container mit Hostname 'lector' gefunden"

# ════════════════ H. Uninstall / Status ════════════════
t "--uninstall --yes: CT stoppen + löschen"
seed_ct
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_calls 1 "pct destroy 200 --purge"
assert_out "Container 200 entfernt"

t "--uninstall ohne CT → nichts zu tun (exit 0)"
reset_state
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_out "nichts zu tun"

t "--uninstall ohne --yes, stdin 'nein' → Abbruch"
seed_ct
ec=$(run_installer_stdin "nein" --uninstall); assert_exit 0 "$ec"
assert_out "Abgebrochen – nichts gelöscht"
assert_calls 0 "pct destroy 200 --purge"

t "--uninstall ohne --yes, kein stdin → die() mit --yes-Hinweis"
seed_ct
ec=$(run_installer_devnull --uninstall); assert_exit 1 "$ec"
assert_out "--uninstall --yes"

t "--status (laufend): Service, Stack, Version, Health, Anki-Token"
seed_ct
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Service:   lector läuft"
assert_out "lector running"
assert_out "Version:   3.20.0"
assert_out "API-Health: http://$CT_IP:3457/health (ok:true)"
assert_out "Web-UI:    http://$CT_IP:3400/"
assert_out "Anki-Token: vorhanden"

t "--status: gestoppter CT → Start-Hinweis"
seed_ct
echo "stopped" > "$HS/ct_200.status"
/bin/sed -i 's|^200 .*|200 stopped lector|' "$HS/ct_list"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "nicht gestartet"
assert_out "pct start 200"

echo ""
echo "════════════════════════════════════════════════════════════"
echo " Ergebnis: ${PASSED} bestanden, ${FAILED} fehlgeschlagen"
echo "════════════════════════════════════════════════════════════"
[[ "$FAILED" -eq 0 ]]
