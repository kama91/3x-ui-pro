#!/usr/bin/env bash
# Manage multiple clients on one panel-managed MTProto inbound.
# All panel writes go through the local HTTPS API. SQLite is read-only.
set +x
set -Eeuo pipefail
shopt -s inherit_errexit
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
unset CDPATH BASH_ENV ENV token SSLKEYLOGFILE
cd /

readonly db=/etc/x-ui/x-ui.db
readonly app=/usr/local/x-ui/x-ui
readonly main=/etc/nginx/nginx.conf
readonly stream=/etc/nginx/stream-enabled/stream.conf
readonly vault=/var/backups/3x-ui-pro-tgproxy

mode=${1:---check}
work='' tmp='' snapshot=''
domain='' reality='' sni=''
webport='' base='' token=''
mtg='' port='' fallback=''
email='' remark='' digest='' iid='' cid=''

# Only the initial installation can trigger automatic rollback. A new client
# may already exist after a failed request, so cleanup only warns about it.
armed=0
adding=0

log() { printf '%s\n' "$*" >&2; }
fail() { log "ERROR: $*"; exit 1; }

usage() {
    cat <<'HELP'
sudo bash x-ui-tgproxy.sh [--check | --apply | --rollback]
sudo bash x-ui-tgproxy.sh --add-client NAME
sudo bash x-ui-tgproxy.sh --list-clients
sudo bash x-ui-tgproxy.sh --show-link [ID]

--check      Inspect 3x-ui, MTG and nginx. Test the proposed stream
             configuration, or check an existing installation. Default.
--apply      Back up the database and nginx stream, add a dedicated client,
             inbound and public host via the panel API, then reload nginx.
--add-client NAME  Add one client to the installed inbound. Use a unique name
             (1-63 letters, digits, dots, underscores or hyphens, starting
             with a letter or digit). Manage clients in the panel afterwards.
--list-clients     List attached client IDs, names and enabled states.
--show-link [ID]   Print both private links for one enabled client. Omitting
             the numeric ID selects the original client.
--rollback   Restore the stream and remove only the unchanged original records.
             Detach additional clients in the panel first.

For changes, enter an admin API token at the hidden terminal prompt.
Do not pass credentials as arguments. Do not edit the panel during a change.
The public address is the existing panel domain on TCP 443. The MTProto
SNI is separate. Neither an extra DNS record nor a public port is needed.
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

put() {
    local src=$1 dest=$2
    [[ ! -L $dest ]] || fail 'Refusing to overwrite a symbolic link.'
    tmp=$(mktemp -- "${dest%/*}/.xui-tg.XXXXXXXX")
    cp --preserve=mode,ownership -- "$src" "$tmp"
    mv -fT -- "$tmp" "$dest"
    tmp=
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

layout() {
    local f version pid uri arch
    for f in "$app" "$db" "$main" "$stream"; do regular "$f"; done
    version=$("$app" -v 2>/dev/null) || fail 'Cannot determine the panel version.'
    [[ $version =~ ^(x-ui[[:blank:]]+)?v?((0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2})$ ]] ||
        fail 'Expected a stable 3x-ui version in major.minor.patch format.'
    printf '%s\n' 3.12.0 "${BASH_REMATCH[2]}" | sort -VC ||
        fail 'This add-on requires 3x-ui v3.12.0 or later. Run x-ui-migrate.sh first.'
    pid=$(systemctl show -p MainPID --value x-ui)
    [[ $pid =~ ^[1-9][0-9]*$ && $(readlink "/proc/$pid/exe") == "$app" ]] ||
        fail 'Expected the standard running x-ui service.'
    tr '\0' '\n' <"/proc/$pid/environ" >"$work/env"
    for f in "$work/env" /etc/default/x-ui /usr/local/x-ui/.env; do
        if [[ -f $f ]] && grep -Eq '^[[:space:]]*(export[[:space:]]+)?XUI_(DB_TYPE|DB_DSN|DB_FOLDER|MAIN_FOLDER|BIN_FOLDER|PORT)=' "$f"; then
            fail 'Custom panel paths, database or port overrides are not supported.'
        fi
    done
    rm -f -- "$work/env"
    case $(uname -m) in
        x86_64) arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) fail 'Expected amd64 or arm64.' ;;
    esac
    mtg="/usr/local/x-ui/bin/mtg-linux-$arch"
    if [[ $mode != --rollback ]]; then
        regular "$mtg"
        [[ -x $mtg && $(stat -c %u "$mtg") == 0 ]] ||
            fail 'The bundled MTG binary must be executable and owned by root. Check the panel installation.'
        systemctl is-active --quiet nginx || fail 'nginx is not active.'
    fi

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
    [[ $webport =~ ^[1-9][0-9]{4}$ && $webport -le 59151 && $base =~ ^/?([a-zA-Z0-9_-]{1,255})/?$ ]] ||
        fail 'Unsupported panel port or base path.'
    base=${BASH_REMATCH[1]}
    [[ $uri =~ ^https://([A-Za-z0-9.-]+)(:443)?/[a-zA-Z0-9_-]+/?$ ]] || fail 'Unsupported subscription URL.'
    domain=${BASH_REMATCH[1],,}
    reality=$(sql "SELECT lower(json_extract(stream_settings,'$.realitySettings.serverNames[0]'))
        FROM inbounds WHERE protocol='vless' AND port=8443 AND node_id IS NULL
        AND json_array_length(stream_settings,'$.realitySettings.serverNames')=1;")
    if ! valid_name "$domain" || ! valid_name "$reality" || [[ $domain == "$reality" ]] ||
        ! jq -e --arg d "$domain" '(.webDomain // "" | ascii_downcase) | . == "" or . == $d' "$work/layout" >/dev/null; then
        fail 'Cannot identify the two standard domains.'
    fi
    sni="tg.$domain"
    if [[ $sni == "$reality" ]]; then sni="mtproto.$domain"; fi
    valid_name "$sni" || fail 'The generated SNI name is too long.'
    grep -Fxq 'stream { include /etc/nginx/stream-enabled/*.conf; }' "$main" ||
        fail 'Unexpected nginx stream include.'
    for f in /etc/nginx/stream-enabled/*.conf; do
        [[ $f == "$stream" ]] || fail 'Additional stream configuration found. Review it manually.'
    done
}

# Connect directly to the local panel with normal certificate and hostname checks.
# Keep the bearer token and the private panel path off the command line.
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
    api hosts/raw
}

panel_ready() {
    local code
    code=$(printf 'url = "https://%s:%s/%s/"\n' "$domain" "$1" "$base" |
        curl -q --silent --noproxy '*' --resolve "$domain:$1:127.0.0.1" \
            --header "Host: $domain" --max-time 6 --output /dev/null --write-out '%{http_code}' --config -) || return 1
    [[ $code =~ ^(200|30[1278])$ ]]
}

# nginx routing and listener checks

# Accept the installer and both known updater layouts. The digest covers every
# active line after masking only the two exact, validated DNS names.
render_stream() {
    local normalized checksum
    cp --preserve=mode,ownership "$stream" "$work/before"
    normalized=$(awk -v panel="$domain" -v reality="$reality" '
        NF && $1 !~ /^#/ {
            $1=$1
            if ($0 ~ /@[DR]/) exit 1
            if ($0 == panel " www;") $0="@D www;"
            if ($0 == reality " xray;") $0="@R xray;"
            print
        }' "$work/before") || fail 'Invalid placeholders in the nginx stream.'
    checksum=$(printf '%s' "$normalized" | sha256sum)
    case ${checksum%% *} in
        3490f8eae43abe273b76ba9f066e68a3cd5be6403291a6eac825cd3bbc7e1b57) ;;
        9a91900c490498ee2fcb3edabfe300125cef58440fcdfce2f96ba5313f96b233|\
        4d1d8b8641a85c738ae827d5230fe78dcc73524666d3e2762cf435e7aa5af8cc)
            log 'Legacy SNI routing detected. Consider running x-ui-migrate.sh before enabling MTProto.' ;;
        *) fail 'Unknown nginx stream layout. No existing routes will be overwritten.' ;;
    esac
    awk -v sni="$sni" -v port="$port" -v drop="$fallback" '
        { print }
        $1=="hostnames;" { print "    " sni " tg_mtg;" }
        $1=="upstream" && $2=="www" {
            print "upstream tg_mtg { server 127.0.0.1:" port "; }"
            print "# Close non-Telegram connections locally. Never forward them back to 443."
            print "server { listen 127.0.0.1:" drop "; return \"\"; }"
        }' "$work/before" >"$work/after"
    chmod --reference="$work/before" "$work/after"
    chown --reference="$work/before" "$work/after"
}

test_stream() {
    mkdir -p "$work/streams"
    cp "$1" "$work/streams/stream.conf"
    sed "s|/etc/nginx/stream-enabled/|$work/streams/|g" "$main" >"$work/nginx.conf"
    nginx -t -c "$work/nginx.conf" >"$work/test.log" 2>&1 ||
        fail 'nginx rejected the proposed configuration.'
}

listeners() { ss -H -ltnp "sport = :$1"; }

port_free() {
    local sockets
    sockets=$(listeners "$1") || fail 'Cannot inspect local TCP listeners.'
    [[ -z $sockets ]]
}

mtg_clients_match() {
    # A grep pattern file would succeed on just one matching client.
    awk '/^\[/ { active=($0=="[secrets]"); next } active && NF { print }' "$1" |
        sort | cmp -s - "$work/active"
}

# Confirm the exact address, executable and enabled client set.
mtg_ready() {
    local sockets pid toml="/usr/local/x-ui/bin/mtproto/mtg-$iid.toml"
    # 3x-ui stops MTG when there are no enabled clients.
    [[ -f $work/active ]] || return 1
    if [[ ! -s $work/active ]]; then
        port_free "$port"
        return
    fi
    sockets=$(listeners "$port") || return 1
    [[ $sockets != *$'\n'* && $sockets == *" 127.0.0.1:$port "* && $sockets =~ pid=([1-9][0-9]*), ]] || return 1
    pid=${BASH_REMATCH[1]}
    [[ $(readlink "/proc/$pid/exe") == "$mtg" && -f $toml && ! -L $toml ]] || return 1
    grep -Fxq 'proxy-protocol-listener = true' "$toml" &&
        grep -Fxq "bind-to = \"127.0.0.1:$port\"" "$toml" &&
        grep -Fxq 'host = "127.0.0.1"' "$toml" &&
        grep -Fxq "port = $fallback" "$toml" || return 1
    mtg_clients_match "$toml"
}

nginx_ready() {
    local sockets
    sockets=$(listeners "$fallback") || return 1
    [[ $sockets == *" 127.0.0.1:$fallback "* && $sockets == *'"nginx"'* && $sockets != *$'\n'* ]]
}

reload_stream() {
    local target=$1 i
    nginx -t >"$work/test.log" 2>&1 || fail 'nginx configuration test failed.'
    if ! systemctl is-active --quiet nginx; then
        [[ $target == before ]] || fail 'nginx stopped during installation.'
        log 'nginx is inactive. The previous configuration will be used at the next start.'
        return
    fi
    systemctl reload nginx || fail 'nginx reload failed.'
    for i in {1..20}; do
        if [[ $target == before ]]; then
            if port_free "$fallback"; then return 0; fi
        elif nginx_ready && panel_ready 443; then
            return 0
        fi
        sleep 1
    done
    fail 'The nginx workers did not load the expected configuration.'
}

choose_ports() {
    local candidate reject_port occupied
    # Each route needs adjacent ports for MTG and the nginx reject listener.
    occupied=$(sql "SELECT port FROM inbounds WHERE node_id IS NULL UNION SELECT value FROM settings WHERE key IN ('webPort','subPort');")
    for ((candidate=10443; candidate<10543; candidate+=2)); do
        reject_port=$((candidate + 1))
        if grep -Fxq -e "$candidate" -e "$reject_port" <<<"$occupied"; then
            continue
        fi
        if port_free "$candidate" && port_free "$reject_port"; then
            port=$candidate
            fallback=$reject_port
            break
        fi
    done
    [[ -n $port ]] || fail 'No free pair of loopback ports was found.'
}

plan() {
    [[ $(sql "SELECT count(*) FROM inbounds WHERE protocol='mtproto' AND node_id IS NULL;") == 0 ]] ||
        fail 'An unmanaged local MTProto inbound already exists. Review it in the panel.'
    choose_ports
    render_stream
    test_stream "$work/after"
    log "Public endpoint: $domain:443. MTProto SNI: $sni."
    log "Local MTG port: $port. Local reject port: $fallback."
}

# Initial client and inbound

secret_hash() { sha256sum | cut -d' ' -f1; }

check_new_name() {
    local name=$1
    [[ $name =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,62}$ ]] || fail 'Invalid client name.'
    [[ $(sql "SELECT (SELECT count(*) FROM clients WHERE lower(email)=lower('$name'))+
        (SELECT count(*) FROM client_traffics WHERE lower(email)=lower('$name'));") == 0 ]] ||
        fail 'This client name is already in use. Choose a new name.'
}

# Keep secrets in the panel, its live MTG configuration and private work files.
prepare_client() {
    local name=$1 middle suffix
    check_new_name "$name"
    middle=$(openssl rand -hex 16)
    suffix=$(printf %s "$sni" | od -An -v -tx1 | tr -d ' \n')
    [[ $middle =~ ^[0-9a-f]{32}$ && $suffix =~ ^[0-9a-f]+$ ]] || fail 'Failed to generate the secret.'
    printf 'ee%s%s' "$middle" "$suffix" >"$work/secret"
    openssl rand -hex 12 | jq -Rn --rawfile secret "$work/secret" --arg email "$name" '
        {email:$email,enable:true,secret:$secret,subId:input,totalGB:0,expiryTime:0,limitIp:0}' \
        >"$work/client"
}

prepare_records() {
    email="tg-$(openssl rand -hex 8)"
    remark="Telegram MTProto $email"
    [[ $email =~ ^tg-[0-9a-f]{16}$ ]] || fail 'Failed to generate an ownership marker.'
    prepare_client "$email"
    digest=$(secret_hash <"$work/secret")
    jq -n --slurpfile clients "$work/client" --arg remark "$remark" \
        --arg sni "$sni" --argjson port "$port" --argjson drop "$fallback" '
        {remark:$remark,protocol:"mtproto",enable:true,listen:"127.0.0.1",port:$port,
         excludeFromSub:true,trafficReset:"never",streamSettings:{},sniffing:{},
         settings:{fakeTlsDomain:$sni,proxyProtocolListener:true,routeThroughXray:false,debug:false,
           domainFronting:{ip:"127.0.0.1",port:$drop,proxyProtocol:false},
           clients:$clients}}' \
        >"$work/add"
    [[ $(sql "SELECT count(*) FROM inbounds WHERE remark='$remark';") == 0 ]] ||
        fail 'The generated client name is already in use.'
}

# Installation snapshot and ownership checks

backup() {
    if [[ ! -e $vault ]]; then mkdir -m 700 -- "$vault"; fi
    private_dir "$vault"
    snapshot="$vault/$email"
    mkdir -m 700 -- "$snapshot"
    cp --preserve=mode,ownership "$work/before" "$work/after" "$snapshot/"
    printf '%s\n' "$domain" "$reality" "$port" "$digest" >"$snapshot/plan"
    sql ".backup '$snapshot/x-ui.db'"
    [[ $(sqlite3 -batch -bail -init /dev/null -readonly "$snapshot/x-ui.db" 'PRAGMA quick_check(1);') == ok ]] ||
        fail 'The SQLite backup failed validation.'
    (cd "$snapshot" && sha256sum before after plan x-ui.db >SHA256SUMS)
    printf '%s\n' "$email" >"$work/marker"
    : >"$snapshot/pending"
    sync -f "$snapshot"
    put "$work/marker" "$vault/current"
    sync -f "$vault"
    log "Backup: $snapshot. Do not share its contents."
}

load_backup() {
    local -a meta
    private_dir "$vault"
    regular "$vault/current"
    email=$(<"$vault/current")
    [[ $email =~ ^tg-[0-9a-f]{16}$ ]] || fail 'Invalid installation marker.'
    remark="Telegram MTProto $email"
    snapshot="$vault/$email"
    private_dir "$snapshot"
    regular "$snapshot/SHA256SUMS"
    (cd "$snapshot" && sha256sum --strict --status -c SHA256SUMS) || fail 'The backup checksum failed.'
    mapfile -t meta <"$snapshot/plan"
    [[ ${#meta[@]} == 4 && ${meta[0]} == "$domain" && ${meta[1]} == "$reality" &&
       ${meta[2]} =~ ^10[45][0-9]{2}$ && ${meta[3]} =~ ^[0-9a-f]{64}$ ]] ||
        fail 'The installation marker does not match this server.'
    port=${meta[2]}
    fallback=$((port+1))
    digest=${meta[3]}
    if [[ -e $snapshot/pending && $mode != --rollback ]]; then
        fail 'An earlier operation was interrupted. Review the backup and use --rollback.'
    fi
}

# Re-discover committed rows even if the API connection was lost after a POST.
# Only validated names and numeric IDs are interpolated into read-only SQL.
identify() {
    iid=$(sql "SELECT id FROM inbounds WHERE remark='$remark';")
    cid=$(sql "SELECT id FROM clients WHERE email='$email';")
    [[ -z $iid || $iid =~ ^[1-9][0-9]*$ ]] || fail 'Ambiguous inbound identity.'
    [[ -z $cid || $cid =~ ^[1-9][0-9]*$ ]] || fail 'Ambiguous client identity.'
    if [[ -e $snapshot/ids ]]; then
        local saved_iid saved_cid
        read -r saved_iid saved_cid <"$snapshot/ids"
        [[ $saved_iid =~ ^[1-9][0-9]*$ && $saved_cid =~ ^[1-9][0-9]*$ &&
           ( -z $iid || $iid == "$saved_iid" ) && ( -z $cid || $cid == "$saved_cid" ) ]] ||
            fail 'The managed identities changed.'
        if [[ -z $iid ]]; then
            [[ $(sql "SELECT count(*) FROM inbounds WHERE id=$saved_iid;") == 0 ]] ||
                fail 'The original inbound was renamed or its ID was reused.'
        fi
        if [[ -z $cid ]]; then
            [[ $(sql "SELECT count(*) FROM clients WHERE id=$saved_cid;") == 0 ]] ||
                fail 'The original client was renamed or its ID was reused.'
        fi
    fi
    if [[ -n $cid ]]; then
        sql "SELECT secret FROM clients WHERE id=$cid;" | tr -d '\n' >"$work/secret"
        [[ $(secret_hash <"$work/secret") == "$digest" ]] || fail 'Client secret changed. Review the installation manually.'
    fi
}

save_ids() {
    [[ -n $iid && -n $cid ]] || fail 'Missing panel record IDs.'
    printf '%s %s\n' "$iid" "$cid" >"$work/ids"
    put "$work/ids" "$snapshot/ids"
    sync -f "$snapshot"
}

# A dedicated inbound must not be deleted after other clients or hosts were
# attached. Check both directions of the relationship, including orphan cleanup.
validate_rows() {
    local links
    [[ -n $cid ]] || fail 'The managed client was removed or renamed.'
    links=$(sql "SELECT inbound_id FROM client_inbounds WHERE client_id=$cid;")
    [[ $links == "$iid" && $(sql "SELECT count(*) FROM client_external_links WHERE client_id=$cid;") == 0 ]] ||
        fail 'This client has other links. Refusing to modify it.'
    if [[ -z $iid ]]; then return 0; fi
    [[ $(sql "SELECT client_id FROM client_inbounds WHERE inbound_id=$iid;") == "$cid" ]] ||
        fail 'Rollback needs the original client alone. Detach additional clients in the panel first.'
    validate_transport "$1"
}

# Live membership can change in 3x-ui. Keep the installation identity, public
# host and local routing checks independent of exclusive rollback ownership.
validate_transport() {
    local hosts
    [[ $(sql "SELECT count(*) FROM inbounds WHERE id=$iid AND node_id IS NULL AND protocol='mtproto'
         AND remark='$remark'
         AND listen='127.0.0.1' AND port=$port AND enable=1 AND exclude_from_sub=1
         AND json_extract(settings,'$.fakeTlsDomain')='$sni'
         AND json_extract(settings,'$.proxyProtocolListener')=1
         AND json_extract(settings,'$.routeThroughXray')=0
         AND json_extract(settings,'$.domainFronting.ip')='127.0.0.1'
         AND json_extract(settings,'$.domainFronting.port')=$fallback;") == 1 ]] ||
        fail 'Unexpected MTProto configuration. Review the inbound before continuing.'
    hosts=$(sql "SELECT count(*) FROM hosts WHERE inbound_id=$iid;")
    if [[ $hosts == 0 && $1 == partial ]]; then return 0; fi
    [[ $hosts == 1 && $(sql "SELECT count(*) FROM hosts h WHERE h.inbound_id=$iid AND h.remark='$remark'
        AND h.address='$domain' AND h.port=443 AND h.is_disabled=0 AND
        (SELECT count(*) FROM hosts WHERE group_id=h.group_id)=1;") == 1 ]] ||
        fail 'The public host is missing, shared or changed.'
}

# The original byte-for-byte digest remains valid for old installations.
# 3x-ui may reserialize settings and rotate snapshot_revision when attaching
# or detaching a client. Compare the parsed settings on new snapshots.
fingerprint() {
    sql -json "SELECT * FROM inbounds WHERE id=$iid;
               SELECT * FROM clients WHERE id=$cid;
               SELECT * FROM client_inbounds WHERE inbound_id=$iid;
               SELECT * FROM hosts WHERE inbound_id=$iid;" |
        jq -cS --arg format "${1:-legacy}" '
          map(del(.up,.down,.all_time,.last_traffic_reset_time,.updated_at) |
            if $format == "stable" then
              del(.snapshot_revision) |
              if .protocol == "mtproto" then .settings |= fromjson else . end
            else . end)' 2>/dev/null | secret_hash
}

# Never learn ownership from a database that has changed since installation.
upgrade_digest() {
    [[ ! -e $snapshot/records-v2 ]] || return 0
    regular "$snapshot/records"
    local old
    old=$(<"$snapshot/records")
    if [[ $(fingerprint) != "$old" ]]; then
        log 'Legacy records already changed. Automatic rollback still requires the original snapshot match.'
        return 0
    fi
    fingerprint stable >"$work/stable"
    [[ $(fingerprint) == "$old" ]] || fail 'Panel records changed during inspection.'
    put "$work/stable" "$snapshot/records-v2"
    sync -f "$snapshot"
}

match_records() {
    identify
    [[ -n $iid ]] || fail 'The managed inbound was removed or renamed.'
    validate_rows complete
    regular "$snapshot/records"
    local file="$snapshot/records" format=legacy actual
    if [[ -e $snapshot/records-v2 ]]; then
        file="$snapshot/records-v2"
        regular "$file"
        format=stable
    fi
    actual=$(fingerprint "$format")
    [[ $actual == "$(<"$file")" ]] ||
        fail 'Managed records were edited. Review them in the panel before continuing.'
}

# Client membership, secrets and Telegram links

verify_link() {
    api "clients/links/${1:-$email}"
    jq -e --arg d "$domain" --rawfile key "$work/secret" '
        (.obj | type == "array" and length == 1) and
        (.obj[0] | startswith("tg://proxy?") and
         ((split("?")[1] | split("&") | sort) == (["server="+$d,"port=443","secret="+$key] | sort)))' \
        "$work/response" >/dev/null 2>&1 || fail 'The panel did not advertise the expected Telegram link.'
}

# IDs come from the original installation. Never infer the inbound from a
# client name, which can also be attached to unrelated services.
inspect_clients() {
    local field=c.secret
    if [[ ${mode:-} == --list-clients ]]; then field=NULL; fi
    sql -json "SELECT c.id,c.email,c.enable,$field AS secret
        FROM client_inbounds b LEFT JOIN clients c ON c.id=b.client_id
        WHERE b.inbound_id=$iid ORDER BY c.id;" |
        jq -ces 'add // [] |
          if all(.[]; (.id | type == "number" and . > 0 and . < 1e15 and floor == .)
            and (.email | type == "string" and length > 0 and (test("[[:cntrl:]]") | not))
            and (.enable == 0 or .enable == 1))
            and (unique_by(.id) | length) == length
            and (unique_by(.email) | length) == length
          then . else error("Invalid membership") end' >"$work/clients" 2>/dev/null ||
        fail 'Invalid or ambiguous MTProto client records. Review the inbound in the panel.'
    if [[ $field == NULL ]]; then return; fi
    jq -r '.[] | select(.enable == 1) | "\(.email|@json) = \(.secret|@json)"' "$work/clients" |
        sort >"$work/active"
}

list_clients() {
    printf 'ID\tSTATE\tCLIENT\n'
    jq -r '.[] | [.id, (if .enable == 1 then "enabled" else "disabled" end), .email] | @tsv' \
        "$work/clients"
}

# FakeTLS secrets include the SNI used by the single nginx stream route.
# MTG accepts both hexadecimal and unpadded URL-safe base64 encodings.
check_secrets() {
    local id key hex suffix
    local -A seen=()
    suffix=$(printf %s "$sni" | od -An -v -tx1 | tr -d ' \n')
    jq -r '.[] | select(.enable == 1) |
        if (.secret | type == "string" and test("^[A-Za-z0-9_-]{1,540}\\z"))
        then [.id,.secret] | @tsv else error("Invalid secret") end' \
        "$work/clients" >"$work/keys" 2>/dev/null || fail 'Invalid MTProto client secret.'
    while IFS=$'\t' read -r id key; do
        if [[ $key =~ ^([0-9a-fA-F]{2})+$ ]]; then
            hex=${key,,}
        else
            while (( ${#key} % 4 )); do key+='='; done
            hex=$(printf %s "$key" | tr '_-' '/+' | base64 -d 2>/dev/null | od -An -v -tx1 | tr -d ' \n') ||
                fail "Invalid MTProto secret for client ID $id."
        fi
        [[ $hex =~ ^ee[0-9a-f]{32}$suffix$ ]] ||
            fail "Client ID $id needs a FakeTLS secret for the configured MTProto SNI."
        [[ -z ${seen[$hex]+present} ]] || fail "Duplicate MTProto secret for client ID $id."
        seen[$hex]=1
    done <"$work/keys"
}

select_client() {
    local id=${1:-$cid}
    [[ $id =~ ^[1-9][0-9]{0,14}$ ]] || fail 'Expected a numeric client ID.'
    check_secrets
    jq -erj --argjson id "$id" '.[] | select(.id == $id and .enable == 1) | .secret' \
        "$work/clients" >"$work/secret" ||
        fail 'No enabled client with this ID on the managed inbound. Use --list-clients.'
    if [[ -z ${1:-} ]]; then
        if [[ $(secret_hash <"$work/secret") != "$digest" ]] ||
            ! jq -e --argjson id "$id" --arg name "$email" \
                'any(.[]; .id == $id and .email == $name)' "$work/clients" >/dev/null; then
            fail 'Original client changed. Select a current ID with --show-link ID.'
        fi
    fi
}

show_links() {
    log 'Private Telegram credentials. Share only with intended users.'
    printf 'tg://proxy?server=%s&port=443&secret=%s\n' "$domain" "$(<"$work/secret")"
    printf 'https://t.me/proxy?server=%s&port=443&secret=%s\n' "$domain" "$(<"$work/secret")"
}

wait_mtg() {
    local attempt
    for ((attempt=0; attempt<30; attempt++)); do
        if mtg_ready; then return 0; fi
        sleep 1
    done
    fail 'MTG did not load the expected configuration. Check the panel.'
}

# Additional users belong to the operator. A failed or timed-out POST must
# never arm installation rollback or delete a potentially committed client.
add_client() {
    local name=$1 id
    check_new_name "$name"
    cp -- "$work/clients" "$work/previous"
    authenticate
    inspect_clients
    cmp -s "$work/clients" "$work/previous" || fail 'Client memberships changed during authentication.'

    upgrade_digest
    prepare_client "$name"
    jq -n --slurpfile client "$work/client" --argjson iid "$iid" \
        '{client:$client[0],inboundIds:[$iid]}' >"$work/add-client"
    validate_transport complete
    cmp -s "$stream" "$snapshot/after" || fail 'The nginx stream changed before client creation.'

    adding=1
    api clients/add "$work/add-client"

    # Confirm that this request added exactly one client and kept every existing membership.
    inspect_clients
    id=$(jq -er --slurpfile old "$work/previous" --slurpfile new "$work/client" '
        ($new[0]) as $c |
        select(map(select(.email != $c.email)) == $old[0]) |
        .[] | select(.email == $c.email and .enable == 1 and .secret == $c.secret) | .id
        ' "$work/clients") || fail 'Could not verify the new client and existing memberships.'
    [[ $id =~ ^[1-9][0-9]{0,14}$ &&
       $(sql "SELECT inbound_id FROM client_inbounds WHERE client_id=$id;") == "$iid" ]] ||
        fail 'The new client has unexpected inbound links.'
    sql -json "SELECT sub_id FROM clients WHERE id=$id;" |
        jq -e --slurpfile new "$work/client" '.[0].sub_id == $new[0].subId' >/dev/null ||
        fail 'The panel returned a different subscription ID for the new client.'
    check_secrets
    verify_link "$name"
    wait_mtg
    adding=0
    log "MTProto client added. Show its private links with --show-link $id"
}

# Proxy installation and rollback

create_proxy() {
    # A timed-out POST can still commit. Keep a durable marker until we
    # have observed both records and recorded their permanent IDs.
    : >"$snapshot/creating"
    sync -f "$snapshot"
    api inbounds/add "$work/add"
    identify
    if [[ -z $iid ]] || ! jq -e --argjson id "$iid" '.obj.id == $id' "$work/response" >/dev/null; then
        fail 'The panel did not confirm the new inbound ID.'
    fi
    validate_rows partial
    save_ids
    rm -f -- "$snapshot/creating"

    jq -n --argjson id "$iid" --arg d "$domain" --arg r "$remark" \
        '{inboundIds:[$id],hosts:[$d],port:443,security:"same",remark:$r}' >"$work/host"
    api hosts/add "$work/host"
    validate_rows complete

    fingerprint >"$work/records"
    put "$work/records" "$snapshot/records"
    upgrade_digest
    verify_link
    inspect_clients
    check_secrets
    wait_mtg
}

remove_proxy() {
    local old_id=$iid i
    if [[ -f $snapshot/ids ]]; then read -r old_id _ <"$snapshot/ids"; fi
    printf '{}\n' >"$work/delete"
    if [[ -n $iid ]]; then
        validate_rows partial
        api "inbounds/del/$iid" "$work/delete"
        [[ $(sql "SELECT count(*) FROM inbounds WHERE id=$old_id;") == 0 ]] ||
            fail 'The inbound still exists.'
        iid=
    fi
    if [[ -n $cid ]]; then
        validate_rows partial
        api "clients/get/$email"
        jq -e --argjson id "$cid" --arg name "$email" --rawfile secret "$work/secret" '
            .obj | .client.id == $id and .client.email == $name and .client.secret == $secret and
            ((.inboundIds // []) | length == 0) and ((.externalLinks // []) | length == 0)' \
            "$work/response" >/dev/null || fail 'The client is no longer an isolated, managed client.'
        api "clients/del/$email" "$work/delete"
        [[ $(sql "SELECT count(*) FROM clients WHERE id=$cid;") == 0 ]] || fail 'The client still exists.'
    fi
    if [[ -n $old_id ]]; then
        for ((i=0; i<15; i++)); do
            if port_free "$port"; then break; fi
            sleep 1
        done
        port_free "$port" || fail 'The MTG listener is still active. Check the panel.'
        if [[ -e /usr/local/x-ui/bin/mtproto/mtg-$old_id.toml ]]; then
            log "Warning: check the leftover private MTG configuration for inbound $old_id."
        fi
    fi
}

check_rollback_records() {
    identify
    if [[ -e $snapshot/creating && -z $iid && -z $cid && $mode != --rollback ]]; then
        fail 'The inbound POST result is unknown. Wait for the panel to finish, then use --rollback to recheck.'
    fi
    if [[ -n $iid && -e $snapshot/records ]]; then
        match_records
    elif [[ -n $iid || -n $cid ]]; then
        validate_rows partial
    fi
    if [[ ! -e $snapshot/pending ]]; then
        [[ -n $iid && -n $cid && -e $snapshot/records ]] || fail 'Managed records are missing.'
    fi
    if [[ -n $iid && ! -e $snapshot/ids ]]; then
        save_ids
    fi
}

rollback() {
    local changed=0
    if cmp -s "$stream" "$snapshot/after"; then
        changed=1
    elif ! cmp -s "$stream" "$snapshot/before"; then
        fail 'nginx was edited independently. Refusing to overwrite the stream.'
    fi
    check_rollback_records
    test_stream "$snapshot/before"

    : >"$snapshot/pending"
    sync -f "$snapshot"
    # Stop routing traffic to the inbound before removing it from the panel.
    if (( changed )); then
        cmp -s "$stream" "$snapshot/after" || fail 'The nginx stream changed during rollback.'
        put "$snapshot/before" "$stream"
    fi
    if (( changed )) || ! port_free "$fallback"; then
        reload_stream before
    fi
    remove_proxy

    rm -f -- "$vault/current"
    rm -f -- "$snapshot/pending" "$snapshot/creating"
    log "Rollback complete. The original backup remains in $snapshot."
}

cleanup() {
    local rc=$? result=0
    trap - EXIT
    trap '' INT TERM HUP
    set +e
    if [[ -n $tmp ]]; then rm -f -- "$tmp"; fi
    if (( adding )); then
        log 'The panel may have saved the client. Check --list-clients and the panel before retrying.'
    fi
    if (( armed )); then
        log 'Installation failed. Attempting to roll back the managed changes.'
        (set -Eeuo pipefail; rollback)
        result=$?
    fi
    if (( result != 0 )) || [[ -n $snapshot && -e $snapshot/pending && $rc != 0 ]]; then
        log "Recovery required. Check $snapshot and use --rollback. Never share the backup."
        rc=1
    fi
    if [[ $work =~ ^/run/3x-ui-tg\.[a-zA-Z0-9]{8}$ ]]; then rm -rf -- "$work"; fi
    exit "$rc"
}

apply() {
    authenticate
    prepare_records
    backup
    armed=1

    cmp -s "$stream" "$snapshot/before" || fail 'The nginx stream changed during preparation.'
    create_proxy
    cmp -s "$stream" "$snapshot/before" || fail 'The nginx stream changed before reload.'
    put "$snapshot/after" "$stream"
    reload_stream after

    match_records
    if ! mtg_ready || ! nginx_ready; then
        fail 'The new loopback listeners are not healthy.'
    fi
    sync -f "$snapshot"
    rm -f -- "$snapshot/pending"
    armed=0
    log "MTProto enabled for $email. Verify the connection in Telegram."
    log 'Show private links: sudo bash x-ui-tgproxy.sh --show-link'
    log 'Rollback: sudo bash x-ui-tgproxy.sh --rollback'
}

installed_proxy() {
    local arg=$1
    cmp -s "$stream" "$snapshot/after" || fail 'The live nginx stream differs from the managed version.'
    regular "$snapshot/ids"
    regular "$snapshot/records"
    read -r iid cid <"$snapshot/ids"
    [[ $iid =~ ^[1-9][0-9]{0,14}$ && $cid =~ ^[1-9][0-9]{0,14}$ ]] || fail 'Invalid installation IDs.'
    validate_transport complete
    inspect_clients

    # Listing reads no secrets and does not depend on running listeners.
    if [[ $mode == --list-clients ]]; then
        list_clients
        return
    fi
    if [[ $mode == --show-link ]]; then
        select_client "$arg"
    else
        check_secrets
    fi
    if ! mtg_ready || ! nginx_ready; then
        fail 'Check the managed MTG client configuration and nginx listeners.'
    fi

    case $mode in
        --show-link) show_links ;;
        --add-client) add_client "$arg" ;;
        --check|--apply)
            if [[ $mode == --apply ]]; then upgrade_digest; fi
            log "MTProto configured on $domain:443. Enabled clients: $(wc -l <"$work/active")."
            log 'Use --list-clients to see client IDs and --show-link ID for a private link.'
            ;;
    esac
}

# Command line and execution

parse_arguments() {
    case $mode in
        --add-client)
            [[ $# == 2 && $2 =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,62}$ ]] ||
                fail 'Use --add-client NAME. See --help for the allowed characters.'
            ;;
        --show-link)
            [[ $# == 1 || ( $# == 2 && $2 =~ ^[1-9][0-9]{0,14}$ ) ]] ||
                fail 'Use --show-link [ID] with a numeric ID from --list-clients.'
            ;;
        --check|--apply|--list-clients|--rollback|-h|--help)
            (( $# <= 1 )) || fail 'Choose one mode. Never pass credentials as arguments.'
            if [[ $mode == -h || $mode == --help ]]; then
                usage
                exit 0
            fi
            ;;
        *)
            usage >&2
            fail 'Unknown option.'
            ;;
    esac
}

prepare_run() {
    local cmd
    (( EUID == 0 )) || fail 'Run as root.'
    for cmd in sqlite3 jq openssl nginx systemctl ss sha256sum curl flock awk od realpath sync sort base64 cmp wc; do
        command -v "$cmd" >/dev/null || fail "Missing command: $cmd"
    done

    [[ ! -L /run/3x-ui-pro-update.lock ]] || fail 'Unexpected lock file symlink.'
    exec 9>/run/3x-ui-pro-update.lock
    flock -n 9 || fail 'Another update or renewal is running.'
    [[ ! -e /var/lib/3x-ui-pro-update.pending ]] || fail 'Resolve the unfinished panel upgrade first.'

    work=$(mktemp -d /run/3x-ui-tg.XXXXXXXX)
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    private_dir "$work"
}

main() {
    parse_arguments "$@"
    prepare_run
    layout
    if [[ -e $vault/current || -L $vault/current ]]; then
        load_backup
    fi

    # Recovery must also work when the public route is unavailable.
    if [[ $mode == --rollback ]]; then
        [[ -n $snapshot ]] || fail 'No managed installation to roll back.'
        authenticate
        rollback
        return 0
    fi

    nginx -t >"$work/test.log" 2>&1 || fail 'The existing nginx configuration is invalid.'
    if ! panel_ready "$webport" || ! panel_ready 443; then
        fail 'The local HTTPS panel or its public route is unavailable.'
    fi

    if [[ -n $snapshot ]]; then
        installed_proxy "${2:-}"
        return 0
    fi

    [[ $mode == --check || $mode == --apply ]] || fail 'No active managed proxy. Use --apply first.'
    plan
    if [[ $mode == --apply ]]; then
        apply
    else
        log 'Preflight complete. No changes applied. Use --apply to install.'
    fi
}

main "$@"
