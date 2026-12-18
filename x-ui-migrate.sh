#!/usr/bin/env bash
# In-place migration for existing two-domain 3x-ui installations.
# Review the migration instructions in README.md first. No remote script execution. No new accounts.
set +x
set -Eeuo pipefail
shopt -s inherit_errexit
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
unset CDPATH ENV BASH_ENV
cd /

# Managed files and recovery paths
readonly db=/etc/x-ui/x-ui.db
readonly app=/usr/local/x-ui
readonly units=/etc/systemd/system
readonly ngx=/etc/nginx
readonly diag=/var/www/diagnostics
readonly helper=/usr/local/lib/3x-ui-pro/mtr-backend.py
readonly deploy_hook=/etc/letsencrypt/renewal-hooks/deploy/90-3x-ui-pro
readonly reject_socket=/run/3x-ui-pro-reject.sock
readonly marker=/var/lib/3x-ui-pro-update.pending
readonly vault=/var/backups/3x-ui-pro-update
readonly tg_vault=/var/backups/3x-ui-pro-tgproxy
readonly clash_vault=/var/backups/3x-ui-pro-clash
readonly agent_regex='(?i)(clash|mihomo|rabbit-hole|stash|surfboard)'

# Command-line options
action=check
local_archive=''
rollback_id=''

# The EXIT trap uses these even if preparation stops halfway.
stage=''
tmp_file=''
backup=''
recovery_action=none

# Migration plan. src and dst map nginx components to live and staged paths.
arch=''
renewal_only=0
bind_change=0
reality_enabled=0
native_clash=0
declare -A src=() dst=()
declare -A changes=() modes=()
declare -a active_ports=()

log() { printf '%s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

usage() {
    cat <<'HELP'
bash x-ui-migrate.sh [--check | --apply] [--archive /absolute/path/to/release.tar.gz]
bash x-ui-migrate.sh --rollback BACKUP_ID

--check     Check the installation and look up the latest stable release on GitHub.
            No services restart. By default the archive is not downloaded.
--apply     Back up the installation, upgrade to the latest stable 3x-ui release,
            restrict TCP listeners to loopback and allow only known SNI names on 443.
            The public panel URL, login and firewall rules stay unchanged.
            The first migration interrupts active connections.
--archive   Use a local copy of the latest release. GitHub must be reachable
            to verify the version and SHA-256 checksum.
--rollback  Restore files and the database from a backup. Later database changes
            will remain only in a separate copy made immediately before rollback.
            A renewal-only backup restores just the hook and cron changes.
HELP
}

parse_arguments() {
    local chosen=0
    while (($#)); do
        case "$1" in
            --check|--apply|--rollback)
                (( chosen == 0 )) || die "Select only one mode."
                chosen=1
                action=${1#--}
                if [[ $action == rollback ]]; then
                    [[ ${2:-} =~ ^[0-9]{8}T[0-9]{6}Z-[A-Za-z0-9]{8}$ ]] || die "Provide a valid backup ID."
                    rollback_id=$2
                    shift
                fi
                ;;
            --archive)
                [[ -z $local_archive && ${2:-} == /* && -f $2 && ! -L $2 ]] ||
                    die "Provide an absolute path to a regular archive file."
                local_archive=$2
                shift
                ;;
            --help|-h) usage; exit 0 ;;
            *) usage >&2; die "Unknown option." ;;
        esac
        shift
    done
    [[ $action != rollback || -z $local_archive ]] ||
        die "The --rollback option cannot be used with --archive."
}

# Keep command output with request paths, tokens and credentials out of the terminal.
quiet() {
    local label=$1
    shift
    "$@" >"$stage/command.log" 2>&1 || die "$label"
}

plain() {
    [[ -f $1 && ! -L $1 && $(realpath -e -- "$1") == "$1" ]] ||
        die "Expected a regular file with no symbolic links in its path: $1"
}

private_dir() {
    [[ -d $1 && ! -L $1 && $(realpath -e -- "$1") == "$1" &&
       $(stat -c '%u:%a' -- "$1") == 0:700 ]] || die "Expected a directory owned by root with permissions 0700: $1"
}

plan_file() {
    local dest=$1 input=$2 mode=$3
    [[ -f $input && ! -L $input ]] || die "The staged file is missing."
    if [[ -e $dest || -L $dest ]]; then
        plain "$dest"
        if cmp -s -- "$input" "$dest" && [[ $(stat -c '%u:%g:%a' -- "$dest") == "0:0:$mode" ]]; then
            return 0
        fi
    fi
    changes[$dest]=$input
    modes[$dest]=$mode
}

# One rename on the destination filesystem. No in-place truncation of live files.
put_file() {
    local input=$1 dest=$2 mode=${3:-} parent=${2%/*}
    [[ -d $parent && ! -L $parent && $(realpath -e -- "$parent") == "$parent" && ! -L $dest ]] || return 1
    tmp_file=$(mktemp "$parent/.3xui.XXXXXXXX") || return 1
    if [[ -n $mode ]]; then
        install -o root -g root -m "$mode" -- "$input" "$tmp_file" || return 1
    else
        cp --preserve=mode,ownership,timestamps -- "$input" "$tmp_file" || return 1
    fi
    mv -fT -- "$tmp_file" "$dest" || return 1
    tmp_file=
}

# Release selection, verification and extraction
release_arch() {
    local machine
    machine=$(uname -m) || die 'Could not determine the CPU architecture.'
    case "$machine" in
        x86_64|amd64)  printf '%s\n' amd64 ;;
        aarch64|arm64) printf '%s\n' arm64 ;;
        *) die "No verified 3x-ui release is available for $machine." ;;
    esac
}

resolve_release() {
    local metadata tag checksum
    # Resolve the tag and compressed archive digest from the same API response.
    # A release published during the download must not change the selected asset.
    curl -q --fail --silent --show-error --proto '=https' --connect-timeout 15 \
        --max-time 45 --max-filesize 2097152 --retry 2 \
        -H 'Accept: application/vnd.github+json' --output "$stage/release.json" \
        'https://api.github.com/repos/MHSanaei/3x-ui/releases/latest' ||
        die 'Could not look up the latest stable 3x-ui release on GitHub.'
    metadata=$(jq -esr --arg file "x-ui-linux-$arch.tar.gz" '
        select(length == 1) | .[0] |
        select(.draft == false and .prerelease == false) |
        .tag_name as $tag |
        [.assets[] | select(.name == $file)] |
        select(length == 1) | .[0] | select(.state == "uploaded") |
        [$tag, .digest] | @tsv
    ' "$stage/release.json") || die "No unique stable 3x-ui archive found for $arch."
    IFS=$'\t' read -r tag checksum <<<"$metadata"
    [[ $tag =~ ^v(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2}$ &&
       $checksum =~ ^sha256:[0-9a-f]{64}$ ]] ||
        die "Invalid 3x-ui release tag or missing SHA-256 checksum for $arch."
    TARGET_VERSION=${tag#v}
    RELEASE_SHA256=${checksum#sha256:}
    printf '%s\n' 3.12.0 "$TARGET_VERSION" | sort -VC ||
        die 'The latest release predates the required 3x-ui features.'
    readonly TARGET_VERSION RELEASE_SHA256
}

fetch_release_archive() {
    local archive=$1 url digest
    local max_bytes=$((128 * 1024 * 1024))

    # Hash a private copy so a local archive cannot change after verification.
    if [[ -n $local_archive ]]; then
        [[ $local_archive == /* && -f $local_archive && ! -L $local_archive ]] ||
            die 'Provide an absolute path to a regular archive file.'
        [[ $(stat -c '%s' -- "$local_archive") -le $max_bytes ]] ||
            die 'The 3x-ui archive exceeds the size limit.'
        cp -- "$local_archive" "$archive" || die 'Could not copy the local 3x-ui archive.'
    else
        url="https://github.com/MHSanaei/3x-ui/releases/download/v$TARGET_VERSION/x-ui-linux-$arch.tar.gz"
        log "Downloading 3x-ui v$TARGET_VERSION for $arch."
        curl -q --fail --silent --show-error --location --max-redirs 5 \
            --proto '=https' --proto-redir '=https' --connect-timeout 15 \
            --max-time 300 --max-filesize "$max_bytes" --retry 2 \
            --output "$archive" "$url" || die 'Could not download the 3x-ui release.'
    fi

    digest=$(sha256sum < "$archive") || die 'Could not calculate the SHA-256 checksum of the 3x-ui archive.'
    [[ ${digest%% *} == "$RELEASE_SHA256" ]] ||
        die "SHA-256 checksum mismatch for the 3x-ui v$TARGET_VERSION archive ($arch)."
}

extract_release_archive() {
    local archive=$1 work=$2 mode size name key
    local count=0 total=0 max_files=512 max_bytes=$((512 * 1024 * 1024))
    local -A permissions=()

    # GNU tar's escaped listing makes names with control characters fail the allowlist.
    tar --list --gzip --verbose --numeric-owner --quoting-style=escape \
        --file="$archive" > "$work/list" || die 'Could not read the 3x-ui archive.'
    while IFS=' ' read -r mode _ size _ _ name; do
        [[ $name =~ ^x-ui(/[-A-Za-z0-9._]+)*/?$ &&
           /$name/ != */../* && /$name/ != */./* ]] || die 'Invalid path in the 3x-ui archive.'
        key=${name%/}
        [[ -z ${permissions[$key]+set} ]] || die 'Duplicate path in the 3x-ui archive.'
        case ${mode:0:1} in
            d) permissions[$key]=755 ;;
            -) permissions[$key]=644 ;;
            *) die 'The 3x-ui archive must not contain links or special files.' ;;
        esac
        [[ $size =~ ^[0-9]{1,9}$ ]] || die 'Invalid file size in the 3x-ui archive.'
        count=$((count + 1))
        total=$((total + 10#$size))
        (( count <= max_files && total <= max_bytes )) ||
            die 'The 3x-ui archive exceeds the file count or extracted size limit.'
    done < "$work/list"

    tar --extract --gzip --no-same-owner --no-same-permissions --keep-old-files \
        --file="$archive" --directory="$work" || die 'Could not extract the 3x-ui release.'
    for key in "${!permissions[@]}"; do
        chmod "${permissions[$key]}" -- "$work/$key" || die 'Could not set permissions on the 3x-ui files.'
    done
}

verify_release_files() {
    local directory=$1 name version
    local unit="$directory/x-ui.service.debian"
    local -a required=(
        x-ui x-ui.sh x-ui.service.debian
        "bin/xray-linux-$arch" "bin/mtg-linux-$arch"
        bin/geoip.dat bin/geosite.dat
    )

    for name in "${required[@]}"; do
        [[ -f $directory/$name && -s $directory/$name ]] ||
            die "The release is missing a required file or the file is empty: $name"
    done
    chmod 755 -- "$directory/x-ui" "$directory/x-ui.sh" \
        "$directory/bin/xray-linux-$arch" "$directory/bin/mtg-linux-$arch" ||
        die 'Could not prepare the 3x-ui executables.'

    grep -Fxq 'ExecStart=/usr/local/x-ui/x-ui' "$unit" &&
        grep -Eq '^WorkingDirectory=/usr/local/x-ui/?$' "$unit" ||
        die 'The release uses an incompatible systemd service layout.'
    version=$(cd "$directory" && timeout 15 ./x-ui -v 2>/dev/null) ||
        die 'Could not determine the version of the staged 3x-ui executable.'
    [[ $version =~ ^(x-ui[[:blank:]]+)?v?([0-9]+\.[0-9]+\.[0-9]+)$ && ${BASH_REMATCH[2]} == "$TARGET_VERSION" ]] ||
        die 'The 3x-ui executable does not match the selected release tag.'
}

stage_release() {
    local -x LC_ALL=C TAR_OPTIONS=
    local work archive

    [[ $stage == /* && $stage != / && -d $stage && ! -L $stage &&
       $(stat -c '%u:%a' -- "$stage") == 0:700 ]] ||
        die 'The staging directory must be owned by root with permissions 0700.'
    [[ ! -e $stage/x-ui && ! -L $stage/x-ui ]] || die 'The 3x-ui release directory already exists.'
    work=$(mktemp -d -- "$stage/.release.XXXXXXXX") || die 'Could not create the release directory.'
    archive="$work/release.tar.gz"

    fetch_release_archive "$archive"
    extract_release_archive "$archive" "$work"
    verify_release_files "$work/x-ui"

    mv -T -- "$work/x-ui" "$stage/x-ui" || die 'Could not prepare the 3x-ui release directory.'
    rm -f -- "$archive" "$work/list"
    rmdir -- "$work"
    log "Verified and extracted the 3x-ui v$TARGET_VERSION archive ($arch)."
}

# Read through the sqlite3 CLI in read-only mode. Keep WAL and locking enabled.
# Ignore user startup commands and never print raw query results or error context.
_upgrade_db_read() {
    sqlite3 -batch -bail -init /dev/null -readonly -noheader \
        -cmd 'PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; BEGIN;' "$1" 2>/dev/null
}

_upgrade_db_check() {
    local result
    [[ -f $1 && ! -L $1 ]] || die 'Expected a regular 3x-ui database file.'
    result=$(_upgrade_db_read "$1" <<'SQL'
PRAGMA quick_check(1);
SELECT 'ambiguous' FROM settings
WHERE key IN ('webBasePath','webPort','webDomain','webListen','webCertFile','webKeyFile',
              'subPath','subJsonPath','subPort','subURI','subDomain','subListen',
              'subCertFile','subKeyFile','subEnable','subJsonEnable','subJsonURI',
              'subClashPath','subClashEnable','subClashURI','trustedProxyCIDRs',
              'twoFactorEnable','twoFactorToken','secret','xrayTemplateConfig')
GROUP BY key HAVING count(*) > 1 LIMIT 1;
SQL
    ) || die 'Could not read the 3x-ui database.'
    [[ $result == ok ]] || die 'SQLite integrity check failed or critical 3x-ui settings have duplicate entries.'
}

_upgrade_db_domain() {
    local label='[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?'
    [[ ${#1} -le 253 && $1 =~ ^$label(\.$label)+$ && ! ${1##*.} =~ ^[0-9]+$ ]]
}

_upgrade_db_port() {
    [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 ))
}

# Shared by the fresh installer and the standalone Clash transition. Only
# transform the reviewed template. The panel supplies the actual proxies.
native_clash_rules() {
    local digest
    digest=$(sha256sum <"$1") || return 1
    [[ ${digest%% *} == 34b7ce42a420fe0879ebf9638aadd11b097c024280ade6bf04034a7f8192f750 ]] || return 1
    awk '
      /^proxy-providers:$/ { skip=1 }
      /^proxy-groups:$/ { skip=0 }
      skip { next }
      /^allow-lan:/ { print "allow-lan: false"; next }
      /^    use:$/ { print "    include-all-proxies: true"; groups++; next }
      /^      - sub$/ { next }
      /^  [^ ]+:$/ && providers { count++ }
      /^rule-providers:$/ { providers=1 }
      /^rules:$/ { providers=0 }
      /^  - MATCH,DIRECT$/ { direct++ }
      /^(proxies|proxy-providers):|\$\{|[?]provider=1/ { exit 1 }
      { print }
      END { if (groups != 7 || count != 13 || direct != 1) exit 1 }
    ' "$1" >"$2"
}

native_clash_settings() {
    jq -ncS --rawfile rules "$1" --arg url "https://$domain/mihomo/" \
        --arg agent "$agent_regex" --arg detect "$2" '{
        subClashEnable:"true", subClashPath:"/mihomo/", subClashURI:$url,
        subClashAutoDetect:$detect, subClashUserAgentRegex:$agent,
        subClashEnableRouting:"true", subClashRules:$rules
    }'
}

native_clash_valid() {
    jq -e --arg url "https://$domain/mihomo/" --arg agent "$agent_regex" '
        length == 7 and .subClashEnable == "true" and (.subClashPath | test("^/?mihomo/?$")) and
        .subClashURI == $url and .subClashAutoDetect == "true" and
        .subClashUserAgentRegex == $agent and .subClashEnableRouting == "true" and
        (.subClashRules | type == "string" and test("\\S"))' >/dev/null
}

check_native_clash_settings() {
    # Allow operators to edit the routing profile in the panel. Never overwrite
    # these settings on upgrade or accept missing or duplicate managed keys.
    if ! _upgrade_db_read "$1" <<'SQL' | native_clash_valid
SELECT CASE WHEN count(*)=7 AND count(DISTINCT key)=7 THEN json_group_object(key,value) ELSE '{}' END
FROM settings WHERE key IN ('subClashEnable','subClashPath','subClashURI','subClashRules',
                            'subClashEnableRouting','subClashAutoDetect','subClashUserAgentRegex');
SQL
    then
        die 'The native Clash settings do not match the managed subscription routes.'
    fi
}

_upgrade_db_inventory() {
    # Never split raw database text on shell delimiters. jq validates each
    # projected field first. Secrets in stream_settings stay inside this pipe.
    _upgrade_db_read "$1" <<'SQL' | _upgrade_db_project
SELECT json_object('key',key,'value',value) FROM settings
WHERE key IN ('webBasePath','webPort','webDomain','webListen','webCertFile','webKeyFile',
              'subPath','subJsonPath','subPort','subURI','subDomain','subListen',
              'subCertFile','subKeyFile','subEnable','subJsonEnable');
SELECT json_object('id',id,'port',port,'listen',coalesce(listen,''),'enabled',enable,
                   'protocol',protocol,'tag',tag,'stream',stream_settings,'node',node_id)
FROM inbounds ORDER BY id;
SQL
}

_upgrade_db_project() {
    jq -ser '
        def clean:
            if type == "number" then tostring
            elif type == "string" and length <= 4096 and (test("[^ -~]|[|]") | not) then .
            else error("invalid field") end;
        .[] | if has("key") then ["setting",.key,.value]
        elif .node != null then ["extra"]
        else
            ((.stream // "") | if . == "" then {} else fromjson end) as $s |
            if .port == 8443 then
                $s.realitySettings as $r |
                if .tag != "inbound-8443" or .protocol != "vless" or $s.security != "reality" or
                   ($s.network != "tcp" and $s.network != "raw") or
                   (($s.tcpSettings.acceptProxyProtocol // $s.rawSettings.acceptProxyProtocol //
                     $s.sockopt.acceptProxyProtocol // false) != true) or
                   $r.target != "127.0.0.1:9443" or
                   ($r.serverNames | type) != "array" or ($r.serverNames | length) != 1
                then error("unexpected REALITY")
                else ["reality",.port,.enabled,.listen,$r.serverNames[0],.id] end
            elif (.listen | split(",")[0]) == "/dev/shm/uds2023.sock" then
                if $s.network != "xhttp" or .port != 0 then error("unexpected socket")
                else ["xhttp",.port,.enabled,.listen,$s.xhttpSettings.path] end
            elif $s.network == "ws" or $s.network == "grpc" then
                (if $s.network == "ws" then $s.wsSettings.path else $s.grpcSettings.serviceName end) as $route |
                ($s.network == "grpc" and (($route // "") | test("^g[0-9]{5}-"))) as $named |
                if $named or (($route // "") | test("^/?[0-9]+/")) then
                    if (.tag != "inbound-\(.port)" and .tag != "in-\(.port)-tcp") or
                       ($s.network == "ws" and .protocol != "vless") or
                       ($s.network == "grpc" and .protocol != "trojan")
                    then error("nonstandard transport")
                    elif $named and $s.grpcSettings.multiMode then error("expected single-mode gRPC")
                    elif ($s.security // "none") != "none" and $s.security != ""
                    then error("unexpected transport security")
                    else [$s.network,.port,.enabled,.listen,$route,.id] end
                elif .tag == ("inbound-" + (.port|tostring)) then error("missing managed route")
                else ["extra"] end
            else ["extra"] end
        end | map(clean) | join("|")
    ' 2>/dev/null
}

# Identify nginx inputs and the exact local TCP records owned by this layout.
# Keep paths, certificate locations and routes out of logs and shell traces.
inspect_database() {
    local LC_ALL=C inventory kind key_or_port value_or_status listen route id
    local inbound_port enabled port value
    local -a grpc_names=()
    local -A cfg=() used=([80]=1 [443]=1 [7443]=1 [8443]=1 [9443]=1)

    # These settings are shared by the nginx renderer and the health checks.
    declare -g domain reality_domain panel_port sub_port panel_path sub_path json_path
    declare -g web_cert web_key sub_cert sub_key web_listen sub_listen extra_count
    declare -ga routes=() xhttp=() managed_tcp_ports=() enabled_tcp_ports=()
    declare -ga managed_ids=()
    declare -g reality_id=''
    extra_count=0
    enabled_xhttp=0
    reality_domain=''
    _upgrade_db_check "$1"
    inventory=$(_upgrade_db_inventory "$1") || die 'Could not reliably identify the 3x-ui settings and Xray routes.'

    # The inventory contains settings, unrelated inbounds and managed transports.
    while IFS='|' read -r kind key_or_port value_or_status listen route id; do
        case "$kind" in
            setting)
                [[ -z ${cfg[$key_or_port]+present} ]] || die "Duplicate 3x-ui setting: $key_or_port"
                cfg[$key_or_port]=$value_or_status
                continue
                ;;
            extra)
                extra_count=$((extra_count + 1))
                continue
                ;;
        esac

        inbound_port=$key_or_port
        enabled=$value_or_status
        case "$kind" in
            reality)
                [[ -z $reality_domain ]] && _upgrade_db_domain "$route" \
                    || die 'Expected a single REALITY domain on the standard inbound.'
                reality_domain=${route,,}
                reality_enabled=$enabled
                reality_id=$id
                ;;
            xhttp)
                [[ ${#xhttp[@]} == 0 && $route =~ ^/[A-Za-z0-9_-]{1,255}$ &&
                   $listen =~ ^/dev/shm/uds2023\.sock(,[0-7]{3,4})?$ ]] \
                    || die 'Unsupported XHTTP path or socket.'
                [[ $enabled =~ ^[01]$ ]] || die 'Unknown XHTTP status.'
                enabled_xhttp=$enabled
                xhttp+=("$route /dev/shm/uds2023.sock")
                continue
                ;;
            ws|grpc)
                _upgrade_db_port "$inbound_port" && (( inbound_port >= 10000 && inbound_port <= 59151 )) ||
                    die 'The WS/gRPC port is outside the range generated by x-ui-install.sh.'
                [[ -z ${used[$inbound_port]+present} ]] || die 'Conflicting WS/gRPC port.'
                if [[ $kind == grpc && $route =~ ^g$inbound_port-[a-zA-Z0-9_-]{1,255}$ ]]; then
                    grpc_names+=("$route")
                elif [[ ! $route =~ ^/$inbound_port/[a-zA-Z0-9_-]{1,255}$ ]]; then
                    die 'Nonstandard WebSocket path or gRPC service name.'
                fi
                used[$inbound_port]=1
                if [[ $enabled == 1 ]]; then routes+=("$kind $inbound_port $route"); fi
                ;;
            *) die 'Invalid 3x-ui inventory format.' ;;
        esac

        # Only enabled TCP listeners must be reachable after activation.
        [[ $id =~ ^[1-9][0-9]{0,14}$ && $enabled =~ ^[01]$ &&
           ( -z $listen || $listen == 127.0.0.1 || $listen == 0.0.0.0 || $listen == :: ) ]] \
            || die 'Unsupported address or status for an Xray inbound.'
        managed_ids+=("$id")
        managed_tcp_ports+=("$inbound_port")
        if [[ $listen != 127.0.0.1 ]]; then bind_change=1; fi
        if [[ $enabled == 1 ]]; then enabled_tcp_ports+=("$inbound_port"); fi
    done <<< "$inventory"

    # Validate panel and subscription ports against the reserved and inbound ports.
    panel_port=${cfg[webPort]-}
    sub_port=${cfg[subPort]-}
    for port in "$panel_port" "$sub_port"; do
        _upgrade_db_port "$port" && [[ -z ${used[$port]+present} ]] || die 'Invalid or conflicting 3x-ui port.'
        used[$port]=1
    done
    [[ ${cfg[subEnable]-true} == true ]] || die '3x-ui subscriptions are disabled.'

    # Each public path must select exactly one route.
    [[ ${cfg[webBasePath]-} =~ ^/?([a-zA-Z0-9_-]{1,255})/?$ ]] || die 'Nonstandard 3x-ui panel path.'
    panel_path=${BASH_REMATCH[1]}
    [[ ${cfg[subPath]-} =~ ^/?([a-zA-Z0-9_-]{1,255})/?$ ]] || die 'Nonstandard subscription path.'
    sub_path=${BASH_REMATCH[1]}
    json_path=''
    if [[ -n ${cfg[subJsonPath]-} || ${cfg[subJsonEnable]-false} == true ]]; then
        [[ ${cfg[subJsonPath]-} =~ ^/?([a-zA-Z0-9_-]{1,255})/?$ ]] || die 'Nonstandard JSON subscription path.'
        json_path=${BASH_REMATCH[1]}
    fi
    [[ $panel_path != "$sub_path" && $panel_path != "$json_path" && $sub_path != "$json_path" ]] \
        || die 'Panel and subscription paths overlap.'
    for value in "$panel_path" "$sub_path" "$json_path"; do
        [[ -n $value ]] || continue
        [[ ${xhttp[0]-} != "/$value "* && ! $value =~ ^[0-9]+$ ]] || die 'A path conflicts with an Xray route.'
    done
    for value in "${grpc_names[@]}"; do
        [[ $value != "$panel_path" && $value != "$sub_path" && $value != "$json_path" &&
           ${xhttp[0]-} != "/$value "* ]] || die 'A gRPC service name conflicts with another route.'
    done

    [[ ${cfg[subURI]-} =~ ^https://([A-Za-z0-9.-]+)(:443)?/$sub_path/?$ ]] \
        || die 'Expected an HTTPS subURI matching subPath.'
    domain=${BASH_REMATCH[1],,}
    _upgrade_db_domain "$domain" && [[ -n $reality_domain && $domain != "$reality_domain" ]] \
        || die 'Invalid panel or REALITY domain.'
    for value in "${cfg[webDomain]-}" "${cfg[subDomain]-}"; do
        [[ -z $value || ${value,,} == "$domain" ]] || die 'The panel or subscription domain does not match subURI.'
    done
    web_listen=${cfg[webListen]-}
    sub_listen=${cfg[subListen]-}
    for listen in "$web_listen" "$sub_listen"; do
        case $listen in
            ''|127.0.0.1|0.0.0.0|::) ;;
            *) die 'The panel or subscription listen address is incompatible with local nginx.' ;;
        esac
        if [[ $listen != 127.0.0.1 ]]; then bind_change=1; fi
    done

    web_cert=${cfg[webCertFile]-}
    web_key=${cfg[webKeyFile]-}
    sub_cert=${cfg[subCertFile]-}
    sub_key=${cfg[subKeyFile]-}
    for value in "$web_cert" "$web_key" "$sub_cert" "$sub_key"; do
        [[ -z $value ]] || [[ $value =~ ^(/[A-Za-z0-9_.-]+)+$ && ! $value =~ /[.]{1,2}(/|$) ]] \
            || die 'Invalid certificate or key path.'
    done
}

# Verify the public link targets before making private listeners unreachable
# from the network. The optional SNI pool columns vary across panel releases.
check_public_hosts() {
    local source_db=$1 ids
    ids=$(IFS=,; printf '%s' "${managed_ids[*]}")
    [[ $ids =~ ^[1-9][0-9]*(,[1-9][0-9]*)*$ ]] || die 'Missing managed TCP inbound IDs.'
    if ! _upgrade_db_read "$source_db" <<SQL | jq -se --arg domain "$domain" --arg reality "$reality_domain" \
        --argjson ids "[$ids]" --argjson rid "$reality_id" '
        def names: if . == null or . == "" then [] elif type == "array" then . else (fromjson // []) end;
        if length == 1 then .[0] else error("missing Hosts") end | . as $rows |
        ([$rows[].inbound_id] | unique) == ($ids | sort) and
        all($rows[];
            (if .inbound_id == $rid then $reality else $domain end) as $sni |
            (.address | ascii_downcase) == $domain and .port == 443 and
            (.keep_sni_blank // 0) == 0 and
            (if .inbound_id == $rid then
                .security == "same" and (.override_sni_from_address // 0) == 0
             else .security == "tls" end) and
            ((.sni // "") | ascii_downcase | . == "" or . == $sni) and
            (.snis | names | type == "array" and all(.[]; ascii_downcase == $sni)))' >/dev/null 2>&1
.mode json
SELECT * FROM hosts WHERE inbound_id IN ($ids) AND coalesce(is_disabled,0)=0;
SQL
    then
        die 'Missing or nonstandard public Hosts/SNI settings. Review the advertised endpoints before restricting listeners.'
    fi
}

# v3.12.0 adds two SQLite revision triggers. Validate the entire statement,
# including its generated column comparisons, then pin it for both transactions.
binding_triggers() {
    _upgrade_db_read "$db" <<'SQL' | jq -ser '
        def revision:
            "CREATE TRIGGER snapshot_revision_inbounds_" as $start |
            " BEGIN UPDATE inbounds SET snapshot_revision = lower(hex(randomblob(16))) WHERE id = NEW.id; END" as $suffix |
            ($start + "update AFTER UPDATE ON inbounds WHEN ") as $update |
            (. == ($start + "insert AFTER INSERT ON inbounds" + $suffix)) or
            (startswith($update) and endswith($suffix) and
             (ltrimstr($update) | rtrimstr($suffix) | split(" OR ") |
              length > 0 and all(.[]; test("^NEW\\.\"[a-z0-9_]+\" IS NOT OLD\\.\"[a-z0-9_]+\"$"))));
        map(if (.sql | revision) and (.digest | test("^[0-9A-F]{64}$")) then .digest
            else error("unrecognized trigger") end) | join(",")' 2>/dev/null
SELECT json_object('sql',sql,'digest',hex(sha3(sql,256))) FROM sqlite_schema
WHERE type='trigger' AND lower(tbl_name) IN ('settings','inbounds');
SQL
}

# One guarded transaction on a private rehearsal copy, then on the stopped
# panel database after the backup is sealed. Only validated numeric IDs and
# port numbers enter SQL. Never rewrite client JSON, hosts, tags or Unix sockets.
binding_sql() {
    local n trusted
    trusted=$(binding_triggers) || die 'Unexpected SQLite trigger on panel settings or inbounds.'
    [[ -z $trusted || $trusted =~ ^[0-9A-F]{64}(,[0-9A-F]{64})*$ ]] || die 'Invalid trigger digest.'
    cat <<SQL
PRAGMA trusted_schema=OFF;
BEGIN IMMEDIATE;
CREATE TEMP TABLE checks (ok INTEGER NOT NULL CHECK (ok=1));
CREATE TEMP TABLE managed (id INTEGER PRIMARY KEY, port INTEGER UNIQUE);
INSERT INTO checks SELECT NOT EXISTS (
    SELECT 1 FROM sqlite_schema WHERE type='trigger' AND lower(tbl_name) IN ('settings','inbounds')
    AND instr(',$trusted,', ',' || hex(sha3(sql,256)) || ',')=0
);
SQL
    for n in "${!managed_ids[@]}"; do
        printf 'INSERT INTO managed VALUES (%s,%s);\n' "${managed_ids[$n]}" "${managed_tcp_ports[$n]}"
    done
    cat <<'SQL'
INSERT INTO checks SELECT count(*)=(SELECT count(*) FROM managed)
FROM managed m JOIN inbounds i ON i.id=m.id AND i.port=m.port
WHERE i.node_id IS NULL AND (i.tag=('inbound-' || m.port)
  OR (m.port BETWEEN 10000 AND 59151 AND i.tag=('in-' || m.port || '-tcp')))
  AND coalesce(i.listen,'') IN ('','127.0.0.1','0.0.0.0','::');
INSERT INTO checks SELECT NOT EXISTS (
    SELECT 1 FROM settings WHERE key IN ('webListen','subListen')
    GROUP BY key HAVING count(*)<>1 OR coalesce(value,'') NOT IN ('','127.0.0.1','0.0.0.0','::')
);
UPDATE settings SET value='127.0.0.1'
WHERE key IN ('webListen','subListen') AND value IS NOT '127.0.0.1';
INSERT INTO settings (key,value)
SELECT name,'127.0.0.1' FROM (SELECT 'webListen' AS name UNION ALL SELECT 'subListen') AS required
WHERE NOT EXISTS (SELECT 1 FROM settings WHERE key=required.name);
UPDATE inbounds SET listen='127.0.0.1'
WHERE id IN (SELECT id FROM managed) AND listen IS NOT '127.0.0.1';
INSERT INTO checks SELECT count(*)=2 AND count(DISTINCT key)=2 FROM settings
WHERE key IN ('webListen','subListen') AND value='127.0.0.1';
INSERT INTO checks SELECT count(*)=(SELECT count(*) FROM managed) FROM inbounds
WHERE id IN (SELECT id FROM managed) AND listen='127.0.0.1';
COMMIT;
SQL
}

write_bindings() {
    sqlite3 -batch -bail -init /dev/null -cmd '.timeout 5000' "$1" \
        <"$stage/bind.sql" >"$stage/bind.log" 2>&1 ||
        die 'Could not restrict the managed listeners. Check the database schema and local customizations.'
}

plan_bindings() {
    local trial="$stage/bindings.db"
    check_public_hosts "$db"
    if (( !bind_change )); then
        cp "$stage/initial.id" "$stage/expected.id"
        log 'The panel, subscription server and managed TCP inbounds already use loopback.'
        return
    fi
    binding_sql >"$stage/bind.sql"
    sqlite3 -batch -bail -init /dev/null -readonly -cmd '.timeout 5000' "$db" ".backup '$trial'"
    db_identity "$trial" "$stage/trial.id"
    cmp -s "$stage/trial.id" "$stage/initial.id" ||
        die 'Panel records changed during the preflight. Run the check again.'
    write_bindings "$trial"
    db_identity "$trial" "$stage/expected.id"
    rm -f -- "$trial" "$trial-wal" "$trial-shm" "$trial-journal"
    log "Verified the loopback change on a temporary copy: panel, subscriptions and ${#managed_ids[@]} managed TCP inbounds."
}

# Store a sorted multiset of typed SHA3-256 digests, one per stable record.
# No raw rows leave SQLite. Only the common 3.4.2 / 3.12.0 columns participate.
# Login session secrets rotate on upgrade. Xray templates and final masks are
# rewritten by upstream migrations. Traffic counts can advance after startup,
# so compare client traffic ownership, not byte counts or last-online times.
db_identity() {
    local source_db=$1 output=$2
    _upgrade_db_check "$source_db"
    [[ ! -L $output && ! $output -ef $source_db ]] || die 'Invalid path for the database fingerprint file.'
    if ! _upgrade_db_read "$source_db" <<'SQL' | LC_ALL=C sort > "$output"
SELECT 'users ' || hex(sha3(json_array(id,username,password),256)) FROM users;
SELECT 'clients ' || hex(sha3(json_array(
    id,email,sub_id,uuid,password,auth,flow,security,enable,limit_ip,total_gb,expiry_time
),256)) FROM clients;
SELECT 'links ' || hex(sha3(json_array(client_id,inbound_id,flow_override),256)) FROM client_inbounds;
SELECT 'external ' || hex(sha3(json_array(
    id,client_id,kind,value,remark,sort_index
),256)) FROM client_external_links;
SELECT 'traffic ' || hex(sha3(json_array(inbound_id,email),256)) FROM client_traffics;
SELECT 'inbounds ' || hex(sha3(json_array(
    id,user_id,protocol,tag,enable,port,coalesce(listen,''),remark,total,expiry_time,
    json_extract(nullif(stream_settings,''),'$.realitySettings.privateKey'),
    json_extract(nullif(stream_settings,''),'$.realitySettings.settings.publicKey'),
    json_extract(nullif(stream_settings,''),'$.realitySettings.target'),
    json_extract(nullif(stream_settings,''),'$.realitySettings.shortIds'),
    json_extract(nullif(stream_settings,''),'$.realitySettings.serverNames'),
    json_extract(nullif(stream_settings,''),'$.wsSettings.path'),
    json_extract(nullif(stream_settings,''),'$.grpcSettings.serviceName'),
    json_extract(nullif(stream_settings,''),'$.xhttpSettings.path')
),256)) FROM inbounds;
SELECT 'hosts ' || hex(sha3(json_array(
    id,inbound_id,address,port,security,coalesce(sni,''),coalesce(path,''),coalesce(fingerprint,''),
    coalesce(host_header,''),coalesce(alpn,''),coalesce(is_disabled,0),coalesce(is_hidden,0)
),256)) FROM hosts;
SELECT 'settings ' || hex(sha3(json_array(key,
    CASE WHEN key IN ('webBasePath','subPath','subJsonPath','subClashPath') THEN trim(value,'/')
         WHEN key IN ('xrayTemplateConfig','subJsonFinalMask') THEN length(coalesce(value,'')) > 0
         ELSE value END
),256)) FROM settings WHERE key <> 'secret';
SQL
    then
        die 'Could not generate database fingerprints. Check the 3x-ui schema and SHA3 support in sqlite3.'
    fi
    grep -Eq '^users [A-F0-9]{64}$' "$output" && grep -Eq '^inbounds [A-F0-9]{64}$' "$output" \
        || die 'The 3x-ui snapshot has no users or no inbounds.'
}

# Additions from migrations are permitted. Every previous digest must be
# present with at least the original multiplicity. Fail on I/O errors too.
compare_identity() {
    local missing
    [[ -s $1 && -s $2 ]] || die 'Missing snapshots for the 3x-ui database comparison.'
    missing=$(LC_ALL=C comm --check-order -23 -- "$1" "$2") || die 'Could not compare the 3x-ui database snapshots.'
    [[ -z $missing ]] || die "The upgrade changed or removed 3x-ui records in category ${missing%% *}."
}

# nginx templates and compatibility checks
# routes[] holds "ws|grpc PORT PATH_OR_SERVICE" and xhttp[] holds "/path UDS".
# Normalize a copy for comparison, then render new files in the staging directory.
# Activation happens only after the candidate passes nginx validation.

_nginx_normalize() {
    LC_ALL=C awk 'NF && $1 !~ /^#/ { $1=$1; print }' "$1"
}

# Mask values in the caller's normalized copy only, never in the file to install.
_nginx_mask() {
    raw=${raw//"$1"/"$2"}
}

# These are SHA-256 digests of the active lines from the two a2c430c generators.
# Normalize horizontal whitespace, omit blank/comment lines and final LF, mask
# only the validated substitutions below. The patch also emits three redundant
# headers for /__clash_api, accounting for the second panel digest.
_nginx_check_original() {
    local section=$1 raw=$2 expected alternative='' digest key old_xhttp
    [[ ! $raw =~ @[DRPSJXNKspmaA] ]] || die 'The nginx template contains unresolved placeholders.'
    case "$section" in
        panel|reality)
            if [[ $section == panel ]]; then
                expected=4da00f88f8ef5fea664e1f212eed9f36c34f0927f51a8393aaeba9a8ed06571d
                alternative=eb57e3ee0b14bbafc5e8b6503d605f3494088d0f640fbd03a6581262055c48c5
                key=$(awk '/^"[^"]+" 1;$/ { print substr($1, 2, length($1)-2) }' <<<"$raw")
                [[ $key =~ ^[A-Za-z0-9]+$ ]] || die 'Unrecognized diagnostics key format.'
                _nginx_mask "\"$key\" 1;" '"@K" 1;'
                _nginx_mask "diag_key=$key;" 'diag_key=@K;'
                _nginx_mask "$legacy_diag" '/@N/'
                _nginx_mask "127.0.0.1:$panel_port/$panel_path/" '127.0.0.1:@p/@P/'
                _nginx_mask "127.0.0.1:$mtr_backend_port/" '127.0.0.1:@m/'
                _nginx_mask "$domain" '@D'
                if [[ -n $agh_path ]]; then
                    [[ $raw == *"$agh_include"$'\n'"$shared_include"* ]] ||
                        die 'Unrecognized AdGuard include directive.'
                    _nginx_mask "$agh_include"$'\n'"$shared_include" "$shared_include"
                fi
            else
                expected=38505b08bfcb04215f391bd40f0a99212054acf85dd6d5d8f73782eb1c3695e5
                _nginx_mask "$reality_domain" '@R'
            fi
            _nginx_mask " /$panel_path" ' /@P'
            _nginx_mask "127.0.0.1:$panel_port;" '127.0.0.1:@p;'
            if [[ -n $h2_on ]]; then
                _nginx_mask $'\nhttp2 on;\n' $'\n'
                _nginx_mask ' ssl proxy_protocol;' ' ssl http2 proxy_protocol;'
                _nginx_mask ' ssl;' ' ssl http2;'
            fi
            ;;
        shared)
            expected=898ca42d4615dbf4fd6dcc8cdc1d3b6f3961f6a8cb0ba010d628c0e4ff0273a5
            old_xhttp=$(awk '/^grpc_pass grpc:\/\/unix:/ {print prev} {prev=$2}' <<<"$raw")
            [[ $old_xhttp =~ ^/[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*/?$ ]] ||
                die 'Unrecognized XHTTP path.'
            if (( ${#xhttp[@]} )); then
                [[ ${xhttp[0]%% *} == "$old_xhttp" ]] || die 'The XHTTP path differs from the one in the database.'
            fi
            _nginx_mask "location $old_xhttp {" 'location /@X {'
            _nginx_mask " /$sub_path/" ' /@S/'
            _nginx_mask " /$sub_path {" ' /@S {'
            _nginx_mask " ^/$sub_path/" ' ^/@S/'
            _nginx_mask " /$json_path/" ' /@J/'
            _nginx_mask " /$json_path {" ' /@J {'
            _nginx_mask "127.0.0.1:$sub_port;" '127.0.0.1:@s;'
            ;;
        stream)
            expected=9a91900c490498ee2fcb3edabfe300125cef58440fcdfce2f96ba5313f96b233
            # The first updater also sent unrecognized SNI to Xray.
            alternative=4d1d8b8641a85c738ae827d5230fe78dcc73524666d3e2762cf435e7aa5af8cc
            _nginx_mask "$domain www;" '@D www;'
            _nginx_mask "$reality_domain xray;" '@R xray;'
            ;;
        http80)
            expected=304f65d3897b22ffd629ea09e8a80784b1159a74fdecb449b526c748f02c97f9
            _nginx_mask "server_name $domain $reality_domain;" 'server_name @D @R;'
            ;;
        maps)
            expected=b4998930346810a3354b011e06f9315d9cd315455cd15f6f48b3a1051cfbf9d0
            ;;
        adguard)
            expected=b6e1022fee9ace79e2ae80ed3372faf19403d2252bf8f31bd4de97f7a22cef3a
            _nginx_mask "127.0.0.1:$agh_port" '127.0.0.1:@a'
            _nginx_mask "/$agh_path" '/@A'
            ;;
        *) die 'Unexpected nginx configuration file.' ;;
    esac
    digest=$(printf '%s' "$raw" | sha256sum)
    digest=${digest%% *}
    [[ -n $digest && ( $digest == "$expected" || $digest == "$alternative" ) ]] ||
        die "Unknown or manually modified nginx template ($section)."
}

_nginx_native_clash_maps() {
    # Provider refreshes must receive raw links even when the client identifies
    # as Mihomo. Leave the browser and the normal panel auto-detection intact.
    cat <<'EOF'
map $arg_provider $xui_mihomo_agent {
    default $http_user_agent;
    1 "";
}
map $arg_provider $xui_mihomo_accept {
    default $http_accept;
    1 "*/*";
}
map $upstream_http_content_type $xui_mihomo_interval {
    default $upstream_http_profile_update_interval;
    ~*^application/yaml 1;
}
EOF
}

_nginx_maps() {
    cat <<EOF
# No URLs, request arguments, cookies or referrers in access logs.
log_format xui_safe '\$time_iso8601 \$request_id \$status \$body_bytes_sent \$request_time';
map \$http_upgrade \$xui_upgrade {
    default close;
    ~*^websocket\$ upgrade;
}
map \$ssl_server_name \$xui_sni {
    $domain $domain;
    $reality_domain $reality_domain;
    default "";
}
EOF
    if (( native_clash )); then
        _nginx_native_clash_maps
    else
        cat <<EOF
map \$http_user_agent \$is_clash_ua {
    ~*(clash|mihomo|stash|surfboard|rabbit-hole) 1;
    default 0;
}
map "\$is_clash_ua:\$arg_provider:\$request_method:\$arg_format:\$arg_view:\$arg_html" \$serve_clash_yaml {
    "1::GET:::" 1;
    "1::HEAD:::" 1;
    default 0;
}
EOF
    fi
    cat <<EOF
map \$uri \$xui_login {
    /$panel_path/login \$binary_remote_addr;
    default "";
}
limit_req_zone \$xui_login zone=xui_login:1m rate=10r/m;
limit_req_zone \$binary_remote_addr zone=xui_sub:5m rate=15r/s;
limit_req_zone \$server_name zone=xui_sub_all:1m rate=200r/s;
limit_req_zone \$binary_remote_addr zone=xui_mtr:1m rate=3r/m;
limit_req_zone \$binary_remote_addr zone=xui_diag:1m rate=40r/s;
EOF
    _nginx_limit_zones
}

_nginx_limit_zones() {
    local group
    local -a groups=(panel import mtr speed sub clash transport)
    if [[ -n $agh_path ]]; then
        groups+=(doh adguard)
        printf '%s\n' 'limit_req_zone $binary_remote_addr zone=xui_doh:5m rate=100r/s;'
    fi
    # Long-lived transports must not exhaust the panel or diagnostics budget.
    for group in "${groups[@]}"; do
        printf 'limit_conn_zone $binary_remote_addr zone=xui_%s_peer:1m;\n' "$group"
        case $group in
            panel|import|adguard) ;;
            *) printf 'limit_conn_zone $server_name zone=xui_%s_total:1m;\n' "$group" ;;
        esac
    done
}

_nginx_stream() {
    cat <<EOF
map \$ssl_preread_server_name \$sni_name {
    hostnames;
    $reality_domain xray;
    $domain www;
    default xui_reject;
}
upstream xray { server 127.0.0.1:8443; }
upstream www { server 127.0.0.1:7443; }
upstream xui_reject { server unix:$reject_socket; }

# Missing or unknown SNI, including non-TLS traffic, never goes to Xray.
server {
    listen unix:$reject_socket proxy_protocol;
    proxy_protocol_timeout 3s;
    access_log off;
    return "";
}

# Count concurrent connections before TLS preread. Log only over-limit events,
# with no client addresses, raw SNI values, URLs or credentials.
limit_conn_zone \$binary_remote_addr zone=xui_stream_peer:10m;
map \$limit_conn_status \$xui_stream_over {
    default 0;
    REJECTED_DRY_RUN 1;
}
log_format xui_stream_limit '\$time_iso8601 \$sni_name \$limit_conn_status';
server {
    listen 443;
    listen [::]:443;
    limit_conn xui_stream_peer 128;
    limit_conn_dry_run on;
    limit_conn_log_level info;
    access_log /var/log/nginx/xui-stream-limits.log xui_stream_limit if=\$xui_stream_over;
    error_log /var/log/nginx/error.log crit;
    preread_timeout 15s;
    proxy_connect_timeout 5s;
    proxy_protocol on;
    proxy_pass \$sni_name;
    ssl_preread on;
}
EOF
}

_nginx_http80() {
    cat <<EOF
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    access_log off;
    error_log /var/log/nginx/error.log crit;
    return 444;
}
server {
    listen 80;
    listen [::]:80;
    server_name $domain $reality_domain;
    access_log /var/log/nginx/access.log xui_safe;
    error_log /var/log/nginx/error.log crit;
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
        try_files \$uri =404;
    }
    location / { return 301 https://\$host\$request_uri; }
}
EOF
}

# These are separate because nginx inherits proxy_set_header and grpc_set_header
# only if the child location defines no such directives of its own.
_nginx_headers() {
    local module=${1:-proxy}
    cat <<EOF
        ${module}_set_header Host \$host;
        ${module}_set_header X-Forwarded-Host \$host;
        ${module}_set_header X-Forwarded-Proto https;
        ${module}_set_header X-Forwarded-Port 443;
        ${module}_set_header X-Real-IP \$remote_addr;
        ${module}_set_header X-Forwarded-For \$remote_addr;
        ${module}_set_header Forwarded "";
        ${module}_set_header CF-Connecting-IP "";
        ${module}_set_header True-Client-IP "";
EOF
}

_nginx_tls() {
    local name=$1 bind=$2 protocol=''
    if [[ $bind == 7443 ]]; then protocol=' proxy_protocol'; fi
    cat <<EOF
server {
    listen 127.0.0.1:$bind ssl$h2_listen$protocol;
    $h2_on
    server_name $name;
    server_tokens off;
    absolute_redirect off;
    root /var/www/html/;
    index index.html index.htm;
    access_log /var/log/nginx/access.log xui_safe;
    error_log /var/log/nginx/error.log crit;
    limit_req_status 429;
    limit_conn_status 429;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE+AESGCM:ECDHE+CHACHA20;
    ssl_certificate /etc/letsencrypt/live/$name/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$name/privkey.pem;
    if (\$host != $name) { return 444; }
    if (\$xui_sni != $name) { return 444; }
    proxy_intercept_errors off;
    proxy_connect_timeout 5s;
    proxy_ssl_server_name on;
    proxy_ssl_name $domain;
    proxy_ssl_verify on;
    proxy_ssl_verify_depth 3;
    proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
    add_header Referrer-Policy no-referrer always;
    add_header X-Content-Type-Options nosniff always;
EOF
}

_nginx_panel() {
    _nginx_tls "$domain" 7443
    cat <<EOF
    real_ip_header proxy_protocol;
    set_real_ip_from 127.0.0.1;
    http2_body_preread_size 128k;
    client_body_buffer_size 512k;

    location = /$panel_path { return 302 /$panel_path/; }
    location ^~ /$panel_path/ {
        limit_req zone=xui_login burst=8 nodelay;
        limit_conn xui_panel_peer 48;
        client_max_body_size 10m;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$xui_upgrade;
$proxy_headers
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_pass https://127.0.0.1:$panel_port;
    }

    location = /$panel_path/panel/api/server/importDB {
        limit_conn xui_import_peer 2;
        client_max_body_size 128m;
        proxy_read_timeout 300s;
$proxy_headers
        proxy_pass https://127.0.0.1:$panel_port;
    }

    # All content lives under the panel session cookie's path.
    location = $legacy_diag { return 302 /$panel_path/diag/; }
    location = /$panel_path/diag { return 302 /$panel_path/diag/; }
    location = /__diag_auth {
        internal;
        proxy_pass https://127.0.0.1:$panel_port/$panel_path/panel/;
        proxy_http_version 1.1;
        proxy_method GET;
        proxy_pass_request_headers off;
        proxy_pass_request_body off;
        proxy_set_header Content-Length "";
        proxy_set_header Cookie \$http_cookie;
        proxy_set_header X-Requested-With XMLHttpRequest;
$proxy_headers
    }
    location @diag_login { return 302 /$panel_path/; }
    location ^~ /$panel_path/diag/ {
        auth_request /__diag_auth;
        error_page 401 403 = @diag_login;
        limit_req zone=xui_diag burst=30 nodelay;
        limit_conn xui_speed_peer 12;
        alias /var/www/diagnostics/;
        index index.html;
        add_header Cache-Control no-store always;
        add_header Referrer-Policy no-referrer always;
        add_header X-Robots-Tag "noindex, nofollow" always;
    }
    location ^~ /$panel_path/diag/testfiles/ {
        auth_request /__diag_auth;
        limit_req zone=xui_diag burst=30 nodelay;
        limit_conn xui_speed_peer 12;
        limit_conn xui_speed_total 48;
        alias /var/www/diagnostics/testfiles/;
        add_header Cache-Control no-store always;
        add_header Content-Disposition attachment always;
    }
    location = /$panel_path/diag/api/mtr {
        auth_request /__diag_auth;
        limit_req zone=xui_mtr burst=2 nodelay;
        limit_conn xui_mtr_peer 2;
        limit_conn xui_mtr_total 12;
        client_max_body_size 1k;
        proxy_read_timeout 370s;
$diag_proxy
        proxy_pass http://127.0.0.1:$mtr_backend_port/api/mtr;
    }
    location = /$panel_path/diag/api/st/up {
        auth_request /__diag_auth;
        limit_req zone=xui_diag burst=30 nodelay;
        limit_conn xui_speed_peer 12;
        limit_conn xui_speed_total 48;
        proxy_request_buffering off;
        client_max_body_size 64m;
$diag_proxy
        proxy_pass http://127.0.0.1:$mtr_backend_port/api/st/up;
    }
    location = /$panel_path/diag/api/st/getip {
        auth_request /__diag_auth;
        limit_req zone=xui_diag burst=30 nodelay;
        limit_conn xui_speed_peer 8;
$diag_proxy
        proxy_pass http://127.0.0.1:$mtr_backend_port/api/st/getip;
    }
    location = /$panel_path/diag/api/st/ping {
        auth_request /__diag_auth;
        limit_req zone=xui_diag burst=30 nodelay;
        limit_conn xui_speed_peer 8;
        # A direct return would run before auth_request.
        try_files /__xui_no_ping_file @xui_ping;
    }
    location @xui_ping {
        add_header Cache-Control no-store always;
        default_type text/plain;
        return 200 "";
    }
EOF
    if [[ -n $agh_path ]]; then printf '    %s\n' "$agh_include"; fi
    printf '    %s\n}\n' "$shared_include"
}

_nginx_reality() {
    _nginx_tls "$reality_domain" 9443
    # xver=0: this listener cannot attribute requests to individual peers.
    # The stock share links use the primary domain for all HTTP transports.
    cat <<'EOF'
    location = / { try_files /index.html =404; }
    location = /index.html { }
    location / { return 404; }
}
EOF
}

_nginx_subscriptions() {
    local sub_proxy
    sub_proxy=$(cat <<EOF
        limit_req zone=xui_sub burst=40 nodelay;
        limit_req zone=xui_sub_all burst=100 nodelay;
        limit_conn xui_sub_peer 32;
        limit_conn xui_sub_total 256;
        proxy_redirect off;
        proxy_hide_header Cache-Control;
        add_header Cache-Control "private, no-store" always;
        add_header Referrer-Policy no-referrer always;
        add_header X-Content-Type-Options nosniff always;
$proxy_headers
        proxy_pass https://127.0.0.1:$sub_port;
EOF
)
    cat <<EOF
    location = /$sub_path {
$sub_proxy
    }
    location /$sub_path/ {
$sub_proxy
    }
EOF
    if (( native_clash )); then
        cat <<EOF
    # 3x-ui-pro native Clash subscriptions
    location ~ "^/(mihomo|$sub_path)/[A-Za-z0-9_-]{1,128}\$" {
        if (\$request_method !~ ^(GET|HEAD)\$) { return 405; }
        access_log off;
        proxy_set_header User-Agent \$xui_mihomo_agent;
        proxy_set_header Accept \$xui_mihomo_accept;
        proxy_hide_header Profile-Update-Interval;
        add_header Profile-Update-Interval \$xui_mihomo_interval;
        add_header Vary "User-Agent, Accept" always;
$sub_proxy
    }
EOF
    else
        cat <<EOF
    location ~ "^/$sub_path/(?<clash_sub_id>[A-Za-z0-9_-]{1,128})\$" {
        if (\$serve_clash_yaml = 1) { rewrite ^ /__clash_api?sub_id=\$clash_sub_id? last; }
$sub_proxy
    }
EOF
    fi
    cat <<EOF
    location = /assets {
$sub_proxy
    }
    location ^~ /assets/ {
$sub_proxy
    }
    location = /$json_path {
$sub_proxy
    }
    location ^~ /$json_path/ {
$sub_proxy
    }
EOF
    if (( native_clash )); then return 0; fi
    cat <<EOF
    location = /__clash_api {
        internal;
        limit_req zone=xui_sub burst=20 nodelay;
        limit_req zone=xui_sub_all burst=60 nodelay;
        limit_conn xui_clash_peer 8;
        limit_conn xui_clash_total 48;
        proxy_method GET;
        proxy_pass_request_headers off;
        proxy_pass_request_body off;
        proxy_set_header Content-Length "";
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_pass http://127.0.0.1:$mtr_backend_port/api/clash;
    }
EOF
}

_nginx_transports() {
    local entry kind port route sock pattern rewrite
    for entry in "${routes[@]}"; do
        IFS=' ' read -r kind port route <<<"$entry"
        if [[ $kind == ws ]]; then
            cat <<EOF
    location = $route {
        if (\$request_method != GET) { return 405; }
        if (\$http_upgrade !~* ^websocket\$) { return 404; }
        limit_conn xui_transport_peer 128;
        limit_conn xui_transport_total 1024;
        proxy_http_version 1.1;
        proxy_buffering off;
        proxy_socket_keepalive on;
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection upgrade;
$proxy_headers
        proxy_pass http://127.0.0.1:$port;
    }
EOF
        else
            if [[ $route == /* ]]; then
                # Preserve the original template for existing absolute service names.
                pattern="^$route(/|\$)"
                rewrite=''
            else
                # Forward old links and the named service to the single Tun method.
                pattern="^(?:/$port/${route#*-}(?:/Tun)?|/$route/Tun)\$"
                rewrite=$'\n'"        rewrite ^ /$route/Tun? break;"
            fi
            cat <<EOF
    location ~ $pattern {
        if (\$request_method != POST) { return 405; }
        if (\$content_type !~* ^application/grpc) { return 415; }
        limit_conn xui_transport_peer 128;
        limit_conn xui_transport_total 1024;
        # One gRPC body spans a whole stream. Bound concurrency and idle time.
        client_max_body_size 0;
        client_body_timeout 1h;
        grpc_read_timeout 1h;
        grpc_send_timeout 1h;
        grpc_socket_keepalive on;
${grpc_headers}${rewrite}
        grpc_pass grpc://127.0.0.1:$port;
    }
EOF
        fi
    done
    for entry in "${xhttp[@]}"; do
        IFS=' ' read -r route sock <<<"$entry"
        cat <<EOF
    #XHTTP
    location ~ ^${route%/}(/|\$) {
        limit_conn xui_transport_peer 128;
        limit_conn xui_transport_total 1024;
        grpc_buffer_size 16k;
        grpc_socket_keepalive on;
        grpc_read_timeout 1h;
        grpc_send_timeout 1h;
        grpc_set_header Connection "";
$grpc_headers
        grpc_pass grpc://unix:$sock;
    }
EOF
    done
}

_nginx_shared() {
    _nginx_subscriptions
    _nginx_transports
    cat <<'EOF'
    location / { try_files $uri $uri/ =404; }
EOF
}

_nginx_adguard() {
    cat <<EOF
    location ~ ^/dns-query(/|\$) {
        if (\$request_method !~ ^(GET|POST)\$) { return 405; }
        limit_req zone=xui_doh burst=150 nodelay;
        limit_conn xui_doh_peer 64;
        limit_conn xui_doh_total 256;
        client_max_body_size 64k;
        proxy_pass http://127.0.0.1:$agh_port;
        proxy_http_version 1.1;
$proxy_headers
        proxy_buffering off;
        access_log off;
    }
    location /$agh_path/ {
        limit_conn xui_adguard_peer 48;
        proxy_pass http://127.0.0.1:$agh_port/;
        proxy_redirect / /$agh_path/;
        proxy_cookie_path / /$agh_path/;
        proxy_http_version 1.1;
$proxy_headers
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$xui_upgrade;
        proxy_read_timeout 300s;
        add_header Referrer-Policy no-referrer always;
        add_header X-Robots-Tag "noindex, nofollow" always;
    }
    location = /$agh_path { return 302 /$agh_path/; }
EOF
}

# Render into the private staging tree. Both entry points use the same
# validated inventory, headers, route checks and nginx templates.
_nginx_render_files() {
    local section path proxy_headers grpc_headers diag_proxy
    [[ $legacy_diag =~ ^/net-[A-Za-z0-9]+/$ ]] || die 'Unrecognized legacy diagnostics path.'
    [[ -n $json_path ]] || die 'Could not identify the JSON subscription path.'
    for path in "$panel_path" "$sub_path" "$json_path" "${xhttp[@]}"; do
        path=${path%% *}
        path=${path#/}
        case $path in
            assets|dns-query|__clash_api|__diag_auth|"$agh_path") die 'A path conflicts with a reserved nginx location.' ;;
            mihomo) (( !native_clash )) || die 'A path conflicts with the native Clash route.' ;;
        esac
        [[ /$path/ != "$legacy_diag" ]] || die 'A path conflicts with the diagnostics route.'
    done
    proxy_headers=$(_nginx_headers proxy)
    grpc_headers=$(_nginx_headers grpc)
    # The panel cookie is needed by the auth subrequest, never by the worker.
    diag_proxy=$(cat <<EOF
        proxy_http_version 1.1;
        proxy_set_header Cookie "";
        proxy_set_header Authorization "";
$proxy_headers
EOF
)
    for section in "${sections[@]}"; do
        "_nginx_$section" >"${dst[$section]}"
    done
}

# The optional Telegram script records both sides of its stream edit.
# Never learn a template from an arbitrary live file or discard its SNI route.
preserve_telegram_route() {
    local id dir file
    [[ -e $tg_vault/current || -L $tg_vault/current ]] || return 0
    private_dir "$tg_vault"
    plain "$tg_vault/current"
    id=$(<"$tg_vault/current")
    [[ $id =~ ^tg-[0-9a-f]{16}$ ]] || die 'Invalid MTProto marker.'
    dir="$tg_vault/$id"
    private_dir "$dir"
    [[ ! -e $dir/pending ]] || die 'Resolve the interrupted MTProto operation before upgrading.'
    for file in before after SHA256SUMS; do plain "$dir/$file"; done
    (cd "$dir" && sha256sum --strict --status -c SHA256SUMS) ||
        die 'Could not verify the MTProto snapshot.'
    cmp -s "$dir/before" "${dst[stream]}" && cmp -s "$dir/after" "${src[stream]}" ||
        die 'MTProto uses a different stream template. Review the installation before upgrading.'
    cp -- "$dir/after" "${dst[stream]}"
    log 'Preserving the verified MTProto SNI route. Check the proxy separately with x-ui-tgproxy.sh --check.'
}

render_nginx() {
    local -A original=()
    local -a sections=(panel reality shared stream http80 maps)
    local section path legacy_diag agh_path='' agh_port='' updated=0
    local h2_on='' h2_listen=' http2'
    local shared_include='include /etc/nginx/snippets/includes.conf;'
    local agh_include='include /etc/nginx/snippets/adguard.conf;'
    if [[ -n ${src[adguard]:-} ]]; then sections+=(adguard); fi
    for section in "${sections[@]}"; do
        original[$section]=$(_nginx_normalize "${src[$section]}")
    done

    if [[ ${original[panel]} == *'listen 127.0.0.1:7443 ssl'* ]]; then updated=1; fi
    if [[ ${original[panel]} == *'http2 on;'* ]]; then
        h2_on='http2 on;'
        h2_listen=''
    fi
    legacy_diag=$(awk '$1 == "location" && $3 ~ /^\/net-[A-Za-z0-9]+\/$/ {print $3}' <<<"${original[panel]}")
    [[ $legacy_diag =~ ^/net-[A-Za-z0-9]+/$ ]] || die 'Unrecognized legacy diagnostics path.'
    [[ -n $json_path ]] || die 'Could not identify the JSON subscription path.'
    if [[ -n ${src[adguard]:-} ]]; then
        agh_path=$(awk '$1 == "location" && $2 ~ /^\/adg-[A-Za-z0-9]+\/$/ {
            print substr($2, 2, length($2)-2)
        }' <<<"${original[adguard]}")
        agh_port=$(sed -nE 's|^proxy_pass http://127\.0\.0\.1:([0-9]+);$|\1|p' <<<"${original[adguard]}")
        [[ $agh_path =~ ^adg-[A-Za-z0-9]+$ && $agh_port =~ ^[1-9][0-9]{0,4}$ &&
           $agh_port -lt 65536 ]] || die 'Unrecognized AdGuard path or port.'
        for path in 80 443 7443 8443 9443 "$panel_port" "$sub_port" "$mtr_backend_port" "${managed_tcp_ports[@]}"; do
            [[ $agh_port != "$path" ]] || die 'A port conflicts with AdGuard.'
        done
    fi
    if (( !updated )); then
        (( !native_clash )) || die 'Native Clash requires the loopback nginx layout.'
        for section in "${sections[@]}"; do
            _nginx_check_original "$section" "${original[$section]}"
        done
    fi
    _nginx_render_files
    preserve_telegram_route
    for section in "${sections[@]}"; do
        if (( updated )) && ! cmp -s -- "${src[$section]}" "${dst[$section]}"; then
            [[ $section == stream ]] || die "The nginx file ($section) or the set of routes has changed since the upgrade."
            _nginx_check_original stream "${original[stream]}"
        fi
    done
}

# Existing installation and service checks
check_host() {
    local cmd service pid version envfile
    for cmd in nginx systemctl ss sqlite3 jq flock curl openssl sort sha256sum \
               tar gzip comm stat cmp install readlink realpath sed awk mktemp \
               df find xargs tac sync timeout; do
        command -v "$cmd" >/dev/null || die "The $cmd command is missing. Packages are not installed automatically."
    done
    arch=$(release_arch)
    systemctl --version | awk 'NR==1 { ok=($2 + 0 >= 239) } END { exit !ok }' ||
        die 'The 3x-ui service sandbox requires systemd 239 or later.'
    for service in nginx x-ui mtr-backend; do
        systemctl is-active --quiet "$service" || die "Check the status of $service before continuing."
    done
    plain "$app/x-ui"
    plain "$db"
    plain "$units/x-ui.service"
    plain "$units/mtr-backend.service"
    [[ $(systemctl show -p FragmentPath --value x-ui) == "$units/x-ui.service" ]] ||
        die "3x-ui uses a different systemd unit."
    pid=$(systemctl show -p MainPID --value x-ui)
    [[ $pid =~ ^[1-9][0-9]*$ && $(readlink "/proc/$pid/exe") == "$app/x-ui" ]] ||
        die "The running panel uses a different executable."
    # A CLI connected to a different DB than systemd is unsafe. Do not source env files.
    local env_pattern='^[[:space:]]*(export[[:space:]]+)?XUI_(DB_TYPE|DB_DSN|DB_FOLDER|MAIN_FOLDER|BIN_FOLDER|PORT)='
    tr '\0' '\n' <"/proc/$pid/environ" >"$stage/env"
    for envfile in "$stage/env" /etc/default/x-ui "$app/.env"; do
        if [[ -f $envfile ]] && grep -Eq "$env_pattern" "$envfile"; then
            die "Custom XUI_* database, path or port settings detected. Review this installation separately."
        fi
    done
    rm -f -- "$stage/env"
    version=$("$app/x-ui" -v 2>/dev/null) || die "Could not determine the panel version."
    [[ $version =~ ^(x-ui[[:blank:]]+)?v?((0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2})$ ]] || die "Unrecognized panel version format."
    current_version=${BASH_REMATCH[2]}
    resolve_release
    printf '%s\n' 3.4.2 "$current_version" "$TARGET_VERSION" | sort -VC ||
        die "Supported versions range from 3.4.2 to $TARGET_VERSION. Downgrades are not allowed."
    log "3x-ui $current_version -> $TARGET_VERSION ($arch)."
    [[ ! -L $reject_socket ]] || die 'Unexpected symbolic link at the nginx rejection socket.'
    if [[ -e $reject_socket ]]; then
        reject_ready || die 'The rejection socket path is already in use by another process or is stale.'
        grep -Fxq "    listen unix:$reject_socket proxy_protocol;" "$ngx/stream-enabled/stream.conf" ||
            die 'The existing nginx rejection socket belongs to a different configuration.'
    fi
    quiet "The current nginx configuration failed validation." nginx -t
}

# Static checks for the two release-note warnings in v3.12.0. This does not
# attempt a complete Xray validation or parse arbitrary cron expressions.
check_xray_template() {
    local result
    result=$(_upgrade_db_read "$db" <<'SQL' | jq -er '
        def needs_tls:
            (.protocol == "vless" or .protocol == "trojan") and
            ((.streamSettings.security // "none") | . == "none" or . == "") and
            (.protocol == "trojan" or ((.settings.encryption //
                .settings.vnext[0].users[0].encryption // "none") | . == "none" or . == ""));
        def unsafe_ip:
            (.settings.address // .settings.servers[0].address // .settings.vnext[0].address // "") |
            test("^[0-9]+([.][0-9]+){3}$") and
            (test("^(10|127|169[.]254|172[.](1[6-9]|2[0-9]|3[01])|192[.]168)[.]") | not);
        .geodata as $g | ($g.assets // []) as $files | ($g.cron // "") as $cron |
        if type != "object" then "template"
        elif any(.outbounds[]?; needs_tls and unsafe_ip) then "outbound"
        elif ($files | length) > 100 or
             any($files[]; ((.file // "") | endswith(".dat") | not) or
                           ((.url // "") | startswith("https://") | not)) or
             ($cron | test("^@every +([0-9]|[1-5][0-9])s$"))
             then "geodata"
        elif $cron != "" then "scheduled"
        else "ok" end' 2>/dev/null
SELECT coalesce((SELECT value FROM settings WHERE key='xrayTemplateConfig'), '{}');
SQL
    ) || die 'Could not read the Xray template as JSON.'
    case $result in
        ok) ;;
        scheduled) log 'The template includes a geodata schedule. Check the cron expression and allow at least one minute between runs.' ;;
        outbound) die 'An unencrypted VLESS or Trojan outbound uses an unsupported IPv4 address. Review the outbound settings.' ;;
        geodata) die 'Check the Xray geodata settings. Use HTTPS URLs, .dat files and a valid update interval.' ;;
        *) die 'Unrecognized Xray template format.' ;;
    esac
}

read_layout() {
    local name v path link secondary
    inspect_database "$db"
    # The SQL literal is a strictly validated DNS name from inspect_database.
    secondary=$(_upgrade_db_read "$db" <<SQL
SELECT EXISTS(
    SELECT 1 FROM hosts h JOIN inbounds i ON i.id=h.inbound_id
    WHERE i.port<>8443 AND (lower(h.address)='$reality_domain'
          OR lower(h.sni)='$reality_domain' OR lower(h.host_header)='$reality_domain')
    UNION ALL SELECT 1 FROM settings WHERE key IN ('subURI','subJsonURI','subClashURI')
          AND lower(value) LIKE 'https://$reality_domain/%'
);
SQL
    )
    [[ $secondary == 0 ]] || die 'The secondary domain is also used outside REALITY. Review its routes before upgrading.'
    mtr_backend_port=$(sed -nE 's|^ExecStart=/usr/bin/python3 /usr/local/lib/3x-ui-pro/mtr-backend\.py --port ([0-9]+)$|\1|p' \
                       "$units/mtr-backend.service")
    [[ $mtr_backend_port =~ ^[1-9][0-9]{3,4}$ && $mtr_backend_port -lt 65536 ]] ||
        die "Could not identify the diagnostics port."
    for v in "$panel_port" "$sub_port" 7443 9443 "${managed_tcp_ports[@]}"; do
        [[ $v != "$mtr_backend_port" ]] || die "A port conflicts with the diagnostics service."
    done
    src[panel]="$ngx/sites-available/$domain"
    src[reality]="$ngx/sites-available/$reality_domain"
    src[http80]="$ngx/sites-available/80.conf"
    src[maps]="$ngx/sites-available/00-maps.conf"
    src[stream]="$ngx/stream-enabled/stream.conf"
    src[shared]="$ngx/snippets/includes.conf"
    src[adguard]=''
    dst[adguard]=''
    for name in panel reality maps http80; do
        path=${src[$name]}
        link="$ngx/sites-enabled/${path##*/}"
        [[ -L $link && $(readlink -f -- "$link") == "$path" ]] || die "Nonstandard nginx site link ($name)."
    done
    if grep -Fq 'snippets/adguard.conf' "${src[panel]}"; then
        src[adguard]="$ngx/snippets/adguard.conf"
        log 'AdGuard detected. Keeping its current path and port.'
    fi
    mkdir -p "$stage/nginx/sites" "$stage/nginx/streams"
    for name in "${!src[@]}"; do
        path=${src[$name]}
        [[ -n $path ]] || continue
        plain "$path"
        case $name in
            stream) dst[$name]="$stage/nginx/streams/stream.conf" ;;
            shared|adguard) dst[$name]="$stage/nginx/${path##*/}" ;;
            *) dst[$name]="$stage/nginx/sites/${path##*/}" ;;
        esac
    done
    # This marker selects a candidate only. render_nginx still requires the
    # installed files to match the generated layout byte for byte.
    if grep -Fxq '    # 3x-ui-pro native Clash subscriptions' "${src[shared]}"; then
        native_clash=1
        check_native_clash_settings "$db"
        log 'Keeping the native Clash profile and subscription routes.'
    fi
    plain "$ngx/nginx.conf"
    for path in "$ngx"/sites-enabled/* "$ngx"/stream-enabled/*; do
        case "$path" in
            "$ngx/sites-enabled/$domain"|"$ngx/sites-enabled/$reality_domain"|\
            "$ngx/sites-enabled/80.conf"|"$ngx/sites-enabled/00-maps.conf"|"${src[stream]}") ;;
            *) die "An additional nginx site or stream was found. Review its configuration before upgrading." ;;
        esac
    done
    for path in "$web_cert" "$web_key" "$sub_cert" "$sub_key"; do
        [[ -n $path && -s $path ]] || die "A configured certificate or key for the panel or subscriptions is missing."
    done
    for path in "$web_cert" "$sub_cert" "/etc/letsencrypt/live/$domain/fullchain.pem" \
                "/etc/letsencrypt/live/$reality_domain/fullchain.pem"; do
        quiet "A certificate is invalid or expires within an hour." \
            openssl x509 -in "$path" -checkend 3600 -noout
    done
    log "Found ${#routes[@]} WS/gRPC routes and ${#xhttp[@]} XHTTP routes. Keeping $extra_count other inbounds unchanged."
}

# Validate the package's incoming policy. Do not flush, disable or re-enable UFW.
check_firewall() {
    local result
    local -a internal=(7443 9443 "$panel_port" "$sub_port" "$mtr_backend_port" "${managed_tcp_ports[@]}")
    command -v ufw >/dev/null || die "UFW was not found. Check how the internal ports are protected."
    LC_ALL=C ufw status verbose >"$stage/ufw" || die 'Could not read the UFW policy.'
    grep -qx 'Status: active' "$stage/ufw" &&
        grep -Eq '^Default: (deny|reject) \(incoming\)' "$stage/ufw" ||
        die "UFW must be active and deny incoming connections by default."
    if { [[ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 ]] && grep -qx 0 /proc/sys/net/ipv6/conf/all/disable_ipv6; } ||
       { [[ -r /proc/net/if_inet6 ]] && grep -q . /proc/net/if_inet6; }; then
        grep -Eq '^IPV6=yes[[:space:]]*$' /etc/default/ufw || die 'Check IPv6 filtering in UFW.'
    fi

    # Inspect the destination column only. A source port or a comment can also
    # contain numbers. LIMIT still permits traffic. Never echo the original rules.
    result=$(awk -v ports="${internal[*]}" '
        BEGIN { split(ports, protected_ports, " ") }
        function address(s) {
            return s == "Anywhere" || s ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/ ||
                   (s ~ /:.*:/ && s ~ /^[0-9a-fA-F:.]+(\/[0-9]+)?$/)
        }
        function check_ports(spec, proto,    n,i,j,part,bounds,low,high) {
            n = split(spec, part, ",")
            for (i = 1; i <= n; i++) {
                if (part[i] !~ /^[0-9]+([:-][0-9]+)?$/) { unknown = 1; continue }
                split(part[i], bounds, /[:-]/)
                low = bounds[1] + 0
                high = (2 in bounds) ? bounds[2] + 0 : low
                if (low > high || high > 65535) { unknown = 1; continue }
                if (proto != "tcp" && low <= 443 && high >= 443) udp443 = 1
                if (proto == "udp") continue
                for (j in protected_ports)
                    if (low <= protected_ports[j] && protected_ports[j] <= high) conflict = 1
            }
        }
        {
            sub(/#.*/, "")
            $1 = $1
            if (!match($0, / (ALLOW|LIMIT) IN /)) {
                if ($0 ~ / (ALLOW|LIMIT) / && $0 !~ / (ALLOW|LIMIT) (OUT|FWD) /) unknown = 1
                next
            }
            dest = substr($0, 1, RSTART - 1)
            gsub(/ \(v6\)/, "", dest)
            if (dest ~ / on lo$/) next
            sub(/ on [^ ]+$/, "", dest)
            sub(/ \([^()]*\)$/, "", dest)
            proto = ""
            if (dest ~ /\/(tcp|udp)$/) {
                proto = substr(dest, length(dest) - 2)
                sub(/\/(tcp|udp)$/, "", dest)
            }
            split(dest, fields, " ")
            if (address(fields[1])) sub(/^[^ ]+ ?/, "", dest)
            if (dest == "tcp" || dest == "udp") { proto = dest; dest = "" }
            # An address with no port applies to every port of the protocol.
            check_ports(dest == "" ? "1:65535" : dest, proto)
        }
        END {
            if (udp443) print "udp443"
            if (unknown) print "unknown"
            if (conflict) print "conflict"
        }
    ' "$stage/ufw") || die 'Could not parse UFW status.'
    if [[ $result == *udp443* ]]; then
        log 'WARNING: A UFW rule permits UDP 443. Review whether any service needs it.'
    fi
    if [[ $result == *unknown* ]]; then
        log 'WARNING: Some UFW profiles or permissions could not be resolved. Review their ports and scope manually.'
    fi
    [[ $result != *conflict* ]] ||
        die 'A UFW ALLOW or LIMIT rule covers an internal TCP port. Review its scope.'
    log 'Checked common UFW rules only. This does not verify effective network access.'
}

prepare_nginx() {
    local name
    render_nginx
    for name in "${!src[@]}"; do
        [[ -n ${src[$name]} ]] || continue
        plan_file "${src[$name]}" "${dst[$name]}" 640
    done

    test_nginx_candidate
}

test_nginx_candidate() {
    local file
    # Test the candidate without making it visible to a reload of the live master.
    # Preserve absolute references to package modules, certificates and mime.types.
    cp -a -- "$stage/nginx" "$stage/test"
    # Keep candidate-only log files and the test socket in the private tree.
    sed -i -e "s|unix:$reject_socket|unix:$stage/test/reject.sock|g" \
           -e "s|/var/log/nginx/xui-stream-limits.log|$stage/test/stream-limits.log|g" \
           "$stage/test/streams/stream.conf"
    for file in "$stage/test/sites/$domain" "$stage/test/sites/$reality_domain"; do
        sed -i -e "s|/etc/nginx/snippets/includes.conf|$stage/test/includes.conf|g" \
               -e "s|/etc/nginx/snippets/adguard.conf|$stage/test/adguard.conf|g" "$file"
    done
    sed -e "s|/etc/nginx/sites-enabled/|$stage/test/sites/|g" \
        -e "s|/etc/nginx/stream-enabled/|$stage/test/streams/|g" \
        "$ngx/nginx.conf" >"$stage/test/nginx.conf"
    grep -Fq "$stage/test/sites/*" "$stage/test/nginx.conf" &&
        grep -Fq "$stage/test/streams/*.conf" "$stage/test/nginx.conf" ||
        die "Unrecognized include directives in nginx.conf."
    if ! nginx -t -c "$stage/test/nginx.conf" >"$stage/test.log" 2>&1; then
        sed -nE 's/^.* in [^ ]+:([0-9]+)$/nginx error on line \1 of the proposed configuration/p' "$stage/test.log" >&2
        die "The proposed nginx configuration failed validation. The running nginx configuration is unchanged."
    fi
    log "The proposed configuration passed nginx -t."
}

tcp_listens() {
    local sockets
    sockets=$(ss -H -ltn "sport = :$1") || return 1
    [[ -n $sockets ]]
}

loopback_only() {
    local sockets
    sockets=$(ss -H -ltn "sport = :$1") || return 1
    [[ -n $sockets ]] && awk -v expected="127.0.0.1:$1" '
        $4 != expected { exit 1 }
    ' <<<"$sockets"
}

reject_ready() {
    local sockets
    [[ -S $reject_socket && ! -L $reject_socket ]] || return 1
    sockets=$(ss -H -xlpn) || return 1
    awk -v name="$reject_socket" '/"nginx"/ {
        for (i=1; i<=NF; i++) if ($i==name) ok=1
    } END { exit !ok }' <<<"$sockets"
}

# Require a peer close before a certificate, not a timeout or a local client error.
rejected_tls() {
    local rc=0
    timeout 5 openssl s_client -connect 127.0.0.1:443 "$@" </dev/null >"$stage/reject.log" 2>&1 || rc=$?
    # OpenSSL may report ECONNRESET (104 on Linux) instead of an EOF.
    [[ $rc == 1 || $rc == 104 ]] && grep -Fq 'CONNECTED(' "$stage/reject.log" &&
        grep -Fq 'no peer certificate available' "$stage/reject.log"
}

check_stream() {
    local name status
    reject_ready || die 'The internal nginx rejection socket is not listening.'
    name="unmatched-$(openssl rand -hex 12).invalid"
    rejected_tls -servername "$name" && rejected_tls -noservername ||
        die 'Could not confirm rejection of both unknown and absent TLS server names.'
    if (( reality_enabled )); then
        # A regular HTTPS request verifies the REALITY fallback route and its
        # certificate. Only a configured client can verify authenticated traffic.
        status=$(curl -q --silent --noproxy '*' --max-time 8 --http1.1 --tlsv1.3 \
            --resolve "$reality_domain:443:127.0.0.1" -o /dev/null -w '%{http_code}' \
            "https://$reality_domain/") && [[ $status == 200 || $status == 404 ]] ||
            die 'The local REALITY TLS fallback route did not respond as expected.'
    fi
}

# Use only the server's own loopback and real TLS names. Never request a client ID.
local_status() {
    local port=$1 uri=$2
    curl -q --silent --noproxy '*' --max-time 4 --connect-timeout 2 \
        --resolve "$domain:$port:127.0.0.1" -H "Host: $domain" \
        -D "$stage/probe.headers" -o /dev/null -w '%{http_code}' --config - \
        <<<"url = \"https://$domain:$port/$uri\""
}

check_baseline() {
    local port
    [[ $(local_status "$panel_port" "$panel_path/") =~ ^(200|30[1278])$ ]] ||
        die "Could not reach the current panel with TLS verification enabled."
    [[ $(local_status 443 "$panel_path/") =~ ^(200|30[1278])$ ]] ||
        die "Could not reach the current panel through nginx or verify its TLS certificate."
    sub_baseline=$(local_status "$sub_port" "$sub_path/") &&
        [[ $sub_baseline =~ ^[234][0-9][0-9]$ ]] ||
        die "The current HTTPS subscription server is not responding."
    if (( enabled_xhttp )); then
        [[ -S /dev/shm/uds2023.sock ]] || die "XHTTP is enabled but its socket is missing."
    fi
    for port in "${enabled_tcp_ports[@]}"; do
        if tcp_listens "$port"; then
            active_ports+=("$port")
        else
            die "An enabled Xray TCP inbound is not listening before the upgrade."
        fi
    done
}

# Restore directory ownership separately. Never walk or chown arbitrary web trees.
check_webroot() {
    case $1 in /var/www/html|/var/www/subpage|"$diag"|"$diag/testfiles") ;;
        *) die 'Unknown static content directory.' ;;
    esac
    [[ -d $1 && ! -L $1 && $(realpath -e -- "$1") == "$1" ]] || die 'Invalid static content directory.'
}

prepare_static() {
    local dir file props
    local -a dirs=(/var/www/html "$diag" "$diag/testfiles")
    local -a files=(/var/www/html/index.html "$diag/speedtest.js" "$diag/speedtest_worker.js")
    # Native profiles and their DNS and routing rules live in the panel database.
    if (( !native_clash )); then
        dirs+=(/var/www/subpage)
        files+=(/var/www/subpage/clash.yaml.tpl)
    fi
    : >"$stage/dirs"
    for dir in "${dirs[@]}"; do
        check_webroot "$dir"
        props=$(stat -c '%u %g %a' -- "$dir")
        if [[ $props != '0 0 755' ]]; then
            printf '%s %s\n' "$props" "$dir" >>"$stage/dirs"
        fi
    done
    # Stage only small known files. Do not copy 1 GB of speed-test data.
    for file in "${files[@]}"; do
        plain "$file"
        [[ -s $file && $(stat -c '%s' -- "$file") -lt 16777216 ]] || die 'Check the sizes of the static files.'
        cp -- "$file" "$stage/static-${file##*/}"
        plan_file "$file" "$stage/static-${file##*/}" 644
    done
    if (( !native_clash )); then
        grep -Fq "https://$domain/$sub_path/" "$stage/static-clash.yaml.tpl" ||
            die 'The installed Clash template does not match the subscription URL.'
    fi
}

secure_dirs() {
    local uid gid mode dir
    while read -r uid gid mode dir; do
        check_webroot "$dir"
        chown --no-dereference 0:0 -- "$dir"
        chmod 755 -- "$dir"
    done <"$1"
}

revert_dirs() {
    local uid gid mode dir
    # Return child directories to their owners before their parents.
    tac "$1" >"$stage/reverse"
    while read -r uid gid mode dir; do
        check_webroot "$dir"
        [[ $uid =~ ^[0-9]+$ && $gid =~ ^[0-9]+$ && $mode =~ ^[0-7]{3,4}$ ]] ||
            die 'Invalid directory attributes in the backup.'
        chown --no-dereference "$uid:$gid" -- "$dir"
        chmod "$mode" -- "$dir"
    done <"$stage/reverse"
}

plan_release() {
    local file target dropin
    stage_release
    for file in x-ui x-ui.sh "bin/xray-linux-$arch" "bin/mtg-linux-$arch"; do
        plan_file "$app/$file" "$stage/x-ui/$file" 755
    done
    # Keep geodata managed by the operator. Supply only missing default files.
    for file in "$stage"/x-ui/bin/*.dat; do
        target="$app/bin/${file##*/}"
        if [[ ! -e $target ]]; then
            plan_file "$target" "$file" 644
        fi
    done
    plan_file /usr/bin/x-ui "$stage/x-ui/x-ui.sh" 755
    plan_file "$app/x-ui.service.debian" "$stage/x-ui/x-ui.service.debian" 644
    plan_file "$units/x-ui.service" "$stage/x-ui/x-ui.service.debian" 644
    # The packaged unit grants the default writable directories.
    # Preserve /etc/default/x-ui and every local administrator override.
    dropin="$units/x-ui.service.d/10-xui-sandbox.conf"
    if [[ ! -e $dropin ]]; then
        printf '%s\n' '[Service]' 'SystemCallFilter=@system-service' 'SystemCallErrorNumber=EPERM' >"$stage/sandbox"
        plan_file "$dropin" "$stage/sandbox" 644
    fi
}

render_diagnostics() {
    local html=$1 backend=$2 checksum
    plain "$html"
    plain "$backend"
    # Preserve the installed domain, original IP, logo and all download links.
    # The independent diag cookie is retired. All assets live below the panel cookie Path.
    sed -E "s|/net-[A-Za-z0-9]+/|/$panel_path/diag/|g" "$html" >"$stage/page"
    grep -Fq "/$panel_path/diag/api/mtr" "$stage/page" &&
        grep -Fq "/$panel_path/diag/testfiles/" "$stage/page" ||
        die "Could not identify the relative links on the diagnostics page."
    if grep -Fq "count=1&detect_only=1" "$stage/page"; then
        sed -i "/^[(]async function detectIP() {/,/^})();$/c\\
(async function detectIP() {\\
  try {\\
    const r = await fetch('/$panel_path/diag/api/st/getip');\\
    if (r.ok) document.getElementById('client-ip').textContent = await r.text();\\
  } catch {}\\
})();" "$stage/page"
        if grep -Fq 'detect_only=1' "$stage/page" || ! grep -Fq 'async function runMtr()' "$stage/page"; then
            die "Could not safely update the diagnostics page."
        fi
    fi

    # Text edits to the installed MTR service only for the exact upstream asset.
    # Never fetch or execute a helper from a moving Git branch.
    checksum=$(sha256sum <"$backend")
    if [[ ${checksum%% *} == eaa4efa88a9447b80369ce50a86d8e105ebc06335a9706cb6251fe0ea06f7a0f ]]; then
        sed -E \
            -e 's/ or parsed\.path\.endswith\("[^"]+"\)//g' \
            -e 's/\[0-9\]\{1,2\}/[0-9]{1,3}/g' \
            -e 's/1-2 digit/1-3 digit/g' \
            -e 's/if addr.is_reserved:/if addr.is_reserved or not addr.is_global:/' \
            -e '/log\.info\("MTR request from/d' -e '/log\.info\("Running mtr:/d' \
            -e 's/except \(ValueError, json.JSONDecodeError\)/except (ValueError, json.JSONDecodeError, AttributeError)/' \
            -e 's/if content_length > 200:/if not 0 <= content_length <= 200:/' \
            -e 's/mtr exited \{result.returncode\}: \{error\[:500\]\}/mtr exited {result.returncode}/' \
            "$backend" >"$stage/helper"
        if (( native_clash )); then
            # The verified upstream helper bundles a legacy YAML handler.
            # On native installations keep the worker limited to diagnostics.
            sed -i '/Clash subscription generator/,/^            return$/d' "$stage/helper"
        fi
    elif ! grep -Fq '[0-9]{1,3}' "$backend"; then
        log 'The local MTR backend differs from the expected version. Its code remains unchanged.'
    fi
}

prepare_diagnostics() {
    render_diagnostics "$diag/index.html" "$helper"
    plan_file "$diag/index.html" "$stage/page" 644
    if [[ -f $stage/helper ]]; then plan_file "$helper" "$stage/helper" 755; fi
}

read_cron() {
    local output=$1
    if ! crontab -l >"$output" 2>"$stage/cron.err"; then
        grep -q '^no crontab for ' "$stage/cron.err" || die "Could not read the crontab."
        : >"$output"
    fi
}

prepare_deploy_hook() {
    local hup='/usr/bin/systemctl kill --kill-who=main --signal=HUP x-ui.service'
    # Certbot runs deploy hooks after successful issuance, once per certificate.
    # This applies to both the webroot checks and the system Certbot timer.
    cat >"$stage/deploy" <<EOF
#!/bin/bash
set -eu
case \${RENEWED_LINEAGE:-} in
    /etc/letsencrypt/live/$domain|/etc/letsencrypt/live/$reality_domain) ;;
    *) exit 0 ;;
esac
/usr/sbin/nginx -t
/usr/bin/systemctl reload nginx
EOF
    # Recognize the previous updater hook without overwriting local edits.
    { cat "$stage/deploy"; printf '%s\n' "$hup"; } >"$stage/deploy.previous"
    cat >>"$stage/deploy" <<EOF
# Follow the panel and subscription certificate symlinks after renewal.
# On 3x-ui v3.12.0 HUP refreshes these two HTTPS servers without restarting Xray.
if [[ "\$RENEWED_LINEAGE/fullchain.pem" -ef "$web_cert" ||
      "\$RENEWED_LINEAGE/fullchain.pem" -ef "$sub_cert" ]]; then
    $hup
fi
EOF
    if [[ -e $deploy_hook ]]; then
        plain "$deploy_hook"
        if ! cmp -s "$deploy_hook" "$stage/deploy" && ! cmp -s "$deploy_hook" "$stage/deploy.previous"; then
            die 'A different 3x-ui deploy hook already exists.'
        fi
    fi
    plan_file "$deploy_hook" "$stage/deploy" 750
}

append_renewal_jobs() {
    local d check
    for d in "$domain" "$reality_domain"; do
        check="23 3,15 * * * /usr/bin/flock -w 600 /run/3x-ui-pro-update.lock /usr/bin/certbot renew --quiet --cert-name $d --webroot -w /var/www/html"
        if ! grep -Fxq "$check" "$stage/cron.after"; then
            printf '%s\n' "$check" >>"$stage/cron.after"
        fi
    done
}

prepare_cron() {
    local daily monthly d
    cron_change=0
    # Update a previously installed hook even if the old cron jobs are gone.
    if [[ -e $deploy_hook ]]; then prepare_deploy_hook; fi
    if ! command -v crontab >/dev/null; then
        log 'The crontab command is unavailable. Check automatic certificate renewal separately.'
        return 0
    fi
    read_cron "$stage/cron.before"
    # Match the original installer entries for removal only. Never schedule a restart.
    daily='@daily   x-ui restart > /dev/null 2>&1 && nginx -s reload'
    monthly='@monthly certbot renew --non-interactive --pre-hook "systemctl stop nginx" --post-hook "systemctl start nginx" > /dev/null 2>&1'
    if ! grep -Fxq -e "$daily" -e "$monthly" "$stage/cron.before"; then
        return 0
    fi
    awk -v daily="$daily" -v monthly="$monthly" '$0 != daily && $0 != monthly' \
        "$stage/cron.before" >"$stage/cron.after"
    if grep -Fxq "$daily" "$stage/cron.before"; then
        log 'The daily x-ui restart and nginx reload will be removed.'
    fi
    if grep -Fxq "$monthly" "$stage/cron.before"; then
        [[ -x /usr/bin/certbot && -d ${deploy_hook%/*} ]] || die "Certbot or its deploy hooks directory is missing."
        for d in "$domain" "$reality_domain"; do
            [[ -f /etc/letsencrypt/renewal/$d.conf ]] || die "Could not find the Certbot renewal configuration."
        done
        # The old monthly job was global. Do not remove coverage for other lineages.
        for d in /etc/letsencrypt/renewal/*.conf; do
            if [[ $d != "/etc/letsencrypt/renewal/$domain.conf" &&
                  $d != "/etc/letsencrypt/renewal/$reality_domain.conf" ]]; then
                die "Additional Certbot certificates found. Review their renewal settings before upgrading."
            fi
        done
        if [[ ! -e $deploy_hook ]]; then prepare_deploy_hook; fi
        # The installer used standalone validation. Use webroot so nginx keeps port 80.
        append_renewal_jobs
        log 'Replacing the monthly nginx shutdown with Certbot webroot checks. Only renewed certificates trigger the deploy hook.'
    fi
    cron_change=1
}

# Record only paths this version can write. No execution of saved shell state.
check_target() {
    local path=$1
    [[ $path =~ ^/[a-zA-Z0-9._/-]+$ && $path != *..* && $path != *//* &&
       $(realpath -m -- "$path") == "$path" ]] || die 'Invalid restore path.'
    case "$path" in
        "$app/x-ui"|"$app/x-ui.sh"|"$app/x-ui.service.debian"|/usr/bin/x-ui|\
        "$app"/bin/xray-linux-amd64|"$app"/bin/mtg-linux-amd64|\
        "$app"/bin/xray-linux-arm64|"$app"/bin/mtg-linux-arm64|"$app"/bin/*.dat|"$app/bin/config.json"|\
        "$units/x-ui.service"|"$units/x-ui.service.d/10-xui-sandbox.conf"|\
        "$ngx"/sites-available/*|"$ngx"/snippets/includes.conf|"$ngx"/snippets/adguard.conf|\
        "$ngx/stream-enabled/stream.conf"|"$helper"|"$diag/index.html"|"$deploy_hook"|\
        "$diag/speedtest.js"|"$diag/speedtest_worker.js"|/var/www/subpage/clash.yaml.tpl|/var/www/html/index.html) ;;
        *) die 'The path is not on the list of files managed by this upgrade.' ;;
    esac
    if [[ -e $path || -L $path ]]; then plain "$path"; fi
}

ensure_space() {
    local path=$1 size=$2 free
    free=$(df -Pk -- "$path" | awk 'END {print $4}')
    [[ $free =~ ^[0-9]+$ && $free -gt $size ]] || die "Insufficient free space on the filesystem containing $path."
}

# Migration backup and recovery
backup_files() {
    local path base
    local -a targets=("${!changes[@]}")
    if [[ ! -e $vault ]]; then install -d -m 700 -- "$vault"; fi
    private_dir "$vault"
    base=$(date -u +%Y%m%dT%H%M%SZ)
    backup=$(mktemp -d -- "$vault/$base-XXXXXXXX")
    private_dir "$backup"
    ensure_space "$vault" "$((524288 + db_kb * 2))"
    ensure_space "$app" 262144
    ensure_space /etc/x-ui "$((65536 + db_kb * 2))"
    mkdir "$backup/files"
    if (( renewal_only )); then
        : >"$backup/renewal-only"
    else
        targets+=("$app/bin/config.json")
    fi
    : >"$backup/paths"
    for path in "${targets[@]}"; do
        check_target "$path"
        if [[ -f $path ]]; then
            mkdir -p -- "$backup/files${path%/*}"
            cp -p -- "$path" "$backup/files$path"
            printf 'file %s\n' "$path" >>"$backup/paths"
        else
            printf 'absent %s\n' "$path" >>"$backup/paths"
        fi
    done
    if [[ ! -d $units/x-ui.service.d ]]; then : >"$backup/new-dir"; fi
    cp "$stage/dirs" "$backup/dirs"
    if (( cron_change )); then cp "$stage"/cron.{before,after} "$backup/"; fi
    # Hash the large files while the old panel is still serving requests.
    (cd "$backup" && find . -type f ! -name partial -print0 | sort -z | xargs -0 sha256sum > partial)
    (cd "$backup" && sha256sum -c --strict --status partial) || die 'Could not verify the backed-up files.'
    log "Saving the backup in $backup."
}

stop_panel() {
    systemctl stop x-ui
    [[ $(systemctl show -p MainPID --value x-ui) == 0 ]] || die 'Could not stop the panel.'
}

snapshot_db() {
    local snapshot="$backup/x-ui.db"
    if (( !renewal_only )); then
        log 'Stopping the panel to take a consistent database snapshot.'
        # Until the backup is complete, recovery can only restart the old panel.
        recovery_action=restart_panel
        stop_panel
    fi
    # .backup reads committed WAL data too. The snapshot is a separate SQLite file.
    sqlite3 -batch -bail -init /dev/null -readonly "$db" ".backup '$snapshot'"
    chmod 600 "$snapshot"
    db_identity "$snapshot" "$backup/before.id"
    cmp -s "$backup/before.id" "$stage/initial.id" ||
        die 'Settings or user records changed during preparation. Run the check again.'
    (cd "$backup" && sha256sum x-ui.db before.id >> partial && mv -T partial SHA256SUMS)
    sync -f "$backup"
    printf '%s\n' "${backup##*/}" >"$marker"
    sync -f "$marker"
    recovery_action=restore_backup
}

verify_backup() {
    local kind path
    private_dir "$vault"
    private_dir "$backup"
    plain "$backup/SHA256SUMS"
    grep -Eq '^[0-9a-f]{64}  x-ui\.db$' "$backup/SHA256SUMS" &&
        grep -Eq '^[0-9a-f]{64}  before\.id$' "$backup/SHA256SUMS" ||
        die 'The database backup is incomplete. Restore canceled.'
    (cd "$backup" && sha256sum -c --strict --status SHA256SUMS) || die 'Backup checksum mismatch.'
    renewal_only=0
    if grep -Eq '^[0-9a-f]{64}  \./renewal-only$' "$backup/SHA256SUMS"; then
        renewal_only=1
    fi
    [[ -f $backup/paths && -s $backup/before.id ]] || die 'The backup is incomplete.'
    [[ -s $backup/paths || ( $renewal_only == 1 && -f $backup/cron.before ) ]] ||
        die 'The backup contains no changes to restore.'
    while read -r kind path; do
        check_target "$path"
        [[ $renewal_only == 0 || $path == "$deploy_hook" ]] || die 'Invalid renewal-only backup.'
        case $kind in
            file) plain "$backup/files$path" ;;
            absent) ;;
            *) die 'Invalid entry in the backup file list.' ;;
        esac
    done <"$backup/paths"
    # Never open the sealed snapshot itself. SQLite may create WAL sidecars.
    cp "$backup/x-ui.db" "$stage/verify.db"
    db_identity "$stage/verify.db" "$stage/verified.id"
    cmp -s "$stage/verified.id" "$backup/before.id" || die 'Could not verify the database backup.'
}

restore_cron() {
    if [[ ! -f $backup/cron.before ]]; then return 0; fi
    read_cron "$stage/cron.current"
    if cmp -s "$backup/cron.after" "$stage/cron.current"; then
        crontab "$backup/cron.before"
    elif ! cmp -s "$backup/cron.before" "$stage/cron.current"; then
        log 'WARNING: The crontab was modified separately. Review it manually. The original is saved in cron.before.'
    fi
}

restore_files() {
    local kind path
    while read -r kind path; do
        if [[ $kind == file ]]; then
            put_file "$backup/files$path" "$path"
        else
            rm -f -- "$path"
        fi
    done <"$backup/paths"
}

check_addon_state() {
    local dir
    for dir in "$tg_vault" "$clash_vault" /var/backups/3x-ui-pro-watchdog; do
        if [[ -e $dir/current || -L $dir/current ]]; then
            die "A full database replacement or migration would invalidate an active add-on snapshot. Review $dir/current first."
        fi
    done
}

restore() {
    local rescue path suffix
    verify_backup
    if (( renewal_only )); then
        restore_files
        restore_cron
        rm -f -- "$marker"
        log 'Restored renewal settings without replacing the live database or restarting services.'
        return 0
    fi
    if [[ $action == rollback ]]; then check_addon_state; fi
    rescue=$(mktemp -d -- "$vault/rescue.XXXXXXXX")
    log "Rolling back to ${backup##*/}. Saving the current database in $rescue."
    printf '%s\n' "${backup##*/}" >"$marker"
    stop_panel
    # Preserve the DB and its sidecars as a set, including a failed migration.
    for suffix in '' -wal -shm -journal; do
        path=$db$suffix
        if [[ -e $path || -L $path ]]; then
            plain "$path"
            cp -p -- "$path" "$rescue/"
        fi
    done
    sync -f "$rescue"
    secure_dirs "$backup/dirs"
    restore_files
    if [[ -f $backup/new-dir && -d $units/x-ui.service.d ]]; then
        rmdir -- "$units/x-ui.service.d" 2>/dev/null || log 'Kept the nonempty systemd drop-in directory.'
    fi
    revert_dirs "$backup/dirs"
    rm -f -- "$db-wal" "$db-shm" "$db-journal"
    put_file "$backup/x-ui.db" "$db" 600
    systemctl daemon-reload
    systemctl reset-failed x-ui mtr-backend nginx 2>/dev/null || true
    systemctl start x-ui
    systemctl restart mtr-backend
    quiet 'Check the original nginx configuration.' nginx -t
    systemctl restart nginx
    restore_cron
    sleep 2
    for path in x-ui nginx mtr-backend; do
        systemctl is-active --quiet "$path" || die "Service $path is not running after rollback."
    done
    db_identity "$db" "$stage/returned.id"
    compare_identity "$backup/before.id" "$stage/returned.id"
    rm -f -- "$marker"
    log 'Files and database restored. Service status and database records verified.'
}

cleanup() {
    local rc=$? result=0
    trap - EXIT
    trap '' HUP INT TERM
    set +e
    if [[ -n $tmp_file ]]; then rm -f -- "$tmp_file"; fi
    if [[ $recovery_action == restart_panel ]]; then
        systemctl start x-ui || result=$?
        if (( result == 0 )); then rm -f -- "$marker"; fi
    elif [[ $recovery_action == restore_backup ]]; then
        # A standalone subshell is deliberate. An 'if restore' disables errexit
        # inside every function in the call chain.
        (set -Eeuo pipefail; restore)
        result=$?
    fi
    if (( result != 0 )) || [[ -e $marker && $action == rollback && $rc != 0 ]]; then
        log "Restore incomplete. Check the services and the backup at $backup. Keep the staging directory at $stage."
        exit 1
    fi
    if [[ $stage =~ ^/var/lib/3x-ui-pro-update\.[A-Za-z0-9]{8}$ ]]; then
        rm -rf -- "$stage"
    fi
    exit "$rc"
}

# Activation checks
check_cron_unchanged() {
    if (( cron_change )); then
        read_cron "$stage/cron.current"
        cmp -s "$stage/cron.before" "$stage/cron.current" ||
            die 'The crontab changed during preparation.'
    fi
}

mtr_ready() {
    curl -q --silent --fail --noproxy '*' --max-time 2 \
        "http://127.0.0.1:$mtr_backend_port/health" | jq -e '.ok == true' >/dev/null 2>&1
}

backends_ready() {
    local port
    systemctl is-active --quiet x-ui || return 1
    for port in "$panel_port" "$sub_port" "$mtr_backend_port" "${active_ports[@]}"; do
        loopback_only "$port" || return 1
    done
    if (( enabled_xhttp )); then [[ -S /dev/shm/uds2023.sock ]] || return 1; fi
    [[ $(local_status "$panel_port" "$panel_path/") =~ ^(200|30[1278])$ ]] || return 1
    backend_status=$(local_status "$sub_port" "$sub_path/") || return 1
    [[ $backend_status =~ ^[234][0-9][0-9]$ ]] || return 1
    mtr_ready
}

frontend_ready() {
    systemctl is-active --quiet nginx || return 1
    loopback_only 7443 && loopback_only 9443 && reject_ready || return 1
    [[ $(local_status 443 "$panel_path/") =~ ^(200|30[1278])$ ]] || return 1
    [[ $(local_status 443 "$sub_path/") == "$backend_status" ]] || return 1
    # This header is set only by the subscription locations, even on a 404
    # without a client ID. A generic 404 from the cover site must not pass.
    grep -Eiq '^cache-control: private, no-store[[:space:]]*$' "$stage/probe.headers" || return 1
    [[ $(local_status 443 "$panel_path/diag/api/st/getip") =~ ^40[13]$ ]] || return 1
    [[ $(local_status 443 "$panel_path/diag/") == 302 ]]
}

check_clash() {
    local token path status
    token=$(openssl rand -hex 12)
    if (( native_clash )); then
        check_native_clash_settings "$db"
        # A fresh database has no clients. A registered subscription handler
        # returns 404 with its no-cache headers for an unknown ID. Require the
        # native nginx location too. Test real nodes separately with --verify.
        for path in "mihomo/$token" "$sub_path/$token" "$sub_path/$token?provider=1"; do
            status=$(curl -q --silent --noproxy '*' --max-time 5 --resolve "$domain:443:127.0.0.1" \
                -A 'Clash' -D "$stage/probe.headers" -o /dev/null -w '%{http_code}' --config - \
                <<<"url = \"https://$domain/$path\"") &&
                [[ $status == 404 ]] &&
                grep -Eiq '^(pragma: no-cache|expires: 0)[[:space:]]*$' "$stage/probe.headers" &&
                grep -Eiq '^vary: User-Agent, Accept[[:space:]]*$' "$stage/probe.headers" ||
                die 'Could not verify the native subscription routes through local nginx.'
        done
        return
    fi
    # Legacy installations serve the provider template even for a placeholder.
    curl -q --silent --fail --noproxy '*' --max-time 5 --resolve "$domain:443:127.0.0.1" \
        -A 'Clash' -o "$stage/clash.yaml" --config - \
        <<<"url = \"https://$domain/$sub_path/$token\"" &&
        grep -Fq "https://$domain/$sub_path/$token?provider=1" "$stage/clash.yaml" ||
        die 'Could not retrieve the Clash template through local nginx.'
}

wait_ready() {
    local check=$1 message=$2 until=$((SECONDS + 45))
    while ! "$check"; do
        (( SECONDS < until )) || die "$message"
        sleep 1
    done
}

classify_changes() {
    # A previous upgrade may have installed the old deploy hook. Updating only
    # that hook or the installer cron entries needs no service interruption.
    if [[ $current_version == "$TARGET_VERSION" && ! -s $stage/dirs && $bind_change == 0 ]] &&
       { (( ${#changes[@]} == 0 )) ||
         [[ ${#changes[@]} == 1 && -n ${changes[$deploy_hook]+set} ]]; }; then
        renewal_only=1
    fi
    if (( !renewal_only )); then check_addon_state; fi
}

apply_cron_changes() {
    check_cron_unchanged
    if (( cron_change )); then
        crontab "$stage/cron.after"
    fi
}

apply_renewal_changes() {
    if [[ -n ${changes[$deploy_hook]+set} ]]; then
        put_file "$stage/deploy" "$deploy_hook" 750
    fi
    apply_cron_changes
}

apply_listener_changes() {
    check_public_hosts "$db"
    write_bindings "$db"
    db_identity "$db" "$stage/bound.id"
    cmp -s "$stage/expected.id" "$stage/bound.id" ||
        die 'The listener changes differ from the verified plan.'
}

deploy_migration_files() {
    local path
    if [[ -f $backup/new-dir ]]; then
        install -d -m 755 "$units/x-ui.service.d"
    fi
    secure_dirs "$stage/dirs"
    for path in "${!changes[@]}"; do
        put_file "${changes[$path]}" "$path" "${modes[$path]}"
    done
    quiet 'The installed nginx configuration failed validation.' nginx -t
}

restart_services() {
    systemctl daemon-reload
    if [[ -n ${changes[$helper]+set} ]]; then
        systemctl restart mtr-backend
    fi

    # A reload cannot reliably change a wildcard listen to loopback on the same port.
    systemctl restart nginx
    # The release handles schema migrations after the binding changes.
    systemctl start x-ui
}

verify_migration() {
    wait_ready backends_ready 'The panel, subscription server, Xray or diagnostics service is not ready after the upgrade.'
    wait_ready frontend_ready 'Could not verify nginx, subscriptions or the restriction on anonymous access to diagnostics.'
    check_stream
    check_clash
    db_identity "$db" "$stage/after.id"
    compare_identity "$stage/expected.id" "$stage/after.id"
    check_public_hosts "$db"
}

apply_migration() {
    check_cron_unchanged
    backup_files
    snapshot_db

    if (( renewal_only )); then
        apply_renewal_changes
    else
        if (( bind_change )); then
            apply_listener_changes
        fi
        deploy_migration_files
        restart_services
        verify_migration
        apply_cron_changes
        sleep 2
        backends_ready && frontend_ready || die 'The services failed the follow-up check.'
    fi

    rm -f -- "$marker"
    recovery_action=none
    if (( renewal_only )); then
        log 'Updated renewal settings without restarting services.'
    else
        log "Installed 3x-ui v$TARGET_VERSION. The backup is in $backup."
    fi
    log "Manual rollback command: sudo bash x-ui-migrate.sh --rollback ${backup##*/}"
}

# Command dispatch
prepare_run() {
    local pending
    (( EUID == 0 )) || die 'Root privileges are required.'
    [[ ! -L $marker && ! -L /run/3x-ui-pro-update.lock ]] ||
        die 'Unexpected symbolic link for the upgrade marker or lock file.'
    exec 9>/run/3x-ui-pro-update.lock
    flock -n 9 || die 'Another upgrade or certificate renewal is in progress.'
    if [[ -e $marker ]]; then
        plain "$marker"
        pending=$(<"$marker")
        [[ $action == rollback && $pending == "$rollback_id" ]] ||
            die "The previous operation did not finish. Check the backup and run the script with --rollback $pending"
    fi

    stage=$(mktemp -d -- /var/lib/3x-ui-pro-update.XXXXXXXX)
    private_dir "$stage"
    export TMPDIR="$stage"
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
}

plan_migration() {
    local path
    check_host
    db_kb=$(( $(stat -c '%s' -- "$db") / 1024 + 1 ))
    ensure_space "$stage" "$((786432 + db_kb * 2))"
    db_identity "$db" "$stage/initial.id"
    awk '
        { counts[$1]++ }
        END {
            printf "Found %d users, %d clients, %d inbounds and %d hosts.\n",
                counts["users"], counts["clients"], counts["inbounds"], counts["hosts"]
        }
    ' "$stage/initial.id" >&2

    read_layout
    check_xray_template
    check_firewall
    check_baseline
    plan_bindings
    mtr_ready || die 'The diagnostics backend is not responding.'

    prepare_nginx
    prepare_static
    prepare_diagnostics
    prepare_cron
    if [[ $action == apply || -n $local_archive ]]; then
        plan_release
    else
        log 'The release archive is verified when you use --apply or --archive.'
    fi

    for path in "${!changes[@]}"; do
        check_target "$path"
    done
    classify_changes
    log "Pending file updates: ${#changes[@]}. Crontab change: $cron_change. Loopback change: $bind_change."
}

main() {
    parse_arguments "$@"
    prepare_run

    if [[ $action == rollback ]]; then
        backup="$vault/$rollback_id"
        restore
        return 0
    fi

    plan_migration
    if [[ $action == check ]]; then
        log 'Check complete. No live files were replaced and no services were restarted.'
    elif (( ${#changes[@]} == 0 && !cron_change && !bind_change )) && [[ ! -s $stage/dirs ]]; then
        backends_ready && frontend_ready || die 'The availability check failed.'
        check_stream
        check_clash
        log 'The files already match the release and configuration. No restart is required.'
    else
        apply_migration
    fi
}

main "$@"
