#!/usr/bin/env bash
# Fresh two-domain installation and managed nginx routes on Debian or Ubuntu.
# Keep shared functions in sync with x-ui-migrate.sh.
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
readonly helper=/usr/local/lib/3x-ui-pro/mtr-backend.py
readonly deploy_hook=/etc/letsencrypt/renewal-hooks/deploy/90-3x-ui-pro
readonly marker=/var/lib/3x-ui-pro-update.pending
readonly reject_socket=/run/3x-ui-pro-reject.sock
readonly tg_vault=/var/backups/3x-ui-pro-tgproxy
readonly clash_vault=/var/backups/3x-ui-pro-clash
readonly agent_regex='(?i)(clash|mihomo|rabbit-hole|stash|surfboard)'
readonly credentials=/root/3x-ui-pro-credentials
readonly tuning=/etc/sysctl.d/90-3x-ui-pro.conf

# Command-line options
requested_version=latest
local_archive=''
packages=y
uninstall=n
sync_routes=0
allow_dns_mismatch=0
domain=''
reality_domain=''
panel_address=''
country_code=''

# The EXIT trap restores nginx first and removes panel files only after deployment begins.
stage=''
tmp_file=''
rollback_scope=none
firewall_pending=0
firewall_enabling=0
firewall_initial=''
firewall_backup=''
firewall_original=''
firewall_expected=''
readonly -a firewall_files=(/etc/default/ufw /etc/ufw/ufw.conf /etc/ufw/{user,user6,after,after6}.rules)

# Values shared by database setup, nginx rendering and startup checks
arch=''
mtr_backend_port=''
ws_port='' ws_path=''
trojan_port='' trojan_path=''
xhttp_path=''
bind_change=0
native_clash=1
cron_change=0
declare -A src=() dst=()
declare -A changes=() modes=()
declare -a active_ports=()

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

Use x-ui-migrate.sh to upgrade an existing installation.
Native Clash profiles include the panel's nodes and the project's routing rules.
-version defaults to the latest stable release. A verified version also accepts a leading v.
v3.11.0 lacks later fixes and requires an upgrade before using Clash, MTProto or watchdog tools.
--archive verifies a local copy against the SHA-256 for the selected release and architecture.
--allow-dns-mismatch permits other IPs for verified NAT setups. Both domains must still resolve.
--sync-routes updates nginx from local WS/gRPC inbounds on a native installation.
-install n skips package installation. Assets and certificates still require Internet access.
-ONLY_CF_IP_ALLOW n is accepted for compatibility. Cloudflare-only access is unsupported.
-uninstall y deletes the managed panel, database, nginx routes and site files.
HELP
}

parse_arguments() {
    local count=$#
    while (( $# )); do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            --allow-dns-mismatch) allow_dns_mismatch=1; shift; continue ;;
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
# BEGIN shared quiet plain private_dir plan_file put_file ensure_space check_addon_state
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

ensure_space() {
    local path=$1 size=$2 free
    free=$(df -Pk -- "$path" | awk 'END {print $4}')
    [[ $free =~ ^[0-9]+$ && $free -gt $size ]] || die "Insufficient free space on the filesystem containing $path."
}

check_addon_state() {
    local dir
    for dir in "$tg_vault" "$clash_vault" /var/backups/3x-ui-pro-watchdog; do
        if [[ -e $dir/current || -L $dir/current ]]; then
            die "A full database replacement or migration would invalidate an active add-on snapshot. Review $dir/current first."
        fi
    done
}
# END shared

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
        log 'WARNING: v3.11.0 lacks later security fixes. Upgrade before using the Clash, MTProto or watchdog tools.'
    fi
}

# BEGIN shared release_arch resolve_release fetch_release_archive extract_release_archive verify_release_files stage_release plan_release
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
# END shared

# Panel settings and transport validation
# BEGIN shared _upgrade_db_read _upgrade_db_check _upgrade_db_domain _upgrade_db_port _upgrade_db_inventory _upgrade_db_project inspect_database check_public_hosts check_xray_template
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
# END shared

# Native subscriptions and nginx templates
# BEGIN shared native_clash_rules native_clash_settings native_clash_valid check_native_clash_settings _nginx_native_clash_maps _nginx_maps _nginx_limit_zones _nginx_stream _nginx_http80 _nginx_headers _nginx_tls _nginx_panel _nginx_reality _nginx_subscriptions _nginx_transports _nginx_shared _nginx_render_files test_nginx_candidate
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
# END shared

# Diagnostics and certificate renewal
# BEGIN shared render_diagnostics read_cron prepare_deploy_hook append_renewal_jobs check_cron_unchanged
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

check_cron_unchanged() {
    if (( cron_change )); then
        read_cron "$stage/cron.current"
        cmp -s "$stage/cron.before" "$stage/cron.current" ||
            die 'The crontab changed during preparation.'
    fi
}
# END shared

# Firewall and service checks
# BEGIN shared check_firewall loopback_only reject_ready rejected_tls check_stream local_status mtr_ready backends_ready frontend_ready check_clash wait_ready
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

local_status() {
    local port=$1 uri=$2
    curl -q --silent --noproxy '*' --max-time 4 --connect-timeout 2 \
        --resolve "$domain:$port:127.0.0.1" -H "Host: $domain" \
        -D "$stage/probe.headers" -o /dev/null -w '%{http_code}' --config - \
        <<<"url = \"https://$domain:$port/$uri\""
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
# END shared

# Fresh server preparation
read_domains() {
    local name
    if [[ -z $domain ]]; then read -rp 'Panel domain: ' domain; fi
    if [[ -z $reality_domain ]]; then read -rp 'REALITY domain: ' reality_domain; fi
    domain=${domain,,}
    reality_domain=${reality_domain,,}
    for name in "$domain" "$reality_domain"; do
        _upgrade_db_domain "$name" && [[ $name != 00-maps.conf && $name != 80.conf ]] ||
            die 'Enter a valid DNS name without a URL, port or path.'
    done
    [[ $domain != "$reality_domain" ]] || die 'The panel and REALITY domains must differ.'
}

check_dns() {
    local result
    # One optional lookup supplies both the country and a possible NAT address.
    # No hostnames, generated paths or account data are sent to the service.
    curl -q --silent --fail --noproxy '*' --proto '=https' --connect-timeout 2 --max-time 4 \
        --max-filesize 4096 'https://ipwho.is/?fields=success,ip,country_code' \
        >"$stage/location.json" || : >"$stage/location.json"

    if ! result=$(timeout 30 python3 -I - "$domain" "$reality_domain" "$allow_dns_mismatch" 3<"$stage/location.json" <<'PY'
import ipaddress
import json
import re
import socket
import subprocess
import sys

interfaces = json.loads(subprocess.check_output(["ip", "-j", "address", "show", "scope", "global"]))
known = {ipaddress.ip_address(a["local"]) for iface in interfaces for a in iface.get("addr_info", [])}
country = ""
try:
    with open(3, encoding="utf-8") as response:
        info = json.load(response)
    if isinstance(info, dict) and info.get("success") is True:
        code = info.get("country_code")
        if isinstance(code, str) and re.fullmatch("[a-zA-Z]{2}", code):
            country = code.upper()
        if isinstance(info.get("ip"), str):
            known.add(ipaddress.ip_address(info["ip"]))
except (ValueError, RecursionError):
    pass

panel, reality, allow_mismatch = sys.argv[1:]
resolved = {}
for name in (panel, reality):
    try:
        answers = socket.getaddrinfo(name, None, type=socket.SOCK_STREAM)
    except socket.gaierror:
        answers = []
    addresses = [ipaddress.ip_address(a[4][0]) for a in answers]
    if not addresses:
        print(f"No A or AAAA record resolved for {name}. Check DNS and try again.", file=sys.stderr)
        continue
    unmatched = sorted({str(addr) for addr in addresses if addr not in known})
    if unmatched:
        print(f"Unrecognized A/AAAA addresses for {name}: {', '.join(unmatched)}.", file=sys.stderr)
        if allow_mismatch != "1":
            print("Check DNS. Use --allow-dns-mismatch only after verifying NAT for TCP 80 and 443.", file=sys.stderr)
            continue
    resolved[name] = next((addr for addr in addresses if addr in known), addresses[0])

if len(resolved) != 2:
    sys.exit(1)
print(resolved[panel], country)
PY
    ); then
        die 'Could not verify DNS for both domains. The installer has not changed UFW.'
    fi
    read -r panel_address country_code <<<"$result"
    [[ $panel_address =~ ^[0-9A-Fa-f:.]+$ ]] || die 'Could not identify the panel IP address.'
}

require_absent() {
    local file
    for file in "$@"; do
        [[ ! -e $file && ! -L $file ]] ||
            die "Found an existing installation or conflicting file: $file. Review it before proceeding. For migration, use x-ui-migrate.sh."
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

check_fresh_host() {
    local file
    # shellcheck disable=SC1091
    . /etc/os-release
    case "$ID:$VERSION_ID" in
        debian:12|debian:13|ubuntu:24.04|ubuntu:26.04) ;;
        *) die 'Use Debian 12/13 or Ubuntu 24.04/26.04.' ;;
    esac
    arch=$(release_arch)
    [[ -d /run/systemd/system ]] || die 'A running systemd host is required.'
    systemctl --version | awk 'NR==1 { ok=($2 + 0 >= 239) } END { exit !ok }' ||
        die 'The service sandbox requires systemd 239 or later.'
    require_absent /etc/x-ui "$app" /usr/bin/x-ui /etc/default/x-ui "$units/x-ui.service" \
        "$units/x-ui.service.d" "$units/mtr-backend.service" "$units/mtr-backend.service.d" \
        "$helper" "$diag" /var/www/subpage /var/www/html/index.html "$deploy_hook" "$ngx/snippets/adguard.conf" \
        "$reject_socket" /dev/shm/uds2023.sock "$credentials" "$tuning" "${src[@]}"
    for file in x-ui mtr-backend; do
        if systemctl cat "$file" >/dev/null 2>&1; then die "A $file unit already exists."; fi
    done
    for file in "$ngx" "$ngx"/{sites-available,sites-enabled,stream-enabled,snippets} \
            /var/www /var/www/html "${helper%/*}"; do
        [[ $(realpath -m -- "$file") == "$file" ]] || die "Unexpected symbolic link: $file"
    done
    shopt -s nullglob
    for file in "$ngx"/sites-enabled/* "$ngx"/stream-enabled/* "$ngx"/conf.d/*.conf /var/www/html/*; do
        case $file in
            "$ngx/sites-enabled/default")
                [[ -L $file && $(readlink -f "$file") == "$ngx/sites-available/default" ]] ||
                    die 'Custom nginx default site detected.' ;;
            /var/www/html/index.nginx-debian.html|/var/www/html/.well-known) ;;
            *) die 'This installer requires a dedicated server without existing nginx sites or web content.' ;;
        esac
    done
    shopt -u nullglob
    if [[ -f $ngx/nginx.conf ]]; then
        plain "$ngx/nginx.conf"
        if grep -Eq '^[[:space:]]*stream[[:space:]]*[{]' "$ngx/nginx.conf"; then
            die 'An nginx stream configuration already exists.'
        fi
    fi
}

install_packages() {
    local cmd
    if [[ $packages == y ]]; then
        log 'Installing dependencies.'
        (
            umask 022
            export DEBIAN_FRONTEND=noninteractive
            apt-get update
            apt-get install -y ca-certificates curl jq nginx-full libnginx-mod-stream sqlite3 ufw certbot \
                python3 python3-bcrypt mtr-tiny openssl cron iproute2 util-linux procps tar gzip tzdata
        )
    fi
    for cmd in nginx systemctl ss sqlite3 jq flock curl openssl sort sha256sum tar gzip stat cmp \
               dpkg install realpath sed awk mktemp timeout ufw crontab certbot python3 mtr \
               useradd truncate getent ip sysctl; do
        command -v "$cmd" >/dev/null || die "Missing dependency: $cmd"
    done
    python3 -I -c 'import bcrypt, sqlite3' || die 'Install python3-bcrypt and Python SQLite support.'
    [[ -x /usr/bin/certbot && -x /usr/bin/flock ]] || die 'Check the Certbot and flock packages.'
    quiet 'The packaged nginx configuration failed validation.' nginx -t
}

new_settings() {
    local name port attempt listeners
    local -A used=()
    for port in 443 7443 8443 9443; do
        listeners=$(ss -H -ltn "sport = :$port")
        [[ -z $listeners ]] || die "Required TCP port $port is already in use."
    done
    for name in panel_port sub_port ws_port trojan_port mtr_backend_port; do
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
    for name in panel_path sub_path json_path ws_path trojan_path xhttp_path; do
        printf -v "$name" 'p%s' "$(openssl rand -hex 12)"
        [[ ${!name} =~ ^p[a-f0-9]{24}$ ]] || die 'Could not generate a private path.'
    done
    config_username=$(openssl rand -hex 7)
    config_password=$(openssl rand -hex 18)
    legacy_diag="/net-$(openssl rand -hex 12)/"
    web_cert="/etc/letsencrypt/live/$domain/fullchain.pem"
    web_key="/etc/letsencrypt/live/$domain/privkey.pem"
    sub_cert=$web_cert
    sub_key=$web_key
}

# Panel database and default inbounds
configure_xui_db() {
    local directory=${db%/*} path
    [[ $db == /*/x-ui.db && ! -L $directory ]] || die 'Invalid 3x-ui database path.'
    if [[ ! -e $directory ]]; then
        mkdir -m 700 -- "$directory" || die 'Could not create the private 3x-ui database directory.'
    fi
    private_dir "$directory"
    for path in "$db" "$db-wal" "$db-shm" "$db-journal"; do
        [[ ! -e $path && ! -L $path ]] || die 'Refusing to overwrite an existing 3x-ui database.'
    done

    # Initialize the release schema without starting the web server or creating
    # a default account. The separate "migrate" command imports legacy data.
    quiet 'Could not initialize the 3x-ui schema.' env XUI_DB_FOLDER="$directory" XUI_DB_TYPE=sqlite \
        "$app/x-ui" setting -listenIP 127.0.0.1
    plain "$db"
    chmod 600 -- "$db" || die 'Could not restrict database permissions.'

    # FD 3 carries generated values and FD 4 the native profile settings.
    # Keep credentials and keys out of arguments, SQL text, the environment and logs.
    if ! printf '%s\n' "$db" "$app/bin/xray-linux-$arch" "$config_username" "$config_password" \
            "$domain" "$reality_domain" "$panel_port" "$sub_port" "$panel_path" "$sub_path" "$json_path" \
            "$web_cert" "$web_key" "$sub_cert" "$sub_key" "$ws_port" "$ws_path" "$trojan_port" "$trojan_path" "$xhttp_path" \
            "$country_code" |
        python3 -I - 3<&0 4<"$stage/clash.json" 2>/dev/null <<'PY'
import json
import re
import secrets
import sqlite3
import subprocess

import bcrypt

with open(3, encoding="utf-8") as values:
    (database, xray, username, password, domain, reality_domain, panel_port, sub_port,
     panel_path, sub_path, json_path, web_cert, web_key, sub_cert, sub_key,
     ws_port, ws_path, trojan_port, trojan_path, xhttp_path, country_code) = values.read().splitlines()

flag = "\U0001f310"
if re.fullmatch("[A-Z]{2}", country_code):
    flag = "".join(chr(0x1F1E6 + ord(letter) - ord("A")) for letter in country_code)

if not username or not 1 <= len(password.encode()) <= 72:
    raise ValueError("Invalid generated credentials")
password_hash = bcrypt.hashpw(password.encode(), bcrypt.gensalt(rounds=12)).decode("ascii")
output = subprocess.check_output([xray, "x25519"], text=True, timeout=30)
private = re.search(r"^PrivateKey:\s+([\w-]{43})$", output, re.MULTILINE)
public = re.search(r"^Password \(PublicKey\):\s+([\w-]{43})$", output, re.MULTILINE)
if not private or not public or private[1] == public[1]:
    raise ValueError("Invalid Xray key pair")

settings = {
    "webPort": panel_port, "webListen": "127.0.0.1", "webDomain": "",
    "webBasePath": f"/{panel_path}/", "webCertFile": web_cert, "webKeyFile": web_key,
    "subPort": sub_port, "subListen": "127.0.0.1", "subDomain": "",
    "subCertFile": sub_cert, "subKeyFile": sub_key, "subEnable": "true",
    "subPath": f"/{sub_path}/", "subURI": f"https://{domain}/{sub_path}/",
    "subJsonPath": f"/{json_path}/", "subJsonURI": f"https://{domain}/{json_path}/",
    "subJsonEnable": "false", "subEnableRouting": "false",
    "subEncrypt": "true", "subUpdates": "12", "subShowInfo": "true", "sessionMaxAge": "60",
    "expireDiff": "0", "trafficDiff": "0", "remarkModel": "-ieo",
    "pageSize": "50", "timeLocation": "Europe/Moscow", "datepicker": "gregorian",
}
with open(4, encoding="utf-8") as profile:
    settings.update(json.load(profile))

def inbound(name, port, stream, protocol="vless", socket=None):
    listen = socket or "127.0.0.1"
    tag = f"inbound-{socket}:0|" if socket else f"inbound-{port}"
    config = {"clients": [], "fallbacks": []}
    if protocol == "vless":
        config["decryption"] = "none"
    sniffing = {
        "enabled": bool(socket), "destOverride": ["http", "tls", "quic", "fakedns"],
        "metadataOnly": False, "routeOnly": False,
    }
    row = db.execute("""
        INSERT INTO inbounds (user_id, up, down, total, remark, enable, expiry_time, listen,
                              port, protocol, settings, stream_settings, tag, sniffing)
        VALUES (1, 0, 0, 0, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?)
    """, (f"{flag} {name}", not socket, listen, port, protocol, json.dumps(config),
          json.dumps(stream), tag, json.dumps(sniffing)))

    # TLS terminates at nginx. WebSocket Upgrade requires HTTP/1.1 in the client profile.
    reality = stream["security"] == "reality"
    alpn = [] if reality else ["h2", "http/1.1"]
    if stream["network"] == "ws":
        alpn = ["http/1.1"]
    db.execute("""
        INSERT INTO hosts (inbound_id, group_id, sort_order, remark, address, port, security, fingerprint, alpn)
        VALUES (?, ?, 0, ?, ?, 443, ?, ?, ?)
    """, (row.lastrowid, secrets.token_hex(8), name.split("-")[0], domain,
          "same" if reality else "tls", "" if reality else "firefox",
          json.dumps(alpn)))

with sqlite3.connect(database) as db:
    db.execute("PRAGMA trusted_schema=OFF")
    db.execute("BEGIN IMMEDIATE")
    if db.execute("""SELECT EXISTS(SELECT 1 FROM users) OR EXISTS(SELECT 1 FROM inbounds)
                            OR EXISTS(SELECT 1 FROM hosts)""").fetchone()[0]:
        raise ValueError("Expected a fresh database")
    db.execute("INSERT INTO users (id, username, password) VALUES (1, ?, ?)", (username, password_hash))

    # Replace seeded paths once, preserving any other release defaults.
    db.executemany("DELETE FROM settings WHERE key=?", [(key,) for key in settings])
    db.executemany("INSERT INTO settings (key, value) VALUES (?, ?)", settings.items())

    inbound("reality", 8443, {
        "network": "tcp", "security": "reality",
        "realitySettings": {
            "show": False, "xver": 0, "target": "127.0.0.1:9443", "serverNames": [reality_domain],
            "privateKey": private[1], "minClient": "", "maxClient": "", "maxTimediff": 0,
            "shortIds": [secrets.token_hex(8) for _ in range(8)],
            "settings": {"publicKey": public[1], "fingerprint": "firefox", "serverName": "", "spiderX": "/"},
        },
        "tcpSettings": {"acceptProxyProtocol": True, "header": {"type": "none"}},
    })
    # Only loopback WS and gRPC use this trust setting. nginx overwrites both
    # X-Real-IP and X-Forwarded-For with the address from the stream proxy.
    proxy_sockopt = {"trustedXForwardedFor": ["X-Real-IP"]}
    inbound("ws", int(ws_port), {
        "network": "ws", "security": "none",
        "sockopt": proxy_sockopt,
        "wsSettings": {
            "acceptProxyProtocol": False, "path": f"/{ws_port}/{ws_path}", "host": domain, "headers": {},
        },
    })
    inbound("xhttp", 0, {
        "network": "xhttp", "security": "none",
        "xhttpSettings": {
            "path": f"/{xhttp_path}", "host": domain, "headers": {}, "scMaxBufferedPosts": 30,
            "scMaxEachPostBytes": "1000000", "noSSEHeader": False, "xPaddingBytes": "100-1000",
            "mode": "packet-up",
        },
        "sockopt": {
            "acceptProxyProtocol": False, "tcpFastOpen": True, "mark": 0, "tproxy": "off",
            "tcpMptcp": True, "tcpNoDelay": True, "domainStrategy": "UseIP", "tcpMaxSeg": 1440,
            "dialerProxy": "", "tcpKeepAliveInterval": 0, "tcpKeepAliveIdle": 300,
            "tcpUserTimeout": 10000, "tcpcongestion": "bbr", "V6Only": False,
            "tcpWindowClamp": 600, "interface": "",
        },
    }, socket="/dev/shm/uds2023.sock,0666")
    inbound("trojan-grpc", int(trojan_port), {
        "network": "grpc", "security": "none",
        "sockopt": proxy_sockopt,
        "grpcSettings": {
            # A single service name keeps Xray's Tun and TunMulti methods distinct.
            "serviceName": f"g{trojan_port}-{trojan_path}", "authority": domain, "multiMode": False,
        },
    }, protocol="trojan")

    counts = db.execute("""SELECT (SELECT count(*) FROM users), (SELECT count(*) FROM inbounds),
                                  count(*), count(DISTINCT group_id) FROM hosts""").fetchone()
    if counts != (1, 4, 4, 4):
        raise ValueError("Incomplete panel configuration")
PY
    then
        die 'Could not provision the panel account, subscriptions and Xray inbounds.'
    fi
}

render_fresh_nginx() {
    local legacy_diag=$1 version agh_path='' agh_include='' h2_on='' h2_listen=' http2'
    local -a sections=(panel reality shared stream http80 maps)
    local shared_include='include /etc/nginx/snippets/includes.conf;'
    version=$(nginx -v 2>&1) || die 'Could not identify nginx.'
    [[ $version =~ nginx/([0-9]+\.[0-9]+\.[0-9]+) ]] || die 'Unrecognized nginx version.'
    if dpkg --compare-versions "${BASH_REMATCH[1]}" ge 1.25.1; then
        h2_on='http2 on;'
        h2_listen=''
    fi
    _nginx_render_files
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
    fetch_asset clash/clash.yaml "$stage/template"
    native_clash_rules "$stage/template" "$stage/clash-native.yaml" ||
        die 'Unexpected Clash template checksum or routing configuration.'
    native_clash_settings "$stage/clash-native.yaml" true >"$stage/clash.json"
    native_clash_valid <"$stage/clash.json" || die 'Invalid native Clash settings.'
    fetch_asset diagnostics/index.html "$stage/index" 81c23969052ce49d5a219a8d39fdb4ae8a30596048f959500ca2a85aec4c22f2
    fetch_asset diagnostics/librespeed/speedtest.js "$stage/speedtest.js" 547fe95eac9c25c1894a479c7189fff4ea3150d42108abb357644a665e4640c2
    fetch_asset diagnostics/librespeed/speedtest_worker.js "$stage/speedtest_worker.js" 1474191964a47cda84011070415a1a622f8d139a17a3ed8af7d22adfa8473b34
    fetch_asset diagnostics/mtr-backend.py "$stage/backend"
    sed -e "s|__DIAG_PATH__|/$panel_path/diag/|g" -e "s|__SERVER_DOMAIN__|$domain|g" \
        -e "s|__SERVER_IP__|$panel_address|g" "$stage/index" >"$stage/html"
    # The migration script only renders a helper for the exact reviewed SHA-256 digest.
    render_diagnostics "$stage/html" "$stage/backend"
    [[ -s $stage/helper ]] || die 'Unrecognized MTR backend checksum.'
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
    plan_file /var/www/html/index.html "$stage/cover" 644
    plan_file "$diag/index.html" "$stage/page" 644
    plan_file "$diag/speedtest.js" "$stage/speedtest.js" 644
    plan_file "$diag/speedtest_worker.js" "$stage/speedtest_worker.js" 644
    plan_file "$helper" "$stage/helper" 755
    plan_file "$units/mtr-backend.service" "$stage/mtr-backend.service" 644
}

# Public HTTP challenge and certificate issuance
prepare_webroot() {
    local path agh_path=''
    install -d -m 755 /var/www/html "$ngx/stream-enabled"
    mkdir -p "$stage/nginx/sites" "$stage/nginx/streams"
    cp -p "$ngx/nginx.conf" "$stage/nginx.original"
    sed -E 's/^([[:space:]]*)worker_connections[[:space:]]+[0-9]+;/\1worker_connections 4096;/' \
        "$stage/nginx.original" >"$stage/nginx.conf"
    # x-ui-tgproxy.sh checks the exact single-line stream include.
    cat >>"$stage/nginx.conf" <<'EOF'

# 3x-ui-pro stream routing
stream { include /etc/nginx/stream-enabled/*.conf; }
EOF
    _nginx_maps >"${dst[maps]}"
    _nginx_http80 >"${dst[http80]}"
    if [[ -L $ngx/sites-enabled/default ]]; then
        readlink "$ngx/sites-enabled/default" >"$stage/default"
    fi
    rollback_scope=nginx
    put_file "$stage/nginx.conf" "$ngx/nginx.conf" 644
    if [[ -s $stage/default ]]; then unlink "$ngx/sites-enabled/default"; fi
    for path in maps http80; do
        put_file "${dst[$path]}" "${src[$path]}" 640
        ln -s "${src[$path]}" "$ngx/sites-enabled/"
    done
    quiet 'The HTTP challenge configuration failed validation.' nginx -t
    systemctl enable nginx
    systemctl restart nginx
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
        _upgrade_db_port "$ssh_port" || die 'Could not identify the SSH port.'
    fi
    firewall_backup="$stage/ufw.before"
    mkdir -m 700 -- "$firewall_backup"
    ufw status >"$firewall_backup/status"
    firewall_initial=$(awk '/^Status: / {print $2}' "$firewall_backup/status")
    [[ $firewall_initial == active || $firewall_initial == inactive ]] || die 'Could not determine UFW status.'
    firewall_expected=$(firewall_state) || die 'Unexpected UFW configuration files.'
    firewall_original=$firewall_expected
    for path in "${firewall_files[@]}"; do
        if [[ -e $path ]]; then cp -p -- "$path" "$firewall_backup/"; fi
    done
    if [[ $firewall_initial == active ]]; then enabled=yes; fi
    grep -Eiq "^ENABLED=${enabled}[[:space:]]*$" "$firewall_backup/ufw.conf" ||
        die 'UFW status differs from its boot configuration. Resolve the discrepancy before installing.'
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
        [[ -s /etc/letsencrypt/live/$name/privkey.pem && -s /etc/letsencrypt/renewal/$name.conf ]] ||
            die 'Certificate key or renewal configuration missing.'
        quiet 'A certificate is invalid or expires within an hour.' openssl x509 \
            -in "/etc/letsencrypt/live/$name/fullchain.pem" -checkend 3600 -checkhost "$name" -noout
    done
    install -d -m 755 "${deploy_hook%/*}"
    prepare_deploy_hook
    read_cron "$stage/cron.before"
    cp "$stage/cron.before" "$stage/cron.after"
    append_renewal_jobs
    cron_change=1
}

deploy_files() {
    local path size
    if ! id mtr-backend >/dev/null 2>&1; then
        useradd --system --user-group --no-create-home --shell /usr/sbin/nologin mtr-backend
    fi
    getent group mtr-backend >/dev/null || die 'Missing mtr-backend group.'
    install -d -m 755 "$app" "$app/bin" "$units/x-ui.service.d" "${helper%/*}" \
        "$diag" "$diag/testfiles"
    for size in 15K 17K 100M 1G; do
        path="$diag/testfiles/test-${size,,}.bin"
        truncate -s "$size" "$path"
        chmod 644 "$path"
    done
    for path in "${!changes[@]}"; do
        require_absent "$path"
        put_file "${changes[$path]}" "$path" "${modes[$path]}"
    done
}

prepare_panel_routes() {
    configure_xui_db
    inspect_database "$db"
    (( !bind_change && reality_enabled && !enabled_xhttp && !extra_count && ${#enabled_tcp_ports[@]} == 3 )) ||
        die 'Unexpected listening addresses or transport configuration.'
    check_public_hosts "$db"
    check_xray_template
    active_ports=("${enabled_tcp_ports[@]}")
    render_fresh_nginx "$legacy_diag"
    test_nginx_candidate
}

enable_panel_routes() {
    local name
    for name in panel reality shared stream; do
        put_file "${dst[$name]}" "${src[$name]}" 640
    done
    for name in panel reality; do
        ln -s "${src[$name]}" "$ngx/sites-enabled/"
    done
    quiet 'The installed nginx configuration failed validation.' nginx -t
    systemctl restart nginx
}

activate_installation() {
    prepare_panel_routes
    systemctl daemon-reload
    systemctl enable --now x-ui mtr-backend cron
    wait_ready backends_ready 'The panel, subscriptions, Xray or diagnostics service did not start.'

    enable_panel_routes
    wait_ready frontend_ready 'Could not verify the public TLS routes, subscriptions or diagnostics access restrictions.'
    check_stream
    check_clash
    check_public_hosts "$db"
    sleep 2
    backends_ready && frontend_ready || die 'The services failed the follow-up check.'

    check_cron_unchanged
    crontab "$stage/cron.after"
}

tune_system() {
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
    put_file "$stage/tuning" "$tuning" 644
    sysctl -p "$tuning" >"$stage/tuning.log" 2>&1 ||
        log 'Some network tuning options are unavailable on this kernel. Review the sysctl drop-in.'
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
    local name proxy_headers grpc_headers original="$stage/shared.original" inventory
    plain "$db"
    inventory=$(_upgrade_db_inventory "$db") || die 'Could not read the panel routes.'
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
    [[ $inventory == "$(_upgrade_db_inventory "$db")" ]] || die 'The panel routes changed. Run --sync-routes again.'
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
    systemctl disable --now x-ui.service mtr-backend.service >/dev/null 2>&1 || true
    if systemctl is-active --quiet x-ui || systemctl is-active --quiet mtr-backend; then
        log 'Could not stop the panel or diagnostics. Keeping the panel files.'
        return 1
    fi
    rm -f -- "$units/x-ui.service" "$units/x-ui.service.d/10-xui-sandbox.conf" \
        "$units/mtr-backend.service" "$helper" /usr/bin/x-ui "$deploy_hook" \
        /var/www/html/index.html "$credentials" "$tuning"
    rm -rf -- /etc/x-ui "$app" "$diag"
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
    read_cron "$stage/cron.before"
    : >"$stage/cron.after"
    append_renewal_jobs
    awk 'NR==FNR {job[$0]=1; next} !($0 in job)' "$stage/cron.after" "$stage/cron.before" >"$stage/cron.keep"
    cron_change=1
    check_cron_unchanged
    crontab "$stage/cron.keep"
    remove_sites
    if grep -Fxq '# 3x-ui-pro stream routing' "$ngx/nginx.conf"; then
        sed -e '/^# 3x-ui-pro stream routing$/d' \
            -e '\|^stream { include /etc/nginx/stream-enabled/\*\.conf; }$|d' \
            "$ngx/nginx.conf" >"$stage/nginx.conf"
        put_file "$stage/nginx.conf" "$ngx/nginx.conf" 644
    fi
    quiet 'Verify nginx.conf before restarting nginx.' nginx -t
    systemctl restart nginx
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
        log 'Installation failed. Restoring nginx and removing the incomplete installation.'
        remove_sites
        if [[ -s $stage/default && ! -L $ngx/sites-enabled/default ]]; then
            ln -s "$(<"$stage/default")" "$ngx/sites-enabled/default"
        fi
        if ! put_file "$stage/nginx.original" "$ngx/nginx.conf" ||
            ! nginx -t >"$stage/restore.log" 2>&1 || ! systemctl restart nginx; then
            log "Check nginx manually. The original configuration is in $stage/nginx.original."
            stage=
        fi
        if [[ $rollback_scope == installation ]] && ! remove_panel; then
            log 'Review the remaining panel files manually.'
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

show_results() {
    log "Installed and verified 3x-ui v$TARGET_VERSION on $domain."
    log 'Native Clash is enabled. Create a client in the panel and import its subscription URL.'
    if [[ -t 1 ]]; then
        cat "$stage/credentials"
    else
        put_file "$stage/credentials" "$credentials" 600
        log "Save the login details from $credentials privately, then delete that file."
    fi
}

# Command dispatch
prepare_run() {
    (( EUID == 0 )) || die 'Root privileges are required.'
    [[ ! -L /run/3x-ui-pro-update.lock ]] || die 'Unexpected symbolic link for the lock file.'
    exec 9>/run/3x-ui-pro-update.lock
    flock -n 9 || die 'Another installation, upgrade or renewal is in progress.'
    require_absent "$marker"
    if (( sync_routes )); then
        # A route refresh never replaces the database or the Telegram stream.
        require_absent "$clash_vault/current"
    else
        check_addon_state
    fi

    stage=$(mktemp -d -- /var/lib/3x-ui-pro-install.XXXXXXXX)
    private_dir "$stage"
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
}

prepare_installation() {
    step 1 'Checking the server and dependencies.'
    require_absent /etc/x-ui "$app" /usr/bin/x-ui
    read_domains
    nginx_paths
    check_fresh_host
    ensure_space "$stage" 786432
    ensure_space /usr/local 262144

    # Package installation may create nginx sites or service units.
    install_packages
    check_fresh_host

    step 2 "Checking DNS for $domain and $reality_domain."
    check_dns

    step 3 'Preparing the 3x-ui release, Clash rules and diagnostics.'
    resolve_install_release
    new_settings
    plan_release
    prepare_assets
    managed_tcp_ports=(8443 "$ws_port" "$trojan_port")
}

install_panel() {
    rollback_scope=installation
    deploy_files
    printf 'Panel: https://%s/%s/\nUsername: %s\nPassword: %s\nDiagnostics: https://%s/%s/diag/\n' \
        "$domain" "$panel_path" "$config_username" "$config_password" "$domain" "$panel_path" >"$stage/credentials"
    activate_installation
    rollback_scope=none firewall_pending=0
}

main() {
    parse_arguments "$@"
    prepare_run

    if (( sync_routes )); then
        sync_panel_routes
        return
    fi
    if [[ $uninstall == y ]]; then
        uninstall_xui
        return
    fi

    prepare_installation
    step 4 'Configuring and checking the firewall.'
    configure_firewall
    check_firewall
    step 5 'Preparing nginx and HTTPS certificates.'
    prepare_webroot
    issue_certificates
    step 6 "Starting 3x-ui v$TARGET_VERSION and verifying the panel, subscriptions and diagnostics."
    install_panel
    show_results
    tune_system
}

main "$@"
