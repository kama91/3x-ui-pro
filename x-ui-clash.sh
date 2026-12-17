#!/usr/bin/env bash
# Standalone migration from the 3x-ui-pro Clash template to native panel profiles.
# Use x-ui-migrate.sh first if needed. No installers, package downloads or cron jobs.
set +x
set -Eeuo pipefail
shopt -s inherit_errexit
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
unset CDPATH BASH_ENV ENV
cd /

readonly db=/etc/x-ui/x-ui.db
readonly app=/usr/local/x-ui/x-ui
readonly tpl=/var/www/subpage/clash.yaml.tpl
readonly vault=/var/backups/3x-ui-pro-clash
readonly shared=/etc/nginx/snippets/includes.conf
readonly keys="'subClashEnable','subClashPath','subClashURI','subClashRules','subClashEnableRouting','subClashAutoDetect','subClashUserAgentRegex'"
readonly agent_regex='(?i)(clash|mihomo|rabbit-hole|stash|surfboard)'

# Keep the previous phase available to the EXIT trap until verification succeeds.
work='' snapshot='' tmp=''
phase=original armed=0
site='' domain='' sub_path='' panel_path='' port=''
pid='' token='' legacy=0

log() { printf '%s\n' "$*" >&2; }
fail() { log "ERROR: $*"; exit 1; }

usage() {
    cat <<'HELP'
sudo bash x-ui-clash.sh [--check | --stage | --verify | --switch | --rollback]

--check     Inspect the installation and test the proposed nginx configuration.
            This is the default. No changes are applied.
--stage     Enable native YAML at /mihomo/<subscription-id>. Keep the old URL
            on its existing generator until you explicitly select --switch.
--verify    Test the staged or active profile with a test subscription ID.
--switch    Verify the staged profile, switch existing URLs to native detection
            and check that old provider requests still return links.
--rollback  Restore only the managed settings and site from before --stage.

Fresh native installations support --check and --verify only.
Use a dedicated active test subscription for --verify and --switch.
Enter its ID at the hidden prompt. Never put it on the command line.
The native profile disables LAN access. It keeps the original routing and DNS.
The panel and subscription servers reload via HUP. Xray is not restarted by this script.
HELP
}

parse_arguments() {
    (( $# <= 1 )) || fail 'Select a single mode. Do not pass subscription IDs as arguments.'
    mode=${1:---check}
    case $mode in
        -h|--help) usage; exit 0 ;;
        --check|--stage|--switch|--verify|--rollback) ;;
        *) usage >&2; fail 'Unknown option.' ;;
    esac
}

# File and database access

regular() {
    [[ -f $1 && ! -L $1 && $(realpath -e -- "$1") == "$1" ]] ||
        fail "Expected a regular file with no symlinks in its path: $1"
}

private_dir() {
    [[ -d $1 && ! -L $1 && $(realpath -e -- "$1") == "$1" &&
       $(stat -c '%u:%a' -- "$1") == 0:700 ]] || fail "Expected a private root directory: $1"
}

# Atomic replacement on the destination filesystem, including for the state marker.
put() {
    local src=$1 dest=$2
    [[ ! -L $dest ]] || fail 'Refusing to overwrite a symbolic link.'
    tmp=$(mktemp -- "${dest%/*}/.xui-clash.XXXXXXXX")
    cp --preserve=mode,ownership -- "$src" "$tmp"
    mv -fT -- "$tmp" "$dest"
    tmp=
}

read_db() {
    sqlite3 -batch -bail -init /dev/null -readonly -noheader -cmd '.timeout 5000' \
        -cmd 'PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; BEGIN;' "$db" 2>"$work/sql.err"
}

# JSON keeps multiline YAML, quotes and empty strings intact. Never source DB data.
read_settings() {
    local names=$1 dest=$2
    read_db <<SQL | jq -ceS '
        if (type != "object" or any(.[]; type != "string")) then error("Invalid or duplicate setting")
        else . end' >"$dest" 2>"$work/json.err"
SELECT CASE WHEN count(*)=count(DISTINCT key) THEN json_group_object(key,value)
            ELSE 'null' END FROM settings WHERE key IN ($names);
SQL
}

read_clash() {
    read_settings "$keys" "$1" || fail 'Could not read Clash settings. Check for duplicate keys.'
}

# Panel and subscription layout

inspect_panel() {
    local version envfile
    regular "$app"
    regular "$db"
    regular "$shared"
    version=$("$app" -v 2>/dev/null) || fail 'Cannot determine the installed panel version.'
    [[ $version =~ ^(x-ui[[:blank:]]+)?v?((0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2})$ ]] ||
        fail 'Expected a stable 3x-ui version in major.minor.patch format.'
    printf '%s\n' 3.12.0 "${BASH_REMATCH[2]}" | sort -VC ||
        fail 'This add-on requires 3x-ui v3.12.0 or later. Run x-ui-migrate.sh first.'
    if [[ $mode != --rollback ]]; then
        systemctl is-active --quiet nginx || fail 'nginx is not active.'
    fi
    pid=$(systemctl show -p MainPID --value x-ui)
    if [[ $mode == --rollback && $pid == 0 ]]; then
        [[ $(systemctl show -p FragmentPath --value x-ui) == /etc/systemd/system/x-ui.service ]] ||
            fail 'Cannot identify the stopped x-ui service.'
        : >"$work/env"
    else
        [[ $pid =~ ^[1-9][0-9]*$ && $(readlink "/proc/$pid/exe") == "$app" ]] ||
            fail 'Expected the standard running x-ui service.'
        tr '\0' '\n' <"/proc/$pid/environ" >"$work/env"
    fi
    for envfile in "$work/env" /etc/default/x-ui /usr/local/x-ui/.env; do
        if [[ -f $envfile ]] && grep -Eq '^[[:space:]]*(export[[:space:]]+)?XUI_(DB_TYPE|DB_DSN|DB_FOLDER|MAIN_FOLDER|PORT)=' "$envfile"; then
            fail 'Custom XUI database, path or port overrides are not supported.'
        fi
    done
    rm -f -- "$work/env"
}

read_subscription_layout() {
    local path name url label
    read_settings "'subEnable','subPath','subURI','subPort','subJsonPath','subJsonEnable','webBasePath','subListen','subCertFile','subKeyFile'" \
        "$work/layout.json" || fail 'Could not read the subscription settings.'
    jq -e '(.subEnable // "true") == "true" and
           ((.subListen // "") | IN("", "0.0.0.0", "::", "127.0.0.1")) and
           (.subCertFile | length > 0) and (.subKeyFile | length > 0) and
           all(.[]; test("[[:cntrl:]]") | not)' "$work/layout.json" >/dev/null ||
        fail 'Expected enabled HTTPS subscriptions on the local server.'
    port=$(jq -er .subPort "$work/layout.json")
    [[ $port =~ ^[1-9][0-9]{3,4}$ && $port -ge 10000 && $port -le 59151 ]] ||
        fail 'Nonstandard subscription port.'

    for name in subPath webBasePath subJsonPath; do
        if [[ $name == subJsonPath ]] &&
           jq -e '(.subJsonPath // "") == "" and .subJsonEnable != "true"' "$work/layout.json" >/dev/null; then
            continue
        fi
        path=$(jq -er --arg name "$name" '.[$name]' "$work/layout.json")
        [[ $path =~ ^/?([a-zA-Z0-9_-]{1,128})/?$ ]] || fail "Unsupported $name."
        path=${BASH_REMATCH[1]}
        [[ $path != mihomo ]] || fail 'The /mihomo/ path is already in use.'
        case $name in
            subPath) sub_path=$path ;;
            webBasePath) panel_path=$path ;;
        esac
    done

    url=$(jq -er .subURI "$work/layout.json")
    label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
    [[ $url =~ ^https://($label(\.$label)+)(:443)?/$sub_path/?$ ]] ||
        fail 'Expected the standard HTTPS subscription URL.'
    domain=${BASH_REMATCH[1],,}
    [[ ${#domain} -le 253 && $sub_path != "$panel_path" ]] || fail 'Invalid domain or path conflict.'
}

check_panel_site() {
    site="/etc/nginx/sites-available/$domain"
    regular "$site"
    [[ $(readlink -f "/etc/nginx/sites-enabled/$domain") == "$site" ]] ||
        fail 'The main nginx site is not enabled as expected.'
    grep -Eq '^[[:space:]]*listen (127\.0\.0\.1:)?7443 ssl.*proxy_protocol;' "$site" &&
        grep -Fq "server_name $domain;" "$site" &&
        grep -Fq "proxy_pass https://127.0.0.1:$port;" "$shared" ||
        fail 'Expected the original or updated 3x-ui-pro nginx layout.'
}

check_clash_routes() {
    # Fresh installations have native routes in the shared snippet and no
    # migration snapshot. Never create or restore a legacy site for them.
    if grep -Fqx '    # 3x-ui-pro native Clash subscriptions' "$shared"; then
        [[ -z $snapshot ]] || fail 'The native installation conflicts with a saved Clash migration.'
        [[ $mode == --check || $mode == --verify ]] ||
            fail 'Clash was installed natively. Only --check and --verify apply.'
        grep -Fq "location ~ \"^/(mihomo|$sub_path)/" "$shared" &&
            native_clash_valid <"$work/live.json" ||
            fail 'Expected the native Clash routes and settings from the installer.'
        phase=native
        return
    fi
    grep -Fq "location /$sub_path/ {" "$shared" &&
        grep -Fq 'if ($serve_clash_yaml = 1)' "$shared" ||
        fail 'Expected the original Clash subscription routes.'
    if grep -Eq '^[[:space:]]*listen 7443 ssl' "$site"; then
        legacy=1
        log 'Original dual-site layout detected. Only the main site will select native YAML.'
    fi
}

# Native profiles and nginx routes
# BEGIN shared native_clash_rules native_clash_settings native_clash_valid _nginx_native_clash_maps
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
# END shared

# Accept only the repository template after reversing its two installation-time
# substitutions. This prevents a local template from overriding native proxies.
build_profile() {
    regular "$tpl"
    awk -v url="https://$domain/$sub_path/" '
      $1 == "url:" && $2 == (url "${SUB_ID}?provider=1") {
        print "    url: https://${DOMAIN}/${SUB_PATH}/${SUB_ID}?provider=1"
        replaced++; next
      }
      { print }
      END { if (replaced != 1) exit 1 }
    ' "$tpl" >"$work/stock.yaml" || fail 'The installed Clash provider URL is not the expected URL.'
    native_clash_rules "$work/stock.yaml" "$work/clash-native.yaml" ||
        fail 'The Clash template differs from the supported revision. Review local customizations first.'
}

# Add a main-site regex before the shared include. nginx uses the first matching
# regex. Keep the legacy handler available for rollback and leave diagnostics alone.
# There is no new location on the REALITY virtual host.
render_site() {
    local state=$1 file=$2 route=mihomo
    if [[ $state == native ]]; then route="(mihomo|$sub_path)"; fi
    {
        echo '# BEGIN 3x-ui-pro native Clash maps'
        _nginx_native_clash_maps
        echo '# END 3x-ui-pro native Clash maps'
    } >"$work/maps"
    cat >"$work/location" <<EOF
    # BEGIN 3x-ui-pro native Clash ($state)
    location ~ "^/$route/[^/]+\$" {
        if (\$request_method !~ ^(GET|HEAD)\$) { return 405; }
EOF
    if [[ $state == native && $legacy == 1 ]]; then
        # Older installations expose subPath on BOTH sites. Global panel UA
        # detection would change provider responses on the untouched second site.
        # Keep the original UA decision there and route only the main site.
        cat >>"$work/location" <<EOF
        if (\$serve_clash_yaml = 1) {
            rewrite ^/$sub_path/([a-zA-Z0-9_-]+)\$ /mihomo/\$1 break;
        }
EOF
    fi
    cat >>"$work/location" <<EOF
        access_log off;
        error_log /var/log/nginx/error.log crit;
        proxy_intercept_errors off;
        proxy_redirect off;
        proxy_ssl_verify on;
        proxy_ssl_verify_depth 3;
        proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
        proxy_ssl_server_name on;
        proxy_ssl_name $domain;
        proxy_set_header Host $domain;
        proxy_set_header X-Forwarded-Host $domain;
        proxy_set_header X-Forwarded-Port 443;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header Forwarded "";
        proxy_set_header CF-Connecting-IP "";
        proxy_set_header True-Client-IP "";
        proxy_set_header User-Agent \$xui_mihomo_agent;
        proxy_set_header Accept \$xui_mihomo_accept;
        proxy_hide_header Profile-Update-Interval;
        add_header Profile-Update-Interval \$xui_mihomo_interval;
        proxy_hide_header Cache-Control;
        add_header Cache-Control "private, no-store" always;
        add_header Vary "User-Agent, Accept" always;
        add_header Referrer-Policy no-referrer always;
        add_header X-Content-Type-Options nosniff always;
EOF
    if grep -Fq 'limit_req zone=xui_sub ' "$shared"; then
        cat >>"$work/location" <<'EOF'
        limit_req zone=xui_sub burst=40 nodelay;
        limit_req zone=xui_sub_all burst=100 nodelay;
        limit_conn xui_sub_peer 32;
        limit_conn xui_sub_total 256;
EOF
    else
        printf '%s\n' '        limit_conn per_ip 32;' >>"$work/location"
    fi
    cat >>"$work/location" <<EOF
        proxy_pass https://127.0.0.1:$port;
    }
    # END 3x-ui-pro native Clash
EOF
    cat "$work/maps" >"$file"
    awk -v snippet="$work/location" '
      $1=="include" && $2=="/etc/nginx/snippets/includes.conf;" {
          while ((getline line <snippet)>0) print line
          close(snippet); n++
      }
      {print}
      END {if(n!=1) exit 1}
    ' "$work/original.site" >>"$file" || fail 'Expected exactly one shared include in the main site.'
    chmod --reference="$work/original.site" "$file"
    chown --reference="$work/original.site" "$file"
}

test_site() {
    local f sites="$work/sites"
    mkdir -p "$sites"
    for f in /etc/nginx/sites-enabled/*; do
        [[ ${f##*/} == "$domain" ]] && continue
        [[ -f $f ]] || fail 'Unexpected file in sites-enabled.'
        ln -sfn -- "$f" "$sites/${f##*/}"
    done
    cp -- "$1" "$sites/$domain"
    sed "s|/etc/nginx/sites-enabled/|$sites/|g" /etc/nginx/nginx.conf >"$work/nginx.conf"
    grep -Fq "$sites/*" "$work/nginx.conf" || fail 'Unrecognized nginx.conf include layout.'
    nginx -t -c "$work/nginx.conf" >"$work/nginx-test.log" 2>&1 ||
        fail 'The proposed configuration failed nginx -t. No candidate files were installed.'
}

check_existing_settings() {
    jq -e '(.subClashEnable // "false") == "false" and
           (.subClashEnableRouting // "false") == "false" and
           (.subClashAutoDetect // "false") == "false" and
           (.subClashRules // "") == "" and (.subClashURI // "") == "" and
           (.subClashUserAgentRegex // "") == ""' "$work/live.json" >/dev/null ||
        fail 'Custom or active native Clash settings detected. Refusing to overwrite them.'
    if grep -Eq 'xui_mihomo_|/mihomo(/|[^a-zA-Z])' "$site" "$shared" ||
       grep -Fq 'location ^~ /'"$sub_path"'/' "$shared"; then
        fail 'A native route or conflicting nginx location already exists.'
    fi
}

prepare_profiles() {
    build_profile
    cp -p -- "$site" "$work/original.site"
    cp -- "$work/live.json" "$work/original.json"
    native_clash_settings "$work/clash-native.yaml" false >"$work/staged.json"
    if (( legacy )); then
        cp "$work/staged.json" "$work/native.json"
    else
        jq -cS '.subClashAutoDetect="true"' "$work/staged.json" >"$work/native.json"
    fi
}

# Exercise forward and rollback transactions on a scratch table.
# The live database is opened read-only throughout --check.
check_settings_transactions() {
    sqlite3 -batch -bail -init /dev/null "$work/scratch.db" \
        'CREATE TABLE settings(id INTEGER PRIMARY KEY, key TEXT, value TEXT);' ||
        fail 'Could not create the private SQLite check database.'
    printf '{}\n' >"$work/empty.json"
    write_settings "$work/empty.json" "$work/original.json" "$work/scratch.db" &&
        write_settings "$work/original.json" "$work/staged.json" "$work/scratch.db" &&
        write_settings "$work/staged.json" "$work/native.json" "$work/scratch.db" &&
        write_settings "$work/native.json" "$work/original.json" "$work/scratch.db" ||
        fail 'The SQLite transaction check failed. Check sqlite3 JSON and readfile support.'
}

plan() {
    local name
    check_existing_settings
    prepare_profiles
    check_settings_transactions
    for name in staged native; do
        render_site "$name" "$work/$name.site"
        test_site "$work/$name.site"
    done
    log 'Validated the original template, routing profile and both nginx configurations.'
}

# The CLI reads JSON files from a private directory. Only the seven named keys
# are writable. Compare both directions in the write transaction to catch races.
write_settings() {
    local before=$1 after=$2 destination=${3:-$db}
    sqlite3 -batch -bail -init /dev/null -cmd '.timeout 5000' "$destination" >"$work/write.log" 2>&1 <<SQL
PRAGMA trusted_schema=OFF;
BEGIN IMMEDIATE;
CREATE TEMP TABLE expected(k TEXT PRIMARY KEY, v TEXT NOT NULL);
CREATE TEMP TABLE wanted(k TEXT PRIMARY KEY CHECK(k IN ($keys)), v TEXT NOT NULL);
INSERT INTO expected SELECT key,value FROM json_each(CAST(readfile('$before') AS TEXT));
INSERT INTO wanted SELECT key,value FROM json_each(CAST(readfile('$after') AS TEXT));
CREATE TEMP TABLE guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO guard SELECT json_valid(CAST(readfile('$before') AS TEXT)) AND json_valid(CAST(readfile('$after') AS TEXT));
CREATE TEMP VIEW live AS SELECT key AS k,value AS v FROM settings WHERE key IN ($keys);
INSERT INTO guard SELECT (SELECT count(*) FROM live)=(SELECT count(*) FROM expected)
    AND NOT EXISTS(SELECT * FROM live EXCEPT SELECT * FROM expected)
    AND NOT EXISTS(SELECT * FROM expected EXCEPT SELECT * FROM live);
DELETE FROM settings WHERE key IN ($keys) AND key NOT IN (SELECT k FROM wanted);
UPDATE settings SET value=(SELECT v FROM wanted WHERE k=settings.key)
    WHERE key IN (SELECT k FROM wanted) AND value IS NOT (SELECT v FROM wanted WHERE k=settings.key);
INSERT INTO settings(key,value) SELECT k,v FROM wanted WHERE NOT EXISTS(SELECT 1 FROM settings WHERE key=wanted.k);
INSERT INTO guard SELECT (SELECT count(*) FROM live)=(SELECT count(*) FROM wanted)
    AND NOT EXISTS(SELECT * FROM live EXCEPT SELECT * FROM wanted)
    AND NOT EXISTS(SELECT * FROM wanted EXCEPT SELECT * FROM live);
COMMIT;
SQL
}

# Persistent migration state

read_phase() {
    [[ -e $vault || -L $vault ]] || return 0
    private_dir "$vault"
    [[ -e $vault/current || -L $vault/current ]] || return 0
    regular "$vault/current"
    local id
    id=$(<"$vault/current")
    [[ $id =~ ^[0-9]{8}T[0-9]{6}Z-[a-zA-Z0-9]{8}$ ]] || fail 'Invalid snapshot ID.'
    snapshot="$vault/$id"
    private_dir "$snapshot"
    regular "$snapshot/manifest"
    (cd "$snapshot" && sha256sum --strict --status -c manifest) ||
        fail 'The migration snapshot failed verification.'
    cmp -s "$work/layout.json" "$snapshot/layout.json" ||
        fail 'The subscription layout has changed since staging. Review the saved site first.'
    regular "$snapshot/phase"
    phase=$(<"$snapshot/phase")
    case $phase in
        original|staged|native) ;;
        *) fail 'Invalid saved phase.' ;;
    esac
    if [[ -e $snapshot/pending ]]; then
        [[ $mode == --rollback ]] || fail 'Interrupted change detected. Use --rollback.'
    else
        cmp -s "$snapshot/$phase.json" "$work/live.json" &&
            cmp -s "$snapshot/$phase.site" "$site" ||
            fail 'The managed settings or nginx site were edited separately. Review the snapshot before proceeding.'
    fi
}

save_plan() {
    if [[ ! -e $vault ]]; then install -d -m 700 -- "$vault"; fi
    private_dir "$vault"
    snapshot=$(mktemp -d "$vault/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXXXX")
    private_dir "$snapshot"
    cp -p -- "$work"/{original,staged,native}.{json,site} "$work/layout.json" "$work/clash-native.yaml" "$snapshot/"
    (cd "$snapshot" && sha256sum *.site *.json clash-native.yaml >manifest)
    printf 'original\n' >"$snapshot/phase"
    printf '%s\n' "${snapshot##*/}" >"$work/current"
    put "$work/current" "$vault/current"
    sync -f "$vault"
    log "Saved the original site, Clash settings and proposed profiles in $snapshot."
}

# Subscription and service checks

# Local TLS only. Keep the token out of command arguments and shell tracing.
request() {
    local uri=$1 agent=$2
    curl -q --silent --fail --noproxy '*' --resolve "$domain:443:127.0.0.1" \
        --max-time 10 --connect-timeout 2 --max-filesize 16777216 \
        -A "$agent" -H 'Accept: */*' -D "$work/headers" -o "$work/body" \
        --config - <<<"url = \"https://$domain/$uri\""
}

get_test_id() {
    log 'Use a dedicated active test subscription. The panel may record a fetch.'
    printf 'Test subscription ID (hidden): ' >&2
    IFS= read -rs token || fail 'No test ID received.'
    printf '\n' >&2
    [[ $token =~ ^[A-Za-z0-9_-]{1,128}$ ]] || fail 'Enter the ID only, without the URL.'
}

yaml_ok() {
    request "$1" "$2" &&
        grep -Eiq '^content-type: application/yaml' "$work/headers" &&
        grep -Eiq '^subscription-userinfo:' "$work/headers" &&
        grep -Eiq '^profile-update-interval: 1[[:space:]]*$' "$work/headers" &&
        grep -Eq '^proxies:' "$work/body" &&
        grep -Eq '^[[:space:]]*(- )?type:[[:space:]]*(vless|trojan)[[:space:]]*$' "$work/body" &&
        grep -Eq '^proxy-groups:' "$work/body" &&
        grep -Eq '^rule-providers:' "$work/body" &&
        [[ $(grep -Fc 'include-all-proxies: true' "$work/body") == 7 ]] &&
        grep -Fq 'allow-lan: false' "$work/body" &&
        grep -Fq 'MATCH,DIRECT' "$work/body" &&
        ! grep -Eq '^proxy-providers:|[?]provider=1|MATCH,PROXY' "$work/body"
}

links_ok() {
    request "$sub_path/$token?provider=1" 'Mihomo' || return 1
    grep -Eiq '^subscription-userinfo:' "$work/headers" || return 1
    if ! grep -Eq '(vless|trojan|vmess|ss|hysteria2|tuic)://' "$work/body"; then
        base64 --decode <"$work/body" >"$work/decoded" 2>/dev/null || return 1
        grep -Eq '(vless|trojan|vmess|ss|hysteria2|tuic)://' "$work/decoded" || return 1
    fi
}

verify_client() {
    yaml_ok "mihomo/$token" 'Mihomo' ||
        fail 'The native test profile is missing nodes, rules or metadata. Check the test account and its device policy.'
    if [[ $1 == native ]]; then
        yaml_ok "$sub_path/$token" 'Clash' || fail 'The original URL did not return native YAML.'
        links_ok || fail 'The original provider request did not return subscription links.'
    fi
    log 'The local subscription checks passed.'
}

ready() {
    local code
    [[ $(systemctl show -p MainPID --value x-ui) == "$pid" ]] || return 1
    systemctl is-active --quiet nginx || return 1
    code=$(curl -q --silent --noproxy '*' --resolve "$domain:$port:127.0.0.1" \
        --max-time 3 --connect-timeout 2 -H "Host: $domain" -o /dev/null -w '%{http_code}' \
        --config - <<<"url = \"https://$domain:$port/$sub_path/\"") || return 1
    [[ $code =~ ^[234][0-9][0-9]$ ]] || return 1
    code=$(curl -q --silent --noproxy '*' --resolve "$domain:443:127.0.0.1" \
        --max-time 3 --connect-timeout 2 -o /dev/null -w '%{http_code}' \
        --config - <<<"url = \"https://$domain/$panel_path/\"") || return 1
    [[ $code =~ ^(200|30[1278])$ ]]
}

reload_services() {
    local attempt action=${1:-apply}
    nginx -t >"$work/test.log" 2>&1 || fail 'Installed nginx configuration failed validation.'
    # Use HUP to reload both HTTP servers. USR1 would restart Xray.
    if [[ $action == restore ]] && ! systemctl is-active --quiet x-ui; then
        systemctl start x-ui
        pid=$(systemctl show -p MainPID --value x-ui)
    else
        systemctl kill --kill-who=main --signal=HUP x-ui.service
    fi
    if [[ $action == restore ]] && ! systemctl is-active --quiet nginx; then
        systemctl start nginx
    else
        systemctl reload nginx
    fi
    for attempt in {1..15}; do
        sleep 1
        if ready; then return 0; fi
    done
    fail 'The panel or subscription server is unavailable, or the panel PID changed.'
}

# Applying and recovering changes

# Accept a mix of two known phases only during recovery from an interrupted
# write. Never replace a site or setting that no longer matches our snapshot.
restore_state() {
    local status=$1 known found_db=0 found_site=0
    read_clash "$work/recovery.json"
    for known in original staged native; do
        if cmp -s "$work/recovery.json" "$snapshot/$known.json"; then found_db=1; fi
        if cmp -s "$site" "$snapshot/$known.site"; then found_site=1; fi
    done
    (( found_db && found_site )) ||
        fail 'External changes detected during recovery. No further settings will be overwritten.'
    test_site "$snapshot/$status.site"
    write_settings "$work/recovery.json" "$snapshot/$status.json" || fail 'Could not restore the saved Clash settings.'
    put "$snapshot/$status.site" "$site"
    pid=$(systemctl show -p MainPID --value x-ui)
    reload_services restore
    read_clash "$work/restored.json"
    cmp -s "$work/restored.json" "$snapshot/$status.json" || fail 'Restored settings failed verification.'
    finish "$status"
    log "Restored the $status configuration. No client or inbound records were replaced."
}

finish() {
    printf '%s\n' "$1" >"$work/phase"
    put "$work/phase" "$snapshot/phase"
    sync -f "$snapshot"
    rm -f -- "$snapshot/pending"
    if [[ $1 == original ]]; then rm -f -- "$vault/current"; fi
    armed=0
}

cleanup() {
    local rc=$? result=0
    trap - EXIT
    trap '' INT TERM HUP
    set +e
    if [[ -n $tmp ]]; then rm -f -- "$tmp"; fi
    if (( armed )); then
        log "The change failed. Restoring the $phase configuration."
        (set -Eeuo pipefail; restore_state "$phase")
        result=$?
    fi
    if (( result != 0 )) || [[ -n $snapshot && -e $snapshot/pending && $rc != 0 ]]; then
        log "Recovery required. Review the services and the snapshot at $snapshot, then use --rollback."
        rc=1
    fi
    if [[ $work =~ ^/run/3x-ui-clash\.[a-zA-Z0-9]{8}$ ]]; then rm -rf -- "$work"; fi
    exit "$rc"
}

apply_change() {
    local target=$1
    test_site "$snapshot/$target.site"
    cmp -s "$site" "$snapshot/$phase.site" || fail 'The nginx site changed during preparation.'
    ready || fail 'Check the existing panel, nginx and subscription server before applying changes.'
    printf '%s\n' "$target" >"$snapshot/pending"
    sync -f "$snapshot"
    armed=1
    write_settings "$snapshot/$phase.json" "$snapshot/$target.json" ||
        fail 'The settings transaction failed. Check for concurrent panel edits.'
    put "$snapshot/$target.site" "$site"
    reload_services
    read_clash "$work/after.json"
    cmp -s "$work/after.json" "$snapshot/$target.json" || fail 'The panel changed the requested Clash settings.'
    if [[ $target == native ]]; then verify_client native; fi
    finish "$target"
}

# Command dispatch

prepare_run() {
    local cmd
    (( EUID == 0 )) || fail 'Run as root.'
    for cmd in sqlite3 jq nginx systemctl sha256sum curl flock base64 awk realpath sync sort; do
        command -v "$cmd" >/dev/null || fail "Missing command: $cmd"
    done
    [[ ! -L /run/3x-ui-pro-update.lock ]] || fail 'Unexpected lock file symlink.'
    exec 9>/run/3x-ui-pro-update.lock
    flock -n 9 || fail 'Another update or renewal is running.'
    [[ ! -e /var/lib/3x-ui-pro-update.pending ]] || fail 'Resolve the unfinished panel upgrade first.'
    work=$(mktemp -d /run/3x-ui-clash.XXXXXXXX)
    private_dir "$work"
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
}

check_phase() {
    case $phase in
        original) plan ;;
        staged) test_site "$snapshot/native.site" ;;
        native) if [[ -n $snapshot ]]; then test_site "$snapshot/original.site"; fi ;;
    esac
    log "Current phase: $phase. No changes applied."
}

stage_profiles() {
    [[ $phase == original ]] || fail "Already $phase. Use --verify or --rollback."
    plan
    save_plan
    apply_change staged
    log 'Staged. Try https://<panel-domain>/mihomo/<test-id> in a separate client profile.'
    log 'The original subscription URL still uses the previous generator.'
}

verify_active_profile() {
    [[ $phase != original ]] || fail 'Run --stage first.'
    get_test_id
    verify_client "$phase"
}

switch_profiles() {
    verify_active_profile
    if [[ $phase == staged ]]; then
        apply_change native
        log 'Native detection is active. The original URL and provider mode were verified.'
    fi
}

rollback() {
    [[ -n $snapshot ]] || fail 'No active migration to roll back.'
    printf 'original\n' >"$snapshot/pending"
    restore_state original
}

main() {
    parse_arguments "$@"
    prepare_run
    inspect_panel
    read_subscription_layout
    check_panel_site
    read_clash "$work/live.json"
    read_phase
    check_clash_routes

    # Recovery can replace a broken live site with a validated snapshot.
    if [[ $mode != --rollback ]]; then
        nginx -t >"$work/test.log" 2>&1 || fail 'The current nginx configuration failed validation.'
    fi
    case $mode in
        --check)    check_phase ;;
        --stage)    stage_profiles ;;
        --verify)   verify_active_profile ;;
        --switch)   switch_profiles ;;
        --rollback) rollback ;;
    esac
}

main "$@"
