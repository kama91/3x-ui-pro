# 3x-ui-pro

Set up [3x-ui](https://github.com/MHSanaei/3x-ui) and Xray on one server with two domains and automatic HTTPS.

[New server](#installation) · [Existing server](#migration) · [Optional tools](#optional-tools) · [Backup and recovery](#backup-and-recovery)

| Included | What you get |
| --- | --- |
| Web panel | Manage clients and subscriptions. |
| Xray | VLESS + REALITY, VLESS + WebSocket and Trojan + gRPC on TCP 443. XHTTP is off by default. |
| HTTPS | nginx routes traffic. Certbot renews Let's Encrypt certificates. |
| Subscriptions | 3x-ui serves a web page to browsers and a native YAML profile with embedded nodes to Clash, Mihomo or Stash on the same link. |
| Diagnostics | Sign in for browser speed tests and MTR route tracing. |

New installations default to the [latest stable 3x-ui release](https://github.com/MHSanaei/3x-ui/releases/latest). Migration always selects that release. Both verify the archive's SHA-256 checksum. Run commands as **root** in Bash with `curl` installed.

## Installation

- **Clean server** — Debian 12/13 or Ubuntu 24.04/26.04 with systemd (amd64 or arm64).
- **DNS** — Point two domains or subdomains to the server, such as `panel.example.com` and `reality.example.com`.
- **Firewall** — Open TCP 443 and 80. Keep 80 open for certificate renewal. Check SSH access before the installer enables UFW.

[The installer](x-ui-install.sh) asks for the panel domain first, then the REALITY domain. Omit `https://`.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-install.sh)
```

The installer shows six steps. Set `NO_COLOR=1` for plain terminal output. Before changing UFW it resolves both domains with the server's resolver and checks every A and AAAA address against local addresses and the detected public IP. It makes one HTTPS request to [ipwho.is](https://ipwhois.io/documentation) for the public IP and country flag. The request omits both domains. If the lookup fails, the installer uses local addresses and 🌐.

If the server is behind NAT and the public address differs, verify forwarding for both domains on TCP 80 and 443 before passing `--allow-dns-mismatch`. Both names must still resolve. This check cannot confirm public reachability.

If installation fails after a UFW change, the installer restores the saved policy, IPv4 and IPv6 rules and active or inactive state. If UFW changed independently or recovery fails, review the private backup at the path printed by the installer. Installed packages and issued certificates remain.

**First connection** — Save the login details and diagnostics URL. Sign in, create a client and import its subscription link into your app.

**Native Clash** is enabled on new installations. Use the regular subscription link or `https://panel.example.com/mihomo/<subscription-id>` with your own domain and ID. Treat both links as credentials. The installer checks the routes without creating a test client. After creating a client, you can run `bash x-ui-clash.sh --verify` to check the profile and the original link locally.

The installer verifies the downloaded [Clash template](assets/clash/clash.yaml) and saves its DNS, seven groups and 13 rule providers in the panel's Clash routing settings. Unmatched traffic uses `DIRECT`. The profile disables LAN sharing and includes the client's nodes directly. Enable automatic profile updates in your app to receive changes to the node list. The server suggests a one-hour refresh interval. Later edits to the source template do not update installed profiles.

### Choose a release

If the latest release causes problems, select a verified version on a **clean server**. Both `3.12.0` and `3.11.0` accept a leading `v`. These versions use checksums stored in the installer for amd64 and arm64. To supply the matching archive, add `--archive /absolute/path/to/release.tar.gz`. The installer never downgrades automatically.

```bash
curl -fsSLO https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-install.sh &&
  bash x-ui-install.sh -version 3.12.0
```

Use `-version 3.11.0` only as a temporary fallback. It lacks [later security fixes](https://github.com/MHSanaei/3x-ui/releases/tag/v3.12.0). Native Clash is included, but the separate Clash, Telegram and watchdog tools require at least v3.12.0.

### Add WS or gRPC routes

On a native installation, create or clone a local inbound in the panel. Keep the default tag, set **Listen** to `127.0.0.1` and choose a free port from `10000` through `59151`. Select `none` for inbound security. Use the same port in the path or service name.

| Transport | Example port | Field | Example value |
| --- | --- | --- | --- |
| VLESS over WebSocket | 25001 | Path | `/25001/example-ws` |
| Trojan over gRPC | 25002 | Service Name | `g25002-example-grpc` |

Use letters, digits, `_` or `-` for the name after the port separator. For gRPC, use `g<port>-<name>` with no slashes and keep **Multi Mode** off. Set the WS Host or gRPC Authority to the panel domain. In **Hosts**, select the panel domain, port `443` and TLS. For WS, set ALPN to `http/1.1` only.

New installations set `sockopt.trustedXForwardedFor` to `["X-Real-IP"]` for these two loopback transports. Use the same setting for new routes only behind the managed nginx proxy, which overwrites both IP headers. Enable the inbound, apply the panel changes and sync the routes from the server.

```bash
curl -fsSLO https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-install.sh &&
  bash x-ui-install.sh --sync-routes
```

Run it again after changing, disabling or deleting a route. The command reads the panel database, checks Xray listeners, validates the proposed nginx configuration and reloads nginx only when the routes change. It leaves UFW and the database untouched. It refuses to overwrite a customized snippet and restores the previous snippet if activation fails.

## Migration

For an existing two-domain setup from this project, take a server snapshot and [check compatibility](x-ui-migrate.sh). The check looks up the latest release on GitHub without downloading the archive.

```bash
curl -fsSLO https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-migrate.sh &&
  bash x-ui-migrate.sh --check
```

If the check passes, pause panel edits and run `bash x-ui-migrate.sh --apply`. Save the backup ID. Clients may briefly disconnect, but accounts, domains and subscription links stay the same.

Migration preserves the installed Clash mode. Older installations using a template and `?provider=1` can switch separately using the optional tool below.

## Optional tools

For Telegram and watchdog setup, use a temporary `admin` API token and revoke it afterward.

<details>
<summary><b>AdGuard Home</b> — DNS-over-HTTPS on the panel domain</summary>

On new installations, [AdGuard Home](x-ui-adguard.sh) works alongside native Clash. On older installations, install AdGuard before running `x-ui-clash.sh --stage`. Use `https://panel.example.com/dns-query` with your own panel domain.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-adguard.sh)
```

</details>

<details>
<summary><b>Clash / Mihomo</b> — verify profiles or switch an older installation</summary>

Use the [Clash tool](x-ui-clash.sh) for 3x-ui v3.12.0 or later.

```bash
curl -fsSLO https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-clash.sh &&
  bash x-ui-clash.sh --check
```

- **New native installation** — Only `--check` and `--verify` apply. There is no separate Clash migration snapshot.
- **Older template installation** — Run `bash x-ui-clash.sh --stage` to enable `/mihomo/<subscription-id>` alongside existing links. Run `bash x-ui-clash.sh --verify` and test the profile in your app before running `bash x-ui-clash.sh --switch`. Use `bash x-ui-clash.sh --rollback` to undo this transition.

Use an active test subscription for `--verify` and `--switch`. Enter its ID only at the hidden prompt. Verification checks the subscription response, headers and profile structure. Test each connection in your client separately.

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
