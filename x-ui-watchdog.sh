#!/usr/bin/env bash
# Enable 3x-ui's own tunnel monitor on an existing two-domain installation.
# Only the local HTTPS panel API writes inbounds. SQLite is read-only.
set +x
set -Eeuo pipefail
shopt -s inherit_errexit
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
unset CDPATH BASH_ENV ENV token SSLKEYLOGFILE
cd /

readonly db=/etc/x-ui/x-ui.db
readonly app=/usr/local/x-ui/x-ui
readonly vault=/var/backups/3x-ui-pro-watchdog
readonly dropin=/etc/systemd/system/x-ui.service.d/30-xui-watchdog.conf
readonly target=https://www.cloudflare.com/cdn-cgi/trace

mode=${1:---check}
work='' tmp=''
domain='' webport='' base='' token=''
xray='' tag='' remark='' port='' iid=0 digest=-

# A failed inbound request needs rollback. After the override changes,
# rollback also has to reload systemd and restart the panel.
armed=0
activating=0

log() { printf '%s\n' "$*" >&2; }
fail() { log "ERROR: $*"; exit 1; }

usage() {
    cat <<'HELP'
sudo bash x-ui-watchdog.sh [--check | --apply | --rollback]

--check     Inspect an existing 3x-ui server. After setup, verify
            the monitor environment, loopback listener and HTTPS probe.
            This is the default. No panel token or service changes.
--apply     Create an isolated Mixed inbound via the local API, test SOCKS
            and enable the built-in monitor. Restart x-ui once to activate.
            Running this again only checks the managed installation.
--rollback  Disable the monitor, restart x-ui and remove the unchanged
            managed inbound. Leave the other inbounds and clients intact.

Use a temporary admin API token at the hidden prompt for panel changes.
Do not pass credentials as arguments or edit the panel during a change.
The monitor restarts Xray after three consecutive failed HTTPS probes.
A restart interrupts active connections.
HELP
}

regular() {
    [[ -f $1 && ! -L $1 && $(realpath -e -- "$1") == "$1" ]] ||
        fail "Expected a regular file without symbolic links: $1"
}

private_dir() {
    [[ -d $1 && ! -L $1 && $(realpath -e -- "$1") == "$1" &&
       $(stat -c '%u:%a' -- "$1") == 0:700 ]] || fail "Unsafe directory: $1"
}

sql() {
    local -a options=()
    if [[ ${1:-} == -json ]]; then options=(-json); shift; fi
    sqlite3 -batch -bail -init /dev/null -readonly -noheader -cmd '.timeout 5000' \
        -cmd 'PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; BEGIN;' "${options[@]}" "$db" "$@" 2>"$work/sql.err"
}

valid_name() {
    local label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
    [[ ${#1} -le 253 && $1 =~ ^$label(\.$label)+$ && ! ${1##*.} =~ ^[0-9]+$ ]]
}

read_layout() {
    local uri
    sql <<'SQL' | jq -e 'if type == "object" and all(.[]; type == "string" and (test("[[:cntrl:]]") | not))
        and (.webCertFile | length > 0) and (.webKeyFile | length > 0)
        and ((.webListen // "") | IN("", "0.0.0.0", "127.0.0.1", "::"))
        then . else error("Invalid panel settings") end' >"$work/layout" || fail 'Expected the standard HTTPS panel.'
SELECT CASE WHEN count(*)=count(DISTINCT key) THEN json_group_object(key,value)
            ELSE 'null' END FROM settings
WHERE key IN ('webPort','webBasePath','webListen','webDomain','webCertFile','webKeyFile','subURI');
SQL
    webport=$(jq -er .webPort "$work/layout")
    base=$(jq -er .webBasePath "$work/layout")
    uri=$(jq -er .subURI "$work/layout")
    [[ $webport =~ ^[1-9][0-9]{0,4}$ && $webport -le 65535 && $base =~ ^/?([a-zA-Z0-9_-]{1,255})/?$ ]] ||
        fail 'Unsupported panel port or base path.'
    base=${BASH_REMATCH[1]}
    [[ $uri =~ ^https://([A-Za-z0-9.-]+)(:443)?/[a-zA-Z0-9_-]+/?$ ]] || fail 'Unsupported subscription URL.'
    domain=${BASH_REMATCH[1],,}
    valid_name "$domain" &&
        jq -e --arg d "$domain" '(.webDomain // "" | ascii_downcase) | . == "" or . == $d' "$work/layout" >/dev/null ||
        fail 'Cannot identify the local HTTPS panel domain.'
}

# Keep the token and private panel path off the command line.
api() {
    local endpoint=$1 body=${2:-}
    local -a args=()
    if [[ -n $body ]]; then args=(--header 'Content-Type: application/json' --data-binary "@$body"); fi
    if ! printf 'url = "https://%s:%s/%s/panel/api/%s"\nheader = "Authorization: Bearer %s"\n' \
        "$domain" "$webport" "$base" "$endpoint" "$token" |
        curl -q --silent --fail --noproxy '*' --connect-timeout 4 --max-time 40 \
            --resolve "$domain:$webport:127.0.0.1" --header "Host: $domain" "${args[@]}" --config - >"$work/response" ||
        ! jq -e '.success == true' "$work/response" >/dev/null 2>&1; then
        fail "Panel API request failed (protocol, admin scope or panel error): ${endpoint%%/*}."
    fi
}

authenticate() {
    printf '3x-ui admin API token (hidden): ' >/dev/tty
    IFS= read -rs token </dev/tty || fail 'A terminal and an admin API token are required.'
    printf '\n' >/dev/tty
    [[ $token =~ ^[a-zA-Z0-9._~+/=-]{16,512}$ ]] || fail 'Enter the token without the Bearer prefix.'
    api inbounds/options
}

panel_ready() {
    local code
    code=$(printf 'url = "https://%s:%s/%s/"\n' "$domain" "$1" "$base" |
        curl -q --silent --noproxy '*' --resolve "$domain:$1:127.0.0.1" \
            --header "Host: $domain" --max-time 6 --output /dev/null --write-out '%{http_code}' --config -) || return 1
    [[ $code =~ ^(200|30[1278])$ ]]
}

inspect_panel() {
    local version f pid
    regular "$app"
    regular "$db"
    version=$("$app" -v 2>/dev/null) || fail 'Cannot determine the panel version.'
    [[ $version =~ ^(x-ui[[:blank:]]+)?v?((0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2})$ ]] ||
        fail 'Expected a stable 3x-ui version in major.minor.patch format.'
    printf '%s\n' 3.12.0 "${BASH_REMATCH[2]}" | sort -VC ||
        fail 'This add-on requires 3x-ui v3.12.0 or later. Run x-ui-migrate.sh first.'
    case $(uname -m) in
        x86_64|amd64) xray=/usr/local/x-ui/bin/xray-linux-amd64 ;;
        aarch64|arm64) xray=/usr/local/x-ui/bin/xray-linux-arm64 ;;
        *) fail 'Expected amd64 or arm64.' ;;
    esac
    [[ $(systemctl show -p FragmentPath --value x-ui) == /etc/systemd/system/x-ui.service ]] ||
        fail 'Expected the standard x-ui systemd service.'
    pid=$(systemctl show -p MainPID --value x-ui)
    if [[ $pid =~ ^[1-9][0-9]*$ && $(readlink "/proc/$pid/exe") == "$app" ]]; then
        tr '\0' '\n' <"/proc/$pid/environ" | awk -F= '/^XUI_/ {print $1 "="}' >"$work/env"
    elif [[ $mode == --rollback && $pid == 0 ]]; then
        : >"$work/env"
    else
        fail 'Expected the standard running x-ui service.'
    fi
    for f in "$work/env" /etc/default/x-ui /usr/local/x-ui/.env; do
        [[ -f $f ]] || continue
        if grep -Eq '^[[:space:]]*(export[[:space:]]+)?XUI_(DB_TYPE|DB_DSN|DB_FOLDER|MAIN_FOLDER|BIN_FOLDER|PORT)=' "$f"; then
            fail 'Custom panel paths, database or port overrides are unsupported.'
        fi
        if [[ $mode != --rollback && $f != "$work/env" ]] && grep -Eq '^[[:space:]]*(export[[:space:]]+)?XUI_TUNNEL_HEALTH_' "$f"; then
            fail 'An existing tunnel monitor configuration was found. Review it before continuing.'
        fi
    done
    read_layout
}

# Loopback listener and tunnel checks

choose_port() {
    local candidate busy
    # Reserve disabled local inbounds too. No public listener or firewall rule.
    sql 'SELECT port FROM inbounds WHERE node_id IS NULL;' >"$work/ports"
    for candidate in {1080..1099}; do
        if grep -Fxq "$candidate" "$work/ports"; then
            continue
        fi
        busy=$(ss -H -ltn "sport = :$candidate") || fail 'Cannot inspect TCP listeners.'
        if [[ -z $busy ]]; then
            port=$candidate
            return
        fi
    done
    fail 'No free loopback TCP port in 1080-1099.'
}

render_dropin() {
    cat <<EOF
[Service]
Environment=XUI_TUNNEL_HEALTH_MONITOR=true
Environment=XUI_TUNNEL_HEALTH_PROXY=socks5://127.0.0.1:$port
Environment=XUI_TUNNEL_HEALTH_URL=$target
Environment=XUI_TUNNEL_HEALTH_INTERVAL=30s
Environment=XUI_TUNNEL_HEALTH_TIMEOUT=10s
Environment=XUI_TUNNEL_HEALTH_FAILURES=3
Environment=XUI_TUNNEL_HEALTH_COOLDOWN=5m
EOF
}

# Check the actual service environment, including any later systemd overrides.
monitor_environment() {
    local pid
    pid=$(systemctl show -p MainPID --value x-ui) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ && $(readlink "/proc/$pid/exe") == "$app" ]] || return 1
    tr '\0' '\n' <"/proc/$pid/environ" | awk '/^XUI_TUNNEL_HEALTH_/' | sort >"$work/live"
}

monitor_enabled() {
    monitor_environment || return 1
    render_dropin | sed -n 's/^Environment=//p' | sort | cmp -s - "$work/live"
}

listening() {
    local sockets pid
    sockets=$(ss -H -ltnp "sport = :$port") || return 1
    [[ $sockets != *$'\n'* && $sockets =~ pid=([1-9][0-9]*), ]] || return 1
    pid=${BASH_REMATCH[1]}
    [[ $(readlink "/proc/$pid/exe") == "$xray" ]] &&
        awk -v addr="127.0.0.1:$port" '$4 != addr {exit 1}' <<<"$sockets"
}

probe() {
    local status
    # Empty --noproxy overrides NO_PROXY. Resolve the destination through Xray.
    status=$(curl -q --silent --noproxy '' --proxy "socks5h://127.0.0.1:$port" \
        --proto '=https' --proto-redir '=https' --location --max-redirs 9 \
        --max-time 10 --output /dev/null --write-out '%{http_code}' "$target") || return 1
    [[ $status =~ ^[23][0-9][0-9]$ ]]
}

wait_for() {
    local check=$1 message=$2 deadline=$((SECONDS + 45))
    shift 2
    until "$check" "$@"; do
        (( SECONDS < deadline )) || fail "$message"
        sleep 1
    done
}

# Managed inbound ownership

save_state() {
    tmp=$(mktemp "$vault/.state.XXXXXXXX")
    printf '%s %s %s %s\n' "$tag" "$port" "$iid" "$digest" >"$tmp"
    mv -fT -- "$tmp" "$vault/current"
    tmp=''
    sync -f "$vault/current"
}

load_state() {
    local entry
    private_dir "$vault"
    regular "$vault/current"
    [[ $(stat -c '%u:%a' "$vault/current") == 0:600 ]] || fail 'Unsafe watchdog state.'
    # Parse the saved fields as data. Never source state as shell code.
    entry=$(<"$vault/current")
    [[ $entry =~ ^(wd-[0-9a-f]{16})\ (10[89][0-9])\ (0|[1-9][0-9]{0,14})\ (-|[0-9a-f]{64})$ ]] ||
        fail 'Invalid watchdog state.'
    tag=${BASH_REMATCH[1]}
    port=${BASH_REMATCH[2]}
    iid=${BASH_REMATCH[3]}
    digest=${BASH_REMATCH[4]}
    remark="Xray watchdog $tag"
    if [[ -e $dropin || -L $dropin ]]; then
        regular "$dropin"
        render_dropin | cmp -s - "$dropin" || fail 'The systemd override has changed. Review it manually.'
    fi
}

validate_inbound() {
    [[ $(sql "SELECT count(*) FROM inbounds WHERE id=$iid AND node_id IS NULL
        AND remark='$remark' AND protocol='mixed' AND listen='127.0.0.1' AND port=$port
        AND enable=1 AND exclude_from_sub=1 AND json_extract(settings,'$.auth')='noauth'
        AND coalesce(json_extract(settings,'$.udp'),0)=0
        AND coalesce(json_array_length(settings,'$.accounts'),0)=0
        AND coalesce(json_array_length(settings,'$.clients'),0)=0
        AND NOT EXISTS (SELECT 1 FROM client_inbounds WHERE inbound_id=$iid)
        AND NOT EXISTS (SELECT 1 FROM hosts WHERE inbound_id=$iid);") == 1 ]] ||
        fail 'The private Mixed inbound is missing, modified or shared. Review it in the panel.'
}

fingerprint() {
    sql -json "SELECT * FROM inbounds WHERE id=$iid;" |
        jq -ceS 'if length != 1 then error("missing inbound") else
            .[0] | del(.up,.down,.all_time,.last_traffic_reset_time,.updated_at,.snapshot_revision)
            | .settings |= fromjson end' 2>/dev/null | sha256sum | cut -d' ' -f1
}

# Deleting a referenced inbound through the API would also change other records.
check_ownership() {
    validate_inbound
    [[ $(sql "SELECT count(*) FROM inbounds WHERE id=$iid AND tag='$tag'
          AND NOT EXISTS (SELECT 1 FROM sub_balancers b, json_each(b.inbound_ids) j WHERE j.value=$iid)
          AND NOT EXISTS (SELECT 1 FROM settings WHERE key='xrayTemplateConfig' AND instr(value,'$tag')>0);") == 1 ]] ||
        fail 'The inbound tag changed or other settings refer to it. Review routing and subscription balancers.'
    if [[ $digest != - ]]; then
        [[ $(fingerprint) == "$digest" ]] || fail 'The managed inbound configuration changed. Review it manually.'
    fi
}

# Setup and verification

prepare() {
    [[ ! -e $dropin && ! -L $dropin ]] || fail 'A watchdog override already exists without its managed state.'
    monitor_environment && [[ ! -s $work/live ]] || fail 'Review the existing tunnel monitor environment first.'
    systemctl cat x-ui | awk '/^[[:space:]]*Environment=.*XUI_TUNNEL_HEALTH_/ {print "conflict"}' >"$work/unit"
    if [[ -s $work/unit ]]; then
        fail 'The service already sets tunnel monitor variables.'
    fi

    if [[ -e $vault || -L $vault ]]; then
        private_dir "$vault"
    fi
    [[ $(realpath -m "$dropin") == "$dropin" && $(realpath -m "$vault") == "$vault" ]] ||
        fail 'Unexpected symbolic link for watchdog settings or state.'
    [[ $(sql "SELECT count(*) FROM inbounds WHERE tag GLOB 'wd-????????????????' AND remark='Xray watchdog '||tag;") == 0 ]] ||
        fail 'Found an earlier watchdog inbound without its state. Review the panel before continuing.'

    choose_port
    log "Ready to create a private Mixed inbound on 127.0.0.1:$port. No firewall or nginx edits."
}

add_inbound() {
    tag="wd-$(openssl rand -hex 8)"
    [[ $tag =~ ^wd-[0-9a-f]{16}$ ]] || fail 'Could not generate an ownership marker.'
    remark="Xray watchdog $tag"
    [[ $(sql "SELECT count(*) FROM inbounds WHERE tag='$tag' OR remark='$remark' OR (node_id IS NULL AND port=$port);") == 0 ]] &&
        port_closed || fail 'The proposed port or tag is no longer available.'
    jq -n --arg name "$remark" --arg tag "$tag" --argjson port "$port" '
        {remark:$name,tag:$tag,protocol:"mixed",enable:true,listen:"127.0.0.1",port:$port,
         excludeFromSub:true,trafficReset:"never",expiryTime:0,total:0,
         settings:{auth:"noauth",udp:false,ip:"127.0.0.1"},streamSettings:{},sniffing:{enabled:false}}' >"$work/add"

    # A timed-out POST may still commit. Record the unique tag before sending it.
    if [[ ! -d $vault ]]; then
        install -d -m 700 -- "$vault"
    fi
    private_dir "$vault"
    save_state
    armed=1
    api inbounds/add "$work/add"

    iid=$(jq -er '.obj.id | numbers' "$work/response") || fail 'The panel did not return an inbound ID.'
    [[ $iid =~ ^[1-9][0-9]{0,14}$ ]] || fail 'Invalid inbound ID.'
    check_ownership
    digest=$(fingerprint)
    save_state

    wait_for listening 'The Xray loopback listener did not become ready.'
    probe || fail 'The HTTPS probe through local Xray failed. Check outbound connectivity to Cloudflare.'
}

restart_panel() {
    systemctl daemon-reload
    systemctl restart x-ui
    wait_for panel_ready 'The HTTPS panel did not become ready.' "$webport"
}

verify() {
    [[ $iid != 0 && $digest != - && -f $dropin ]] || fail 'Setup is incomplete. Use --rollback before retrying.'
    check_ownership
    monitor_enabled || fail 'The running panel does not have the expected tunnel monitor settings.'
    listening || fail 'Xray is not listening exclusively on the expected loopback address.'
    probe || fail 'The HTTPS probe through Xray failed. Check the tunnel monitor journal.'
    log "Tunnel health monitor enabled. Verified HTTPS through Xray on 127.0.0.1:$port."
    log 'Probes every 30s, timeout 10s, restart Xray after 3 failures, cooldown 5m.'
}

install_override() {
    if [[ ! -d ${dropin%/*} ]]; then
        install -d -m 755 -- "${dropin%/*}"
    fi
    tmp=$(mktemp "${dropin%/*}/.watchdog.XXXXXXXX")
    render_dropin >"$tmp"
    chmod 644 "$tmp"
    # Never overwrite a local override placed here by another administrator.
    ln -T -- "$tmp" "$dropin"
    activating=1
    rm -f -- "$tmp"
    tmp=''
}

apply() {
    log 'This operation restarts x-ui once and interrupts active connections.'
    authenticate
    add_inbound

    log 'The local proxy passed the HTTPS probe. Enabling the built-in monitor.'
    install_override
    restart_panel
    wait_for listening 'The private Xray listener did not return after service restart.'
    verify
    armed=0
}

# Rollback and cleanup

port_closed() {
    local sockets
    sockets=$(ss -H -ltn "sport = :$port") || return 1
    [[ -z $sockets ]]
}

identify_inbound() {
    found=$(sql "SELECT id FROM inbounds WHERE tag='$tag' OR remark='$remark' OR id=$iid;")
    if [[ -n $found ]]; then
        [[ $found =~ ^[1-9][0-9]{0,14}$ && ( $iid == 0 || $iid == "$found" ) ]] ||
            fail 'Ambiguous or changed inbound identity. Keeping the watchdog state.'
        iid=$found
        check_ownership
    fi
}

disable_monitor() {
    # Remove the exact managed override before deleting its probe endpoint.
    # This also permits recovery if the panel stopped or the target is down.
    if [[ -f $dropin ]]; then
        activating=1
        rm -- "$dropin"
    fi
    if (( activating )) || ! monitor_environment || [[ -s $work/live ]]; then
        log 'Restarting x-ui without the managed tunnel monitor.'
        restart_panel
    fi
    monitor_environment && [[ ! -s $work/live ]] ||
        fail 'The panel still has tunnel monitor variables. Keeping the inbound for manual review.'
}

rollback() {
    # identify_inbound refreshes this ID before and after the panel restart.
    local found=''
    load_state

    # Refuse an edited or shared inbound and invalid credentials before
    # interrupting a working installation. A stopped panel must start first.
    if [[ $mode == --rollback ]]; then
        identify_inbound
        if [[ -n $found ]] && panel_ready "$webport"; then
            authenticate
        fi
    fi

    disable_monitor
    identify_inbound
    if [[ -n $found ]]; then
        if [[ -z $token ]]; then
            authenticate
        fi
        printf '{}\n' >"$work/delete"
        check_ownership
        api "inbounds/del/$iid" "$work/delete"
        [[ $(sql "SELECT count(*) FROM inbounds WHERE id=$iid OR tag='$tag';") == 0 ]] ||
            fail 'The panel did not remove the managed inbound.'
        wait_for port_closed 'The inbound was removed but its port is still listening. Check Xray.'
    elif [[ $iid == 0 && $mode == --apply ]]; then
        fail 'The panel did not confirm creation. Check the panel and run --rollback before retrying.'
    fi
    rm -- "$vault/current"
    log 'Removed the managed tunnel monitor and its private inbound.'
}

cleanup() {
    local rc=$?
    trap - EXIT
    trap '' HUP INT TERM
    set +e
    if [[ -n $tmp ]]; then rm -f -- "$tmp"; fi
    if (( armed )); then
        log 'Setup failed. Rolling back the watchdog changes.'
        (set -Eeuo pipefail; rollback)
        if (( $? != 0 )); then
            log 'Rollback incomplete. Review the error and retry with --rollback. Keep the watchdog state.'
        fi
    fi
    if [[ $work =~ ^/run/3x-ui-watchdog\.[A-Za-z0-9]{8}$ ]]; then rm -rf -- "$work"; fi
    exit "$rc"
}

# Command line and execution

parse_arguments() {
    (( $# <= 1 )) || fail 'Choose one mode. Never pass credentials as arguments.'
    case $mode in
        -h|--help)
            usage
            exit 0
            ;;
        --check|--apply|--rollback) ;;
        *)
            usage >&2
            fail 'Unknown option.'
            ;;
    esac
}

prepare_run() {
    local cmd
    (( EUID == 0 )) || fail 'Run as root.'
    for cmd in sqlite3 jq openssl systemctl ss sha256sum curl flock awk realpath sync sort cmp; do
        command -v "$cmd" >/dev/null || fail "Missing command: $cmd"
    done

    [[ ! -L /run/3x-ui-pro-update.lock ]] || fail 'Unexpected symbolic link for the service lock.'
    exec 9>/run/3x-ui-pro-update.lock
    flock -n 9 || fail 'Another maintenance task or certificate renewal is running.'
    [[ ! -e /var/lib/3x-ui-pro-update.pending && ! -L /var/lib/3x-ui-pro-update.pending ]] ||
        fail 'Resolve the unfinished panel upgrade first.'

    work=$(mktemp -d -- /run/3x-ui-watchdog.XXXXXXXX)
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    private_dir "$work"
}

main() {
    parse_arguments "$@"
    prepare_run
    inspect_panel

    if [[ $mode == --rollback ]]; then
        [[ -e $vault/current ]] || fail 'No managed watchdog to remove.'
        rollback
        return
    fi

    panel_ready "$webport" || fail 'The local HTTPS panel is unavailable.'
    # Both --check and a repeated --apply verify the existing installation.
    if [[ -e $vault/current || -L $vault/current ]]; then
        load_state
        verify
        return
    fi

    prepare
    if [[ $mode == --apply ]]; then
        apply
    else
        log 'Preflight passed. No changes applied. Run --apply to enable tunnel monitoring.'
    fi
}

main "$@"
