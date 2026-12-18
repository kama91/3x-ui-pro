# 3x-ui-pro

Set up [3x-ui](https://github.com/MHSanaei/3x-ui) and Xray on one server with two domains and automatic HTTPS.

[Installation](#installation) · [Optional tools](#optional-tools) · [Backup and recovery](#backup-and-recovery)

| Included | What you get |
| --- | --- |
| Web panel | Manage clients and subscriptions. |
| Xray | VLESS + REALITY, VLESS + WebSocket and Trojan + gRPC on TCP 443. XHTTP is off by default. |
| HTTPS | nginx routes traffic. Certbot renews Let's Encrypt certificates. |
| Subscriptions | 3x-ui serves a web page to browsers and a native YAML profile with embedded nodes to Clash, Mihomo or Stash on the same link. |
| Diagnostics | Sign in for browser speed tests and MTR route tracing. |

The installer defaults to the [latest stable 3x-ui release](https://github.com/MHSanaei/3x-ui/releases/latest) and verifies the archive's SHA-256 checksum. Run commands as **root** in Bash with `curl` installed.

## Installation

- **Server** — Debian 12/13 or Ubuntu 24.04/26.04 with systemd (amd64 or arm64).
- **Apache** — Use a dedicated server. The installer stops Apache and disables its autostart so nginx can use ports 80 and 443. Apache packages and configuration stay installed.
- **DNS** — Point two domains or subdomains to the server, such as `panel.example.com` and `reality.example.com`.
- **Firewall** — Open TCP 443 and 80. Keep 80 open for certificate renewal. Check SSH access before the installer enables UFW.

Run [the installer](x-ui-install.sh) for an initial installation or to reinstall. For a new database, enter the panel domain first, then the REALITY domain. Omit `https://`.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-install.sh)
```

The installer handles dependencies automatically. Use `-install n` to skip this step if all required packages are already installed, including `apache2-utils`, `sqlite3`, `python3` and `logrotate`.

**First connection** — Save the **X-UI Secure Panel** link, username, password and **Network Diagnostics** link shown at the end of installation. If you redirected the output, retrieve these details from `/root/3x-ui-pro-credentials` and delete the file after saving them securely.

Sign in, create a client and import its private subscription link into your app. In Clash, Mihomo or Stash, enable automatic profile updates.

The installer disables the default nginx site and sets daily log rotation with 14 days of history for all nginx sites.

### Reinstall or retry

Run the same command again. If the installer finds an existing database, it asks what to do before replacing any files.

| Choice | Result |
| --- | --- |
| **1 — Keep** | Reinstall 3x-ui with your existing login, clients, subscriptions, settings and domains. |
| **2 — Start from scratch** | Create a new database and login. Enter both domains again. Old client links stop working. Set up Telegram and the watchdog again if needed. |

Before replacing an existing database or customized files, the installer saves a backup under `/var/backups/3x-ui-pro-reinstall.XXXXXXXX/` and prints its location. Keep this unencrypted backup private.

If installation fails, the installer tries to restore the previous files, services (including Apache) and firewall settings. Packages and certificates remain. If automatic recovery fails, follow the printed recovery paths. Stop the panel before restoring the database and keep all files in the backup's `etc/x-ui/` directory together. For a full server backup, see [Backup and recovery](#backup-and-recovery).

### Choose a release

If the latest release causes problems, select a verified version. Both `3.12.0` and `3.11.0` accept a leading `v`. These versions use checksums stored in the installer for amd64 and arm64. To supply the matching archive, add `--archive /absolute/path/to/release.tar.gz`. Avoid running an older release against a database created by a newer version.

```bash
curl -fsSLO https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-install.sh &&
  bash x-ui-install.sh -version 3.12.0
```

Use `-version 3.11.0` only as a temporary fallback. It lacks [later security fixes](https://github.com/MHSanaei/3x-ui/releases/tag/v3.12.0). Native Clash is included. The Telegram and watchdog tools require at least v3.12.0.

### Sync WebSocket and gRPC routes

After adding, changing, disabling or deleting a WebSocket or gRPC inbound, apply the changes in the panel. Then run this command on the server to update nginx.

```bash
curl -fsSLO https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-install.sh &&
  bash x-ui-install.sh --sync-routes
```

## Optional tools

For Telegram and watchdog setup, use a temporary `admin` API token and revoke it afterward.

<details>
<summary><b>AdGuard Home</b> — DNS-over-HTTPS on the panel domain</summary>

[AdGuard Home](x-ui-adguard.sh) works alongside native Clash. Use `https://panel.example.com/dns-query` with your own panel domain.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-adguard.sh)
```

</details>

<details>
<summary><b>Telegram MTProto</b> — a private proxy link for each user</summary>

```bash
curl -fsSLO https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-tgproxy.sh &&
  bash x-ui-tgproxy.sh --check
```

After the check passes, run `bash x-ui-tgproxy.sh --apply`, then `bash x-ui-tgproxy.sh --show-link`. Open the private link in Telegram.

For more users, run [x-ui-tgproxy.sh](x-ui-tgproxy.sh) with `--add-client NAME`, `--list-clients` and `--show-link ID`.

</details>

<details>
<summary><b>Xray watchdog</b> — restart Xray after repeated connection failures</summary>

[The watchdog](x-ui-watchdog.sh) checks Cloudflare through Xray every 30 seconds. Three consecutive failures trigger an Xray restart.

```bash
curl -fsSLO https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-watchdog.sh &&
  bash x-ui-watchdog.sh --check
```

If the check passes, run `bash x-ui-watchdog.sh --apply`. Setup restarts the panel once.

</details>

## Backup and recovery

<details>
<summary><b>Back up or restore a server</b></summary>

Download [the backup script](assets/backup/x-ui-backup.sh) on the source or recovery server.

```bash
curl -fsSLO https://raw.githubusercontent.com/kama91/3x-ui-pro/main/assets/backup/x-ui-backup.sh
```

- `bash x-ui-backup.sh backup` briefly stops the panel. Protect the unencrypted archives in `/var/backups/x-ui/`.
- `bash x-ui-backup.sh list` shows available backups.
- `bash x-ui-backup.sh restore /path/to/backup.tar.gz` restores a trusted archive on a **clean server only**.

</details>

<details>
<summary><b>Roll back changes or uninstall</b></summary>

- **Add-ons** — To undo MTProto or watchdog setup, run the corresponding script with `--rollback`. Detach extra Telegram clients first.
- **Uninstall** — Take a snapshot and roll back add-ons. Run `x-ui-adguard.sh` if installed, then `x-ui-install.sh`, each with `-uninstall y`. This deletes panel data and leaves nginx and its log rotation in place.

</details>
