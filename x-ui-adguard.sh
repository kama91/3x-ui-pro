#!/usr/bin/env bash
# x-ui-adguard.sh — install AdGuard Home behind the existing 3x-ui panel domain
#
# AdGuard Home listens on loopback. nginx serves DNS-over-HTTPS at /dns-query
# and the admin UI at /adg-<random>/ on the panel domain.
# Re-running this script keeps the existing configuration and credentials.
#
# Usage:
#   bash x-ui-adguard.sh                # install / repair
#   bash x-ui-adguard.sh -uninstall y   # remove AdGuard Home + nginx config
#
# Run before staging native Clash. Its rollback snapshot includes the panel site.
set +x
set -Eeuo pipefail

XUIDB="/etc/x-ui/x-ui.db"
AGH_DIR="/opt/AdGuardHome"
AGH_YAML="${AGH_DIR}/AdGuardHome.yaml"
AGH_SNIPPET="/etc/nginx/snippets/adguard.conf"
AGH_MAPS="/etc/nginx/sites-available/00-maps.conf"
AGH_SERVICE="AdGuardHome"

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
blue()  { printf '\033[34m[*] %s\033[0m\n' "$*"; }
die()   { red "ERROR: $*" >&2; exit 1; }

# Command line and preflight
parse_arguments() {
    while (( $# )); do
        case "$1" in
            -uninstall)
                uninstall="${2:-}"
                shift 2
                ;;
            *)
                die "Unknown argument: $1 (supported: -uninstall y)"
                ;;
        esac
    done
}

lock_maintenance() {
    [[ ! -L /run/3x-ui-pro-update.lock ]] || die 'Unexpected lock file symlink.'
    exec 9>/run/3x-ui-pro-update.lock
    flock -n 9 || die 'Another 3x-ui maintenance task is running.'
    [[ ! -e /var/lib/3x-ui-pro-update.pending ]] || die 'Resolve the unfinished panel upgrade first.'
    [[ ! -e /var/backups/3x-ui-pro-clash/current ]] ||
        die 'Roll back the native Clash migration before changing the panel site.'
}

# Both panel templates terminate TLS on 7443. Only the hardened one binds
# exclusively to loopback and uses per-route connection and request limits.
find_panel_site() {
    local site

    blue "Detecting panel domain..."
    vhost=""
    for site in /etc/nginx/sites-available/*; do
        [[ -f $site && ! -L $site ]] || continue
        grep -Eq '^[[:space:]]*listen (127\.0\.0\.1:)?7443 ssl( http2)? proxy_protocol;' "$site" || continue
        [[ -z $vhost ]] || die 'More than one panel site listens on 7443.'
        vhost=$site
    done
    [[ -n $vhost ]] || die 'Panel site on port 7443 not found.'

    domain=${vhost##*/}
    [[ $domain =~ ^[A-Za-z0-9.-]+$ && /etc/nginx/sites-enabled/$domain -ef $vhost ]] &&
        grep -Fqx "    server_name $domain;" "$vhost" || die 'Unexpected panel site layout.'
    [[ ! -L $AGH_SNIPPET && ( ! -e $AGH_SNIPPET || -f $AGH_SNIPPET ) ]] ||
        die 'Unexpected AdGuard snippet file.'

    hardened=0
    if grep -Fq 'listen 127.0.0.1:7443 ssl' "$vhost"; then
        hardened=1
        [[ -f $AGH_MAPS && ! -L $AGH_MAPS && /etc/nginx/sites-enabled/00-maps.conf -ef $AGH_MAPS ]] ||
            die 'Unexpected nginx maps layout.'
    fi
}

prepare_run() {
    [[ $EUID -eq 0 ]] || die "Run as root: sudo bash $0"
    parse_arguments "$@"
    lock_maintenance
    find_panel_site
}

# nginx routes for hardened and legacy panel sites
# BEGIN shared _nginx_limit_zones _nginx_headers _nginx_adguard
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
# END shared

legacy_adguard() {
    cat <<EOF
    # AdGuard Home — DNS-over-HTTPS (standard path, no auth: DoH clients
    # can't log in; the endpoint only answers DNS wireformat)
    location /dns-query {
        proxy_pass http://127.0.0.1:${agh_web_port};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_buffering off;
        # server-level proxy_intercept_errors would rewrite DoH error bodies
        proxy_intercept_errors off;
        access_log off;
    }

    # AdGuard Home admin UI (random path). The UI uses relative URLs, so a
    # trailing-slash proxy_pass works; Location headers and the session
    # cookie (Path=/) still need rewriting to the sub-path.
    location /${agh_path}/ {
        proxy_pass http://127.0.0.1:${agh_web_port}/;
        proxy_redirect / /${agh_path}/;
        proxy_cookie_path / /${agh_path}/;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 300s;
        proxy_intercept_errors off;
        add_header X-Robots-Tag "noindex, nofollow" always;
    }
    location = /${agh_path} { return 302 /${agh_path}/; }
EOF
}

# Preserve the site-specific maps and replace only the known zone definitions.
adguard_maps() {
    local agh_path=''
    if (( $1 )); then agh_path=installed; fi
    sed '/^limit_req_zone .* zone=xui_diag:/q' "$AGH_MAPS"
    _nginx_limit_zones
}

# Keep the rollback traps inside this subshell. Only replace files after
# checking both the panel include and the expected nginx limit zones.
configure_routes() (
    local enable=$1 work armed=0 current=0 proxy_headers agh_port=${agh_web_port:-}
    work=$(mktemp -d /run/3x-ui-adguard.XXXXXXXX)
    restore_routes() {
        cp -p "$work/site" "$vhost" || return 1
        if (( hardened )); then cp -p "$work/maps" "$AGH_MAPS" || return 1; fi
        if [[ -e $work/snippet ]]; then
            cp -p "$work/snippet" "$AGH_SNIPPET" || return 1
        else
            rm -f "$AGH_SNIPPET" || return 1
        fi
        nginx -t &>/dev/null && systemctl reload nginx
    }
    cleanup_routes() {
        if (( armed )) && ! restore_routes; then
            die "Could not reload the original nginx configuration. Saved files: $work"
        fi
        rm -rf -- "$work"
    }
    trap cleanup_routes EXIT
    trap 'exit 1' HUP INT TERM
    cp -p "$vhost" "$work/site"
    if [[ -f $AGH_SNIPPET ]]; then cp -p "$AGH_SNIPPET" "$work/snippet"; fi
    if grep -Fq 'snippets/adguard.conf' "$vhost"; then current=1; fi
    awk -v enabled="$enable" '
        $1=="include" && $2=="/etc/nginx/snippets/adguard.conf;" { old++; next }
        $1=="include" && $2=="/etc/nginx/snippets/includes.conf;" {
            if (enabled) print "    include /etc/nginx/snippets/adguard.conf;"
            shared++
        }
        {print}
        END {if (shared!=1 || old>1) exit 1}
    ' "$vhost" >"$work/next-site" || die 'Unexpected panel include layout.'

    if (( hardened )); then
        cp -p "$AGH_MAPS" "$work/maps"
        adguard_maps "$current" >"$work/expected"
        cmp -s "$work/expected" "$AGH_MAPS" || die 'Unexpected nginx limit zones.'
        adguard_maps "$enable" >"$work/next-maps"
    fi
    if (( enable )); then
        if (( hardened )); then
            proxy_headers=$(_nginx_headers proxy)
            _nginx_adguard >"$work/next-snippet"
        else
            legacy_adguard >"$work/next-snippet"
        fi
    fi

    armed=1
    if (( enable )); then install -m 640 "$work/next-snippet" "$AGH_SNIPPET"; fi
    if (( hardened )); then cat "$work/next-maps" >"$AGH_MAPS"; fi
    cat "$work/next-site" >"$vhost"
    if (( ! enable )); then rm -f "$AGH_SNIPPET"; fi
    nginx -t &>/dev/null && systemctl reload nginx || die 'Could not apply the proposed nginx routes.'
    armed=0
)

# AdGuard Home installation and removal
uninstall_adguard() {
    blue "Uninstalling AdGuard Home..."
    configure_routes 0
    systemctl stop "$AGH_SERVICE" 2>/dev/null || true
    [[ -x "${AGH_DIR}/AdGuardHome" ]] && "${AGH_DIR}/AdGuardHome" -s uninstall 2>/dev/null || true
    rm -rf "$AGH_DIR"
    green "AdGuard Home removed."
}

rand_str() { tr -dc 'a-zA-Z0-9' </dev/urandom | head -c "$1" || true; }

free_port() {
    local port
    while true; do
        port=$(( ((RANDOM << 15) | RANDOM) % 49152 + 10000 ))
        if ! ss -Hln "sport = :$port" 2>/dev/null | grep -q .; then
            echo "$port"
            return
        fi
    done
}

select_admin_path() {
    agh_path=""
    if [[ -f "$AGH_SNIPPET" ]]; then
        agh_path=$(grep -oP 'location /\Kadg-[a-zA-Z0-9]+' "$AGH_SNIPPET" | head -1 || true)
    fi

    if [[ -n "$agh_path" ]]; then
        blue "Admin path reused: /${agh_path}/"
    else
        agh_path="adg-$(rand_str 12)"
        blue "Admin path generated: /${agh_path}/"
    fi
}

select_ports() {
    agh_web_port=""
    if [[ -f "$AGH_YAML" ]]; then
        agh_web_port=$(grep -oP '^\s*address:\s*127\.0\.0\.1:\K\d+' "$AGH_YAML" | head -1 || true)
    fi

    if [[ -n "$agh_web_port" ]]; then
        blue "Web port reused: $agh_web_port"
    else
        agh_web_port=$(free_port)
        blue "Web port generated: $agh_web_port"
    fi
    agh_dns_port=$(free_port)
}

install_dependencies() {
    blue "Installing packages..."
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q curl tar ca-certificates apache2-utils
}

install_adguard_binary() {
    local agh_arch
    case "$(uname -m)" in
        x86_64)  agh_arch="amd64" ;;
        aarch64) agh_arch="arm64" ;;
        armv7l)  agh_arch="armv7" ;;
        *) die "Unsupported architecture: $(uname -m)" ;;
    esac

    if [[ -x "${AGH_DIR}/AdGuardHome" ]]; then
        blue "AdGuard Home binary already present — keeping it (it self-updates from the UI)."
        return
    fi

    blue "Downloading AdGuard Home (linux_${agh_arch})..."
    curl -fsSL "https://github.com/AdguardTeam/AdGuardHome/releases/latest/download/AdGuardHome_linux_${agh_arch}.tar.gz" \
        | tar -xz -C /opt
    [[ -x "${AGH_DIR}/AdGuardHome" ]] || die "Download/extract failed — ${AGH_DIR}/AdGuardHome missing"
}

seed_config() {
    local agh_hash
    new_credentials=0
    agh_user="admin"
    agh_pass=""

    if [[ -f "$AGH_YAML" ]]; then
        blue "Existing AdGuardHome.yaml found — keeping settings and credentials."
        return
    fi

    blue "Generating AdGuardHome.yaml..."
    new_credentials=1
    agh_pass=$(rand_str 20)
    agh_hash=$(htpasswd -niB x <<<"$agh_pass" | cut -d: -f2)
    [[ "$agh_hash" == \$2* ]] || die "bcrypt hash generation failed (htpasswd)"

    systemctl stop "$AGH_SERVICE" 2>/dev/null || true
    cat > "$AGH_YAML" <<EOF
http:
  address: 127.0.0.1:${agh_web_port}
users:
  - name: ${agh_user}
    password: ${agh_hash}
auth_attempts: 5
block_auth_min: 15
theme: auto
dns:
  bind_hosts:
    - 127.0.0.1
  port: ${agh_dns_port}
  upstream_dns:
    - https://dns.cloudflare.com/dns-query
    - https://dns.google/dns-query
    - https://dns.quad9.net/dns-query
  bootstrap_dns:
    - 1.1.1.1
    - 8.8.8.8
    - 9.9.9.9
  trusted_proxies:
    - 127.0.0.0/8
tls:
  enabled: false
  allow_unencrypted_doh: true
filters:
  - enabled: true
    url: https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt
    name: AdGuard DNS filter
    id: 1
schema_version: 28
EOF
    chmod 600 "$AGH_YAML"
}

start_service() {
    if systemctl list-unit-files --type=service 2>/dev/null | grep -q "^${AGH_SERVICE}\.service"; then
        blue "Restarting AdGuard Home service..."
        systemctl restart "$AGH_SERVICE"
    else
        blue "Installing AdGuard Home service..."
        "${AGH_DIR}/AdGuardHome" -s install
    fi
}

wait_for_service() {
    local attempt
    blue "Waiting for AdGuard Home to come up..."
    for attempt in $(seq 1 20); do
        if curl -fso /dev/null "http://127.0.0.1:${agh_web_port}/"; then
            return
        fi
        sleep 0.5
    done
    die "AdGuard Home did not start on 127.0.0.1:${agh_web_port} — check: journalctl -u ${AGH_SERVICE}"
}

check_doh() {
    local doh_status

    # Send the RFC 8484 example query for www.example.com directly to AdGuard.
    doh_status=$(curl -so /dev/null -w '%{http_code}' \
        -H 'Accept: application/dns-message' \
        "http://127.0.0.1:${agh_web_port}/dns-query?dns=AAABAAABAAAAAAAAA3d3dwdleGFtcGxlA2NvbQAAAQAB" || true)

    if [[ "$doh_status" == "200" ]]; then
        green "DoH endpoint answers (HTTP 200)."
    else
        red "DoH self-test returned HTTP ${doh_status} (expected 200) — check AdGuard Home logs."
    fi
}

show_results() {
    echo
    green "══════════════════════════════════════════════"
    green " AdGuard Home installed"
    green "══════════════════════════════════════════════"
    printf "\n  Admin UI:  https://%s/%s/\n" "$domain" "$agh_path"
    if [[ $new_credentials -eq 1 ]]; then
        printf "  Login:     %s\n" "$agh_user"
        printf "  Password:  %s\n" "$agh_pass"
        echo
        red   "  Save the password now — it is stored only as a bcrypt hash in ${AGH_YAML}."
    else
        printf "  Login:     unchanged (existing credentials kept)\n"
    fi
    printf "\n  DNS-over-HTTPS for clients:\n"
    printf "    https://%s/dns-query\n" "$domain"
    echo
}

main() {
    local uninstall=""
    local vhost domain hardened
    local agh_path agh_web_port agh_dns_port
    local new_credentials agh_user agh_pass

    prepare_run "$@"

    if [[ $uninstall == y ]]; then
        uninstall_adguard
        return
    fi

    [[ -f "$XUIDB" ]] || die "x-ui.db not found at $XUIDB — install 3x-ui first"
    select_admin_path
    select_ports
    install_dependencies
    install_adguard_binary
    seed_config
    start_service
    wait_for_service

    blue "Testing and applying nginx routes..."
    configure_routes 1
    green "nginx reloaded OK."
    check_doh
    show_results
}

main "$@"
