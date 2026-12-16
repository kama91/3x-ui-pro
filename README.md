# 3x-ui-pro

Bash scripts for deploying [3x-ui](https://github.com/MHSanaei/3x-ui) and Xray behind nginx. Two domains share TCP 443. One serves the panel, subscriptions and diagnostics. The other handles REALITY.

Both [fresh installs](#fresh-install) and [migrations](#migration) bind internal services to loopback, reject unknown TLS server names and automate certificate renewal with Certbot.

Review the scripts first. Run the commands as **root** in Bash with `curl` installed. Set `repo` once per session.

```bash
repo=https://raw.githubusercontent.com/kama91/3x-ui-pro/main
```

## Fresh install

Use [x-ui-install.sh](x-ui-install.sh) only on a clean **Debian 12/13** or **Ubuntu 24.04/26.04** server with systemd (amd64 or arm64).

Point both DNS names at the server and replace the examples below. Allow TCP 443 and keep TCP 80 open for certificate renewal. Verify SSH access before the installer enables UFW.

```bash
bash <(curl -fsSL "$repo/x-ui-install.sh") \
  -subdomain panel.example.com -reality_domain reality.example.com
```

Save the panel URL and credentials privately. Sign in to create clients. VLESS with REALITY or WebSocket and Trojan over gRPC are enabled by default.

## Migration

[x-ui-migrate.sh](x-ui-migrate.sh) supports this project's two-domain nginx and SQLite layout on **3x-ui v3.4.2–v3.12.0** (amd64 or arm64). Migration to v3.12.0 preserves accounts, clients, subscription URLs and domains.

Take a server snapshot and check compatibility. If an active add-on blocks migration, [roll it back](#rollback-and-recovery) and repeat the check.

```bash
bash <(curl -fsSL "$repo/x-ui-migrate.sh") --check
```

If the check passes, pause panel edits and rerun with `--apply`. Connections may briefly drop. Save the backup ID printed by the script.

## Optional add-ons

Native Clash, MTProto and the watchdog require **v3.12.0**. Substitute the script and action from the table, one action per run.

```bash
bash <(curl -fsSL "$repo/x-ui-watchdog.sh") --check
```

| Feature                             | Script                               | Steps                                                                                                                                        |
| ----------------------------------- | ------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------- |
| AdGuard Home and DNS-over-HTTPS     | [x-ui-adguard.sh](x-ui-adguard.sh)   | Run without arguments before staging Clash.                                                                                                  |
| Native Clash / Mihomo subscriptions | [x-ui-clash.sh](x-ui-clash.sh)       | `--check` → `--stage` → `--verify` with an active subscription ID. Test the profile before `--switch`.                                       |
| Telegram MTProto                    | [x-ui-tgproxy.sh](x-ui-tgproxy.sh)   | `--check` → `--apply` creates the first client. Use `--add-client NAME`, `--list-clients` and `--show-link [ID]` for individual proxy links. |
| Xray watchdog                       | [x-ui-watchdog.sh](x-ui-watchdog.sh) | `--check` → `--apply` restarts the panel once. Three consecutive failed Cloudflare HTTPS checks through Xray trigger an Xray restart.        |

For MTProto and watchdog changes, enter a temporary panel API token with `admin` scope at the hidden prompt. Revoke it afterward.

## Rollback and recovery

- **Add-ons.** Before replacing the database, run each active Clash, MTProto or watchdog script with `--rollback`. Detach extra MTProto clients first.
- **Migration.** Rerun the migration script with `--rollback BACKUP_ID` to restore the previous database and files. A renewal-only rollback restores just the cron and hook changes.
- **Standalone backups.** [assets/backup/x-ui-backup.sh](assets/backup/x-ui-backup.sh) supports `backup`, `list` and `restore /path/to/backup.tar.gz`. Backups briefly stop the panel. Archives in `/var/backups/x-ui/` contain unencrypted keys and data. Restore only on a clean server.
- **Uninstall.** Take a snapshot and roll back add-ons first. Run `x-ui-adguard.sh` if installed, then `x-ui-install.sh`, each with `-uninstall y`. This deletes panel data.
