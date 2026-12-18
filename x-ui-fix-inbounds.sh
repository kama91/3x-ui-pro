#!/usr/bin/env bash
# One-time repair for this project's loopback WS and single-mode gRPC routes.
#
# Run as root in Bash on the 3x-ui server.
# First preview the changes. Running without arguments also performs this check.
#   bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-fix-inbounds.sh) --check
#
# Apply the fixes after reviewing the preview.
#   bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-fix-inbounds.sh) --apply
#
# To undo the fixes, or before using the original --sync-routes, migration
# or uninstall scripts, restore the saved settings.
#   bash <(curl -fsSL https://raw.githubusercontent.com/kama91/3x-ui-pro/main/x-ui-fix-inbounds.sh) --rollback
#
# Both --apply and --rollback briefly stop x-ui. Refresh client subscriptions afterwards.
set +x
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077
cd /
mode=${1:---check}
case "$mode" in
    --check|--apply|--rollback) ;;
    -h|--help)
        echo 'Usage: bash x-ui-fix-inbounds.sh [--check | --apply | --rollback]'
        echo 'Default: check only. Apply and rollback briefly stop x-ui. Refresh subscriptions afterwards.'
        echo 'Roll back before using the original --sync-routes, migration or uninstall scripts.'
        exit 0 ;;
    *) echo 'Unknown option. See --help.' >&2; exit 2 ;;
esac
(( $# <= 1 && EUID == 0 )) || { echo 'Run as root with one mode at most.' >&2; exit 1; }
exec 9>/run/3x-ui-pro-update.lock
flock -n 9 || { echo 'Another maintenance operation is running.' >&2; exit 1; }
[[ ! -e /var/lib/3x-ui-pro-update.pending ]] || { echo 'Finish the pending migration first.' >&2; exit 1; }

exec python3 -I - "$mode" <<'PY'
import json, os, re, signal, sqlite3, subprocess, sys, tempfile, time
from pathlib import Path

mode = sys.argv[1]
db = Path('/etc/x-ui/x-ui.db')
ng = Path('/etc/nginx')
snippet = ng / 'snippets/includes.conf'
backup = Path('/var/backups/3x-ui-pro-inbounds/current.json')
app = Path('/usr/local/x-ui')
arch = {'x86_64': 'amd64', 'aarch64': 'arm64'}.get(os.uname().machine)
xray = app / 'bin' / f'xray-linux-{arch}'
fields = {'hosts': ('alpn', 'inbound_id,address,port,security,is_disabled'),
          'inbounds': ('stream_settings', 'node_id,port,listen,enable,protocol,tag')}

def require(ok, message):
    if not ok:
        raise SystemExit(message)

def run(*args):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    require(result.returncode == 0, f'Command failed: {args[0]} {args[1]}')
    return result.stdout.decode(errors='replace')

def atomic(path, value):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode='w', delete=False) as f:
        try:
            f.write(value)
            f.flush()
            if path == snippet:
                st = path.stat()
                os.fchown(f.fileno(), st.st_uid, st.st_gid)
                os.fchmod(f.fileno(), st.st_mode & 0o777)
            os.fsync(f.fileno())
            os.replace(f.name, path)
        finally:
            Path(f.name).unlink(missing_ok=True)

def connect(access):
    conn = sqlite3.connect(f'file:{db}?mode={access}', uri=True)
    conn.execute('PRAGMA trusted_schema=OFF')
    conn.execute('BEGIN IMMEDIATE' if access == 'rw' else 'BEGIN')
    # Only the panel's snapshot revision triggers may run as a side effect.
    diff = r'NEW\."[a-z0-9_]+" IS NOT OLD\."[a-z0-9_]+"'
    revision = (r'CREATE TRIGGER snapshot_revision_inbounds_(?:insert AFTER INSERT ON inbounds|'
                fr'update AFTER UPDATE ON inbounds WHEN {diff}(?: OR {diff})*)'
                r' BEGIN UPDATE inbounds SET snapshot_revision = lower\(hex\(randomblob\(16\)\)\) WHERE id = NEW\.id; END')
    for sql, in conn.execute("SELECT sql FROM sqlite_schema WHERE type='trigger' AND lower(tbl_name) IN ('hosts','inbounds')"):
        require(re.fullmatch(revision, sql), 'Unexpected database trigger.')
    return conn

def current(conn, table, key):
    col, identity = fields[table]
    row = conn.execute(f'SELECT {col},{identity} FROM {table} WHERE id=?', (key,)).fetchone()
    require(row, 'Managed database record missing.')
    return row[0], list(row[1:])

def panel_site(conn):
    uri, = conn.execute("SELECT value FROM settings WHERE key='subURI'").fetchall()
    match = re.fullmatch(r'https://([a-zA-Z0-9.-]+)(?::443)?/[\w-]+/?', uri[0])
    require(match, 'Expected a standard HTTPS subscription URL.')
    domain = match[1].lower()
    site = ng / 'sites-enabled' / domain
    require(site.resolve() == ng / 'sites-available' / domain, 'Unexpected panel site.')
    cfg = site.read_text()
    stream_file = ng / 'stream-enabled/stream.conf'
    dump = run('nginx', '-T')
    require(all(f'# configuration file {f}:' in dump for f in (site, snippet, stream_file)),
            'Expected the active project nginx files.')
    require({'upstream www { server 127.0.0.1:7443; }', '    proxy_protocol on;', '    ssl_preread on;',
             f'    {domain} www;'} <= set(stream_file.read_text().splitlines())
            and re.findall(r'(?m)^\s*listen\s+([^;]+);', cfg) in (
                ['127.0.0.1:7443 ssl proxy_protocol'], ['127.0.0.1:7443 ssl http2 proxy_protocol'])
            and re.findall(r'(?m)^\s*real_ip_header\s+([^;]+);', cfg) == ['proxy_protocol']
            and re.findall(r'(?m)^\s*set_real_ip_from\s+([^;]+);', cfg) == ['127.0.0.1']
            and f'    include {snippet};' in cfg.splitlines(), 'Unexpected nginx client IP configuration.')
    return domain, cfg

def plan(conn):
    domain, cfg = panel_site(conn)
    original = text = snippet.read_text()
    rows, ports = [], []
    for iid, port, proto, listen, tag, raw in conn.execute("""
        SELECT id,port,protocol,listen,tag,stream_settings FROM inbounds
        WHERE node_id IS NULL AND enable=1 AND protocol IN ('vless','trojan') ORDER BY id"""):
        stream = json.loads(raw or '{}')
        net = stream.get('network')
        if (proto, net) not in [('vless', 'ws'), ('trojan', 'grpc')] or tag not in (
                f'inbound-{port}', f'in-{port}-tcp'):
            continue
        require(listen == '127.0.0.1' and 10000 <= port <= 59151 and port not in ports
                and stream.get('security') in (None, '', 'none'), 'Expected private WS/gRPC listeners.')
        ports.append(port)
        ws = net == 'ws'
        settings = stream[net + 'Settings']
        path = settings['path' if ws else 'serviceName']
        require(re.fullmatch(fr'/{port}/[A-Za-z0-9_-]{{1,255}}', path)
                and not settings.get('multiMode'), 'Unsupported transport path or gRPC mode.')
        location = f'location = {path}' if ws else f'location ~ ^{path}(/|$)'
        prefix = '    ' + location + ' {\n'
        require(text.count(prefix) == 1 and prefix.rstrip() in text.splitlines(), 'Expected a unique managed nginx location.')
        body, end, _ = text.split(prefix)[1].partition('\n    }')
        module, scheme = ('proxy', 'http') if ws else ('grpc', 'grpc')
        upstream = f'        {module}_pass {scheme}://127.0.0.1:{port};'
        require(end and body.endswith('\n' + upstream) and text.count(upstream) == 1
                and not re.search(r'(?m)^\s*(include|location|rewrite|set_real_ip_from|real_ip_\w+)\s', body),
                'Unexpected nginx transport block.')
        # Xray reads X-Forwarded-For when the named header is present. nginx must replace both.
        for header in ('X-Real-IP', 'X-Forwarded-For'):
            lines = re.findall(fr'(?im)^\s*{module}_set_header\s+{header}\s+([^;]+);', body)
            require(lines == ['$remote_addr'], 'Unsafe or missing nginx IP header override.')
        sock = stream.get('sockopt') or {}
        require(not sock.get('acceptProxyProtocol') and not settings.get('acceptProxyProtocol')
                and sock.get('trustedXForwardedFor') in (None, [], ['X-Real-IP']),
                'Refusing to overwrite custom proxy trust settings.')
        if ws:
            hosts = conn.execute("""SELECT id,alpn FROM hosts WHERE inbound_id=? AND lower(address)=?
                AND port=443 AND security='tls' AND coalesce(is_disabled,0)=0""", (iid, domain)).fetchall()
            require(hosts, 'Missing public WS TLS Host.')
            for hid, old in hosts:
                alpn = json.loads(old or '[]')
                require(alpn in (['h2', 'http/1.1'], ['http/1.1']), 'Custom WS ALPN. Review the Host first.')
                if alpn != ['http/1.1']:
                    rows.append(['hosts', hid, old, '["http/1.1"]'])
        else:
            # A simple name keeps Tun distinct from TunMulti. Accept old links as well.
            name = f'g{port}-' + path.split('/')[-1]
            require('/' + name not in text + cfg, 'New gRPC route conflicts with an existing location.')
            settings['serviceName'] = name
            new = f'    location ~ ^(?:{path}(?:/Tun)?|/{name}/Tun)$ {{\n'
            text = text.replace(prefix, new).replace(upstream, f'        rewrite ^ /{name}/Tun? break;\n' + upstream)
        sock['trustedXForwardedFor'] = ['X-Real-IP']
        stream['sockopt'] = sock
        if stream != json.loads(raw):
            rows.append(['inbounds', iid, raw, json.dumps(stream, separators=(',', ':'))])
    require(ports, 'No active managed WS or gRPC routes found.')
    for row in rows:
        row.append(current(conn, *row[:2])[1])
    return dict(rows=rows, ports=ports, nginx=[original, text])

def verify(conn, state, side=None):
    def matches(value, pair):
        return value in pair if side is None else value == pair[side]
    text = snippet.read_text()
    require(matches(text, state['nginx']), 'nginx snippet changed. Refusing to overwrite it.')
    applied = text == state['nginx'][1]
    for table, key, old, new, identity in state['rows']:
        value, actual = current(conn, table, key)
        require(identity == actual and matches(value, (old, new)), 'Managed database settings changed. Review them first.')
        applied = applied and value == new
    return applied

def ready(ports):
    listeners = run('ss', '-H', '-ltnp').splitlines()
    for port in ports:
        lines = [line for line in listeners if line.split()[3].endswith(f':{port}')]
        if len(lines) != 1 or lines[0].split()[3] != f'127.0.0.1:{port}':
            return False
        pid = re.search(r'pid=(\d+)', lines[0])
        if not pid or Path(f'/proc/{pid[1]}/exe').resolve() != xray:
            return False
    return True

def switch(state, side):
    run('systemctl', 'stop', 'x-ui')
    with connect('rw') as conn:
        verify(conn, state)
        if side == 1 and mode == '--apply':
            require(plan(conn) == state, 'Configuration changed during preparation.')
        for table, key, old, new, _ in state['rows']:
            col = fields[table][0]
            value = (old, new)[side]
            conn.execute(f'UPDATE {table} SET {col}=? WHERE id=? AND {col} IS NOT ?', (value, key, value))
        if snippet.read_text() != state['nginx'][side]:
            atomic(snippet, state['nginx'][side])
        run('nginx', '-t')
        verify(conn, state, side)
    run('systemctl', 'start', 'x-ui')
    for _ in range(60):
        if ready(state['ports']):
            break
        time.sleep(0.5)
    else:
        raise SystemExit('Xray listeners did not become ready.')
    run('systemctl', 'is-active', '--quiet', 'x-ui')
    run('systemctl', 'reload', 'nginx')

def main():
    require(db.is_file() and not db.is_symlink() and snippet.is_file() and not snippet.is_symlink(),
            'Expected the standard SQLite database and nginx snippet.')
    require(not backup.parent.is_symlink() and not backup.is_symlink(), 'Unsafe backup path.')
    if backup.parent.exists():
        st = backup.parent.stat()
        require(st.st_uid == 0 and not st.st_mode & 0o077, 'Expected a private root-owned backup directory.')
    rollback = mode == '--rollback'
    applied = False
    if not rollback:
        run('systemctl', 'is-active', '--quiet', 'nginx')
        pid = run('systemctl', 'show', '-p', 'MainPID', '--value', 'x-ui').strip()
        require(pid.isdecimal() and Path(f'/proc/{pid}/exe').resolve() == app / 'x-ui', 'Unexpected panel process.')
        for path in (Path(f'/proc/{pid}/environ'), Path('/etc/default/x-ui'), app / '.env'):
            if path.exists():
                require(not re.search(rb'(?:^|[\n\0])\s*(?:export\s+)?XUI_(?:DB_\w+|MAIN_FOLDER|BIN_FOLDER|PORT)=',
                                      path.read_bytes()), 'Custom panel paths or database are not supported.')
    with connect('ro') as conn:
        if backup.exists():
            state = json.loads(backup.read_text())
            applied = verify(conn, state, None if rollback else 1)
            if not rollback:
                panel_site(conn)
                require(ready(state['ports']), 'Expected private Xray listeners.')
                print('Already applied. Use --rollback before changing managed routes.')
                return
        else:
            require(not rollback, 'No inbound repair to roll back.')
            version = run(app / 'x-ui', '-v').strip()
            require(re.fullmatch(r'(?:x-ui\s+)?v?3\.(11|12)\.0', version), 'Expected 3x-ui 3.11.0 or 3.12.0.')
            state = plan(conn)
            require(ready(state['ports']), 'Expected private Xray listeners. Apply pending panel settings first.')
            core = run(xray, 'version').split()[1]
            require(tuple(map(int, core.split('.'))) >= (26, 6, 22), 'Xray 26.6.22 or newer required.')
            if not state['rows']:
                print('No changes needed.')
                return
            hosts = sum(row[0] == 'hosts' for row in state['rows'])
            grpc = sum(json.loads(new)['network'] == 'grpc' for table, _, _, new, _ in state['rows'] if table == 'inbounds')
            print(f'WS Hosts to set to HTTP/1.1: {hosts}. gRPC names to repair: {grpc}.')
            print(f"Client IP via nginx: {len(state['ports'])} loopback WS/gRPC routes. Requires trusted local processes.")
            print('Other transports, including XHTTP, are unchanged. Applying briefly stops x-ui.')
            print('Roll back before using the original route sync, migration or uninstall scripts.')
            if mode == '--check':
                return
            backup.parent.mkdir(mode=0o700, exist_ok=True)
            atomic(backup, json.dumps(state))
    try:
        switch(state, 0 if rollback else 1)
    except BaseException:
        for sig in signals:
            signal.signal(sig, signal.SIG_IGN)
        print('Operation failed. Attempting to restore the previous state.', file=sys.stderr)
        try:
            switch(state, int(applied))
        except BaseException:
            subprocess.run(['systemctl', 'start', 'x-ui'], capture_output=True)
            raise SystemExit(f'Recovery incomplete. Keep {backup} and check both services.')
        if not rollback:
            backup.unlink()
        raise
    if rollback:
        backup.unlink()
    print('Rolled back.' if rollback else f'Applied. Recovery data: {backup}')
    print('Refresh client subscriptions.')

signals = (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)
for sig in signals:
    signal.signal(sig, signal.default_int_handler)
try:
    main()
except KeyboardInterrupt:
    sys.exit('Interrupted.')
except Exception as exc:
    sys.exit(f'Operation failed ({type(exc).__name__}). Check the installation and database schema.')
PY
