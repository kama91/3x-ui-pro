#!/usr/bin/env bash
# Two-domain installation, reinstallation and managed nginx routes.
set +x
set -Eeuo pipefail
shopt -s inherit_errexit
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
unset CDPATH ENV BASH_ENV XUI_DB_DSN XUI_DB_FOLDER XUI_DB_TYPE XUI_MAIN_FOLDER XUI_BIN_FOLDER XUI_PORT
cd /

# Managed files and recovery paths
readonly GITHUB_RAW=https://raw.githubusercontent.com/kama91/3x-ui-pro/main
readonly db=/etc/x-ui/x-ui.db
readonly app=/usr/local/x-ui
readonly units=/etc/systemd/system
readonly ngx=/etc/nginx
readonly diag=/var/www/diagnostics
readonly cover_root=/var/www/html/3x-ui-pro
readonly helper=/usr/local/lib/3x-ui-pro/mtr-backend.py
readonly deploy_hook=/etc/letsencrypt/renewal-hooks/deploy/90-3x-ui-pro
readonly reject_socket=/run/3x-ui-pro-reject.sock
readonly agent_regex='(?i)(clash|mihomo|rabbit-hole|stash|surfboard)'
readonly credentials=/root/3x-ui-pro-credentials
readonly tuning=/etc/sysctl.d/90-3x-ui-pro.conf
readonly backup_root=/var/backups

# Command-line options and installation choices
requested_version=latest local_archive=''
packages=y uninstall=n sync_routes=0
domain='' reality_domain=''
reinstall=0 old_domain='' old_reality_domain=''
keep_db=0 db_selected=0

# File and service state for the EXIT trap
stage='' previous='' tmp_file=''
rollback_scope=none save_previous=0 cron_pending=0
declare -a targets=()
declare -A was_active=() was_enabled=()
declare -A changes=() modes=()
firewall_pending=0 firewall_enabling=0
firewall_initial='' firewall_backup='' firewall_original='' firewall_expected=''
readonly -a firewall_files=(/etc/default/ufw /etc/ufw/ufw.conf /etc/ufw/{user,user6,after,after6}.rules)

# Panel settings and nginx routes
arch='' panel_address='' country_code='' legacy_diag=''
mtr_backend_port='' panel_port='' sub_port=''
ws_port='' ws_path='' trojan_port='' trojan_path='' xhttp_path=''
bind_change=0 native_clash=1
declare -a managed_tcp_ports=() managed_ids=() routes=() xhttp=()
declare -A src=() dst=()

log() { printf '%s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

step() {
    if [[ -t 2 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
        printf '\n\033[1;36m[%s/6]\033[0m %s\n' "$1" "$2" >&2
    else
        log "[$1/6] $2"
    fi
}

usage() {
    cat <<'HELP'
bash x-ui-install.sh [-subdomain panel.example.com] [-reality_domain reality.example.com]
                     [-install y|n] [-version latest|3.12.0|3.11.0] [--allow-dns-mismatch]
                     [--archive /absolute/path/to/release.tar.gz]
bash x-ui-install.sh --sync-routes
bash x-ui-install.sh -uninstall y

Both installation modes recognize an earlier installation by this script.
Both modes stop Apache and disable its autostart so nginx can use ports 80 and 443.
If a database exists, choose 1 to keep it or 2 to start over with a private backup.
Keeping the database also keeps its domains, paths, accounts and subscriptions.
Native Clash profiles include the panel's nodes and the project's routing rules.
-version defaults to the latest stable release. A verified version also accepts a leading v.
v3.11.0 lacks later fixes. MTProto and watchdog require v3.12.0 or later.
--archive verifies a local copy against the SHA-256 for the selected release and architecture.
--allow-dns-mismatch is accepted for compatibility. DNS lookups never block installation.
--sync-routes updates nginx from local WS/gRPC inbounds on a native installation.
-install n skips package installation. A new database requires sqlite3 and htpasswd (apache2-utils).
nginx log rotation requires logrotate and keeps 14 days of logs.
Assets and certificates still require Internet access.
-ONLY_CF_IP_ALLOW n is accepted for compatibility. Cloudflare-only access is unsupported.
-uninstall y deletes the managed panel, database, nginx routes and site files.
HELP
}

parse_arguments() {
    local count=$#
    while (( $# )); do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            --allow-dns-mismatch) shift; continue ;;
            --sync-routes)
                (( count == 1 )) || die 'Run --sync-routes separately.'
                sync_routes=1
                return
                ;;
        esac
        (( $# >= 2 )) && [[ -n $2 ]] || die "Missing value for $1."
        case "$1" in
            -subdomain) domain=${2,,} ;;
            -reality_domain) reality_domain=${2,,} ;;
            -install) packages=$2 ;;
            -version)
                [[ $2 == latest || $2 =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Invalid release. See --help.'
                requested_version=${2#v}
                ;;
            --archive) local_archive=$2 ;;
            -uninstall) uninstall=$2 ;;
            -ONLY_CF_IP_ALLOW) [[ $2 == n ]] || die 'Cloudflare-only access is unsupported.' ;;
            *) die 'Unknown option. See --help.' ;;
        esac
        shift 2
    done
    [[ $packages =~ ^[yn]$ && $uninstall =~ ^[yn]$ ]] || die 'Expected y or n.'
    [[ $uninstall == n || $count == 2 ]] || die 'Run -uninstall y separately.'
    if [[ -n $local_archive ]]; then
        [[ $local_archive == /* && -s $local_archive && -f $local_archive && ! -L $local_archive ]] ||
            die 'Provide an absolute path to a local 3x-ui archive.'
    fi
}

# File checks and atomic writes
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
    # A reinstall replaces the managed files even for the same release.
    changes[$dest]=$input
    modes[$dest]=$mode
}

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
resolve_install_release() {
    # Explicit pins also work with --archive during a GitHub API outage.
    case "$requested_version/$arch" in
        3.12.0/amd64) RELEASE_SHA256=1ec662ba9339c97e827e8f6ddf6f3487421203dc95151bb587f68399416bafd2 ;;
        3.12.0/arm64) RELEASE_SHA256=0c86dbb958849a92f0c80203267b74055cb1783066fba5570784ab30b82d10c3 ;;
        3.11.0/amd64) RELEASE_SHA256=0ddfa4702f595442e2962acd81addc768fdacaa4ff2672c971a0463dae744916 ;;
        3.11.0/arm64) RELEASE_SHA256=f50b4c30fd919d018f2f4c3d8db53a4ca027503d581328727770afb116a79d90 ;;
        *)
            resolve_release
            [[ $requested_version == latest || $requested_version == "$TARGET_VERSION" ]] ||
                die "Unverified version. Choose latest (v$TARGET_VERSION), v3.12.0 or v3.11.0."
            return
            ;;
    esac
    TARGET_VERSION=$requested_version
    readonly TARGET_VERSION RELEASE_SHA256
    if [[ $TARGET_VERSION == 3.11.0 ]]; then
        log 'WARNING: v3.11.0 lacks later security fixes. MTProto and watchdog require v3.12.0 or later.'
    fi
}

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

plan_release() {
    local -x TAR_OPTIONS=
    local file target dropin archive="$stage/release.tar.gz"
    fetch_release_archive "$archive"
    extract_release_archive "$archive" "$stage"
    verify_release_files "$stage/x-ui"
    rm -f -- "$archive" "$stage/list"
    log "Verified and extracted the 3x-ui v$TARGET_VERSION archive ($arch)."

    for file in x-ui x-ui.sh "bin/xray-linux-$arch" "bin/mtg-linux-$arch"; do
        plan_file "$app/$file" "$stage/x-ui/$file" 755
    done
    # Keep operator-managed geodata when retaining the existing database.
    for file in "$stage"/x-ui/bin/*.dat; do
        target="$app/bin/${file##*/}"
        if (( !keep_db )) || [[ ! -e $target ]]; then
            plan_file "$target" "$file" 644
        fi
    done
    plan_file /usr/bin/x-ui "$stage/x-ui/x-ui.sh" 755
    plan_file "$app/x-ui.service.debian" "$stage/x-ui/x-ui.service.debian" 644
    plan_file "$units/x-ui.service" "$stage/x-ui/x-ui.service.debian" 644
    # The packaged unit grants the default writable directories.
    # Preserve /etc/default/x-ui and every local administrator override.
    dropin="$units/x-ui.service.d/10-xui-sandbox.conf"
    if (( !keep_db )) || [[ ! -e $dropin ]]; then
        printf '%s\n' '[Service]' 'SystemCallFilter=@system-service' 'SystemCallErrorNumber=EPERM' >"$stage/sandbox"
        plan_file "$dropin" "$stage/sandbox" 644
    fi
}

# Panel settings and transport validation
read_db() {
    sqlite3 -batch -bail -init /dev/null -readonly -noheader \
        -cmd 'PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; BEGIN;' "$1" 2>/dev/null
}

check_database() {
    local result
    [[ -f $1 && ! -L $1 ]] || die 'Expected a regular 3x-ui database file.'
    result=$(read_db "$1" <<'SQL'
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

valid_domain() {
    local label='[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?'
    [[ ${#1} -le 253 && $1 =~ ^$label(\.$label)+$ && ! ${1##*.} =~ ^[0-9]+$ ]]
}

valid_port() {
    [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 ))
}

read_inventory() {
    # Never split raw database text on shell delimiters. jq validates each
    # projected field first. Secrets in stream_settings stay inside this pipe.
    read_db "$1" <<'SQL' | project_inventory
SELECT json_object('key',key,'value',value) FROM settings
WHERE key IN ('webBasePath','webPort','webDomain','webListen','webCertFile','webKeyFile',
              'subPath','subJsonPath','subPort','subURI','subDomain','subListen',
              'subCertFile','subKeyFile','subEnable','subJsonEnable');
SELECT json_object('id',id,'port',port,'listen',coalesce(listen,''),'enabled',enable,
                   'protocol',protocol,'tag',tag,'stream',stream_settings,'node',node_id)
FROM inbounds ORDER BY id;
SQL
}

project_inventory() {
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

inspect_database() {
    local kind key value port enabled listen route id
    local -a grpc_names=()
    local -A cfg=() used=([80]=1 [443]=1 [7443]=1 [8443]=1 [9443]=1)

    routes=() xhttp=() managed_tcp_ports=() managed_ids=()
    extra_count=0 bind_change=0 reality_domain='' reality_id=''
    check_database "$1"
    db_inventory=$(read_inventory "$1") || die 'Could not reliably identify the 3x-ui settings and Xray routes.'

    while IFS='|' read -r kind key value listen route id; do
        if [[ $kind == setting ]]; then
            [[ ! ${cfg[$key]+set} ]] || die "Duplicate 3x-ui setting: $key"
            cfg[$key]=$value
            continue
        fi

        port=$key enabled=$value
        case "$kind" in
            extra) (( ++extra_count )); continue ;;
            reality)
                [[ -z $reality_domain ]] && valid_domain "$route" \
                    || die 'Expected a single REALITY domain on the standard inbound.'
                reality_domain=${route,,}
                reality_id=$id
                ;;
            xhttp)
                [[ ${#xhttp[@]} == 0 && $route =~ ^/[A-Za-z0-9_-]{1,255}$ &&
                   $listen =~ ^/dev/shm/uds2023\.sock(,[0-7]{3,4})?$ ]] \
                    || die 'Unsupported XHTTP path or socket.'
                [[ $enabled =~ ^[01]$ ]] || die 'Unknown XHTTP status.'
                xhttp+=("$route /dev/shm/uds2023.sock")
                continue
                ;;
            ws|grpc)
                valid_port "$port" && (( port >= 10000 && port <= 59151 )) ||
                    die 'The WS/gRPC port is outside the range generated by x-ui-install.sh.'
                [[ -z ${used[$port]+present} ]] || die 'Conflicting WS/gRPC port.'
                if [[ $kind == grpc && $route =~ ^g$port-[a-zA-Z0-9_-]{1,255}$ ]]; then
                    grpc_names+=("$route")
                elif [[ ! $route =~ ^/$port/[a-zA-Z0-9_-]{1,255}$ ]]; then
                    die 'Nonstandard WebSocket path or gRPC service name.'
                fi
                used[$port]=1
                if [[ $enabled == 1 ]]; then routes+=("$kind $port $route"); fi
                ;;
            *) die 'Invalid 3x-ui inventory format.' ;;
        esac

        [[ $id =~ ^[1-9][0-9]{0,14}$ && $enabled =~ ^[01]$ &&
           ( -z $listen || $listen == 127.0.0.1 || $listen == 0.0.0.0 || $listen == :: ) ]] \
            || die 'Unsupported address or status for an Xray inbound.'
        managed_ids+=("$id")
        managed_tcp_ports+=("$port")
        if [[ $listen != 127.0.0.1 ]]; then bind_change=1; fi
    done <<< "$db_inventory"

    # Validate panel and subscription ports against the reserved and inbound ports.
    panel_port=${cfg[webPort]-}
    sub_port=${cfg[subPort]-}
    for port in "$panel_port" "$sub_port"; do
        valid_port "$port" && [[ -z ${used[$port]+present} ]] || die 'Invalid or conflicting 3x-ui port.'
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
    valid_domain "$domain" && [[ -n $reality_domain && $domain != "$reality_domain" ]] \
        || die 'Invalid panel or REALITY domain.'
    for value in "${cfg[webDomain]-}" "${cfg[subDomain]-}"; do
        [[ -z $value || ${value,,} == "$domain" ]] || die 'The panel or subscription domain does not match subURI.'
    done
    for listen in "${cfg[webListen]-}" "${cfg[subListen]-}"; do
        case $listen in
            ''|127.0.0.1|0.0.0.0|::) ;;
            *) die 'The panel or subscription listen address is incompatible with local nginx.' ;;
        esac
        if [[ $listen != 127.0.0.1 ]]; then bind_change=1; fi
    done

    web_cert=${cfg[webCertFile]-}
    sub_cert=${cfg[subCertFile]-}
    for value in "$web_cert" "${cfg[webKeyFile]-}" "$sub_cert" "${cfg[subKeyFile]-}"; do
        [[ -z $value ]] || [[ $value =~ ^(/[A-Za-z0-9_.-]+)+$ && ! $value =~ /[.]{1,2}(/|$) ]] \
            || die 'Invalid certificate or key path.'
    done
}

check_public_hosts() {
    local source_db=$1 ids
    ids=$(IFS=,; printf '%s' "${managed_ids[*]}")
    [[ $ids =~ ^[1-9][0-9]*(,[1-9][0-9]*)*$ ]] || die 'Missing managed TCP inbound IDs.'
    if ! read_db "$source_db" <<SQL | jq -se --arg domain "$domain" --arg reality "$reality_domain" \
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


# Native subscriptions and nginx templates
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
    # Allow edits to the routing profile in the panel. Reject missing or duplicate managed keys.
    if ! read_db "$1" <<'SQL' | native_clash_valid
SELECT CASE WHEN count(*)=7 AND count(DISTINCT key)=7 THEN json_group_object(key,value) ELSE '{}' END
FROM settings WHERE key IN ('subClashEnable','subClashPath','subClashURI','subClashRules',
                            'subClashEnableRouting','subClashAutoDetect','subClashUserAgentRegex');
SQL
    then
        die 'The native Clash settings do not match the managed subscription routes.'
    fi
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
    root $cover_root/;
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
    if [[ -n $legacy_diag ]]; then
        printf '    location = %s { return 302 /%s/diag/; }\n' "$legacy_diag" "$panel_path"
    fi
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
    if [[ -n $agh_path ]]; then printf '    include /etc/nginx/snippets/adguard.conf;\n'; fi
    printf '    include /etc/nginx/snippets/includes.conf;\n}\n'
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
    local location sub_proxy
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
    for location in "= /$sub_path" "/$sub_path/"; do
        printf '    location %s {\n%s\n    }\n' "$location" "$sub_proxy"
    done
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
    for location in '= /assets' '^~ /assets/' "= /$json_path" "^~ /$json_path/"; do
        printf '    location %s {\n%s\n    }\n' "$location" "$sub_proxy"
    done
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
    printf '%s\n' '    location / { try_files $uri $uri/ =404; }'
}

render_nginx() {
    local version agh_path='' h2_on='' h2_listen=' http2'
    local section path proxy_headers grpc_headers diag_proxy
    version=$(nginx -v 2>&1)
    if [[ $version =~ nginx/([0-9]+\.[0-9]+\.[0-9]+) ]] && dpkg --compare-versions "${BASH_REMATCH[1]}" ge 1.25.1; then
        h2_on='http2 on;'
        h2_listen=''
    fi
    if (( reinstall )) && [[ -f $ngx/snippets/adguard.conf ]] &&
        grep -Fq 'include /etc/nginx/snippets/adguard.conf;' "$ngx/sites-available/$old_domain" 2>/dev/null; then
        agh_path=installed
    fi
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
    for section in panel reality shared stream http80 maps; do
        "_nginx_$section" >"${dst[$section]}"
    done
    if (( keep_db )) && [[ -f $backup_root/3x-ui-pro-tgproxy/current && -f ${src[stream]} ]]; then
        cp -- "${src[stream]}" "${dst[stream]}"
    fi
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

# Certificate renewal
read_cron() {
    local output=$1
    if ! crontab -l >"$output" 2>"$stage/cron.err"; then
        grep -q '^no crontab for ' "$stage/cron.err" || die "Could not read the crontab."
        : >"$output"
    fi
}

prepare_deploy_hook() {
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
# Follow the panel and subscription certificate symlinks after renewal.
# On 3x-ui v3.12.0 HUP refreshes these two HTTPS servers without restarting Xray.
if [[ "\$RENEWED_LINEAGE/fullchain.pem" -ef "$web_cert" ||
      "\$RENEWED_LINEAGE/fullchain.pem" -ef "$sub_cert" ]]; then
    /usr/bin/systemctl kill --kill-who=main --signal=HUP x-ui.service
fi
EOF
    plan_file "$deploy_hook" "$stage/deploy" 750
}

renewal_jobs() {
    local d
    for d in "$@"; do
        printf '%s\n' "23 3,15 * * * /usr/bin/flock -w 600 /run/3x-ui-pro-update.lock /usr/bin/certbot renew --quiet --cert-name $d --webroot -w /var/www/html"
    done
}

prepare_cron() {
    read_cron "$stage/cron.before"
    renewal_jobs "$domain" "$reality_domain" >"$stage/jobs"
    if (( reinstall )); then renewal_jobs "$old_domain" "$old_reality_domain" >>"$stage/jobs"; fi
    awk 'NR==FNR {job[$0]=1; next} !($0 in job)' "$stage/jobs" "$stage/cron.before" >"$stage/cron.after"
    if [[ $uninstall != y ]]; then renewal_jobs "$domain" "$reality_domain" >>"$stage/cron.after"; fi
}

# Installation inputs
valid_site_name() {
    valid_domain "$1" && [[ $1 != 00-maps.conf && $1 != 80.conf ]]
}

read_domains() {
    local name
    if [[ -z $domain ]]; then read -rp 'Panel domain: ' domain; fi
    if [[ -z $reality_domain ]]; then read -rp 'REALITY domain: ' reality_domain; fi
    domain=${domain,,}
    reality_domain=${reality_domain,,}
    for name in "$domain" "$reality_domain"; do
        valid_site_name "$name" ||
            die 'Enter a valid DNS name without a URL, port or path.'
    done
    [[ $domain != "$reality_domain" ]] || die 'The panel and REALITY domains must differ.'
}

diagnostics_location() {
    # Optional display values only. Neither domain is looked up or sent here.
    local location
    location=$(curl -q --silent --fail --noproxy '*' --proto '=https' --connect-timeout 2 --max-time 4 \
        --max-filesize 4096 'https://ipwho.is/?fields=success,ip,country_code' |
        jq -r 'select(.success == true) | [.ip, .country_code] | @tsv') || location=''
    read -r panel_address country_code <<<"$location"
    [[ $panel_address =~ ^[0-9A-Fa-f:.]+$ ]] || panel_address=$domain
    [[ $country_code =~ ^[A-Z]{2}$ ]] || country_code=''
}

require_absent() {
    local file
    for file in "$@"; do
        [[ ! -e $file && ! -L $file ]] ||
            die "This operation cannot change active recovery or add-on state at $file."
    done
}

nginx_paths() {
    local name
    src[panel]="$ngx/sites-available/$domain"
    src[reality]="$ngx/sites-available/$reality_domain"
    src[maps]="$ngx/sites-available/00-maps.conf"
    src[http80]="$ngx/sites-available/80.conf"
    src[stream]="$ngx/stream-enabled/stream.conf"
    src[shared]="$ngx/snippets/includes.conf"
    for name in panel reality maps http80; do
        dst[$name]="$stage/nginx/sites/${src[$name]##*/}"
    done
    dst[stream]="$stage/nginx/streams/stream.conf"
    dst[shared]="$stage/nginx/includes.conf"
}

# Identify the two domains without opening a possibly incomplete database.
# The HTTP challenge files are installed before either service or the database.
detect_installation() {
    local maps="$ngx/sites-available/00-maps.conf" http="$ngx/sites-available/80.conf"
    local pair='' panel reality
    reinstall=0 old_domain='' old_reality_domain=''
    if [[ -f $ngx/nginx.conf ]] && awk '
        previous == "# 3x-ui-pro stream routing" &&
        $0 == "stream { include /etc/nginx/stream-enabled/*.conf; }" { found=1 }
        { previous=$0 }
        END { exit !found }
    ' "$ngx/nginx.conf"; then
        if [[ -f $maps && ! -L $maps ]]; then
            pair=$(awk '$0 == "map $ssl_server_name $xui_sni {" {
                getline; panel=$1; getline; print panel, $1; exit
            }' "$maps")
        fi
        if [[ -z $pair && -f $http && ! -L $http ]] && grep -Fq 'access.log xui_safe;' "$http"; then
            pair=$(awk '$1=="server_name" && NF==3 {sub(/;$/, "", $3); print $2, $3; exit}' "$http")
        fi
    fi
    # Fall back to the hook and MTR service after an nginx reset.
    if [[ -z $pair && -f $deploy_hook && -f $units/mtr-backend.service ]] &&
        grep -Fxq 'Description=3x-ui-pro MTR diagnostics backend' "$units/mtr-backend.service"; then
        pair=$(sed -nE 's#^    /etc/letsencrypt/live/([^|]+)\|/etc/letsencrypt/live/([^ ]+) \) ;;$#\1 \2#p' "$deploy_hook")
    fi
    read -r panel reality <<<"$pair"
    valid_site_name "$panel" && valid_site_name "$reality" && [[ $panel != "$reality" ]] || return 0
    old_domain=$panel old_reality_domain=$reality
    reinstall=1
    log "Found a previous 3x-ui-pro installation for $old_domain and $old_reality_domain."
}

choose_database() {
    local choice
    keep_db=0 db_selected=0
    [[ -e $db || -L $db ]] || return 0
    plain "$db"
    db_selected=1
    log 'An existing 3x-ui database was found.'
    log '  1) Keep the database, users, subscriptions, settings and domains.'
    log '  2) Start from scratch with a new database and login. Old subscriptions and panel add-ons will stop working.'
    log 'A private backup will be saved before either action.'
    while true; do
        printf 'Database [1/2]: ' >&2
        IFS= read -r choice || die 'No database choice received. The existing installation is unchanged.'
        case "$choice" in
            1) keep_db=1; return ;;
            2) return ;;
            *) log 'Enter 1 to keep the database or 2 to start from scratch.' ;;
        esac
    done
}

remember_services() {
    local service
    for service in "$@"; do
        if systemctl is-active --quiet "$service"; then was_active[$service]=1; fi
        if systemctl is-enabled --quiet "$service" 2>/dev/null; then was_enabled[$service]=1; fi
    done
}

prepare_web_services() {
    # Package installation can start nginx before we deploy its sites.
    remember_services nginx apache2
    if [[ ${was_active[apache2]+set} || ${was_enabled[apache2]+set} ]]; then
        rollback_scope=web
        log 'Stopping Apache and disabling its autostart to free ports 80 and 443 for nginx.'
        systemctl disable --now apache2
    fi
}

install_packages() {
    [[ $packages == y ]] || return 0
    log 'Installing dependencies.'
    (
        umask 022
        export DEBIAN_FRONTEND=noninteractive
        apt-get update
        apt-get install -y --no-upgrade ca-certificates curl jq nginx-full libnginx-mod-stream sqlite3 ufw certbot \
            python3 apache2-utils mtr-tiny openssl cron logrotate iproute2 util-linux procps tar gzip tzdata
    )
}

allocate_ports() {
    local name port attempt listeners
    local -A used=()
    for port in "${panel_port:-}" "${sub_port:-}" "${managed_tcp_ports[@]}"; do
        if [[ -n $port ]]; then used[$port]=1; fi
    done
    for name in "$@"; do
        for ((attempt=0; attempt<100; attempt++)); do
            port=$((10000 + RANDOM % 22000))
            [[ -z ${used[$port]+set} ]] || continue
            listeners=$(ss -H -ltn "sport = :$port")
            [[ -z $listeners ]] || continue
            used[$port]=1
            printf -v "$name" '%s' "$port"
            break
        done
        (( attempt < 100 )) || die 'Could not allocate distinct local ports.'
    done
}

# Numeric-only paths are reserved for transport routes.
random_panel_id() {
    local value=''
    while [[ ${#value} -ne 10 || $value != *[A-Za-z]* ]]; do
        value=$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | cut -c1-10)
    done
    printf '%s' "$value"
}

new_settings() {
    local name
    allocate_ports panel_port sub_port ws_port trojan_port mtr_backend_port
    panel_path=$(random_panel_id)
    config_username=$(random_panel_id)
    config_password=$(openssl rand -hex 18)
    for name in sub_path json_path ws_path trojan_path xhttp_path; do
        printf -v "$name" 'p%s' "$(openssl rand -hex 12)"
        [[ ${!name} =~ ^p[a-f0-9]{24}$ ]] || die 'Could not generate a private path.'
    done
    web_cert="/etc/letsencrypt/live/$domain/fullchain.pem"
    web_key="/etc/letsencrypt/live/$domain/privkey.pem"
    sub_cert=$web_cert
    sub_key=$web_key
    routes=("ws $ws_port /$ws_port/$ws_path" "grpc $trojan_port g$trojan_port-$trojan_path")
    xhttp=("/$xhttp_path /dev/shm/uds2023.sock")
}

existing_settings() {
    local requested_panel=$domain requested_reality=$reality_domain
    inspect_database "$db"
    if [[ ( -n $requested_panel && $domain != "$requested_panel" ) ||
          ( -n $requested_reality && $reality_domain != "$requested_reality" ) ]]; then
        log 'Keeping the domains from the database instead of the command-line domains.'
    fi
    read_domains
    allocate_ports mtr_backend_port
    local site="$ngx/sites-available/$old_domain"
    if [[ -f $site ]]; then
        legacy_diag=$(awk '$1=="location" && $2=="=" && $3 ~ /^\/net-[A-Za-z0-9]+\/$/ {print $3; exit}' "$site")
    fi
    if grep -Fq 'location = /__clash_api {' "$ngx/snippets/includes.conf" 2>/dev/null; then native_clash=0; fi
    log "Keeping the existing panel at $domain and REALITY at $reality_domain."
}

# Fresh inputs are generated alphanumeric strings, numeric ports, validated DNS names
# and Xray keys. Keep them out of external command arguments and SQL text.
write_panel_config() {
    local xray=$1 hash keys private public id
    local -a short_ids=()
    hash=$(htpasswd -niB -C 12 x <<<"$config_password") ||
        die 'Could not hash the panel password. Check the apache2-utils package.'
    hash=${hash#x:}
    [[ $hash =~ ^\$2[aby]\$12\$[./A-Za-z0-9]{53}$ ]] || die 'Could not hash the panel password.'

    keys=$(timeout 30 "$xray" x25519)
    private=$(awk '$1 == "PrivateKey:" {print $2}' <<<"$keys")
    public=$(awk '$1 == "Password" && $2 == "(PublicKey):" {print $3}' <<<"$keys")
    [[ $private =~ ^[A-Za-z0-9_-]{43}$ && $public =~ ^[A-Za-z0-9_-]{43}$ && $private != "$public" ]] ||
        die 'Could not generate the REALITY key pair.'
    for _ in {1..8}; do
        id=$(openssl rand -hex 8)
        short_ids+=("\"$id\"")
    done

    local IFS=,
    cat >"$stage/panel.json" <<EOF
{
  "username": "$config_username", "hash": "$hash", "domain": "$domain", "country": "$country_code",
  "settings": {
    "webPort": "$panel_port", "webListen": "127.0.0.1", "webDomain": "",
    "webBasePath": "/$panel_path/", "webCertFile": "$web_cert", "webKeyFile": "$web_key",
    "subPort": "$sub_port", "subListen": "127.0.0.1", "subDomain": "",
    "subCertFile": "$sub_cert", "subKeyFile": "$sub_key", "subEnable": "true",
    "subPath": "/$sub_path/", "subURI": "https://$domain/$sub_path/",
    "subJsonPath": "/$json_path/", "subJsonURI": "https://$domain/$json_path/",
    "subJsonEnable": "false", "subEnableRouting": "false",
    "subEncrypt": "true", "subUpdates": "12", "subShowInfo": "true", "sessionMaxAge": "60",
    "expireDiff": "0", "trafficDiff": "0", "remarkModel": "-ieo",
    "pageSize": "50", "timeLocation": "Europe/Moscow", "datepicker": "gregorian"
  },
  "inbounds": [
    {"name": "reality", "port": 8443, "protocol": "vless", "stream": {
      "network": "tcp", "security": "reality",
      "realitySettings": {
        "show": false, "xver": 0, "target": "127.0.0.1:9443", "serverNames": ["$reality_domain"],
        "privateKey": "$private", "minClient": "", "maxClient": "", "maxTimediff": 0,
        "shortIds": [${short_ids[*]}],
        "settings": {"publicKey": "$public", "fingerprint": "firefox", "serverName": "", "spiderX": "/"}
      },
      "tcpSettings": {"acceptProxyProtocol": true, "header": {"type": "none"}}
    }},
    {"name": "ws", "port": $ws_port, "protocol": "vless", "stream": {
      "network": "ws", "security": "none", "sockopt": {"trustedXForwardedFor": ["X-Real-IP"]},
      "wsSettings": {"acceptProxyProtocol": false, "path": "/$ws_port/$ws_path", "host": "$domain", "headers": {}}
    }},
    {"name": "xhttp", "port": 0, "protocol": "vless", "stream": {
      "network": "xhttp", "security": "none",
      "xhttpSettings": {
        "path": "/$xhttp_path", "host": "$domain", "headers": {}, "scMaxBufferedPosts": 30,
        "scMaxEachPostBytes": "1000000", "noSSEHeader": false, "xPaddingBytes": "100-1000", "mode": "packet-up"
      },
      "sockopt": {
        "acceptProxyProtocol": false, "tcpFastOpen": true, "mark": 0, "tproxy": "off",
        "tcpMptcp": true, "tcpNoDelay": true, "domainStrategy": "UseIP", "tcpMaxSeg": 1440,
        "dialerProxy": "", "tcpKeepAliveInterval": 0, "tcpKeepAliveIdle": 300,
        "tcpUserTimeout": 10000, "tcpcongestion": "bbr", "V6Only": false,
        "tcpWindowClamp": 600, "interface": ""
      }
    }},
    {"name": "trojan-grpc", "port": $trojan_port, "protocol": "trojan", "stream": {
      "network": "grpc", "security": "none", "sockopt": {"trustedXForwardedFor": ["X-Real-IP"]},
      "grpcSettings": {"serviceName": "g$trojan_port-$trojan_path", "authority": "$domain", "multiMode": false}
    }}
  ]
}
EOF
}

# One transaction. The shell's readfile() reads only the two private staged files.
seed_panel_db() (
    cd "$stage" || exit 1
    sqlite3 -batch -bail -init /dev/null "$db" <<'SQL'
PRAGMA trusted_schema=OFF;
PRAGMA temp_store=MEMORY;
BEGIN IMMEDIATE;
CREATE TEMP TABLE checks (ok INTEGER NOT NULL CHECK (ok = 1));
INSERT INTO checks SELECT NOT EXISTS(SELECT 1 FROM users)
    AND NOT EXISTS(SELECT 1 FROM inbounds) AND NOT EXISTS(SELECT 1 FROM hosts);

CREATE TEMP TABLE panel (data TEXT NOT NULL, clash TEXT NOT NULL);
INSERT INTO panel VALUES (CAST(readfile('panel.json') AS TEXT), CAST(readfile('clash.json') AS TEXT));
INSERT INTO users (id, username, password) SELECT 1, data->>'username', data->>'hash' FROM panel;

-- Keep release defaults outside the settings managed by the installer.
CREATE TEMP TABLE defaults AS
    SELECT key, value FROM panel, json_each(data, '$.settings')
    UNION ALL SELECT key, value FROM panel, json_each(clash);
DELETE FROM settings WHERE key IN (SELECT key FROM defaults);
INSERT INTO settings (key, value) SELECT key, value FROM defaults;

CREATE TEMP TABLE routes AS
    SELECT value->>'name' AS name, value->>'port' AS port,
           value->>'protocol' AS protocol, value->>'stream' AS stream,
           data->>'domain' AS domain, data->>'country' AS country
    FROM panel, json_each(data, '$.inbounds') ORDER BY key;

-- Regional indicator symbols start 127397 code points above uppercase ASCII.
INSERT INTO inbounds (user_id, up, down, total, remark, enable, expiry_time, listen,
                      port, protocol, settings, stream_settings, tag, sniffing)
SELECT 1, 0, 0, 0,
       CASE WHEN country GLOB '[A-Z][A-Z]' THEN char(unicode(country)+127397, unicode(substr(country,2))+127397)
            ELSE '🌐' END || ' ' || name,
       port != 0, 0, iif(port=0, '/dev/shm/uds2023.sock,0666', '127.0.0.1'),
       port, protocol, iif(protocol='vless', '{"clients":[],"fallbacks":[],"decryption":"none"}',
                                             '{"clients":[],"fallbacks":[]}'),
       stream, iif(port=0, 'inbound-/dev/shm/uds2023.sock,0666:0|', 'inbound-' || port),
       json_object('enabled', json(iif(port=0,'true','false')),
                   'destOverride', json_array('http','tls','quic','fakedns'),
                   'metadataOnly', json('false'), 'routeOnly', json('false'))
FROM routes ORDER BY rowid;

-- Use the IDs assigned by SQLite. WebSocket Upgrade requires HTTP/1.1.
INSERT INTO hosts (inbound_id, group_id, sort_order, remark, address, port, security, fingerprint, alpn)
SELECT i.id, lower(hex(randomblob(8))), 0, replace(r.name,'-grpc',''), r.domain, 443,
       iif(r.name='reality','same','tls'), iif(r.name='reality','','firefox'),
       CASE r.name WHEN 'reality' THEN '[]' WHEN 'ws' THEN '["http/1.1"]' ELSE '["h2","http/1.1"]' END
FROM routes r JOIN inbounds i ON i.port=r.port ORDER BY i.id;

INSERT INTO checks SELECT (SELECT count(*) FROM users)=1 AND (SELECT count(*) FROM inbounds)=4
    AND count(*)=4 AND count(DISTINCT group_id)=4 FROM hosts;
COMMIT;
SQL
)

configure_xui_db() {
    local directory=${db%/*}
    if [[ -d $directory ]]; then
        stat -c '%u:%g %a' -- "$directory" >"$stage/db.directory"
    fi
    install -d -o root -g root -m 700 -- "$directory"

    # Initialize the release schema without starting the web server or creating
    # a default account. The separate "migrate" command imports legacy data.
    quiet 'Could not initialize the 3x-ui schema.' env XUI_DB_FOLDER="$directory" XUI_DB_TYPE=sqlite \
        "$app/x-ui" setting -listenIP 127.0.0.1
    plain "$db"
    chmod 600 -- "$db" || die 'Could not restrict database permissions.'

    seed_panel_db || die 'Could not provision the panel account, subscriptions and Xray inbounds.'
}

# Apply the compatibility edits only to the pinned diagnostics assets.
render_diagnostics() {
    sed -e "s|__DIAG_PATH__|/$panel_path/diag/|g" \
        -e "s|__SERVER_DOMAIN__|$domain|g" \
        -e "s|__SERVER_IP__|$panel_address|g" \
        -e "/^[(]async function detectIP() {/,/^})();$/c\\
(async function detectIP() {\\
  try {\\
    const r = await fetch('/$panel_path/diag/api/st/getip');\\
    if (r.ok) document.getElementById('client-ip').textContent = await r.text();\\
  } catch {}\\
})();" "$stage/index" >"$stage/page"

    sed -E \
        -e 's/ or parsed\.path\.endswith\("[^"]+"\)//g' \
        -e 's/\[0-9\]\{1,2\}/[0-9]{1,3}/g' \
        -e 's/1-2 digit/1-3 digit/g' \
        -e 's/if addr.is_reserved:/if addr.is_reserved or not addr.is_global:/' \
        -e '/log\.info\("MTR request from/d' -e '/log\.info\("Running mtr:/d' \
        -e 's/except \(ValueError, json.JSONDecodeError\)/except (ValueError, json.JSONDecodeError, AttributeError)/' \
        -e 's/if content_length > 200:/if not 0 <= content_length <= 200:/' \
        -e 's/mtr exited \{result.returncode\}: \{error\[:500\]\}/mtr exited {result.returncode}/' \
        "$stage/backend" >"$stage/helper"
    if (( native_clash )); then
        # The verified upstream helper bundles a legacy YAML handler.
        # On native installations keep the worker limited to diagnostics.
        sed -i '/Clash subscription generator/,/^            return$/d' "$stage/helper"
    fi
}

fetch_asset() {
    local relative=$1 output=$2 expected=${3:-} digest
    curl -q --fail --silent --show-error --location --max-redirs 5 \
        --proto '=https' --proto-redir '=https' --connect-timeout 15 \
        --max-time 120 --max-filesize 16777216 --retry 2 \
        --output "$output" "$GITHUB_RAW/assets/$relative" || die "Could not download $relative."
    [[ -s $output ]] || die "Received an empty asset: $relative"
    if [[ -n $expected ]]; then
        digest=$(sha256sum <"$output")
        [[ ${digest%% *} == "$expected" ]] || die "Unexpected SHA-256 checksum for $relative."
    fi
}

prepare_assets() {
    local site
    printf -v site 'site-%02d' "$((RANDOM % 50 + 1))"
    fetch_asset "fake-sites/$site/index.html" "$stage/cover"
    if (( !keep_db )); then
        fetch_asset clash/clash.yaml "$stage/template"
        native_clash_rules "$stage/template" "$stage/clash-native.yaml" ||
            die 'Unexpected Clash template checksum or routing configuration.'
        native_clash_settings "$stage/clash-native.yaml" true >"$stage/clash.json"
        native_clash_valid <"$stage/clash.json" || die 'Invalid native Clash settings.'
    fi
    fetch_asset diagnostics/index.html "$stage/index" 81c23969052ce49d5a219a8d39fdb4ae8a30596048f959500ca2a85aec4c22f2
    fetch_asset diagnostics/librespeed/speedtest.js "$stage/speedtest.js" 547fe95eac9c25c1894a479c7189fff4ea3150d42108abb357644a665e4640c2
    fetch_asset diagnostics/librespeed/speedtest_worker.js "$stage/speedtest_worker.js" 1474191964a47cda84011070415a1a622f8d139a17a3ed8af7d22adfa8473b34
    fetch_asset diagnostics/mtr-backend.py "$stage/backend" eaa4efa88a9447b80369ce50a86d8e105ebc06335a9706cb6251fe0ea06f7a0f
    render_diagnostics
    cat >"$stage/mtr-backend.service" <<EOF
[Unit]
Description=3x-ui-pro MTR diagnostics backend
After=network.target

[Service]
Type=simple
User=mtr-backend
Group=mtr-backend
ExecStart=/usr/bin/python3 ${helper} --port ${mtr_backend_port}
Restart=on-failure
RestartSec=5s
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_NETLINK
RestrictNamespaces=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
RemoveIPC=yes
# Allow the restricted MTR worker to open ICMP sockets.
AmbientCapabilities=CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_RAW
StandardOutput=journal
StandardError=journal
SyslogIdentifier=mtr-backend

[Install]
WantedBy=multi-user.target
EOF
    plan_file "$cover_root/index.html" "$stage/cover" 644
    plan_file "$diag/index.html" "$stage/page" 644
    plan_file "$diag/speedtest.js" "$stage/speedtest.js" 644
    plan_file "$diag/speedtest_worker.js" "$stage/speedtest_worker.js" 644
    plan_file "$helper" "$stage/helper" 755
    plan_file "$units/mtr-backend.service" "$stage/mtr-backend.service" 644
}

prepare_logrotate() {
    local rule=/etc/logrotate.d/nginx
    cat >"$stage/logrotate" <<'EOF'
/var/log/nginx/*.log {
    daily
    rotate 14
    maxage 14
    missingok
    ifempty
    compress
    delaycompress
    create 0640 www-data adm
    sharedscripts
    prerotate
        if [ -d /etc/logrotate.d/httpd-prerotate ]; then
            run-parts /etc/logrotate.d/httpd-prerotate
        fi
    endscript
    postrotate
        if systemctl is-active --quiet nginx; then nginx -s reopen; fi
    endscript
}
EOF
    cmp -s "$stage/logrotate" "$rule" || plan_file "$rule" "$stage/logrotate" 644
}

# Use an explicit file list for both replacement and rollback. Never clear a
# webroot, nginx directory, systemd directory or database folder recursively.
plan_replacement() {
    local path name dir
    targets=("${!changes[@]}" "${src[@]}" "$app/bin/config.json"
             "$db" "$db-wal" "$db-shm" "$db-journal" "$diag"/testfiles/test-{15k,17k,100m,1g}.bin)
    for name in panel reality maps http80; do
        targets+=("$ngx/sites-enabled/${src[$name]##*/}")
    done
    for name in "$old_domain" "$old_reality_domain"; do
        [[ -n $name && $name != "$domain" && $name != "$reality_domain" ]] || continue
        targets+=("$ngx/sites-available/$name" "$ngx/sites-enabled/$name")
    done
    if (( !keep_db )); then targets+=("$credentials"); fi
    if (( !keep_db && (db_selected || reinstall) )); then
        if (( reinstall )) && grep -Fq 'location = /__clash_api {' "${src[shared]}" 2>/dev/null; then
            targets+=(/var/www/subpage/clash.yaml.tpl)
        fi
        # Detach only the previous database's active pointers. Keep the snapshots.
        for path in "$backup_root"/3x-ui-pro-{tgproxy,clash,watchdog}/current \
                    "$units/x-ui.service.d/30-xui-watchdog.conf"; do
            if [[ -f $path ]]; then targets+=("$path"); fi
        done
    fi

    save_previous=$db_selected
    for path in "${targets[@]}"; do
        dir=${path%/*}
        [[ $(realpath -m -- "$dir") == "$dir" ]] || die "Unsafe destination directory: $dir"
        # A stock nginx rule only needs a temporary copy for rollback.
        if [[ $path == /etc/logrotate.d/nginx && -f $path && ! -L $path ]] &&
            dpkg-query -W -f='${Conffiles}\n' nginx-common 2>/dev/null |
            awk -v file="$path" '$1 == file {print $2 "  " file}' | md5sum --check --status 2>/dev/null; then
            continue
        fi
        if [[ -f $path || -L $path ]]; then save_previous=1; fi
    done
    # Keep the packaged default link for rollback without triggering a permanent backup.
    path="$ngx/sites-enabled/default"
    if [[ -L $path && $(readlink -m -- "$path") == "$ngx/sites-available/default" ]]; then targets+=("$path"); fi
}

stop_writers() {
    local service
    for service in x-ui mtr-backend; do
        # A unit waiting for RestartSec is not active, but can reopen the database.
        if [[ -f $units/$service.service ]] || systemctl is-active --quiet "$service"; then
            systemctl stop "$service" || return 1
        fi
    done
}

prepare_replacement() {
    local path
    if (( save_previous )); then
        mkdir -p -- "$backup_root"
        previous=$(mktemp -d -- "$backup_root/3x-ui-pro-reinstall.XXXXXXXX")
        log "Saving replaced files and any database in $previous."
    else
        previous="$stage/previous"
        mkdir -m 700 -- "$previous"
    fi
    remember_services x-ui mtr-backend cron
    rollback_scope=restart
    stop_writers
    # A panel that was still starting could have initialized SQLite while we downloaded the release.
    if (( db_selected )); then
        plain "$db"
    elif [[ -e $db || -L $db ]]; then
        die 'A database appeared during installation. Run the installer again to choose whether to keep it.'
    fi

    # Snapshot SQLite together with its journal after the writer has stopped.
    for path in "$ngx/nginx.conf" "${targets[@]}"; do
        if [[ -e $path || -L $path ]]; then
            mkdir -p -- "$previous${path%/*}"
            cp -a -- "$path" "$previous$path"
        fi
    done
    rollback_scope=installation
    for path in "${targets[@]}"; do
        if (( keep_db )) && [[ $path == "$db" || $path == "$db-"* ]]; then continue; fi
        # Keep nginx routing and log rotation in place until their atomic replacement.
        case $path in
            "${src[maps]}"|"${src[http80]}"|/etc/logrotate.d/nginx) [[ -L $path ]] || continue ;;
        esac
        rm -f -- "$path"
    done
}

restore_installation() {
    local service path owner mode failed=0 db_failed=0
    # Release the ports before restoring Apache, even if package setup failed.
    if [[ ! ${was_active[nginx]+set} ]] && systemctl is-active --quiet nginx; then
        systemctl stop nginx || failed=1
    fi
    if [[ ! ${was_enabled[nginx]+set} ]] && systemctl is-enabled --quiet nginx 2>/dev/null; then
        systemctl disable nginx || failed=1
    fi
    if [[ $rollback_scope == installation ]]; then
        stop_writers || return 1
        if (( cron_pending )); then
            if (read_cron "$stage/cron.current") && cmp -s "$stage/cron.current" "$stage/cron.after"; then
                crontab "$stage/cron.before" || failed=1
            elif ! cmp -s "$stage/cron.current" "$stage/cron.before"; then
                log "Review the original crontab in $stage/cron.before."
                failed=1
            fi
        fi
        for service in x-ui mtr-backend cron; do
            if [[ ! ${was_enabled[$service]+set} ]] && systemctl is-enabled --quiet "$service"; then
                systemctl disable "$service" || failed=1
            fi
        done
        for path in "${targets[@]}"; do
            if rm -f -- "$path"; then
                if [[ ! -e $previous$path && ! -L $previous$path ]]; then continue; fi
                if cp -a -- "$previous$path" "$path"; then continue; fi
            fi
            failed=1
            if [[ $path == "$db" || $path == "$db-"* ]]; then db_failed=1; fi
        done
        if [[ -s $stage/db.directory ]]; then
            read -r owner mode <"$stage/db.directory"
            chown "$owner" -- "${db%/*}" && chmod "$mode" -- "${db%/*}" || failed=1
        fi
        put_file "$previous$ngx/nginx.conf" "$ngx/nginx.conf" || failed=1
        systemctl daemon-reload || failed=1
        if [[ ! ${was_active[cron]+set} ]] && systemctl is-active --quiet cron; then
            systemctl stop cron || failed=1
        fi
    fi
    for service in x-ui mtr-backend; do
        if (( db_failed )) && [[ $service == x-ui ]]; then continue; fi
        if [[ ${was_active[$service]+set} ]]; then systemctl start "$service" || failed=1; fi
    done
    if [[ $rollback_scope == installation && ${was_active[nginx]+set} ]]; then
        nginx -t >"$stage/restore.log" 2>&1 && restart_nginx || failed=1
    fi
    # If both servers were active, restore nginx's original listeners first.
    if [[ ${was_enabled[apache2]+set} ]]; then systemctl enable apache2 || failed=1; fi
    if [[ ${was_active[apache2]+set} ]]; then systemctl start apache2 || failed=1; fi
    return "$failed"
}

# Report bind errors before rollback changes the listeners and starts nginx again.
restart_nginx() {
    local since
    since=$(date '+%Y-%m-%d %H:%M:%S')
    systemctl restart nginx && return 0
    journalctl -q -u nginx.service --since "$since" --no-pager -o cat 2>/dev/null |
        awk '/bind\(\) to / && !seen[$0]++' >&2 || true
    log 'nginx failed to start. Current TCP listeners on ports 80, 443, 7443 and 9443:'
    ss -H -ltnp '( sport = :80 or sport = :443 or sport = :7443 or sport = :9443 )' >&2 || true
    return 1
}

# Public HTTP challenge and certificate issuance
deploy_nginx() {
    local section
    for section in "$@"; do
        put_file "${dst[$section]}" "${src[$section]}" 640
        case $section in
            maps|http80|panel|reality) ln -s "${src[$section]}" "$ngx/sites-enabled/" ;;
        esac
    done
    quiet 'The installed nginx configuration failed validation.' nginx -t
    restart_nginx
}

prepare_webroot() {
    install -d -m 755 "$cover_root" "$ngx/stream-enabled"
    sed -E 's/^([[:space:]]*)worker_connections[[:space:]]+[0-9]+;/\1worker_connections 4096;/' \
        "$previous$ngx/nginx.conf" >"$stage/nginx.conf"
    # x-ui-tgproxy.sh checks the exact single-line stream include.
    if ! grep -Fxq 'stream { include /etc/nginx/stream-enabled/*.conf; }' "$stage/nginx.conf"; then
        cat >>"$stage/nginx.conf" <<'EOF'

# 3x-ui-pro stream routing
stream { include /etc/nginx/stream-enabled/*.conf; }
EOF
    fi
    put_file "$stage/nginx.conf" "$ngx/nginx.conf" 644
    deploy_nginx maps http80
    systemctl enable nginx
}

# UFW can update an existing rule in place, including its comment. Preserve
# both address families and the original policy, even when UFW is inactive.
firewall_state() {
    local path
    for path in "${firewall_files[@]}"; do
        [[ ! -L $path && $(realpath -m -- "$path") == "$path" ]] || return 1
        if [[ -e $path ]]; then
            [[ -f $path ]] && sha256sum -- "$path" || return 1
        else
            printf 'absent %s\n' "$path"
        fi
    done
}

change_firewall() {
    local current rc=0
    current=$(firewall_state)
    [[ $current == "$firewall_expected" ]] || die 'The UFW configuration changed during installation.'
    firewall_pending=1
    # Capture partial writes even on a failed or interrupted UFW command.
    trap 'rc=130' INT
    trap 'rc=143' TERM
    trap 'rc=129' HUP
    if [[ $* == '--force enable' ]]; then firewall_enabling=1; fi
    ufw "$@" || rc=$?
    firewall_expected=$(firewall_state)
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    return "$rc"
}

restore_firewall() {
    local path saved current init=/lib/ufw/ufw-init
    current=$(firewall_state) || return 1
    if [[ $current != "$firewall_expected" ]]; then
        log 'UFW changed independently. Leaving the current configuration untouched.'
        return 1
    fi
    if [[ $current == "$firewall_original" ]] && ufw status | cmp -s -- "$firewall_backup/status" -; then
        log 'The original UFW configuration is already in place.'
        return 0
    fi
    # Stop an installer-enabled firewall before removing its SSH exception.
    if (( firewall_enabling )); then ufw --force disable || return 1; fi
    for path in "${firewall_files[@]}"; do
        saved="$firewall_backup/${path##*/}"
        if [[ -f $saved ]]; then
            cmp -s -- "$saved" "$path" || put_file "$saved" "$path" || return 1
        else
            rm -f -- "$path" || return 1
        fi
    done
    if [[ $firewall_initial == active ]]; then
        # The CLI reload toggles ENABLED and rewrites user rules. Load the
        # saved files directly, preserving the original boot configuration.
        if [[ ! -x $init ]]; then init=/usr/lib/ufw/ufw-init; fi
        "$init" force-reload || return 1
    fi
    ufw status | cmp -s -- "$firewall_backup/status" - || return 1
    current=$(firewall_state) && [[ $current == "$firewall_original" ]] || return 1
    log "Restored the original UFW rules and policy (UFW $firewall_initial)."
}

configure_firewall() {
    local path ssh_port=22 enabled=no
    if [[ -n ${SSH_CONNECTION:-} ]]; then
        ssh_port=${SSH_CONNECTION##* }
        if ! valid_port "$ssh_port"; then
            log 'WARNING: Cannot identify the SSH port. Leaving UFW unchanged.'
            return
        fi
    fi
    firewall_backup="$stage/ufw.before"
    mkdir -m 700 -- "$firewall_backup"
    if ! ufw status >"$firewall_backup/status"; then
        log 'WARNING: UFW is unavailable. Allow TCP ports 80 and 443 in your firewall.'
        return
    fi
    firewall_initial=$(awk '/^Status: / {print $2}' "$firewall_backup/status")
    if [[ $firewall_initial != active && $firewall_initial != inactive ]] || ! firewall_expected=$(firewall_state); then
        log 'WARNING: Could not save the UFW configuration. Leaving UFW unchanged.'
        return
    fi
    firewall_original=$firewall_expected
    for path in "${firewall_files[@]}"; do
        if [[ -e $path ]]; then cp -p -- "$path" "$firewall_backup/"; fi
    done
    if [[ $firewall_initial == active ]]; then enabled=yes; fi
    grep -Eiq "^ENABLED=${enabled}[[:space:]]*$" "$firewall_backup/ufw.conf" ||
        log 'WARNING: The current UFW status differs from its boot configuration.'
    if [[ $firewall_initial == inactive ]]; then
        change_firewall allow "$ssh_port/tcp"
        change_firewall default deny incoming
    fi
    change_firewall allow 80/tcp
    change_firewall allow 443/tcp
    if [[ $firewall_initial == inactive ]]; then change_firewall --force enable; fi
}

issue_certificates() {
    local name
    for name in "$domain" "$reality_domain"; do
        log "Checking the certificate for $name."
        (
            umask 022
            certbot certonly --non-interactive --agree-tos --register-unsafely-without-email \
                --webroot -w /var/www/html --cert-name "$name" -d "$name" --keep-until-expiring
        )
    done
    install -d -m 755 "${deploy_hook%/*}"
}

deploy_files() {
    local path size
    if ! id mtr-backend >/dev/null 2>&1; then
        useradd --system --user-group --no-create-home --shell /usr/sbin/nologin mtr-backend
    fi
    install -d -m 755 "$app" "$app/bin" "$units/x-ui.service.d" "${helper%/*}" \
        "$diag" "$diag/testfiles"
    mkdir -p -m 755 /etc/logrotate.d
    for size in 15K 17K 100M 1G; do
        path="$diag/testfiles/test-${size,,}.bin"
        truncate -s "$size" "$path"
        chmod 644 "$path"
    done
    for path in "${!changes[@]}"; do
        put_file "${changes[$path]}" "$path" "${modes[$path]}"
    done
}

activate_installation() {
    systemctl daemon-reload
    systemctl enable --now x-ui mtr-backend cron
    deploy_nginx panel reality shared stream
    # Merge any changes made by the operator during downloads or certificate issuance.
    prepare_cron
    cp -p -- "$stage/cron.before" "$previous/cron.before"
    cron_pending=1
    crontab "$stage/cron.after"
}

prepare_tuning() {
    cat >"$stage/tuning" <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.tcp_timestamps=1
net.ipv4.tcp_sack=1
net.ipv4.tcp_window_scaling=1
net.core.rmem_max=16777216
net.core.wmem_max=16777216
net.ipv4.tcp_rmem=4096 87380 16777216
net.ipv4.tcp_wmem=4096 65536 16777216
EOF
    plan_file "$tuning" "$stage/tuning" 644
}

# Update only the transport locations in an existing native nginx snippet.
check_installed_routes() {
    local directive operator pattern rest kind
    local named_grpc='/(g([1-9][0-9]{4})-[a-zA-Z0-9_-]{1,255})/Tun\)\$$'
    local -a routes=()
    # Reconstruct the old routes independently of the current inbounds. A full
    # byte comparison protects custom locations, headers and subscription paths.
    while read -r directive operator pattern rest; do
        [[ $directive == location ]] || continue
        case "$operator" in
            '=') kind=ws ;;
            '~')
                if [[ $pattern =~ $named_grpc ]]; then
                    routes+=("grpc ${BASH_REMATCH[2]} ${BASH_REMATCH[1]}")
                    continue
                fi
                kind=grpc
                pattern=${pattern#^}
                pattern=${pattern%'(/|$)'}
                ;;
            *) continue ;;
        esac
        if [[ $pattern =~ ^/([1-9][0-9]{4})/[a-zA-Z0-9_-]{1,255}$ ]]; then
            routes+=("$kind ${BASH_REMATCH[1]} $pattern")
        fi
    done <"$stage/shared.original"
    _nginx_shared >"$stage/shared.expected"
    cmp -s -- "$stage/shared.original" "$stage/shared.expected" ||
        die 'The nginx snippet differs from the native installer template. Review it manually.'
}

check_route_listeners() {
    local entry port sockets xray
    xray="$app/bin/xray-linux-$(release_arch)"
    for entry in "${routes[@]}"; do
        IFS=' ' read -r _ port _ <<<"$entry"
        sockets=$(ss -H -ltnp "sport = :$port") || die 'Could not inspect Xray listeners.'
        [[ $sockets != *$'\n'* && $sockets =~ pid=([1-9][0-9]*), &&
           $(readlink "/proc/${BASH_REMATCH[1]}/exe") == "$xray" ]] &&
            awk -v addr="127.0.0.1:$port" '$4 != addr {exit 1}' <<<"$sockets" ||
            die "Expected Xray on 127.0.0.1:$port. Apply the inbound settings in the panel first."
    done
}

sync_panel_routes() {
    local name proxy_headers grpc_headers original="$stage/shared.original"
    plain "$db"
    inspect_database "$db"
    (( !bind_change )) || die 'Use 127.0.0.1 for the panel, subscriptions and managed TCP inbounds.'
    if (( extra_count )); then log "Leaving $extra_count other inbounds outside the managed routes."; fi
    check_public_hosts "$db"
    check_native_clash_settings "$db"
    nginx_paths
    [[ $(readlink -f -- "$ngx/sites-enabled/$domain") == "${src[panel]}" ]] ||
        die 'The managed panel site is not enabled.'
    plain "${src[shared]}"
    cp -p -- "${src[shared]}" "$original"
    proxy_headers=$(_nginx_headers proxy)
    grpc_headers=$(_nginx_headers grpc)
    check_installed_routes

    mkdir -p "$stage/nginx/sites" "$stage/nginx/streams"
    _nginx_shared >"${dst[shared]}"
    if cmp -s -- "$original" "${dst[shared]}"; then
        log "All ${#routes[@]} active WS/gRPC routes are already configured."
        return
    fi
    for name in panel reality maps http80 stream; do
        plain "${src[$name]}"
        cp -- "${src[$name]}" "${dst[$name]}"
    done
    if grep -Fq 'snippets/adguard.conf' "${src[panel]}"; then
        plain "$ngx/snippets/adguard.conf"
        cp -- "$ngx/snippets/adguard.conf" "$stage/nginx/adguard.conf"
    fi
    grep -Fq 'include /etc/nginx/snippets/includes.conf;' "${src[panel]}" ||
        die 'The panel site does not include the managed routes.'
    test_nginx_candidate
    [[ $db_inventory == "$(read_inventory "$db")" ]] || die 'The panel routes changed. Run --sync-routes again.'
    check_route_listeners
    cmp -s -- "$original" "${src[shared]}" || die 'The nginx snippet changed during route preparation.'
    rollback_scope=routes
    put_file "${dst[shared]}" "${src[shared]}" 640
    quiet 'The updated nginx configuration failed validation.' nginx -t
    systemctl reload nginx
    rollback_scope=none
    log "Updated nginx for ${#routes[@]} active WS/gRPC routes."
}

restore_panel_routes() {
    if cmp -s -- "$stage/shared.original" "${src[shared]}"; then return 0; fi
    cmp -s -- "${dst[shared]}" "${src[shared]}" &&
        put_file "$stage/shared.original" "${src[shared]}" &&
        nginx -t >"$stage/restore.log" 2>&1 && systemctl reload nginx || return 1
    log 'Restored the original nginx routes.'
}

# Uninstall and cleanup after an interrupted installation
remove_sites() {
    local name link
    for name in panel reality maps http80; do
        link="$ngx/sites-enabled/${src[$name]##*/}"
        if [[ -L $link && $(readlink -f -- "$link") == "${src[$name]}" ]]; then unlink "$link"; fi
    done
    rm -f -- "${src[@]}"
}

remove_panel() {
    local arch
    arch=$(release_arch)
    systemctl disable --now x-ui.service mtr-backend.service >/dev/null 2>&1 || true
    if systemctl is-active --quiet x-ui || systemctl is-active --quiet mtr-backend; then
        log 'Could not stop the panel or diagnostics. Keeping the panel files.'
        return 1
    fi
    rm -f -- "$units/x-ui.service" "$units/x-ui.service.d/10-xui-sandbox.conf" \
        "$units/mtr-backend.service" "$helper" /usr/bin/x-ui "$deploy_hook" \
        "$cover_root/index.html" "$credentials" "$tuning" \
        "$db" "$db-wal" "$db-shm" "$db-journal" \
        "$app/x-ui" "$app/x-ui.sh" "$app/x-ui.service.debian" \
        "$app/bin/xray-linux-$arch" "$app/bin/mtg-linux-$arch" \
        "$app/bin/"{geoip.dat,geosite.dat,config.json} \
        "$diag/"{index.html,speedtest.js,speedtest_worker.js} \
        "$diag"/testfiles/test-{15k,17k,100m,1g}.bin
    rmdir -- "${db%/*}" "$app/bin" "$app" "$diag/testfiles" "$diag" "$cover_root" 2>/dev/null || true
    if (( !native_clash )) && [[ ! -L /var/www/subpage ]]; then
        rm -f -- /var/www/subpage/clash.yaml.tpl
        rmdir -- /var/www/subpage 2>/dev/null || true
    fi
    rmdir -- "$units/x-ui.service.d" "${helper%/*}" 2>/dev/null || true
    systemctl daemon-reload
}

uninstall_xui() {
    local file
    plain "$db"
    inspect_database "$db"
    nginx_paths
    for file in "${src[@]}" "$units/x-ui.service" "$units/mtr-backend.service"; do plain "$file"; done
    if grep -Fq 'location = /__clash_api {' "${src[shared]}"; then native_clash=0; fi
    require_absent "$ngx/snippets/adguard.conf"
    log 'Removing the managed installation and its database.'
    prepare_cron
    read_cron "$stage/cron.current"
    cmp -s "$stage/cron.before" "$stage/cron.current" || die 'The crontab changed during preparation.'
    crontab "$stage/cron.after"
    remove_sites
    if grep -Fxq '# 3x-ui-pro stream routing' "$ngx/nginx.conf"; then
        sed -e '/^# 3x-ui-pro stream routing$/d' \
            -e '\|^stream { include /etc/nginx/stream-enabled/\*\.conf; }$|d' \
            "$ngx/nginx.conf" >"$stage/nginx.conf"
        put_file "$stage/nginx.conf" "$ngx/nginx.conf" 644
    fi
    quiet 'Verify nginx.conf before restarting nginx.' nginx -t
    restart_nginx
    remove_panel
    log 'Removed 3x-ui. Packages, certificates, backups and firewall rules were retained.'
}

cleanup() {
    local rc=$?
    trap - EXIT
    trap '' HUP INT TERM
    set +e
    if [[ -n $tmp_file ]]; then rm -f -- "$tmp_file"; fi
    if [[ $rollback_scope == routes ]]; then
        if ! restore_panel_routes; then
            log "Check nginx manually. The original routes are in $stage/shared.original."
            stage=
        fi
    elif [[ $rollback_scope != none ]]; then
        log 'Installation failed. Restoring the previous files and services.'
        if ! restore_installation; then
            log "Automatic recovery was incomplete. Check the services and review ${previous:-$stage}."
            stage=
        fi
        log 'Packages and issued certificates were retained.'
    fi
    if (( firewall_pending )) && ! restore_firewall; then
        log "UFW recovery incomplete. Review the saved configuration in $firewall_backup."
        stage=
    fi
    if [[ $stage =~ ^/var/lib/3x-ui-pro-install\.[A-Za-z0-9]{8}$ ]]; then
        rm -rf -- "$stage"
    fi
    exit "$rc"
}

panel_details() {
    local url="https://$domain/$panel_path/" blue='' reset=''
    local line='────────────────────────────────────────────────────────────────────────────────'
    if [[ -t 1 ]]; then
        if [[ ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
            blue=$'\033[1;34m' reset=$'\033[0m'
        fi
        # Show only status lines from the panel menu. A missing menu must not hide the login.
        timeout 5 /usr/bin/x-ui <<<0 2>/dev/null | awk -v color="${blue:+1}" '
            /^(Panel state|Start automatically|[Xx]ray state):/ {
                if (!color) gsub(/\033\[[0-9;]*m/, "")
                print
            }' || true
    fi
    printf '%s%s\nX-UI Secure Panel: %s%s\n\n' "$blue" "$line" "$url" "$reset"
    if (( keep_db )); then
        printf 'Use your existing username and password.\n\n'
    else
        printf 'Username:  %s\n\nPassword:  %s\n\n' "$config_username" "$config_password"
    fi
    printf '%s%s\nNetwork Diagnostics (panel login required): %sdiag\n\n' "$blue" "$line" "$url"
    printf '%s\nPlease save this screen!%s\n' "$line" "$reset"
}

show_results() {
    log "Installed 3x-ui v$TARGET_VERSION on $domain."
    if [[ -t 1 ]]; then
        panel_details
    elif (( keep_db )); then
        log 'Your existing login, panel URL and subscription links were retained.'
    else
        log "Save the login details from $credentials privately, then delete that file."
    fi
}

# Command dispatch
prepare_run() {
    local marker=/var/lib/3x-ui-pro-update.pending
    (( EUID == 0 )) || die 'Root privileges are required.'
    [[ ! -L /run/3x-ui-pro-update.lock ]] || die 'Unexpected symbolic link for the lock file.'
    exec 9>/run/3x-ui-pro-update.lock
    flock 9
    if (( sync_routes )); then
        # A route refresh never replaces the database or the Telegram stream.
        require_absent "$marker" "$backup_root/3x-ui-pro-clash/current"
    elif [[ $uninstall == y ]]; then
        require_absent "$marker" "$backup_root"/3x-ui-pro-{tgproxy,clash,watchdog}/current
    elif [[ -e $db && -e $marker ]]; then
        log "WARNING: An earlier update left recovery state at $marker. Its backups will be retained."
    fi

    stage=$(mktemp -d -- /var/lib/3x-ui-pro-install.XXXXXXXX)
    private_dir "$stage"
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
}

prepare_installation() {
    step 1 'Preparing the server and dependencies.'
    detect_installation
    choose_database
    arch=$(release_arch)
    prepare_web_services
    install_packages

    step 2 'Preparing the domains and panel settings.'
    if (( keep_db )); then
        existing_settings
    else
        read_domains
        new_settings
    fi
    nginx_paths
    diagnostics_location

    step 3 'Preparing the 3x-ui release, nginx and diagnostics.'
    resolve_install_release
    plan_release
    prepare_assets
    if (( !keep_db )); then
        write_panel_config "$stage/x-ui/bin/xray-linux-$arch"
    fi
    prepare_deploy_hook
    prepare_logrotate
    prepare_tuning
    mkdir -p "$stage/nginx/sites" "$stage/nginx/streams"
    render_nginx
    plan_replacement
}

install_panel() {
    deploy_files
    if (( !keep_db )); then
        configure_xui_db
        if [[ ! -t 1 ]]; then
            panel_details >"$stage/credentials"
            put_file "$stage/credentials" "$credentials" 600
        fi
    fi
    activate_installation
    rollback_scope=none firewall_pending=0
    systemctl enable --now logrotate.timer || log 'WARNING: Could not enable logrotate.timer. Check the logrotate package.'
}

main() {
    parse_arguments "$@"
    prepare_run

    if (( sync_routes )); then sync_panel_routes; return; fi
    if [[ $uninstall == y ]]; then uninstall_xui; return; fi

    prepare_installation
    step 4 'Configuring the firewall.'
    configure_firewall
    step 5 'Preparing nginx and HTTPS certificates.'
    prepare_replacement
    prepare_webroot
    issue_certificates
    step 6 "Installing and starting 3x-ui v$TARGET_VERSION."
    install_panel
    show_results
    sysctl -p "$tuning" >"$stage/tuning.log" 2>&1 ||
        log 'Some network tuning options are unavailable on this kernel. Review the sysctl drop-in.'
}

main "$@"
