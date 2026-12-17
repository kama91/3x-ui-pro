# Working on 3x-ui-pro

This repository contains Bash scripts for a two-domain 3x-ui installation. [README.md](README.md) is the operator guide. Keep its commands, supported versions and rollback instructions aligned with the scripts.

## Where to make changes

| File | Responsibility |
| --- | --- |
| [x-ui-install.sh](x-ui-install.sh) | Fresh installation. Installs the latest stable 3x-ui release and hardened nginx sites on a clean server, configures Certbot, cron and UFW, and downloads assets from `GITHUB_RAW`. |
| [x-ui-migrate.sh](x-ui-migrate.sh) | In-place migration to the latest stable 3x-ui release, nginx configuration, service hardening, certificate renewal and rollback. |
| [x-ui-clash.sh](x-ui-clash.sh) | Stages, verifies, switches and rolls back native Clash subscriptions. |
| [x-ui-tgproxy.sh](x-ui-tgproxy.sh) | Manages MTProto through the local panel API and nginx stream routing. SQLite access is read-only. |
| [x-ui-watchdog.sh](x-ui-watchdog.sh) | Enables the built-in Xray tunnel monitor via a loopback Mixed inbound and a systemd override. Uses the local panel API for changes and reads SQLite only. |
| [x-ui-adguard.sh](x-ui-adguard.sh) | Adds DNS-over-HTTPS and the AdGuard admin route to the original or hardened panel vhost. |
| [assets/backup/x-ui-backup.sh](assets/backup/x-ui-backup.sh) | Creates and restores standalone archives. The migration script has its own recovery format. |

The original subscription generator uses [clash.yaml](assets/clash/clash.yaml) and [mtr-backend.py](assets/diagnostics/mtr-backend.py). The same backend serves [diagnostics](assets/diagnostics/index.html). The installer also downloads files from `assets/diagnostics/librespeed/` and `assets/fake-sites/`. Local asset changes take effect only when the configured download source serves them.

## Preserve compatibility

- Keep shell code, prompts, comments and documentation in English. Use LF line endings and preserve executable modes.
- Keep fresh installation and in-place migrations separate. Both package modes must refuse an existing installation. Use `x-ui-migrate.sh` for migrations.
- Preserve user accounts, subscriptions, inbound IDs, client settings, domains and paths during migrations. Scope database writes to managed fields. Keep backup, validation and rollback paths in sync with every change.
- Review nginx changes across all scripts. The migration script fingerprints normalized installer templates. Clash checks its template digest and panel routes. MTProto checks the stream layout. AdGuard supports both public and loopback `7443` listeners. Review template differences before changing any expected digest.
- Maintain the shared `/run/3x-ui-pro-update.lock` and the separate backup directories for the migration script, Clash, MTProto and watchdog. A full database restore can invalidate add-on snapshots.
- When changing the target release, verify both architecture digests, archive layout, SQLite schema, systemd units and panel API calls. Check the version guards in all add-ons.
- Use placeholders in examples. Keep credentials, private keys, subscription IDs, tokens, proxy links and database copies out of commits and logs.

Shared Bash functions are maintained in `x-ui-migrate.sh`. Run `python3 tools/sync-shared.py` after editing them. Commit the synchronized standalone scripts so a fresh server can download just one script.

## Verification

Start with local source review. The scripts manage real services, files and firewall settings. Run them on a server only when the user requests it. Even `--check` inspects the installed system.

From the repository root, check syntax, shared sections and template compatibility without running the deployment entry points.

```bash
for script in x-ui-*.sh assets/backup/x-ui-backup.sh tests/*.sh; do
  bash -n "$script" || exit 1
done
python3 tools/sync-shared.py --check
bash tests/install-nginx.sh
bash tests/watchdog.sh
```

On Linux, use `bash tests/install-release.sh /absolute/path/to/release.tar.gz` as an unprivileged user with the matching release archive and the installer's CLI dependencies. This offline test initializes a temporary database and checks Xray, static assets and renewal jobs. It starts no services.

Check relative Markdown links and compare documented options with the argument parsers. Report which checks ran and whether service behavior was tested.

<!-- postman-cli:installation:start -->
Postman CLI is installed on this device, and can be used for API Engineering work.
<!-- postman-cli:installation:end -->
