#!/usr/bin/env bash
# x-ui-backup.sh — backup and restore 3x-ui panel + nginx + certs
# Usage:
#   x-ui-backup.sh backup           — create timestamped backup
#   x-ui-backup.sh restore <file>   — restore from backup archive
#   x-ui-backup.sh list             — list available backups
set -Eeuo pipefail

BACKUP_STORE="/var/backups/x-ui"
PACKAGES="nginx-full libnginx-mod-stream certbot cron util-linux python3 sqlite3 curl wget jq ufw mtr-tiny"

# The EXIT trap still needs this path after the command function returns.
staging=

# Files shared by backup and restore
BACKUP_PATHS=(
    /etc/nginx
    /etc/x-ui
    /usr/local/x-ui
    /usr/bin/x-ui
    /usr/local/lib/3x-ui-pro
    /etc/systemd/system/x-ui.service
    /etc/systemd/system/x-ui.service.d/10-xui-sandbox.conf
    /etc/systemd/system/x-ui.service.d/30-xui-watchdog.conf
    /etc/systemd/system/x-ui-watchdog.service
    /etc/systemd/system/x-ui-watchdog.timer
    /var/backups/3x-ui-pro-watchdog
    /etc/systemd/system/mtr-backend.service
    /etc/sysctl.d/90-3x-ui-pro.conf
    /etc/letsencrypt
    /root/cert
    /var/www/html
    /var/www/diagnostics
    /var/www/subpage
    /etc/ufw/user.rules
    /etc/ufw/user6.rules
)

# Output and staging

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
blue()  { printf '\033[34m%s\033[0m\n' "$*"; }
die()   { red "ERROR: $*" >&2; exit 1; }

require_root() { [[ $EUID -eq 0 ]] || die "Run as root (sudo $0)"; }

check_staging_space() {
    # Allow for two copies of the files and a 100 MiB margin.
    local size_kb=$1 need_kb have_kb
    need_kb=$(( size_kb * 2 + 102400 ))
    have_kb=$(df -Pk "${BACKUP_STORE}" | awk 'NR==2 {print $4}')
    (( have_kb >= need_kb )) ||
        die "Not enough free space in ${BACKUP_STORE}: need ~$(( need_kb / 1024 )) MB, have $(( have_kb / 1024 )) MB"
}

# Keep the uncompressed files on disk. A tmpfs-backed /tmp may be too small.
prepare_run() {
    local prefix=$1 size_kb=$2
    mkdir -p "${BACKUP_STORE}"
    check_staging_space "$size_kb"
    staging=$(mktemp -d "${BACKUP_STORE}/.${prefix}-XXXXXX")
    trap 'rm -rf "${staging}"' EXIT
}

# Backup

collect_backup_files() {
    local path dst
    blue "==> Collecting files..."
    for path in "$@"; do
        dst="${staging}/files${path}"
        mkdir -p "$(dirname "${dst}")"
        cp -a "${path}" "${dst}"
    done

    crontab -l 2>/dev/null > "${staging}/root-crontab" || true

    if [[ -d /etc/cron.d ]]; then
        cp -a /etc/cron.d "${staging}/cron.d"
    fi
}

write_backup_metadata() {
    local ts=$1 xui_ver
    xui_ver=$(/usr/local/x-ui/x-ui -v 2>/dev/null | grep -oP '\d+\.\d+\.\d+' | head -1 || echo "unknown")
    cat > "${staging}/meta.json" <<JSON
{
  "created":   "${ts}",
  "hostname":  "$(hostname -f 2>/dev/null || hostname)",
  "x-ui":      "${xui_ver}",
  "kernel":    "$(uname -r)",
  "packages":  "${PACKAGES}"
}
JSON
}

cmd_backup() {
    require_root
    local ts dest path est_kb size
    local -a paths=()
    ts=$(date +%Y%m%d-%H%M%S)
    dest="${BACKUP_STORE}/x-ui-backup-${ts}.tar.gz"

    # Older installs may have /root/cert links and no systemd overrides.
    for path in "${BACKUP_PATHS[@]}"; do
        [[ -e "$path" ]] && paths+=("$path")
    done
    (( ${#paths[@]} )) || die "No installation files found."
    est_kb=$(du -skc "${paths[@]}" | awk 'END {print $1}')
    prepare_run staging "$est_kb"

    blue "==> Stopping x-ui for consistent DB snapshot..."
    systemctl stop x-ui 2>/dev/null || true
    collect_backup_files "${paths[@]}"
    write_backup_metadata "$ts"

    blue "==> Restarting x-ui..."
    systemctl start x-ui 2>/dev/null || true

    blue "==> Compressing..."
    (umask 077; tar --sparse -czf "${dest}" -C "${staging}" .)

    size=$(du -sh "${dest}" | cut -f1)
    green "==> Backup saved: ${dest} (${size})"
}

# Restore

extract_backup() {
    local backup_file=$1
    blue "==> Extracting backup: ${backup_file}"
    tar -xzf "${backup_file}" -C "${staging}"

    if [[ -f "${staging}/meta.json" ]]; then
        blue "==> Backup metadata:"
        cat "${staging}/meta.json"
        echo
    fi
}

prepare_restore_host() {
    local svc
    blue "==> Installing packages..."
    apt-get update -qq
    # shellcheck disable=SC2086
    DEBIAN_FRONTEND=noninteractive apt-get install -y ${PACKAGES}

    blue "==> Stopping services..."
    for svc in nginx x-ui mtr-backend; do
        systemctl stop "${svc}" 2>/dev/null || true
    done
}

restore_files() {
    blue "==> Restoring files..."
    # Copy only the archived paths, preserving their owners and modes.
    # Staging parents must not change /, /root or /etc on the new server.
    local path src
    for path in "${BACKUP_PATHS[@]}"; do
        src="${staging}/files${path}"
        [[ -e "$src" || -L "$src" ]] || continue
        mkdir -p -- "${path%/*}"
        cp -aT -- "$src" "$path"
    done

    # A fresh nginx package enables an extra site absent from our layout.
    local sites="${staging}/files/etc/nginx/sites-enabled"
    if [[ -d "$sites" && ! -e "$sites/default" && ! -L "$sites/default" &&
          -L /etc/nginx/sites-enabled/default &&
          /etc/nginx/sites-enabled/default -ef /etc/nginx/sites-available/default ]]; then
        unlink /etc/nginx/sites-enabled/default
    fi

    [[ -f /usr/local/x-ui/x-ui ]] && chmod +x /usr/local/x-ui/x-ui
    [[ -f /usr/bin/x-ui ]]        && chmod +x /usr/bin/x-ui
    find /usr/local/lib/3x-ui-pro -name "*.py" -exec chmod +x {} \; 2>/dev/null || true
}

# Older archives lack the /root/cert links referenced by webCertFile.
# Recreate missing or dangling links before starting the panel with HTTPS.
restore_panel_cert_links() {
    local db=/etc/x-ui/x-ui.db web_cert cert_domain
    [[ -f "$db" ]] || return 0
    command -v sqlite3 &>/dev/null || return 0
    web_cert=$(sqlite3 "$db" "SELECT value FROM settings WHERE key='webCertFile';" 2>/dev/null || true)
    [[ $web_cert =~ ^/root/cert/([^/]+)/ ]] || return 0
    cert_domain=${BASH_REMATCH[1]}
    [[ ! -e "$web_cert" && -d "/etc/letsencrypt/live/$cert_domain" ]] || return 0

    blue "==> Recreating panel cert symlinks in /root/cert/${cert_domain}..."
    mkdir -p "/root/cert/${cert_domain}"
    chmod 755 /root/cert/* 2>/dev/null || true
    ln -sf "/etc/letsencrypt/live/${cert_domain}/fullchain.pem" "/root/cert/${cert_domain}/fullchain.pem"
    ln -sf "/etc/letsencrypt/live/${cert_domain}/privkey.pem"   "/root/cert/${cert_domain}/privkey.pem"
}

prepare_mtr_backend() {
    getent group mtr-backend >/dev/null || groupadd --system mtr-backend
    id mtr-backend &>/dev/null || \
        useradd --system --gid mtr-backend --no-create-home --shell /usr/sbin/nologin mtr-backend

    # Only legacy units without a service-level capability need this fallback.
    if ! grep -Eq '^AmbientCapabilities=.*CAP_NET_RAW' /etc/systemd/system/mtr-backend.service &&
       command -v setcap &>/dev/null && command -v mtr &>/dev/null; then
        setcap cap_net_raw+ep "$(command -v mtr)" 2>/dev/null || true
    fi
}

start_restored_services() {
    local svc
    blue "==> Enabling and starting services..."
    systemctl daemon-reload

    for svc in x-ui mtr-backend; do
        systemctl enable "${svc}" 2>/dev/null || true
        systemctl start  "${svc}" 2>/dev/null || true
    done

    if nginx -t 2>/dev/null; then
        systemctl enable nginx
        systemctl restart nginx
        green "    nginx restarted OK"
    else
        red "    nginx config test failed — fix manually:"
        nginx -t
    fi
}

restore_cron() {
    blue "==> Restoring cron..."
    if [[ -s "${staging}/root-crontab" ]]; then
        crontab - < "${staging}/root-crontab"
        green "    Root crontab restored"
    fi

    if [[ -d "${staging}/cron.d" ]]; then
        cp -a "${staging}/cron.d/." /etc/cron.d/
        green "    /etc/cron.d restored"
    fi
    systemctl enable --now cron
}

restore_firewall() {
    blue "==> Restoring UFW..."
    # restore_files already copied the archived UFW rules.
    ufw --force enable 2>/dev/null || true
    green "    UFW enabled"
}

restore_watchdog_timer() {
    # Restore the timer only for a complete watchdog archive. Older installs
    # use the panel's own monitor, activated by the restored service override.
    local archived="${staging}/files" legacy=/etc/systemd/system/x-ui.service.d/30-xui-watchdog.conf
    if [[ -f "$archived/etc/systemd/system/x-ui-watchdog.timer" &&
          -f "$archived/etc/systemd/system/x-ui-watchdog.service" &&
          -f "$archived/usr/local/lib/3x-ui-pro/x-ui-watchdog.sh" &&
          -f "$archived/var/backups/3x-ui-pro-watchdog/current" &&
          ! -e "$archived$legacy" && ! -e "$legacy" && ! -L "$legacy" ]]; then
        systemctl enable --now x-ui-watchdog.timer
        green "    Xray watchdog timer enabled"
    fi
}

cmd_restore() {
    require_root
    local backup_file="${1:-}" unpacked_kb
    [[ -n "${backup_file}" ]] || die "Usage: $0 restore <backup.tar.gz>"
    [[ -f "${backup_file}" ]] || die "File not found: ${backup_file}"

    unpacked_kb=$(( $(gzip -l "${backup_file}" | awk 'NR==2 {print $2}') / 1024 ))
    prepare_run restore "$unpacked_kb"

    extract_backup "$backup_file"
    prepare_restore_host
    restore_files
    restore_panel_cert_links
    prepare_mtr_backend
    start_restored_services
    restore_cron
    restore_firewall
    restore_watchdog_timer

    echo
    green "==> Restore complete."
    green "    Check status with:"
    green "      systemctl status x-ui nginx mtr-backend"
}

# Available backups

cmd_list() {
    if [[ ! -d "${BACKUP_STORE}" ]]; then
        echo "No backups found (${BACKUP_STORE} does not exist)"
        return
    fi

    local f
    local -a archives
    mapfile -t archives < <(ls -t "${BACKUP_STORE}"/*.tar.gz 2>/dev/null)

    if [[ ${#archives[@]} -eq 0 ]]; then
        echo "No backups in ${BACKUP_STORE}"
        return
    fi

    blue "Backups in ${BACKUP_STORE}:"
    for f in "${archives[@]}"; do
        printf "  %-55s  %s\n" "$(basename "${f}")" "$(du -sh "${f}" | cut -f1)"
    done
}

# Command line

usage() {
    cat <<EOF
Usage: $(basename "$0") {backup|restore <file>|list}

  backup            create timestamped backup in ${BACKUP_STORE}/
  restore <file>    restore from backup archive (installs packages first)
  list              list available backups

What is backed up:
  /etc/nginx                      nginx config
  /etc/x-ui                       panel DB + config
  /usr/local/x-ui                 panel binary + xray core
  /usr/bin/x-ui                   x-ui management CLI
  /usr/local/lib/3x-ui-pro        MTR backend and optional watchdog runner
  /etc/letsencrypt                SSL certificates and renewal hooks
  /root/cert                      legacy panel cert symlinks, if present
  /var/www/{html,diagnostics,subpage}  web content
  /etc/systemd/system/{x-ui,mtr-backend}.service
  /etc/systemd/system/x-ui.service.d/10-xui-sandbox.conf (if present)
  /etc/systemd/system/x-ui.service.d/30-xui-watchdog.conf (legacy, if present)
  /etc/systemd/system/x-ui-watchdog.{service,timer} (if present)
  /var/backups/3x-ui-pro-watchdog  monitor state, if present
  /etc/ufw/user*.rules            firewall rules
  root crontab + /etc/cron.d/
EOF
}

main() {
    case "${1:-}" in
        backup)  cmd_backup ;;
        restore) cmd_restore "${2:-}" ;;
        list)    cmd_list ;;
        *)       usage; exit 1 ;;
    esac
}

main "$@"
