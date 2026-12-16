# Working on 3x-ui-pro

This repository contains Bash scripts for a two-domain 3x-ui installation. [README.md](README.md) is the operator guide. Keep its commands, supported versions and rollback instructions aligned with the scripts.

## Where to make changes

| File | Responsibility |
| --- | --- |
| [x-ui-latest.sh](x-ui-latest.sh) | Fresh installation. Recreates the panel database and nginx sites, configures Certbot, cron and UFW, and downloads assets from `GITHUB_RAW`. |
| [x-ui-update.sh](x-ui-update.sh) | In-place upgrade to v3.12.0, nginx configuration, service hardening, certificate renewal and rollback. |
| [x-ui-clash.sh](x-ui-clash.sh) | Stages, verifies, switches and rolls back native Clash subscriptions. |
| [x-ui-tgproxy.sh](x-ui-tgproxy.sh) | Manages MTProto through the local panel API and nginx stream routing. SQLite access is read-only. |
| [x-ui-adguard.sh](x-ui-adguard.sh) | Adds DNS-over-HTTPS and the AdGuard admin route to the original panel vhost. |
| [assets/backup/x-ui-backup.sh](assets/backup/x-ui-backup.sh) | Creates and restores standalone archives. The updater has its own recovery format. |

The original subscription generator uses [clash.yaml](assets/clash/clash.yaml) and [mtr-backend.py](assets/diagnostics/mtr-backend.py). The same backend serves [diagnostics](assets/diagnostics/index.html). The installer also downloads files from `assets/diagnostics/librespeed/` and `assets/fake-sites/`. Local asset changes take effect only when the configured download source serves them.

## Preserve compatibility

- Keep shell code, prompts, comments and documentation in English. Use LF line endings and preserve executable modes.
- Keep fresh installation and in-place updates separate. The installer calls `clean_previous_install` even with `-install n`. Never use it to update an existing server.
- Preserve user accounts, subscriptions, inbound IDs, client settings, domains and paths during upgrades. Scope database writes to managed fields. Keep backup, validation and rollback paths in sync with every change.
- Review nginx changes across all scripts. The updater fingerprints normalized installer templates. Clash checks its template digest and panel routes. MTProto checks the stream layout. AdGuard discovers the original `listen 7443` vhost. Review template differences before changing any expected digest.
- Maintain the shared `/run/3x-ui-pro-update.lock` and the separate backup directories for the updater, Clash and MTProto. A full database restore can invalidate add-on snapshots.
- When changing the target release, verify both architecture digests, archive layout, SQLite schema, systemd units and panel API calls. Check the version guards in both add-ons.
- Use placeholders in examples. Keep credentials, private keys, subscription IDs, tokens, proxy links and database copies out of commits and logs.

## Verification

Start with local source review. The scripts manage real services, files and firewall settings. Run them on a server only when the user requests it. Even `--check` inspects the installed system.

From the repository root, Bash can check syntax without executing the scripts.

```bash
for script in x-ui-*.sh assets/backup/x-ui-backup.sh; do
  bash -n "$script" || exit 1
done
```

Check relative Markdown links and compare documented options with the argument parsers. Report which checks ran and whether service behavior was tested.

<!-- postman-cli:installation:start -->
Postman CLI is installed on this device, and can be used for API Engineering work.
<!-- postman-cli:installation:end -->
