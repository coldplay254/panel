#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 ]] || { echo 'Run as root'; exit 1; }
[[ -x /usr/local/x-ui/x-ui ]] || { echo 'Install 3x-ui v2.9.3 first (see README).'; exit 1; }
[[ ! -e /etc/sshws/xray-api.json ]] || { echo 'Adapter already configured; refusing to overwrite.'; exit 1; }
read -rp 'Local administrative port [20531]: ' port
port=${port:-20531}
python3 - "$port" <<'PY'
import socket,sys
with socket.socket() as s: s.bind(('127.0.0.1',int(sys.argv[1])))
PY
read -rp 'This changes 3x-ui admin credentials and bind address. Continue? [y/N] ' yes
[[ $yes == y ]] || exit 1
user=manager
pass=$(python3 -c 'import secrets; print(secrets.token_hex(24))')
path=$(python3 -c 'import secrets; print(secrets.token_hex(16))')
/usr/local/x-ui/x-ui setting -port "$port" -username "$user" -password "$pass" -webBasePath "/$path/" -listenIP 127.0.0.1
systemctl restart x-ui
umask 077
mkdir -p /etc/sshws
printf '{"port":%s,"path":"%s","username":"%s","password":"%s"}\n' "$port" "$path" "$user" "$pass" > /etc/sshws/xray-api.json
chmod 600 /etc/sshws/xray-api.json
echo 'Adapter configured. Check local HTTP access and Xray Manager in VPN Manager.'
