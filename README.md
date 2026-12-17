# 3x-ui-pro

Set up [3x-ui](https://github.com/MHSanaei/3x-ui) and Xray on one server with two domains and automatic HTTPS.

[New server](#installation) · [Existing server](#migration) · [Optional tools](#optional-tools) · [Backup and recovery](#backup-and-recovery)

| Included | What you get |
| --- | --- |
| Web panel | Manage clients and subscriptions. |
| Xray | VLESS + REALITY, VLESS + WebSocket and Trojan + gRPC on TCP 443. XHTTP is off by default. |
| HTTPS | nginx routes traffic. Certbot renews Let's Encrypt certificates. |
| Subscriptions | One link serves a web page to browsers and YAML to Clash, Mihomo or Stash. |
| Diagnostics | Sign in for browser speed tests and MTR route tracing. |

Installation and migration use the [latest stable 3x-ui release](https://github.com/MHSanaei/3x-ui/releases/latest) and verify the archive's SHA-256 checksum. Run commands as **root** in Bash with `curl` installed.

## Installation

- **Clean server** — Debian 12/13 or Ubuntu 24.04/26.04 with systemd (amd64 or arm64).
- **DNS** — Point two domains or subdomains to the server, such as `panel.example.com` and `reality.example.com`.
- **Firewall** — Open TCP 443 and 80. Keep 80 open for certificate renewal. Check SSH access before the installer enables UFW.

[The installer](x-ui-install.sh) asks for the panel domain first, then the REALITY domain. Omit `https://`.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-install.sh)
```

**First connection** — Save the login details and diagnostics URL. Sign in, create a client and import its subscription link into your app.

## Migration

For an existing two-domain setup from this project, take a server snapshot and [check compatibility](x-ui-migrate.sh). The check looks up the latest release on GitHub without downloading the archive.

```bash
curl -fsSLO https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-migrate.sh &&
  bash x-ui-migrate.sh --check
```

If the check passes, pause panel edits and run `bash x-ui-migrate.sh --apply`. Save the backup ID. Clients may briefly disconnect, but accounts, domains and subscription links stay the same.

## Optional tools

For Telegram and watchdog setup, use a temporary `admin` API token and revoke it afterward.

<details>
<summary><b>AdGuard Home</b> — DNS-over-HTTPS on the panel domain</summary>

Install [AdGuard Home](x-ui-adguard.sh) before staging native Clash. Use `https://panel.example.com/dns-query` with your own panel domain.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-adguard.sh)
```

</details>

<details>
<summary><b>Clash / Mihomo</b> — switch to the panel's native profile generator</summary>

Clash already works after installation. [Stage the native generator](x-ui-clash.sh) to try it without changing existing links.

```bash
curl -fsSLO https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-clash.sh &&
  bash x-ui-clash.sh --check
```

Run `bash x-ui-clash.sh --stage`, then `bash x-ui-clash.sh --verify`. Enter an active test subscription ID when prompted. Test the profile before running `bash x-ui-clash.sh --switch`.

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

- **Add-ons** — If Clash, MTProto or the watchdog blocks migration or recovery, run its script with `--rollback`. Detach extra Telegram clients first.
- **Migration** — `bash x-ui-migrate.sh --rollback BACKUP_ID` restores the saved database and files. Renewal-only backups restore just the renewal jobs and hook.
- **Uninstall** — Take a snapshot and roll back add-ons. Run `x-ui-adguard.sh` if installed, then `x-ui-install.sh`, each with `-uninstall y`. This deletes panel data.

</details>
