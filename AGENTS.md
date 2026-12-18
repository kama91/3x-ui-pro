# Working on 3x-ui-pro

This repository contains Bash scripts for a two-domain 3x-ui installation. [README.md](README.md) is the operator guide. Keep its commands, supported versions and rollback instructions aligned with the scripts.

## Where to make changes

| File | Responsibility |
| --- | --- |
| [x-ui-install.sh](x-ui-install.sh) | Installs or reinstalls 3x-ui and hardened nginx sites, configures native Clash, Certbot, cron and UFW, and downloads assets from `GITHUB_RAW`. Also manages WS and gRPC routes with `--sync-routes`. |
| [x-ui-tgproxy.sh](x-ui-tgproxy.sh) | Manages MTProto through the local panel API and nginx stream routing. SQLite access is read-only. |
| [x-ui-watchdog.sh](x-ui-watchdog.sh) | Enables the built-in Xray tunnel monitor via a loopback Mixed inbound and a systemd override. Uses the local panel API for changes and reads SQLite only. |
| [x-ui-adguard.sh](x-ui-adguard.sh) | Adds DNS-over-HTTPS and the AdGuard admin route to the original or hardened panel vhost. |
| [assets/backup/x-ui-backup.sh](assets/backup/x-ui-backup.sh) | Creates and restores standalone archives. |

The installer imports DNS and routing rules from [clash.yaml](assets/clash/clash.yaml) for native Clash subscriptions. [mtr-backend.py](assets/diagnostics/mtr-backend.py) serves [diagnostics](assets/diagnostics/index.html). The installer also downloads files from `assets/diagnostics/librespeed/` and `assets/fake-sites/`. Local asset changes take effect only when the configured download source serves them.

## Preserve compatibility

- Keep shell code, prompts, comments and documentation in English. Use LF line endings and preserve executable modes.
- Both package modes support reinstallation. When a database exists, ask whether to keep it or start over. Keep `--sync-routes` read-only for the panel database.
- Preserve user accounts, subscriptions, inbound IDs, client settings, domains and paths unless the operator chooses a new database. Scope database writes to managed fields. Keep backup, validation and rollback paths in sync with every change.
- Review nginx changes across all scripts. The installer checks the Clash template digest and panel routes. MTProto checks the stream layout. AdGuard supports both public and loopback `7443` listeners. Review template differences before changing any expected digest.
- Maintain the shared `/run/3x-ui-pro-update.lock`, the separate MTProto and watchdog backup directories and the checks for existing recovery state. A full database restore can invalidate add-on snapshots.
- When changing the target release, verify both architecture digests, archive layout, SQLite schema, systemd units and panel API calls. Check the version guards in all add-ons.
- Use placeholders in examples. Keep credentials, private keys, subscription IDs, tokens, proxy links and database copies out of commits and logs.

Keep `_nginx_limit_zones` and `_nginx_headers` identical in `x-ui-install.sh` and `x-ui-adguard.sh`. Commit changes to those functions together so each script remains standalone.

## Verification

Start with local source review. The scripts manage real services, files and firewall settings. Run them on a server only when the user requests it. Even `--check` inspects the installed system.

From the repository root, check shell syntax without running the deployment entry points.

```bash
for script in x-ui-*.sh assets/backup/x-ui-backup.sh; do
  bash -n "$script" || exit 1
done
```

Compare the shared nginx functions in the installer and AdGuard scripts and review template compatibility across scripts.

Check relative Markdown links and compare documented options with the argument parsers. Report which checks ran and whether service behavior was tested.

<!-- postman-cli:installation:start -->
Postman CLI is installed on this device, and can be used for API Engineering work.
<!-- postman-cli:installation:end -->
