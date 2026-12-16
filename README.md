# 3x-ui-pro

Bash scripts for running [3x-ui](https://github.com/MHSanaei/3x-ui) and Xray behind nginx. One domain serves the panel, subscriptions and diagnostics. A second domain handles REALITY. Both use TCP 443.

> **Already running 3x-ui?** Start with [Upgrade](#upgrade). Running the fresh installer again deletes the panel database and existing nginx sites, even with `-install n`.

Run these commands in a **root Bash shell** on the Linux server with `curl` installed. Each command downloads and runs a script from the `main` branch of `kama91/3x-ui-pro`. Review the linked files first. For repeatable checks, upgrades and rollbacks, replace `main` in the URLs with the same reviewed commit SHA.

| Task | Script | When to use it |
| --- | --- | --- |
| [Upgrade](#upgrade) | [x-ui-update.sh](x-ui-update.sh) | Existing two-domain installation |
| [Fresh install](#fresh-install) | [x-ui-latest.sh](x-ui-latest.sh) | Clean, dedicated server |
| [AdGuard Home](#adguard-home) | [x-ui-adguard.sh](x-ui-adguard.sh) | Optional, before the nginx upgrade |
| [Native Clash and Mihomo](#native-clash-and-mihomo) | [x-ui-clash.sh](x-ui-clash.sh) | Optional, after the upgrade |
| [Telegram MTProto](#telegram-mtproto) | [x-ui-tgproxy.sh](x-ui-tgproxy.sh) | Optional, after the upgrade |
| [Backup and restore](#backup-and-restore) | [x-ui-backup.sh](assets/backup/x-ui-backup.sh) | Separate archive for recovery |

## Upgrade

The updater targets **3x-ui v3.12.0** and the bundled Xray on amd64 or arm64. It accepts versions **v3.4.2 through v3.12.0** with the standard SQLite database and nginx layout created by `x-ui-latest.sh`. It reads both domains, paths and ports from the existing installation. Custom templates or a newer panel version can block the upgrade.

1. Take an independent server snapshot. Make sure `x-ui`, `nginx` and `mtr-backend` are running. If you want AdGuard Home, [install it first](#adguard-home).
2. Check the installation and proposed nginx configuration. This leaves live files and services in place.

   ```bash
   bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-update.sh) --check
   ```

3. After the check passes, pause panel edits and apply the upgrade. Clients may briefly reconnect.

   ```bash
   bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-update.sh) --apply
   ```

4. Save the backup ID from the printed rollback command. Sign in again at the existing panel URL, refresh an existing subscription and test a client connection.

By default, `--check` skips the release download. `--apply` verifies the archive against the pinned SHA-256 digest and backs up the installation under `/var/backups/3x-ui-pro-update/` before changing live files. To use a local release with either command, append `--archive /absolute/path/to/release.tar.gz`.

### What changes

- The updater checks users, clients, subscriptions and inbounds across the migration. It binds the panel, subscription server and managed TCP backends to `127.0.0.1`. The panel remains accessible through nginx at its existing HTTPS address.
- On TCP 443, nginx rejects connections with missing or unknown SNI. Client profiles must use the correct server name. The updater leaves SSH and firewall rules unchanged.
- The updater removes the installer's daily restart job. It replaces the original monthly Certbot job with webroot checks that keep nginx running. TCP 80 must remain reachable for certificate validation.

### Rollback

Use the backup ID printed by `--apply`. A full rollback restores the pre-upgrade database. Later edits remain in a separate rescue copy. A renewal-only rollback restores just the cron and hook changes.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-update.sh) --rollback BACKUP_ID
```

Active Clash or MTProto snapshots block a full migration or manual database restore. Roll back those add-ons with their own scripts first. Keep their backup directories intact.

## Fresh install

Use a clean **Debian 12/13** or **Ubuntu 24.04/26.04** server. Point two distinct DNS names at the server and allow inbound TCP 80 and 443. The installer enables UFW and adds rules for TCP 22, 80 and 443 and UDP 443. If SSH uses a different port, allow it before installing.

Replace the example domains. This command pins the panel version used by the upgrade and add-on scripts. Omitting `-version` selects the latest upstream release. The installer fetches additional assets from a separate repository specified by `GITHUB_RAW` in the script.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-latest.sh) -install y -version 3.12.0 \
  -subdomain panel.example.com -reality_domain reality.example.com
```

Save the panel URL, credentials and diagnostics link privately. The installer enables VLESS over REALITY and WebSocket, and Trojan over gRPC. It creates a disabled VLESS XHTTP inbound. Diagnostics require a panel login and include MTR and a speed test.

The original nginx configuration forwards unknown SNI to Xray. Follow [Upgrade](#upgrade) to restrict routing and local listeners, even if the panel is already on v3.12.0.

### AdGuard Home

Install AdGuard Home **before** the upgrade if you want public DNS-over-HTTPS at `https://panel.example.com/dns-query`. The script prints a separate admin URL and credentials.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-adguard.sh)
```

The AdGuard installer looks for the original `listen 7443` directive. The updater preserves the standard AdGuard integration and changes that listener to `127.0.0.1:7443`. Skip the AdGuard installer on an upgraded server.

## Native Clash and Mihomo

The installer uses a [YAML template](assets/clash/clash.yaml) and selects the generator by User-Agent. On v3.12.0, stage the panel's native generator at `/mihomo/<subscription-id>` while existing URLs keep using the original generator.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-clash.sh) --check
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-clash.sh) --stage
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-clash.sh) --verify
```

Enter an active test subscription ID at the hidden prompt. Test the staged profile in your client. Once it works, switch existing URLs and enter the test ID again when prompted.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-clash.sh) --switch
```

To restore the previous settings and nginx site, use the Clash rollback command.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-clash.sh) --rollback
```

## Telegram MTProto

On v3.12.0, the script adds a dedicated MTProto inbound and client outside regular subscriptions. Telegram uses the panel domain on TCP 443. The client has no expiry or traffic quota.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-tgproxy.sh) --check
```

After the check passes, create a temporary panel API token with the `admin` scope. Enter it only at the hidden prompt.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-tgproxy.sh) --apply
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-tgproxy.sh) --show-link
```

Both links contain the proxy secret. Test one in Telegram and revoke the API token.

Removing the proxy requires a valid admin token. Rollback checks the managed records for edits before removing them.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-tgproxy.sh) --rollback
```

## Backup and restore

The [backup helper](assets/backup/x-ui-backup.sh) briefly stops 3x-ui. Run it separately from upgrades.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/assets/backup/x-ui-backup.sh) backup
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/assets/backup/x-ui-backup.sh) list
```

Archives in `/var/backups/x-ui/` contain the database and private keys in unencrypted form. Protect them and keep an encrypted copy off the server. Save AdGuard Home data, `/etc/default/x-ui`, systemd overrides and `/var/backups/3x-ui-pro-*` snapshots separately.

Restore only from a trusted archive on a clean server. Restore replaces system files, cron and UFW rules. For an in-place upgrade rollback, use the [updater's backup ID](#rollback).

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/assets/backup/x-ui-backup.sh) restore /path/to/backup.tar.gz
```

## Uninstall

Take a server snapshot first. Both operations delete data.

Remove AdGuard Home, its settings and its nginx routes.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-adguard.sh) -uninstall y
```

Delete the panel database, remove nginx and its configuration, and delete the site's web files.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-latest.sh) -uninstall y
```
