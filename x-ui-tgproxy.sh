#!/usr/bin/env bash
# Add one panel-managed MTProto inbound to a standard 3x-ui-pro installation.
# All panel writes go through the local HTTPS API. SQLite is read-only.
set +x
set -Eeuo pipefail
shopt -s inherit_errexit
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
unset CDPATH BASH_ENV ENV token SSLKEYLOGFILE
cd /

readonly db=/etc/x-ui/x-ui.db app=/usr/local/x-ui/x-ui
readonly stream=/etc/nginx/stream-enabled/stream.conf main=/etc/nginx/nginx.conf
readonly vault=/var/backups/3x-ui-pro-tgproxy
mode=${1:---check}
work= tmp= snapshot= domain= reality= sni= webport= base= mtg= token=
port= fallback= email= remark= digest= iid= cid= armed=0

log() { printf '%s\n' "$*" >&2; }
fail() { log "ERROR: $*"; exit 1; }
usage() {
    cat <<'HELP'
sudo bash x-ui-tgproxy.sh [--check | --apply | --show-link | --rollback]

--check      Inspect 3x-ui v3.12.0, MTG and nginx. Test the proposed stream
             configuration, or check an existing installation. Default.
--apply      Back up the database and nginx stream, add a dedicated client,
             inbound and public host via the panel API, then reload nginx.
--show-link  Print the private Telegram links for the original client.
--rollback   Restore the stream and remove only the unchanged managed records.
             Never restore the whole database over newer user data.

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
    [[ $version =~ ^(x-ui[[:space:]]+)?v?3\.12\.0$ ]] ||
        fail 'Expected official 3x-ui v3.12.0. Use x-ui-update.sh first on an older installation.'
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
    valid_name "$domain" && valid_name "$reality" && [[ $domain != "$reality" ]] &&
        jq -e --arg d "$domain" '(.webDomain // "" | ascii_downcase) | . == "" or . == $d' "$work/layout" >/dev/null ||
        fail 'Cannot identify the two standard domains.'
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
    printf 'url = "https://%s:%s/%s/panel/api/%s"\nheader = "Authorization: Bearer %s"\n' \
        "$domain" "$webport" "$base" "$endpoint" "$token" |
        curl -q --silent --fail --noproxy '*' --connect-timeout 4 --max-time 40 \
            --resolve "$domain:$webport:127.0.0.1" --header "Host: $domain" "${args[@]}" --config - >"$work/response" &&
        jq -e '.success == true' "$work/response" >/dev/null 2>&1 ||
        fail "Panel API request failed (protocol, admin scope or panel error): ${endpoint%%/*}."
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
            log 'Legacy SNI routing detected. Consider the panel updater before enabling MTProto.' ;;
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

# Confirm the exact address and executable, not just an open TCP port.
mtg_ready() {
    local sockets pid toml="/usr/local/x-ui/bin/mtproto/mtg-$iid.toml"
    sockets=$(listeners "$port") || return 1
    [[ $sockets != *$'\n'* && $sockets == *" 127.0.0.1:$port "* && $sockets =~ pid=([1-9][0-9]*), ]] || return 1
    pid=${BASH_REMATCH[1]}
    [[ $(readlink "/proc/$pid/exe") == "$mtg" && -f $toml && ! -L $toml ]] || return 1
    grep -Fxq 'proxy-protocol-listener = true' "$toml" &&
        grep -Fxq "bind-to = \"127.0.0.1:$port\"" "$toml" &&
        grep -Fxq 'host = "127.0.0.1"' "$toml" && grep -Fxq "port = $fallback" "$toml" &&
        grep -Fxq -f "$work/secret-line" "$toml"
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

plan() {
    local p occupied
    [[ $(sql "SELECT count(*) FROM inbounds WHERE protocol='mtproto' AND node_id IS NULL;") == 0 ]] ||
        fail 'An unmanaged local MTProto inbound already exists. Review it in the panel.'
    occupied=$(sql "SELECT port FROM inbounds WHERE node_id IS NULL UNION SELECT value FROM settings WHERE key IN ('webPort','subPort');")
    for ((p=10443; p<10543; p+=2)); do
        if grep -Fxq -e "$p" -e "$((p+1))" <<<"$occupied"; then continue; fi
        port_free "$p" && port_free "$((p+1))" || continue
        port=$p
        fallback=$((p+1))
        break
    done
    [[ -n $port ]] || fail 'No free pair of loopback ports was found.'
    render_stream
    test_stream "$work/after"
    log "Public endpoint: $domain:443. MTProto SNI: $sni."
    log "Local MTG port: $port. Local reject port: $fallback."
}

secret_hash() { sha256sum | cut -d' ' -f1; }

# Keep a random ownership marker and a digest. The new secret only needs to
# exist in the panel, its live MTG configuration and the private work directory.
prepare_records() {
    local middle suffix
    email="tg-$(openssl rand -hex 8)"
    remark="Telegram MTProto $email"
    [[ $email =~ ^tg-[0-9a-f]{16}$ ]] || fail 'Failed to generate an ownership marker.'
    middle=$(openssl rand -hex 16)
    suffix=$(printf %s "$sni" | od -An -v -tx1 | tr -d ' \n')
    [[ $middle =~ ^[0-9a-f]{32}$ && $suffix =~ ^[0-9a-f]+$ ]] || fail 'Failed to generate the secret.'
    printf 'ee%s%s' "$middle" "$suffix" >"$work/secret"
    digest=$(secret_hash <"$work/secret")
    openssl rand -hex 12 | jq -Rn --rawfile secret "$work/secret" --arg remark "$remark" \
        --arg email "$email" --arg sni "$sni" --argjson port "$port" --argjson drop "$fallback" '
        {remark:$remark,protocol:"mtproto",enable:true,listen:"127.0.0.1",port:$port,
         excludeFromSub:true,trafficReset:"never",streamSettings:{},sniffing:{},
         settings:{fakeTlsDomain:$sni,proxyProtocolListener:true,routeThroughXray:false,debug:false,
           domainFronting:{ip:"127.0.0.1",port:$drop,proxyProtocol:false},
           clients:[{email:$email,enable:true,secret:$secret,subId:input,totalGB:0,expiryTime:0,limitIp:0}]}}' \
        >"$work/add"
    [[ $(sql "SELECT (SELECT count(*) FROM clients WHERE lower(email)='$email')+
        (SELECT count(*) FROM client_traffics WHERE lower(email)='$email')+
        (SELECT count(*) FROM inbounds WHERE remark='$remark');") == 0 ]] ||
        fail 'The generated client name is already in use.'
}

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
        printf '"%s" = "%s"\n' "$email" "$(<"$work/secret")" >"$work/secret-line"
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
    local hosts links
    [[ -n $cid ]] || fail 'The managed client was removed or renamed.'
    links=$(sql "SELECT inbound_id FROM client_inbounds WHERE client_id=$cid;")
    [[ $links == "$iid" && $(sql "SELECT count(*) FROM client_external_links WHERE client_id=$cid;") == 0 ]] ||
        fail 'This client has other links. Refusing to modify it.'
    if [[ -z $iid ]]; then return 0; fi
    [[ $(sql "SELECT client_id FROM client_inbounds WHERE inbound_id=$iid;") == "$cid" ]] ||
        fail 'The inbound has additional or different clients.'
    [[ $(sql "SELECT count(*) FROM inbounds WHERE id=$iid AND node_id IS NULL AND protocol='mtproto'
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

# Ignore traffic counters. Retain the IDs and all other stable record fields
# so rollback can refuse to discard edits made since installation.
fingerprint() {
    sql -json "SELECT * FROM inbounds WHERE id=$iid;
               SELECT * FROM clients WHERE id=$cid;
               SELECT * FROM client_inbounds WHERE inbound_id=$iid;
               SELECT * FROM hosts WHERE inbound_id=$iid;" |
        jq -cS 'map(del(.up,.down,.all_time,.last_traffic_reset_time,.updated_at))' | secret_hash
}

match_records() {
    identify
    [[ -n $iid ]] || fail 'The managed inbound was removed or renamed.'
    validate_rows complete
    regular "$snapshot/records"
    [[ $(fingerprint) == "$(<"$snapshot/records")" ]] ||
        fail 'Managed records were edited. Review them in the panel before continuing.'
}

verify_link() {
    api "clients/links/$email"
    jq -e --arg d "$domain" --rawfile key "$work/secret" '
        (.obj | type == "array" and length == 1) and
        (.obj[0] | startswith("tg://proxy?") and
         ((split("?")[1] | split("&") | sort) == (["server="+$d,"port=443","secret="+$key] | sort)))' \
        "$work/response" >/dev/null 2>&1 || fail 'The panel did not advertise the expected Telegram link.'
}

show_links() {
    log 'Private Telegram credentials. Share only with intended users.'
    printf 'tg://proxy?server=%s&port=443&secret=%s\n' "$domain" "$(<"$work/secret")"
    printf 'https://t.me/proxy?server=%s&port=443&secret=%s\n' "$domain" "$(<"$work/secret")"
}

create_proxy() {
    local i
    # A timed-out POST can still commit. Keep a durable marker until we
    # have observed both records and recorded their permanent IDs.
    : >"$snapshot/creating"
    sync -f "$snapshot"
    api inbounds/add "$work/add"
    identify
    [[ -n $iid ]] && jq -e --argjson id "$iid" '.obj.id == $id' "$work/response" >/dev/null ||
        fail 'The panel did not confirm the new inbound ID.'
    validate_rows partial
    save_ids
    rm -f -- "$snapshot/creating"
    jq -n --argjson id "$iid" --arg d "$domain" --arg r "$remark" \
        '{inboundIds:[$id],hosts:[$d],port:443,security:"same",remark:$r}' >"$work/host"
    api hosts/add "$work/host"
    validate_rows complete
    fingerprint >"$work/records"
    put "$work/records" "$snapshot/records"
    verify_link
    for i in {1..30}; do
        if mtg_ready; then return 0; fi
        sleep 1
    done
    fail 'The panel did not start MTG on the expected loopback socket with the new secret.'
}

remove_proxy() {
    local old_id=$iid old_client i
    if [[ -f $snapshot/ids ]]; then read -r old_id old_client <"$snapshot/ids"; fi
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
        for i in {1..15}; do
            if port_free "$port"; then break; fi
            sleep 1
        done
        port_free "$port" || fail 'The MTG listener is still active. Check the panel.'
        if [[ -e /usr/local/x-ui/bin/mtproto/mtg-$old_id.toml ]]; then
            log "Warning: check the leftover private MTG configuration for inbound $old_id."
        fi
    fi
}

rollback() {
    local changed=0
    if cmp -s "$stream" "$snapshot/after"; then
        changed=1
    elif ! cmp -s "$stream" "$snapshot/before"; then
        fail 'nginx was edited independently. Refusing to overwrite the stream.'
    fi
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
    if [[ -n $iid && ! -e $snapshot/ids ]]; then save_ids; fi
    test_stream "$snapshot/before"
    : >"$snapshot/pending"
    sync -f "$snapshot"
    if (( changed )); then
        cmp -s "$stream" "$snapshot/after" || fail 'The nginx stream changed during rollback.'
        put "$snapshot/before" "$stream"
    fi
    if (( changed )) || ! port_free "$fallback"; then reload_stream before; fi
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
    mtg_ready && nginx_ready || fail 'The new loopback listeners are not healthy.'
    sync -f "$snapshot"
    rm -f -- "$snapshot/pending"
    armed=0
    log "MTProto enabled for $email. Verify the connection in Telegram."
    log 'Show private links: sudo bash x-ui-tgproxy.sh --show-link'
    log 'Rollback: sudo bash x-ui-tgproxy.sh --rollback'
}

main() {
    local cmd
    (( $# <= 1 )) || fail 'Choose one mode. Never pass credentials as arguments.'
    case $mode in
        -h|--help) usage; exit 0 ;;
        --check|--apply|--show-link|--rollback) ;;
        *) usage >&2; fail 'Unknown option.' ;;
    esac
    (( EUID == 0 )) || fail 'Run as root.'
    for cmd in sqlite3 jq openssl nginx systemctl ss sha256sum curl flock awk od realpath sync; do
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
    layout
    if [[ -e $vault/current || -L $vault/current ]]; then load_backup; fi
    if [[ $mode == --rollback ]]; then
        [[ -n $snapshot ]] || fail 'No managed installation to roll back.'
        authenticate
        rollback
        return 0
    fi
    nginx -t >"$work/test.log" 2>&1 || fail 'The existing nginx configuration is invalid.'
    panel_ready "$webport" && panel_ready 443 || fail 'The local HTTPS panel or its public route is unavailable.'
    if [[ -n $snapshot ]]; then
        cmp -s "$stream" "$snapshot/after" || fail 'The live nginx stream differs from the managed version.'
        match_records
        mtg_ready && nginx_ready || fail 'Check the managed MTG and nginx loopback listeners.'
        log "MTProto already configured for $email on $domain:443. No changes applied."
        if [[ $mode == --show-link ]]; then show_links; fi
        return 0
    fi
    [[ $mode != --show-link ]] || fail 'No active managed proxy.'
    plan
    if [[ $mode == --apply ]]; then
        apply
    else
        log 'Preflight complete. No changes applied. Use --apply to install.'
    fi
}

main "$@"
