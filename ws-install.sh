#!/bin/bash
# ==============================================================
#   SSH Tunnel Protocol (ports 80 / 443) - installer + user manager
#   Script by Coldplay
#   Supports: Debian / Ubuntu
# ==============================================================

RED='\033[1;31m'; GREEN='\033[1;32m'; YELLOW='\033[1;33m'
CYAN='\033[1;36m'; WHITE='\033[1;37m'; NC='\033[0m'

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}Please run as root:  sudo bash ws-install.sh${NC}"
    exit 1
fi

# first step: turn the ufw firewall off so no rule can block the installer or the new services
if command -v ufw >/dev/null 2>&1; then
    ufw disable >/dev/null 2>&1 || true
fi

if ! command -v apt-get >/dev/null 2>&1; then
    echo -e "${RED}This installer supports Debian/Ubuntu only.${NC}"
    exit 1
fi

clear
echo -e "${CYAN}==============================================${NC}"
echo -e "${WHITE}      SSH Tunnel Protocol  -  Installer${NC}"
echo -e "${RED}             Script by Coldplay${NC}"
echo -e "${CYAN}==============================================${NC}"
echo

# ---------- safe uninstall ----------
cat_uninstaller() {
    cat <<'UNINSTALL_EOF'
#!/bin/bash
set -u
[[ $EUID -eq 0 ]] || { echo 'Run as root.'; exit 1; }
echo 'Remove VPN Manager and EVERY protocol (SSH WS/TLS, Xray, OpenVPN, WireGuard, AmneziaWG, UDP Custom, SlowDNS, QUICStorm, EtherNova, ECLIPSE)?'
echo 'Linux accounts, OpenSSH, certificates and apt packages are retained. A private backup of all settings is saved first.'
echo 'Existing VPN connections will disconnect. Use ordinary SSH or the VPS console.'
read -r -p 'Type UNINSTALL to confirm: ' answer </dev/tty || exit 1
[[ $answer == UNINSTALL ]] || { echo 'Cancelled.'; exit 0; }
umask 077
backup=$(mktemp -d /root/sshws-backup.XXXXXXXX) || exit 1
if [[ -d /etc/sshws ]]; then
    cp -a /etc/sshws "$backup/" || exit 1
fi
if [[ -f /etc/security/limits.d/sshws.conf ]]; then
    cp -a /etc/security/limits.d/sshws.conf "$backup/" || exit 1
fi
if [[ -d /etc/amnezia ]]; then
    cp -a /etc/amnezia "$backup/" || exit 1
fi
if [[ -d /etc/wireguard ]]; then
    cp -a /etc/wireguard "$backup/" || exit 1
fi
if [[ -f /opt/ethernova/vpn_server.config ]]; then
    cp -a /opt/ethernova/vpn_server.config "$backup/" || exit 1
fi
units=(ws-panel ws-xray ws-proxy ws-tls ws-connlimit ws-limit torrent-block udpgw ws-ovpn-udp ws-ovpn-tcp ws-ovpn-relay ws-ovpn-tls ws-ovpn-nat ws-slowdns ws-udpcustom ws-awg ws-wg ws-slipstream ws-ethernova ws-eclipse ws-eclipse-decoy)
systemctl disable --now ws-autoreboot.timer torrent-block-watch.timer ws-udpcustom-watch.timer >/dev/null 2>&1
rm -f /etc/systemd/system/ws-udpcustom-watch.timer /etc/systemd/system/ws-udpcustom-watch.service /etc/systemd/system/ws-autoreboot.timer /etc/systemd/system/ws-autoreboot.service /etc/systemd/system/torrent-block-watch.timer /etc/systemd/system/torrent-block-watch.service
for unit in "${units[@]}"; do
    [[ -f /etc/systemd/system/$unit.service ]] || continue
    systemctl stop "$unit.service" || { echo "Could not stop $unit; uninstall incomplete."; exit 1; }
    systemctl disable "$unit.service" || exit 1
done
# Clear rules before removing their helper scripts.
for helper in ws-limit torrent-block ovpn-nat slowdns-nat udpcustom-nat slipstream-nat ethernova-guard; do
    if [[ -x /usr/local/bin/$helper ]]; then
        /usr/local/bin/$helper clear || { echo "Cleanup failed: $helper"; exit 1; }
    fi
done
# Close the firewall ports opened for the protocols (ufw only), reading them before the settings are removed.
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
    for r in $(python3 - << 'PYEOF' 2>/dev/null
import json
def j(p):
    try:
        return json.load(open(p))
    except Exception:
        return {}
def env(p):
    d = {}
    try:
        for l in open(p):
            if "=" in l:
                k, v = l.strip().split("=", 1); d[k] = v
    except OSError:
        pass
    return d
out = ["5300/udp", "5301/udp"]
for p, k, proto in (("/etc/sshws/ethernova/params.env", "EN_TCP", "tcp"), ("/etc/sshws/ethernova/params.env", "EN_UDP", "udp")):
    v = env(p).get(k)
    if v and v != "0":
        out.append(v + "/" + proto)
for f in ("slowdns.json", "slipstream.json"):
    d = j("/etc/sshws/" + f)
    if d.get("domain"):
        out.append(str(d.get("public_port", "53")) + "/udp")
for p, k in (("/etc/sshws/awg/params.env", "AWG_PORT"), ("/etc/sshws/wg/params.env", "WG_PORT")):
    v = env(p).get(k)
    if v:
        out.append(v + "/udp")
v = env("/etc/sshws/eclipse/params.env").get("ECLIPSE_PORT")
if v:
    out.append(v + "/tcp")
c = j("/etc/sshws/udpcustom/config.json")
if c.get("listen"):
    out.append(str(c["listen"]).lstrip(":") + "/udp")
if c.get("port_range"):
    out.append(str(c["port_range"]).replace("-", ":") + "/udp")
print(" ".join(out))
PYEOF
); do
        ufw delete allow "$r" >/dev/null 2>&1
    done
fi
for unit in "${units[@]}"; do
    rm -f "/etc/systemd/system/$unit.service" "/etc/systemd/system/$unit.timer" || exit 1
done
systemctl daemon-reload || exit 1
# Remove only the banner directive pointing at our own file.
if [[ -f /etc/ssh/sshd_config ]]; then
    sed -i '\|^[[:space:]]*Banner[[:space:]]\+/etc/sshws/banner[[:space:]]*$|d' /etc/ssh/sshd_config || exit 1
fi
rm -f /etc/security/limits.d/sshws.conf /etc/sysctl.d/99-sshws.conf /etc/letsencrypt/renewal-hooks/deploy/sshws.sh || exit 1
if [[ $(readlink /usr/local/bin/menu) == /usr/local/bin/wsmenu ]]; then
    rm -f /usr/local/bin/menu || exit 1
fi
rm -f /etc/pam.d/ws-ovpn /etc/sysctl.d/99-sshws-ovpn.conf /etc/sysctl.d/99-sshws-awg.conf /etc/sysctl.d/99-sshws-wg.conf /etc/amnezia/amneziawg/awg0.conf /etc/wireguard/wg0.conf /usr/local/bin/{ws-autoreboot,slipstream-nat,slipstream-info,quicstorm-info,slipstream-server,ethernova-client,ethernova-guard,dnstt-server,wg-client,awg-client,udpcustom-info,udp-custom-server,awg-client,awg,awg-quick,amneziawg-go,slowdns-nat,ovpn-relay.py,ovpn-nat,ws-proxy.py,ws-limit,ws-connlimit,torrent-block,ssh-manager-panel.py,wsmenu,eclipse-server,eclipse-info} || exit 1
rm -rf /usr/local/share/ssh-manager /usr/local/go-ws /etc/sshws /etc/amnezia /opt/ethernova /var/www/eclipse-decoy || exit 1
id ethernova >/dev/null 2>&1 && userdel ethernova >/dev/null 2>&1
if [[ -x /usr/local/bin/xray && ! -f /etc/systemd/system/xray.service && ! -f /etc/systemd/system/x-ui.service ]]; then
    read -r -p 'Also delete the Xray-core binary? [Y/n]: ' ans </dev/tty || ans=n
    [[ ${ans:-Y} =~ ^[Nn] ]] || rm -f /usr/local/bin/xray
fi
rm -f /usr/local/bin/ws-uninstall || exit 1
echo "VPN Manager uninstalled. Private configuration backup: $backup"
echo 'All protocol services, keys and client profiles were removed (they are in the backup folder above). Linux accounts, OpenSSH settings and certificates were kept: review SSH settings and certificate renewal hooks manually.'
UNINSTALL_EOF
}
if [[ ${1:-} == --uninstall ]]; then
    tmp=$(mktemp) || exit 1
    cat_uninstaller > "$tmp" || exit 1
    bash "$tmp"; rc=$?
    rm -f "$tmp"
    exit "$rc"
fi
if [[ $# -gt 0 ]]; then
    echo 'Usage: bash ws-install.sh [--uninstall]'; exit 1
fi

# ---------- packages ----------
echo -e "${YELLOW}[1/20] Installing packages...${NC}"
export DEBIAN_FRONTEND=noninteractive
apt-get update -y >/dev/null 2>&1
apt-get install -y openssh-server stunnel4 openssl curl unzip python3 python3-qrcode python3-pil iproute2 iptables procps >/dev/null 2>&1 || {
    echo -e "${RED}Package installation failed.${NC}"
    exit 1
}
mkdir -p /etc/sshws

# ---------- ports ----------
echo -e "${YELLOW}[2/20] Ports...${NC}"
# WebSocket ports are chosen in the panel (SSH Manager > Ports); a re-run keeps them.
# UDPGW is installed automatically on its fixed port (127.0.0.1:7300).
systemctl stop ws-proxy ws-tls 2>/dev/null
port_listening() { ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1\$"; }
WS_PORT=$(cat /etc/sshws/ws_port 2>/dev/null)
WSS_PORT=$(cat /etc/sshws/wss_port 2>/dev/null)
UDPGW_PORT=7300
echo -e "  WebSocket ports are chosen in the panel. UDPGW uses the fixed port ${UDPGW_PORT} (localhost only)."

# ---------- domain ----------
OLD_DOMAIN=$(cat /etc/sshws/domain 2>/dev/null)
DOMAIN=${WS_DOMAIN:-}
if [[ -z $DOMAIN ]]; then
    echo
    read -r -p "Enter your domain (e.g. vpn.example.com) [${OLD_DOMAIN:-none}]: " DOMAIN </dev/tty
    DOMAIN=${DOMAIN:-$OLD_DOMAIN}
fi
DOMAIN=$(echo "$DOMAIN" | tr 'A-Z' 'a-z' | tr -d ' ')
[[ $DOMAIN == "none" ]] && DOMAIN=""
if [[ -n $DOMAIN && ! $DOMAIN =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
    echo -e "${RED}'$DOMAIN' is not a valid domain. Continuing without a domain.${NC}"
    DOMAIN=""
fi
if [[ -n $DOMAIN ]]; then
    echo "$DOMAIN" > /etc/sshws/domain
    SERVER_IP=$(curl -s -m 5 ifconfig.me 2>/dev/null)
    DOMAIN_IP=$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk 'NR==1{print $1}')
    if [[ -z $DOMAIN_IP ]]; then
        echo -e "${YELLOW}Warning: ${DOMAIN} has no DNS record yet. Point it to this server's IP.${NC}"
    elif [[ -n $SERVER_IP && $DOMAIN_IP != "$SERVER_IP" ]]; then
        echo -e "${YELLOW}Warning: ${DOMAIN} points to ${DOMAIN_IP}, but this server is ${SERVER_IP}.${NC}"
    fi
else
    rm -f /etc/sshws/domain
fi

# ---------- certificate (used by the TLS port) ----------
echo -e "${YELLOW}[3/20] Preparing TLS certificate...${NC}"
PEM=/etc/sshws/ssh-ws.pem
CERT_TYPE="self-signed"
LE_DIR="/etc/letsencrypt/live/${DOMAIN}"

if [[ -n $DOMAIN ]]; then
    # no Let's Encrypt certificate yet: try to get one (needs port 80 free)
    if [[ ! -f $LE_DIR/fullchain.pem ]]; then
        if port_listening 80; then
            echo -e "${YELLOW}Port 80 is busy, so a Let's Encrypt certificate can't be requested automatically.${NC}"
            echo -e "${YELLOW}Using a self-signed certificate. If you already have a certificate for ${DOMAIN}, re-run this installer and it will use it.${NC}"
        else
            echo -e "Requesting a Let's Encrypt certificate for ${WHITE}${DOMAIN}${NC}..."
            apt-get install -y certbot >/dev/null 2>&1
            # the hooks free port 80 during renewals, because the proxy may use it
            certbot certonly --standalone -d "$DOMAIN" --non-interactive --agree-tos \
                --register-unsafely-without-email \
                --pre-hook "systemctl stop ws-proxy || true" \
                --post-hook "systemctl start ws-proxy || true" >/tmp/certbot.log 2>&1 \
                || echo -e "${YELLOW}Let's Encrypt failed (see /tmp/certbot.log). Using a self-signed certificate.${NC}"
        fi
    fi

    # use the Let's Encrypt certificate if it exists now
    if [[ -f $LE_DIR/fullchain.pem ]]; then
        cat "$LE_DIR/privkey.pem" "$LE_DIR/fullchain.pem" > "$PEM"
        chmod 600 "$PEM"
        # rebuild the certificate automatically on every renewal
        mkdir -p /etc/letsencrypt/renewal-hooks/deploy
        cat > /etc/letsencrypt/renewal-hooks/deploy/sshws.sh << HOOK
#!/bin/bash
[[ "\$RENEWED_LINEAGE" == */live/${DOMAIN} ]] || exit 0
cat "\$RENEWED_LINEAGE/privkey.pem" "\$RENEWED_LINEAGE/fullchain.pem" > ${PEM}
chmod 600 ${PEM}
systemctl try-restart ws-tls
systemctl try-restart ws-panel 2>/dev/null || true
systemctl try-restart ws-xray 2>/dev/null || true
HOOK
        chmod +x /etc/letsencrypt/renewal-hooks/deploy/sshws.sh
        CERT_TYPE="Let's Encrypt"
    fi
fi

# fallback: self-signed certificate (named after the domain when one was given)
if [[ $CERT_TYPE == "self-signed" ]]; then
    if [[ -n $DOMAIN || ! -f $PEM ]]; then
        CN=${DOMAIN:-$(hostname)}
        ADDEXT=()
        [[ -n $DOMAIN ]] && ADDEXT=(-addext "subjectAltName=DNS:${DOMAIN}")
        openssl req -new -x509 -days 3650 -nodes \
            -subj "/CN=${CN}" "${ADDEXT[@]}" \
            -keyout /tmp/sshws.key -out /tmp/sshws.crt >/dev/null 2>&1
        cat /tmp/sshws.key /tmp/sshws.crt > "$PEM"
        rm -f /tmp/sshws.key /tmp/sshws.crt
        chmod 600 "$PEM"
    fi
fi

# ---------- sshd ----------
echo -e "${YELLOW}[4/20] Configuring SSH...${NC}"
# make sure password login is on (also in drop-in files)
sed -i 's/^\s*PasswordAuthentication\s.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
sed -i 's/^\s*PasswordAuthentication\s.*/PasswordAuthentication yes/' /etc/ssh/sshd_config.d/*.conf 2>/dev/null
grep -q '^PasswordAuthentication' /etc/ssh/sshd_config || sed -i '1i PasswordAuthentication yes' /etc/ssh/sshd_config
# per-user connection limits need pam_limits
grep -q 'pam_limits.so' /etc/pam.d/sshd || echo 'session required pam_limits.so' >> /etc/pam.d/sshd
grep -q '^UsePAM' /etc/ssh/sshd_config || sed -i '1i UsePAM yes' /etc/ssh/sshd_config

touch /etc/sshws/users.db /etc/security/limits.d/sshws.conf

# ---------- speed tuning ----------
echo -e "${YELLOW}[5/20] Applying speed tuning (BBR, TCP buffers, SSH)...${NC}"
modprobe tcp_bbr 2>/dev/null
echo tcp_bbr > /etc/modules-load.d/bbr.conf
cat > /etc/sysctl.d/99-sshws.conf << 'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 4194304
net.core.wmem_default = 4194304
net.core.netdev_max_backlog = 5000
net.ipv4.tcp_rmem = 4096 131072 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.ipv4.tcp_slow_start_after_idle = 0
EOF
sysctl --system >/dev/null 2>&1
# SSH: no compression, no DNS lookups
sed -i '/^\s*Compression\s/d; /^\s*UseDNS\s/d' /etc/ssh/sshd_config
sed -i '1i Compression no\nUseDNS no' /etc/ssh/sshd_config
# drop dead connections within ~45 s so they stop counting against a user's limit
sed -i '/^\s*ClientAliveInterval\s/d; /^\s*ClientAliveCountMax\s/d' /etc/ssh/sshd_config
sed -i '1i ClientAliveInterval 15\nClientAliveCountMax 3' /etc/ssh/sshd_config
BBR_STATE=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)

# reload sshd with the new settings and find its port
if sshd -t 2>/dev/null; then
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null
fi
SSH_PORT=$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}')
SSH_PORT=${SSH_PORT:-22}

# ---------- udpgw ----------
echo -e "${YELLOW}[6/20] Installing udpgw...${NC}"
UDPGW_BIN=$(command -v badvpn-udpgw)

build_udpgw() {
    local d
    d=$(mktemp -d) || return 1
    apt-get install -y build-essential cmake wget >/dev/null 2>&1
    (
        cd "$d" || exit 1
        wget -q -O badvpn.tar.gz "https://github.com/ambrop72/badvpn/archive/1.999.130.tar.gz" || exit 1
        tar xzf badvpn.tar.gz || exit 1
        cd badvpn-1.999.130 || exit 1
        mkdir build && cd build || exit 1
        cmake .. -DBUILD_NOTHING_BY_DEFAULT=1 -DBUILD_UDPGW=1 \
            -DCMAKE_POLICY_VERSION_MINIMUM=3.5 >/dev/null 2>&1 || exit 1
        make -j"$(nproc)" >/dev/null 2>&1 || exit 1
        install -m 755 udpgw/badvpn-udpgw /usr/local/bin/badvpn-udpgw
    )
    local rc=$?
    rm -rf "$d"
    return $rc
}

if [[ -z $UDPGW_BIN ]]; then
    apt-get install -y badvpn >/dev/null 2>&1
    UDPGW_BIN=$(command -v badvpn-udpgw)
fi
if [[ -z $UDPGW_BIN ]]; then
    echo -e "Building udpgw from source..."
    build_udpgw && UDPGW_BIN=/usr/local/bin/badvpn-udpgw
fi

if [[ -n $UDPGW_BIN && -x $UDPGW_BIN ]]; then
    # listens on localhost only: clients reach it through their SSH tunnel
    cat > /etc/systemd/system/udpgw.service << EOF
[Unit]
Description=BadVPN UDP gateway (udpgw)
After=network.target

[Service]
Type=simple
User=nobody
NoNewPrivileges=true
EnvironmentFile=-/etc/sshws/udpgw.env
ExecStart=${UDPGW_BIN} --listen-addr 127.0.0.1:\${UDPGW_PORT} --max-clients 1000 --max-connections-for-client 20 --loglevel warning
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    echo "$UDPGW_PORT" > /etc/sshws/udpgw_port
    echo "UDPGW_PORT=${UDPGW_PORT}" > /etc/sshws/udpgw.env
    systemctl daemon-reload
    systemctl enable udpgw >/dev/null 2>&1
    systemctl restart udpgw
    sleep 1
    systemctl is-active --quiet udpgw || echo -e "${RED}udpgw did not start (is port ${UDPGW_PORT} already in use?).${NC}"
else
    echo -e "${RED}Could not install udpgw. Everything else is installed.${NC}"
    rm -f /etc/sshws/udpgw_port
    UDPGW_PORT=""
fi

# ---------- websocket proxy ----------
echo -e "${YELLOW}[7/20] Installing the WebSocket proxy...${NC}"
cat > /usr/local/bin/ws-proxy.py << 'PY_EOF'
#!/usr/bin/env python3
# SSH WebSocket proxy - Script by Coldplay
#
# Accepts a WebSocket-style HTTP upgrade request, answers "101 Switching
# Protocols", then relays the raw stream to the local SSH server.
#
# Anything the client sends between the HTTP request(s) and its SSH
# identification line (extra requests, padding, big payloads) is discarded,
# so sshd never sees it. A plain SSH client (no HTTP request) also works.

import asyncio
import os
import re

LISTEN_HOST = os.environ.get("WS_BIND", "0.0.0.0")
LISTEN_PORT = int(os.environ.get("WS_PORT", "80"))
SSH_HOST = "127.0.0.1"
SSH_PORT = int(os.environ.get("SSH_PORT", "22"))

RESPONSE = (
    b"HTTP/1.1 101 Switching Protocols\r\n"
    b"Upgrade: websocket\r\n"
    b"Connection: Upgrade\r\n\r\n"
)
HDR_END = re.compile(rb"\r?\n\r?\n")
BUFSIZE = 65536
HEADER_TIMEOUT = 10
MAX_HEADER = 262144      # 256 KB for the first request
MAX_JUNK = 4194304       # 4 MB discarded before the SSH banner
TAIL = 5                 # len(b"\nSSH-")


def close(writer):
    try:
        writer.close()
    except Exception:
        pass


async def pipe(reader, writer):
    try:
        while True:
            data = await reader.read(BUFSIZE)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except Exception:
        pass
    finally:
        close(writer)


def find_ssh(buf, line_start):
    """Index where the client's SSH identification line starts, or -1."""
    if line_start and buf.startswith(b"SSH-"):
        return 0
    i = buf.find(b"\nSSH-")
    return i + 1 if i >= 0 else -1


async def client_to_ssh(reader, writer, pending):
    """Forward client data to sshd, dropping everything before 'SSH-'."""
    buf = pending
    line_start = True
    synced = False
    discarded = 0
    try:
        while True:
            if not synced and buf:
                idx = find_ssh(buf, line_start)
                if idx >= 0:
                    discarded += idx
                    buf = buf[idx:]
                    synced = True
                elif len(buf) > TAIL:
                    # keep only a short tail, in case "SSH-" is split
                    discarded += len(buf) - TAIL
                    line_start = buf[-TAIL - 1:-TAIL] == b"\n"
                    buf = buf[-TAIL:]
                if discarded > MAX_JUNK:
                    return
            if synced and buf:
                writer.write(buf)
                await writer.drain()
                buf = b""
            data = await reader.read(BUFSIZE)
            if not data:
                break
            buf += data
    except Exception:
        pass
    finally:
        close(writer)


async def handle(client_reader, client_writer):
    remote_writer = None
    try:
        first = await asyncio.wait_for(client_reader.read(BUFSIZE), HEADER_TIMEOUT)
        if not first:
            return

        if first.startswith(b"SSH-"):
            # direct SSH client, no HTTP request in front
            pending = first
        else:
            buf = first
            while True:
                m = HDR_END.search(buf)
                if m:
                    break
                if len(buf) > MAX_HEADER:
                    return
                more = await asyncio.wait_for(client_reader.read(BUFSIZE), HEADER_TIMEOUT)
                if not more:
                    return
                buf += more
            pending = buf[m.end():]
            client_writer.write(RESPONSE)
            await client_writer.drain()

        remote_reader, remote_writer = await asyncio.open_connection(SSH_HOST, SSH_PORT)
        await asyncio.gather(
            client_to_ssh(client_reader, remote_writer, pending),
            pipe(remote_reader, client_writer),
        )
    except Exception:
        pass
    finally:
        close(client_writer)
        if remote_writer is not None:
            close(remote_writer)


def main():
    loop = asyncio.new_event_loop()
    asyncio.set_event_loop(loop)
    server = loop.run_until_complete(
        asyncio.start_server(handle, LISTEN_HOST, LISTEN_PORT, backlog=1024)
    )
    try:
        loop.run_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.close()
        loop.close()


if __name__ == "__main__":
    main()
PY_EOF
chmod 755 /usr/local/bin/ws-proxy.py

# TLS front: stunnel on the TLS port forwards to the plain WebSocket proxy
STUNNEL_BIN=$(command -v stunnel4 || command -v stunnel)
cat > /etc/systemd/system/ws-proxy.service << EOF
[Unit]
Description=SSH WebSocket proxy
After=network.target

[Service]
Type=simple
User=nobody
EnvironmentFile=-/etc/sshws/ws.env
Environment=SSH_PORT=${SSH_PORT}
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=/usr/bin/python3 /usr/local/bin/ws-proxy.py
Restart=always
RestartSec=2
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/ws-tls.service << EOF
[Unit]
Description=TLS front for the SSH WebSocket proxy (stunnel)
After=network.target ws-proxy.service

[Service]
Type=simple
ExecStart=${STUNNEL_BIN} /etc/sshws/stunnel.conf
Restart=always
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl disable ws-proxy ws-tls >/dev/null 2>&1   # the panel switches them on when a port is chosen

# ---------- speed-limit helper ----------
echo -e "${YELLOW}[8/20] Installing per-user limits and torrent blocking...${NC}"
cat > /usr/local/bin/ws-limit << 'LIMIT_EOF'
#!/bin/bash
# Per-user speed limits for SSH tunnels - Script by Coldplay
#
#   ws-limit apply    rebuild all limits from the user list
#   ws-limit clear    remove every limit
#   ws-limit status   show the active limits
#
# How it works: sockets that sshd opens for a user's tunnelled traffic are
# owned by that user's uid. iptables marks them (and their connections) and
# tc/htb shapes the marked traffic: uploads on the network interface,
# downloads on an IFB device that is fed from the interface's ingress.

DB=/etc/sshws/users.db
IFACE_FILE=/etc/sshws/iface
CHAIN=WSLIMIT
IFB=ifbws0
DEF=ffe0

detect_iface() {
    ip route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit }}'
}

fw_clear() {
    local ipt
    for ipt in iptables ip6tables; do
        command -v "$ipt" >/dev/null 2>&1 || continue
        while "$ipt" -t mangle -D OUTPUT -j "$CHAIN" 2>/dev/null; do :; done
        "$ipt" -t mangle -F "$CHAIN" 2>/dev/null
        "$ipt" -t mangle -X "$CHAIN" 2>/dev/null
    done
}

clear_all() {
    local dev
    fw_clear
    for dev in "$(cat "$IFACE_FILE" 2>/dev/null)" "$(detect_iface)"; do
        [[ -z $dev ]] && continue
        if tc qdisc show dev "$dev" | grep -q "^qdisc htb 1: root" && [[ -f $IFACE_FILE ]]; then
            tc qdisc del dev "$dev" root 2>/dev/null
        fi
        if tc filter show dev "$dev" parent ffff: 2>/dev/null | grep -q "ifbws0"; then
            tc qdisc del dev "$dev" ingress 2>/dev/null
        fi
    done
    ip link del "$IFB" 2>/dev/null
    rm -f "$IFACE_FILE"
}

# build_htb <device> <root-major>: one class per limited user, the rest unlimited
build_htb() {
    local dev=$1 maj=$2 i mark cls
    tc qdisc add dev "$dev" root handle "${maj}:" htb default "$DEF" || return 1
    tc class add dev "$dev" parent "${maj}:" classid "${maj}:1" htb rate 10gbit || return 1
    tc class add dev "$dev" parent "${maj}:1" classid "${maj}:${DEF}" htb \
        rate 10gbit ceil 10gbit burst 1m cburst 1m || return 1
    tc qdisc add dev "$dev" parent "${maj}:${DEF}" handle "${DEF}:" fq_codel 2>/dev/null
    for i in "${!names[@]}"; do
        mark=$((i + 1))
        cls=$(printf '%x' $((i + 16)))
        tc class add dev "$dev" parent "${maj}:1" classid "${maj}:${cls}" htb \
            rate "${rates[$i]}mbit" ceil "${rates[$i]}mbit" burst 64k cburst 64k || return 1
        tc qdisc add dev "$dev" parent "${maj}:${cls}" handle "${cls}:" fq_codel 2>/dev/null
        tc filter add dev "$dev" parent "${maj}:" protocol all prio 1 \
            handle "$mark" fw flowid "${maj}:${cls}" || return 1
    done
}

apply() {
    local c missing=""
    for c in tc ip iptables; do
        command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
    done
    if [[ -n $missing ]]; then
        echo "missing tools:$missing (install iproute2 and iptables)"
        return 1
    fi

    # users that have a speed limit
    local -a names=() uids=() rates=()
    local u exp m s uid
    if [[ -f $DB ]]; then
        while IFS='|' read -r u exp m s; do
            [[ -z $u || ! $s =~ ^[0-9]+$ ]] && continue
            s=$((10#$s))
            (( s > 0 )) || continue
            uid=$(id -u "$u" 2>/dev/null) || continue
            names+=("$u"); uids+=("$uid"); rates+=("$s")
        done < "$DB"
    fi

    clear_all
    (( ${#names[@]} == 0 )) && return 0

    local IF mod
    IF=$(detect_iface)
    if [[ -z $IF ]]; then
        echo "could not detect the network interface"
        return 1
    fi
    echo "$IF" > "$IFACE_FILE"

    for mod in sch_htb sch_fq_codel cls_fw xt_owner xt_MARK xt_CONNMARK act_connmark act_mirred; do
        modprobe "$mod" 2>/dev/null
    done
    modprobe ifb numifbs=0 2>/dev/null

    # mark everything each limited user's sshd sockets send
    local ipt i mark
    for ipt in iptables ip6tables; do
        command -v "$ipt" >/dev/null 2>&1 || continue
        "$ipt" -t mangle -N "$CHAIN" 2>/dev/null
        "$ipt" -t mangle -I OUTPUT 1 -j "$CHAIN" 2>/dev/null
        for i in "${!names[@]}"; do
            mark=$((i + 1))
            if ! "$ipt" -t mangle -A "$CHAIN" -m owner --uid-owner "${uids[$i]}" -j MARK --set-mark "$mark" 2>/dev/null \
               || ! "$ipt" -t mangle -A "$CHAIN" -m owner --uid-owner "${uids[$i]}" -j CONNMARK --save-mark 2>/dev/null; then
                if [[ $ipt == iptables ]]; then
                    echo "this kernel's iptables lacks the owner/MARK/CONNMARK modules"
                    clear_all
                    return 1
                fi
            fi
        done
    done

    # uploads: shape on the network interface
    if ! build_htb "$IF" 1; then
        echo "tc could not create the traffic classes on $IF (htb not available?)"
        clear_all
        return 1
    fi

    # downloads: mirror the interface's ingress to an IFB device and shape there
    if ip link add "$IFB" type ifb 2>/dev/null \
       && ip link set "$IFB" up \
       && build_htb "$IFB" 2 \
       && tc qdisc add dev "$IF" handle ffff: ingress \
       && tc filter add dev "$IF" parent ffff: protocol all prio 1 u32 match u32 0 0 \
              action connmark action mirred egress redirect dev "$IFB"; then
        return 0
    fi
    echo "warning: download limits are not available (kernel lacks ifb/act_connmark); only uploads are limited"
    tc qdisc del dev "$IF" ingress 2>/dev/null
    ip link del "$IFB" 2>/dev/null
    return 2
}

status() {
    local dev
    dev=$(cat "$IFACE_FILE" 2>/dev/null)
    if [[ -z $dev ]]; then
        echo "no speed limits are active"
        return 0
    fi
    echo "== upload side ($dev) =="
    tc -s class show dev "$dev" 2>/dev/null
    echo "== download side ($IFB) =="
    tc -s class show dev "$IFB" 2>/dev/null
}

case ${1:-apply} in
    apply)  apply ;;
    clear)  clear_all ;;
    status) status ;;
    *) echo "usage: ws-limit apply|clear|status"; exit 1 ;;
esac
LIMIT_EOF
chmod 755 /usr/local/bin/ws-limit

cat > /etc/systemd/system/ws-limit.service << EOF
[Unit]
Description=Per-user speed limits for SSH tunnels
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/ws-limit apply
ExecStop=/usr/local/bin/ws-limit clear

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable ws-limit >/dev/null 2>&1
/usr/local/bin/ws-limit apply >/dev/null 2>&1

cat > /usr/local/bin/ws-connlimit << 'CONN_EOF'
#!/bin/bash
# Enforce the per-user connection limit ("Max users") - Script by Coldplay
#
# sshd's own limit (pam_limits maxlogins) only counts interactive logins, so
# tunnel-only connections slip past it. This service counts the real SSH
# connections of every user in the user list and drops the NEWEST ones above
# that user's limit. The oldest connections are kept.
#
# usage: ws-connlimit [users.db]      (default /etc/sshws/users.db)

DB=${1:-/etc/sshws/users.db}
INTERVAL=2

enforce_once() {
    local out pid user lim
    # oldest connection first, so everything past the limit is the newest
    out=$(ps -eo user:32=,pid=,args= --sort=-etimes,pid 2>/dev/null | awk -v dbfile="$DB" '
        BEGIN {
            while ((getline line < dbfile) > 0) {
                split(line, f, "|")
                if (f[1] != "" && f[3] ~ /^[0-9]+$/ && f[3] + 0 > 0) limit[f[1]] = f[3] + 0
            }
            close(dbfile)
        }
        $3 ~ /^sshd(-session)?:$/ && ($1 in limit) {
            if (++seen[$1] > limit[$1]) print $2, $1, limit[$1]
        }')
    [[ -z $out ]] && return 0
    while read -r pid user lim; do
        kill -KILL "$pid" 2>/dev/null && echo "dropped an extra connection of '$user' (limit $lim)"
    done <<< "$out"
}

while true; do
    enforce_once
    sleep "$INTERVAL"
done
CONN_EOF
chmod 755 /usr/local/bin/ws-connlimit

cat > /etc/systemd/system/ws-connlimit.service << EOF
[Unit]
Description=Enforce per-user connection limits for SSH tunnels
After=network.target ssh.service

[Service]
Type=simple
ExecStart=/usr/local/bin/ws-connlimit /etc/sshws/users.db
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable ws-connlimit >/dev/null 2>&1
systemctl restart ws-connlimit

# ---------- torrent blocking ----------
cat > /usr/local/bin/torrent-block << 'TORRENT_EOF'
#!/bin/bash
# Torrent and abuse blocking for VPN / SSH tunnel users - Script by Coldplay
#
#   torrent-block apply     build (or rebuild) the rules
#   torrent-block clear     remove all of them
#   torrent-block status    show whether they are active
#   torrent-block watch     re-apply when the rules were wiped (used by the 5-minute timer)
#
# Layers (a client has to get past all of them):
#   1. ports        : the usual BitTorrent / tracker ports, in and out
#   2. payload      : BitTorrent handshake, DHT, UDP-tracker and HTTP-tracker signatures, magnet links
#   3. names        : tracker / DHT bootstrap / torrent-site names in DNS lookups, TLS SNI and HTTP Host
#   4. connections  : VPN clients are capped in concurrent TCP connections (a swarm needs hundreds)
#   5. Xray         : the panel's Xray config blocks the bittorrent protocol, torrent domains and ports
# Payload checks only look at the first ~3 KB of each connection (connbytes), so normal traffic is not scanned:
# this keeps CPU use low on small servers.
# Settings (optional): /etc/sshws/torrent.conf  ->  CONNLIMIT=400   (0 turns the connection cap off)

USERS=1000-65534
ENUID=$(id -u ethernova 2>/dev/null)   # EtherNova's NAT sockets belong to this user
RESOLV=${RESOLV_CONF:-/etc/resolv.conf}
[[ -f /etc/sshws/torrent.conf ]] && . /etc/sshws/torrent.conf
CONNLIMIT=${CONNLIMIT:-400}

# BitTorrent peer wire, trackers, DHT, magnet, local peer discovery, common clients
PAYLOAD=("BitTorrent protocol" "BitTorrent" "peer_id=" "info_hash" "get_peers" "announce_peer" "find_node"
         "d1:ad2:id20:" "d1:rd2:id20:" "/announce" "/scrape" "BT-SEARCH" "magnet:?xt=urn:btih" "x-bittorrent"
         "libtorrent" "uTorrent" "qBittorrent" "BitComet" "WebTorrent" "Transmission/" ".torrent")
# 8-byte UDP tracker "connect" magic (0x41727101980)
HEXPAYLOAD=("|0000041727101980|")
# single-label words so they also match DNS names (stored as length-prefixed labels)
NAMES=("torrent" "bittorrent" "transmissionbt" "utorrent" "opentrackr" "openbittorrent" "publicbt" "demonii" "leechers-paradise"
       "coppersurfer" "thepiratebay" "1337x" "rarbg" "torrentgalaxy" "limetorrents" "kickasstorrents" "eztv" "rutracker"
       "torlock" "magnetdl" "tamilrockers" "isohunt" "zooqle" "nyaa" "btdig")
BTPORTS_RANGE=6881:6999
BTPORTS_SINGLE=(6969 51413 2710 1337 6771 6670 9091 8999)
SMTP_PORTS=(25 465 587)
BLOCK4=(10.0.0.0/8 100.64.0.0/10 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.0.2.0/24
        192.88.99.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24 203.0.113.0/24
        240.0.0.0/24 224.0.0.0/4 233.252.0.0/24 185.235.86.0/24 185.235.87.0/24
        114.208.187.0/24 216.218.185.0/24 206.191.152.0/24 45.14.174.0/24
        195.137.167.0/24 103.58.50.0/24 25.0.0.0/19)
BLOCK6=(fc00::/7 fe80::/10 ff00::/8)
CHAINS=(TORRENT_CHAIN_INPUT TORRENT_CHAIN_OUTPUT TORRENT_CHAIN_FORWARD TORRENT_DPI abuse-defender)

remove_rules() {   # remove_rules <iptables|ip6tables>
    local ipt=$1 c
    while "$ipt" -D INPUT -j TORRENT_CHAIN_INPUT 2>/dev/null; do :; done
    while "$ipt" -D FORWARD -j TORRENT_CHAIN_FORWARD 2>/dev/null; do :; done
    while "$ipt" -D OUTPUT -j TORRENT_CHAIN_OUTPUT 2>/dev/null; do :; done
    while "$ipt" -D OUTPUT -j abuse-defender 2>/dev/null; do :; done
    while "$ipt" -D OUTPUT -m owner --uid-owner "$USERS" -j TORRENT_CHAIN_OUTPUT 2>/dev/null; do :; done
    while "$ipt" -D OUTPUT -m owner --uid-owner "$USERS" -j abuse-defender 2>/dev/null; do :; done
    if [[ -n $ENUID ]]; then
        while "$ipt" -D OUTPUT -m owner --uid-owner "$ENUID" -j TORRENT_CHAIN_OUTPUT 2>/dev/null; do :; done
        while "$ipt" -D OUTPUT -m owner --uid-owner "$ENUID" -m conntrack --ctstate NEW -j abuse-defender 2>/dev/null; do :; done
    fi
    for c in "${CHAINS[@]}"; do "$ipt" -F "$c" 2>/dev/null; done
    for c in "${CHAINS[@]}"; do "$ipt" -X "$c" 2>/dev/null; done
}

build() {   # build <iptables|ip6tables> <4|6>
    local ipt=$1 ver=$2 c s p ns cidr mask lim icase="" cb=()
    command -v "$ipt" >/dev/null 2>&1 || return 0
    remove_rules "$ipt"
    for c in "${CHAINS[@]}"; do
        "$ipt" -N "$c" 2>/dev/null || return 1
    done

    # does this kernel have case-insensitive string matching / connbytes?
    "$ipt" -A TORRENT_DPI -m string --algo bm --string x --icase -j RETURN 2>/dev/null && icase="--icase"
    "$ipt" -F TORRENT_DPI
    if "$ipt" -A TORRENT_DPI -m connbytes --connbytes 0:3000 --connbytes-dir both --connbytes-mode bytes -j RETURN 2>/dev/null; then
        cb=(-m connbytes --connbytes 0:3000 --connbytes-dir both --connbytes-mode bytes)
    fi
    "$ipt" -F TORRENT_DPI

    # layer 2 + 3: payload and names, only for the start of each connection
    for s in "${PAYLOAD[@]}" "${NAMES[@]}"; do
        "$ipt" -A TORRENT_DPI -m string --algo bm $icase --string "$s" -j DROP 2>/dev/null || return 3
    done
    for s in "${HEXPAYLOAD[@]}"; do
        "$ipt" -A TORRENT_DPI -p udp -m string --algo bm --hex-string "$s" -j DROP 2>/dev/null || return 3
    done

    # layer 1: ports (inbound)
    for p in tcp udp; do
        "$ipt" -A TORRENT_CHAIN_INPUT -p "$p" --dport "$BTPORTS_RANGE" -j DROP || return 1
        for s in "${BTPORTS_SINGLE[@]}"; do
            "$ipt" -A TORRENT_CHAIN_INPUT -p "$p" --dport "$s" -j DROP || return 1
        done
    done
    # layer 1: ports (what users and VPN clients send out)
    for c in TORRENT_CHAIN_OUTPUT TORRENT_CHAIN_FORWARD; do
        for p in tcp udp; do
            "$ipt" -A "$c" -p "$p" --dport "$BTPORTS_RANGE" -j DROP || return 1
            for s in "${BTPORTS_SINGLE[@]}"; do
                "$ipt" -A "$c" -p "$p" --dport "$s" -j DROP || return 1
            done
        done
        for p in "${SMTP_PORTS[@]}"; do
            "$ipt" -A "$c" -p tcp --dport "$p" -j DROP || return 1
        done
        # layers 2 + 3
        "$ipt" -A "$c" "${cb[@]}" -j TORRENT_DPI || return 1
    done

    # layer 4: cap concurrent TCP connections of each VPN client
    if (( CONNLIMIT > 0 )); then
        mask=32; [[ $ver == 6 ]] && mask=128
        "$ipt" -I TORRENT_CHAIN_FORWARD 1 -p tcp --syn -m connlimit --connlimit-above "$CONNLIMIT" --connlimit-mask "$mask" -j DROP 2>/dev/null
    fi

    # private / reserved ranges: DNS to the server's own resolvers stays open
    for ns in $(awk '/^nameserver[ \t]/ {print $2}' "$RESOLV" 2>/dev/null); do
        ns=${ns%%%*}
        if { [[ $ver == 4 ]] && [[ $ns != *:* ]]; } || { [[ $ver == 6 ]] && [[ $ns == *:* ]]; }; then
            for p in udp tcp; do
                "$ipt" -A abuse-defender -d "$ns" -p "$p" --dport 53 -j RETURN || return 1
            done
        fi
    done
    if [[ $ver == 4 ]]; then
        for cidr in "${BLOCK4[@]}"; do "$ipt" -A abuse-defender -d "$cidr" -j DROP || return 1; done
    else
        for cidr in "${BLOCK6[@]}"; do "$ipt" -A abuse-defender -d "$cidr" -j DROP || return 1; done
    fi

    # hook the chains in at the very top
    "$ipt" -I INPUT 1 -j TORRENT_CHAIN_INPUT || return 1
    "$ipt" -I FORWARD 1 -j TORRENT_CHAIN_FORWARD || return 1
    "$ipt" -I OUTPUT 1 -m owner --uid-owner "$USERS" -j TORRENT_CHAIN_OUTPUT || return 1
    "$ipt" -I OUTPUT 1 -m owner --uid-owner "$USERS" -j abuse-defender || return 1
    if [[ -n $ENUID ]]; then
        "$ipt" -I OUTPUT 1 -m owner --uid-owner "$ENUID" -j TORRENT_CHAIN_OUTPUT || return 1
        "$ipt" -I OUTPUT 1 -m owner --uid-owner "$ENUID" -m conntrack --ctstate NEW -j abuse-defender || return 1
    fi
    return 0
}

clear_all() {
    local ipt
    for ipt in iptables ip6tables; do
        command -v "$ipt" >/dev/null 2>&1 && remove_rules "$ipt"
    done
    return 0
}

apply() {
    if ! command -v iptables >/dev/null 2>&1; then
        echo "iptables is not installed"
        return 1
    fi
    local m try rc
    for m in nft_compat x_tables xt_tcpudp xt_conntrack xt_string xt_owner xt_connbytes xt_connlimit xt_REDIRECT; do
        modprobe "$m" 2>/dev/null
    done
    sysctl -qw net.netfilter.nf_conntrack_acct=1 2>/dev/null   # connbytes needs byte counters
    # right after boot or an install the match modules can still be loading: try a few times
    for try in 1 2 3 4; do
        build iptables 4
        rc=$?
        (( rc == 0 )) && break
        sleep 3
    done
    if (( rc == 3 )); then
        clear_all
        echo "this kernel's iptables has no 'string' match, so torrent blocking cannot be enabled here"
        return 1
    elif (( rc != 0 )); then
        clear_all
        echo "could not build the firewall rules"
        return 1
    fi
    # IPv6 is best effort
    if ! build ip6tables 6; then
        remove_rules ip6tables
        echo "warning: the IPv6 rules could not be applied (IPv4 is protected)"
    fi
    return 0
}

status() {
    if iptables -C OUTPUT -m owner --uid-owner "$USERS" -j TORRENT_CHAIN_OUTPUT 2>/dev/null; then
        echo "torrent blocking: active ($(iptables -S TORRENT_DPI 2>/dev/null | grep -c -- '-j DROP') signature rules, $(iptables -S TORRENT_CHAIN_OUTPUT 2>/dev/null | grep -c -- '-j DROP') port rules)"
        return 0
    fi
    echo "torrent blocking: off"
    return 1
}

case ${1:-apply} in
    apply)  apply ;;
    clear)  clear_all ;;
    status) status ;;
    watch)  systemctl is-enabled --quiet torrent-block 2>/dev/null && ! status >/dev/null 2>&1 && apply ;;
    *) echo "usage: torrent-block apply|clear|status|watch"; exit 1 ;;
esac
TORRENT_EOF
chmod 755 /usr/local/bin/torrent-block

cat > /etc/systemd/system/torrent-block.service << EOF
[Unit]
Description=Torrent and abuse blocking for SSH tunnel users
After=network.target systemd-modules-load.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/torrent-block apply
ExecStop=/usr/local/bin/torrent-block clear

[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/torrent-block-watch.service << 'EOF'
[Unit]
Description=Re-apply torrent blocking if its rules were removed

[Service]
Type=oneshot
ExecStart=/usr/local/bin/torrent-block watch
EOF
cat > /etc/systemd/system/torrent-block-watch.timer << 'EOF'
[Unit]
Description=Check torrent blocking every 5 minutes

[Timer]
OnBootSec=3min
OnUnitActiveSec=5min
AccuracySec=30s

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable torrent-block >/dev/null 2>&1
systemctl enable --now torrent-block-watch.timer >/dev/null 2>&1
systemctl restart torrent-block || echo -e "${YELLOW}Torrent blocking could not be enabled on this server (run: torrent-block apply).${NC}"

# rpcbind is not needed here and is often abused for DDoS amplification
systemctl stop rpcbind.service rpcbind.socket >/dev/null 2>&1
systemctl disable rpcbind.service rpcbind.socket >/dev/null 2>&1
systemctl mask rpcbind.service rpcbind.socket >/dev/null 2>&1

# ---------- web panel ----------
echo -e "${YELLOW}[9/20] Installing the VPN Manager web panel...${NC}"
PANEL_OK=0
PANEL_PASS=""
if python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 7) else 1)' 2>/dev/null; then
    mkdir -p /usr/local/share/ssh-manager
cat > /usr/local/bin/ssh-manager-panel.py << 'PANEL_PY_EOF'
#!/usr/bin/env python3
"""SSH Manager by Coldplay - web panel for the SSH-over-WebSocket server.

Standard library only. Commands:
    ssh-manager-panel.py serve              run the panel (default)
    ssh-manager-panel.py init               create the panel login on first install
    ssh-manager-panel.py info               print port / path / username
    ssh-manager-panel.py reset              generate a new random password
    ssh-manager-panel.py set-port PORT      change the panel port
"""

import collections
import datetime
import hashlib
import hmac
import json
import os
import pwd
import random
import re
import secrets
import signal
import socket
import ssl
import string
import struct
import subprocess
import sys
import threading
import time
import urllib.parse
import uuid
import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "1.4.0"

SSHWS_DIR = os.environ.get("SSHWS_DIR", "/etc/sshws")


def _small_server():
    try:
        with open("/proc/meminfo") as f:
            kb = int(f.readline().split()[1])
    except (OSError, ValueError, IndexError):
        return False
    return kb < 2000 * 1024 or (os.cpu_count() or 1) < 2


SMALL = _small_server()          # fewer background wake-ups on small VPS plans
CONF_FILE = os.path.join(SSHWS_DIR, "panel.json")
DB_FILE = os.path.join(SSHWS_DIR, "users.db")
USAGE_FILE = os.path.join(SSHWS_DIR, "usage.json")
EXTRAS_FILE = os.path.join(SSHWS_DIR, "extras.json")
LIMITS_FILE = os.environ.get("SSHWS_LIMITS", "/etc/security/limits.d/sshws.conf")
WEB_DIR = os.environ.get("SSHM_WEB", "/usr/local/share/ssh-manager")
WSLIMIT = os.environ.get("SSHM_WSLIMIT", "/usr/local/bin/ws-limit")
TORRENT_BLOCK = os.environ.get("SSHM_TORRENT", "/usr/local/bin/torrent-block")
CERT_PEM = os.environ.get("SSHM_CERT", os.path.join(SSHWS_DIR, "ssh-ws.pem"))
SSH_PORT = int(os.environ.get("SSH_PORT", "22"))

USERNAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_-]{2,31}$")
HASH_RE = re.compile(r"^\$[A-Za-z0-9./$]{4,250}$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")

SESSION_TTL = 12 * 3600
MAX_BODY = 8 * 1024 * 1024
GB = 1024 ** 3
LOGIN_MAX_FAILS = 5
LOGIN_WINDOW = 600
LOGIN_LOCK = 300


def log(msg):
    print(f"[ssh-manager] {msg}", file=sys.stderr, flush=True)


# --------------------------------------------------------------------------- files

def atomic_write(path, text, mode=0o600):
    tmp = f"{path}.tmp.{os.getpid()}.{threading.get_ident()}"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def read_text(path, default=""):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def run(cmd, input_text=None, timeout=30):
    try:
        p = subprocess.run(cmd, input=input_text, capture_output=True, text=True, timeout=timeout)
        return p.returncode, (p.stdout + p.stderr).strip()
    except (OSError, subprocess.TimeoutExpired) as e:
        return 127, str(e)


# --------------------------------------------------------------------------- config / auth

def load_conf():
    try:
        with open(CONF_FILE) as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def save_conf(conf):
    os.makedirs(SSHWS_DIR, exist_ok=True)
    atomic_write(CONF_FILE, json.dumps(conf, indent=2), 0o600)


def make_hash(password, salt=None, iterations=200000):
    salt = salt or secrets.token_hex(16)
    dk = hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(salt), iterations)
    return {"salt": salt, "iterations": iterations, "hash": dk.hex()}


def verify_login(conf, username, password):
    dk = hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(conf["salt"]), int(conf["iterations"]))
    ok_pw = hmac.compare_digest(dk.hex(), conf["hash"])
    ok_user = hmac.compare_digest(username.encode(), conf["username"].encode())
    return ok_pw and ok_user


def pick_port():
    rnd = random.SystemRandom()
    for _ in range(300):
        port = rnd.randint(20000, 59999)
        with socket.socket() as s:
            try:
                s.bind(("0.0.0.0", port))
                return port
            except OSError:
                continue
    raise RuntimeError("no free port found")


def rand_text(n, alphabet):
    return "".join(secrets.choice(alphabet) for _ in range(n))


def new_conf():
    password = rand_text(14, string.ascii_letters + string.digits)
    conf = {
        "port": pick_port(),
        "path": rand_text(12, string.ascii_lowercase + string.digits),
        "username": rand_text(8, string.ascii_lowercase),
    }
    conf.update(make_hash(password))
    return conf, password


class Sessions:
    def __init__(self):
        self.lock = threading.Lock()
        self.items = {}
        self.fails = {}

    def create(self):
        token, csrf = secrets.token_urlsafe(32), secrets.token_urlsafe(24)
        with self.lock:
            now = time.time()
            self.items = {t: s for t, s in self.items.items() if s["exp"] > now}
            self.items[token] = {"csrf": csrf, "exp": now + SESSION_TTL}
        return token, csrf

    def get(self, token):
        if not token:
            return None
        with self.lock:
            s = self.items.get(token)
            if s and s["exp"] > time.time():
                return s
            self.items.pop(token, None)
        return None

    def drop(self, token):
        with self.lock:
            self.items.pop(token, None)

    def drop_all(self):
        with self.lock:
            self.items.clear()

    def locked(self, ip):
        with self.lock:
            f = self.fails.get(ip)
            return bool(f and f.get("until", 0) > time.time())

    def failed(self, ip):
        with self.lock:
            now = time.time()
            f = self.fails.get(ip)
            if not f or now - f["first"] > LOGIN_WINDOW:
                f = {"count": 0, "first": now, "until": 0}
            f["count"] += 1
            if f["count"] >= LOGIN_MAX_FAILS:
                f["until"] = now + LOGIN_LOCK
                f["count"] = 0
                f["first"] = now
            self.fails[ip] = f

    def ok(self, ip):
        with self.lock:
            self.fails.pop(ip, None)


SESSIONS = Sessions()


# --------------------------------------------------------------------------- users

class ApiError(Exception):
    def __init__(self, message, status=400):
        super().__init__(message)
        self.message, self.status = message, status


def system_user_exists(name):
    try:
        pwd.getpwnam(name)
        return True
    except KeyError:
        return False


def read_users():
    users = collections.OrderedDict()
    try:
        with open(DB_FILE) as f:
            for line in f:
                parts = line.rstrip("\n").split("|")
                if len(parts) < 3 or not USERNAME_RE.match(parts[0]):
                    continue
                try:
                    mx = max(1, int(parts[2]))
                except ValueError:
                    mx = 1
                try:
                    sp = max(0, int(parts[3])) if len(parts) > 3 and parts[3] != "" else 0
                except ValueError:
                    sp = 0
                users[parts[0]] = {"expires": parts[1], "max": mx, "speed": sp}
    except OSError:
        pass
    return users


def write_users(users):
    os.makedirs(SSHWS_DIR, exist_ok=True)
    text = "".join(f"{n}|{u['expires']}|{u['max']}|{u['speed']}\n" for n, u in users.items())
    atomic_write(DB_FILE, text, 0o600)


def set_maxlogins(name, count):
    lines = []
    try:
        with open(LIMITS_FILE) as f:
            lines = [l for l in f.read().splitlines() if not re.match(rf"^{re.escape(name)}\s", l)]
    except OSError:
        pass
    if count:
        lines.append(f"{name} hard maxlogins {count}")
    try:
        atomic_write(LIMITS_FILE, "\n".join(lines) + ("\n" if lines else ""), 0o644)
    except OSError:
        pass


def apply_limits():
    if os.path.exists(WSLIMIT):
        run([WSLIMIT, "apply"], timeout=60)


def today():
    return datetime.date.today()


def valid_date(text):
    if not DATE_RE.match(text or ""):
        return False
    try:
        datetime.date.fromisoformat(text)
        return True
    except ValueError:
        return False


def need_int(body, key, lo, hi, default=None):
    value = body.get(key, default)
    if value is None or value == "":
        raise ApiError(f"'{key}' is required")
    try:
        value = int(value)
    except (TypeError, ValueError):
        raise ApiError(f"'{key}' must be a whole number")
    if not lo <= value <= hi:
        raise ApiError(f"'{key}' must be between {lo} and {hi}")
    return value


def need_quota(body, key="quota_gb"):
    """Data limit in GB (decimals allowed) -> bytes. Empty or 0 means unlimited."""
    value = body.get(key, 0)
    if value is None or value == "":
        return 0
    if isinstance(value, bool):
        raise ApiError("'quota_gb' must be a number")
    try:
        gb = float(value)
    except (TypeError, ValueError):
        raise ApiError("'quota_gb' must be a number")
    if not (0 <= gb <= 1000000):
        raise ApiError("'quota_gb' must be between 0 and 1,000,000")
    return int(gb * GB)


def need_password(body, key="password"):
    pw = body.get(key)
    if not isinstance(pw, str) or pw == "":
        raise ApiError("A password is required")
    if len(pw) > 128 or any(c in pw for c in "\r\n\0"):
        raise ApiError("Password is too long or contains a line break")
    return pw


def sys_add_user(name, expires, password=None, pw_hash=None):
    base = ["useradd", "-M", "-s", "/bin/false", "-e", expires]
    if pw_hash:
        base += ["-p", pw_hash]
    rc, out = run(base + [name])
    if rc != 0:
        rc, out = run(base[:1] + ["--badname"] + base[1:] + [name])
    if rc != 0:
        raise ApiError(f"Could not create the system user: {out or 'useradd failed'}", 500)
    if password is not None:
        rc, out = run(["chpasswd"], input_text=f"{name}:{password}\n")
        if rc != 0:
            run(["userdel", "-f", name])
            raise ApiError(f"Could not set the password: {out}", 500)


def sys_delete_user(name):
    run(["pkill", "-KILL", "-u", name])
    rc, out = run(["userdel", name])
    if rc != 0 and system_user_exists(name):
        rc, out = run(["userdel", "-f", name])
    return rc == 0 or not system_user_exists(name)


def shadow_hashes():
    out = {}
    try:
        with open("/etc/shadow") as f:
            for line in f:
                p = line.rstrip("\n").split(":")
                if len(p) > 1:
                    out[p[0]] = p[1]
    except OSError:
        pass
    return out


def days_left(expires):
    try:
        return (datetime.date.fromisoformat(expires) - today()).days
    except ValueError:
        return 0


# --------------------------------------------------------------------------- usage tracker

# Title of an authenticated sshd session process: "sshd: user" (port forwarding only), "sshd: user@notty"
# or "sshd: user@pts/0". The pre-login processes ("sshd: user [priv]", "[net]") do not match.
POST_AUTH = re.compile(rb"^sshd(?:-session)?: ([^\s@\[\]]+)(?:@\S+)?$")


def diag_tcp(family):
    """Established TCP sockets with byte counters, straight from the kernel (sock_diag)."""
    s = socket.socket(socket.AF_NETLINK, socket.SOCK_DGRAM, 4)
    s.settimeout(5)
    try:
        payload = struct.pack("=BBBBI", family, socket.IPPROTO_TCP, 1 << 1, 0, 1 << 1) + b"\x00" * 48
        s.send(struct.pack("=IHHII", 16 + len(payload), 20, 0x01 | 0x300, 1, 0) + payload)
        out, done = [], False
        while not done:
            data = s.recv(1 << 20)
            if not data:
                break
            off = 0
            while off + 16 <= len(data):
                ln, typ = struct.unpack_from("=IH", data, off)
                if ln < 16:
                    done = True
                    break
                if typ == 3:
                    done = True
                    break
                if typ == 2:
                    raise OSError("sock_diag refused the request")
                body = data[off + 16: off + ln]
                if len(body) >= 72:
                    sport, dport = struct.unpack_from("!HH", body, 4)
                    inode = struct.unpack_from("=I", body, 68)[0]
                    rec = {"sport": sport, "dport": dport, "inode": inode}
                    a = 72
                    while a + 4 <= len(body):
                        alen, atype = struct.unpack_from("=HH", body, a)
                        if alen < 4:
                            break
                        if atype == 2 and alen - 4 >= 136:
                            rec["acked"], rec["recv"] = struct.unpack_from("=QQ", body, a + 4 + 120)
                        a += (alen + 3) & ~3
                    out.append(rec)
                off += (ln + 3) & ~3
        return out
    finally:
        s.close()


def proc_owners():
    """socket inode -> username, for sockets held by an authenticated sshd session process."""
    owners = {}
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            with open(f"/proc/{pid}/cmdline", "rb") as f:
                cmd = f.read(256)
        except OSError:
            continue
        m = POST_AUTH.match(cmd.split(b"\0")[0].rstrip())
        if not m:
            continue
        user = m.group(1).decode("utf-8", "replace")
        try:
            for fd in os.listdir(f"/proc/{pid}/fd"):
                try:
                    link = os.readlink(f"/proc/{pid}/fd/{fd}")
                except OSError:
                    continue
                if link.startswith("socket:["):
                    owners[int(link[8:-1])] = user
        except OSError:
            continue
    return owners


class Tracker(threading.Thread):
    """Counts the bytes every managed user moves through the SSH connections."""

    def __init__(self):
        super().__init__(daemon=True)
        self.lock = threading.Lock()
        self.totals = {}
        self.conns = {}
        self.online = {}
        self.first = True
        self.dirty = False
        self.ok = None
        self.last_save = time.time()
        try:
            with open(USAGE_FILE) as f:
                data = json.load(f).get("users", {})
            for n, v in data.items():
                self.totals[n] = {"up": int(v.get("up", 0)), "down": int(v.get("down", 0))}
        except (OSError, ValueError, AttributeError):
            pass

    def run(self):
        while True:
            try:
                self.sample()
                self.ok = True
            except Exception as e:  # keep the thread alive whatever happens
                if self.ok is not False:
                    log(f"usage tracking problem: {e}")
                self.ok = False
            try:
                enforce_policies()
            except Exception as e:
                log(f"policy problem: {e}")
            if time.time() - getattr(self, "ovpn_last", 0) >= 5:
                self.ovpn_last = time.time()
                try:
                    ovpn_tick()
                except Exception as e:
                    log(f"openvpn sampling problem: {e}")
            if self.dirty and time.time() - self.last_save >= 5:
                self.save()
            time.sleep(2 if SMALL else 1)

    def sample(self):
        entries = diag_tcp(socket.AF_INET)
        try:
            entries += diag_tcp(socket.AF_INET6)
        except OSError:
            pass
        ssh = [e for e in entries if e["sport"] == SSH_PORT and "recv" in e]
        managed = set(read_users())
        owners = proc_owners() if ssh else {}
        now_conns, online = {}, collections.Counter()
        with self.lock:
            for e in ssh:
                user = owners.get(e["inode"])
                if not user or user not in managed:
                    continue
                rx, tx = e["recv"], e["acked"]
                prev = self.conns.get(e["inode"])
                if prev is None:
                    d_rx, d_tx = (0, 0) if self.first else (rx, tx)
                else:
                    d_rx, d_tx = rx - prev[0], tx - prev[1]
                    if d_rx < 0 or d_tx < 0:
                        d_rx, d_tx = rx, tx
                if d_rx or d_tx:
                    t = self.totals.setdefault(user, {"up": 0, "down": 0})
                    t["up"] += d_rx
                    t["down"] += d_tx
                    self.dirty = True
                now_conns[e["inode"]] = (rx, tx, user)
                online[user] += 1
            self.conns, self.online, self.first = now_conns, dict(online), False

    def save(self):
        with self.lock:
            data = {"users": self.totals, "updated": int(time.time())}
            self.dirty = False
        try:
            atomic_write(USAGE_FILE, json.dumps(data), 0o600)
        except OSError as e:
            log(f"could not save usage: {e}")
        self.last_save = time.time()

    def get(self, name):
        with self.lock:
            t = self.totals.get(name, {"up": 0, "down": 0})
            return t["up"], t["down"], self.online.get(name, 0) + OVPN_LIVE["online"].get(name, 0)

    def reset(self, name):
        with self.lock:
            self.totals[name] = {"up": 0, "down": 0}
            self.dirty = True
        self.save()

    def forget(self, name):
        with self.lock:
            self.totals.pop(name, None)
            self.dirty = True
        self.save()

    def set_totals(self, name, up, down):
        with self.lock:
            self.totals[name] = {"up": max(0, int(up)), "down": max(0, int(down))}
            self.dirty = True


TRACKER = Tracker()


class Extras:
    """Per-user settings that are not part of users.db: paused flag and data limit (bytes)."""

    def __init__(self):
        self.lock = threading.Lock()
        self.data = {}
        try:
            with open(EXTRAS_FILE) as f:
                for n, v in json.load(f).get("users", {}).items():
                    self.data[n] = {"paused": bool(v.get("paused", False)), "quota": max(0, int(v.get("quota", 0)))}
        except (OSError, ValueError, AttributeError):
            pass

    def get(self, name):
        with self.lock:
            v = self.data.get(name)
            return dict(v) if v else {"paused": False, "quota": 0}

    def save(self):
        with self.lock:
            text = json.dumps({"users": self.data})
        try:
            atomic_write(EXTRAS_FILE, text, 0o600)
        except OSError as e:
            log(f"could not save user settings: {e}")

    def set(self, name, paused=None, quota=None):
        with self.lock:
            v = dict(self.data.get(name) or {"paused": False, "quota": 0})
            if paused is not None:
                v["paused"] = bool(paused)
            if quota is not None:
                v["quota"] = int(quota)
            if v["paused"] or v["quota"]:
                self.data[name] = v
            else:
                self.data.pop(name, None)
        self.save()

    def forget(self, name):
        with self.lock:
            existed = self.data.pop(name, None) is not None
        if existed:
            self.save()

    def prune(self, names):
        keep = set(names)
        with self.lock:
            gone = [n for n in self.data if n not in keep]
            for n in gone:
                del self.data[n]
        if gone:
            self.save()


EXTRAS = Extras()
NO_PASSWORD = ("", "!", "!!", "*", "x")


def blocked_reason(name):
    """'paused', 'quota' or None."""
    ex = EXTRAS.get(name)
    if ex["paused"]:
        return "paused"
    up, down, _ = TRACKER.get(name)
    if ex["quota"] > 0 and up + down >= ex["quota"]:
        return "quota"
    return None


def sync_lock(name, shadow=None):
    """Lock the system account while the user is paused or over the data limit, unlock it otherwise.
    A locked account cannot log in, and its open connections are dropped."""
    h = (shadow if shadow is not None else shadow_hashes()).get(name)
    if h is None or h in NO_PASSWORD:
        return
    want = blocked_reason(name) is not None
    locked = h.startswith("!")
    if want and not locked:
        run(["usermod", "-L", name])
    elif not want and locked:
        run(["usermod", "-U", name])
    if want and (not locked or TRACKER.get(name)[2]):
        run(["pkill", "-KILL", "-u", name])


def enforce_policies():
    # the lock keeps this from pruning while a restore / add is half way through
    with STORE_LOCK:
        names = list(read_users())
        if os.path.exists(DB_FILE):
            EXTRAS.prune(names)
    shadow = shadow_hashes()
    for n in names:
        sync_lock(n, shadow)


# --------------------------------------------------------------------------- VPS stats

def primary_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("8.8.8.8", 80))
        return s.getsockname()[0]
    except OSError:
        return ""
    finally:
        s.close()


def os_name():
    for line in read_text("/etc/os-release").splitlines():
        if line.startswith("PRETTY_NAME="):
            return line.split("=", 1)[1].strip('"')
    return os.uname().sysname


def cpu_model():
    for line in read_text("/proc/cpuinfo").splitlines():
        if line.lower().startswith(("model name", "hardware", "cpu model")):
            return line.split(":", 1)[1].strip()
    return "unknown"


class Stats(threading.Thread):
    def __init__(self):
        super().__init__(daemon=True)
        self.lock = threading.Lock()
        self.history = collections.deque(maxlen=90)
        self.cpu = 0.0
        self.rx_rate = self.tx_rate = 0.0
        self._cpu = self._net = None
        self.static = {
            "hostname": socket.gethostname(),
            "os": os_name(),
            "kernel": os.uname().release,
            "cpu_model": cpu_model(),
            "cores": os.cpu_count() or 1,
        }
        self.ip = ""
        self.ip_at = 0
        self.services = []
        self.services_at = 0

    @staticmethod
    def read_cpu():
        parts = read_text("/proc/stat").splitlines()[0].split()[1:]
        vals = [int(x) for x in parts[:8]]
        idle = vals[3] + vals[4]
        return sum(vals), idle

    @staticmethod
    def read_net():
        rx = tx = 0
        for line in read_text("/proc/net/dev").splitlines()[2:]:
            name, _, data = line.partition(":")
            name = name.strip()
            if not data or name == "lo" or name.startswith(("docker", "veth", "br-", "virbr")):
                continue
            f = data.split()
            rx += int(f[0])
            tx += int(f[8])
        return rx, tx

    @staticmethod
    def memory():
        m = {}
        for line in read_text("/proc/meminfo").splitlines():
            k, _, v = line.partition(":")
            m[k] = int(v.split()[0]) * 1024 if v.split() else 0
        total = m.get("MemTotal", 0)
        used = total - m.get("MemAvailable", m.get("MemFree", 0))
        st, sf = m.get("SwapTotal", 0), m.get("SwapFree", 0)
        return {"total": total, "used": max(0, used), "swap_total": st, "swap_used": max(0, st - sf)}

    def run(self):
        while True:
            try:
                self.sample()
            except Exception as e:
                log(f"stats problem: {e}")
            time.sleep(4 if SMALL else 2)

    def sample(self):
        now = time.time()
        total, idle = self.read_cpu()
        rx, tx = self.read_net()
        with self.lock:
            if self._cpu:
                dt, di = total - self._cpu[0], idle - self._cpu[1]
                self.cpu = round(100.0 * (dt - di) / dt, 1) if dt > 0 else 0.0
            if self._net:
                span = max(now - self._net[2], 0.1)
                self.rx_rate = max(0.0, (rx - self._net[0]) / span)
                self.tx_rate = max(0.0, (tx - self._net[1]) / span)
            self._cpu, self._net = (total, idle), (rx, tx, now)
            mem = self.memory()
            self.history.append({
                "t": int(now), "cpu": self.cpu,
                "mem": round(100.0 * mem["used"] / mem["total"], 1) if mem["total"] else 0,
                "rx": int(self.rx_rate), "tx": int(self.tx_rate),
            })

    @staticmethod
    def count_sockets():
        tcp = 0
        for p in ("/proc/net/tcp", "/proc/net/tcp6"):
            for line in read_text(p).splitlines()[1:]:
                f = line.split()
                if len(f) > 3 and f[3] == "01":
                    tcp += 1
        udp = sum(max(0, len(read_text(p).splitlines()) - 1) for p in ("/proc/net/udp", "/proc/net/udp6"))
        return tcp, udp

    def service_states(self):
        if time.time() - self.services_at < 5 and self.services:
            return self.services
        wanted = [("ws-proxy", "WebSocket proxy", ["ws-proxy"]),
                  ("ws-tls", "TLS front (stunnel)", ["ws-tls"]),
                  ("ssh", "OpenSSH server", ["ssh", "sshd"]),
                  ("udpgw", "UDP gateway", ["udpgw"]),
                  ("ws-connlimit", "Connection limits", ["ws-connlimit"]),
                  ("ws-xray", "Xray-core", ["ws-xray"]),
                  ("torrent-block", "Torrent blocking", ["torrent-block"])]
        for _u, _l in (("ws-ovpn-udp", "OpenVPN UDP"), ("ws-ovpn-tcp", "OpenVPN TCP"), ("ws-udpcustom", "UDP Custom"), ("ws-awg", "AmneziaWG"),
                       ("ws-wg", "WireGuard"), ("ws-ethernova", "EtherNova"), ("ws-eclipse", "ECLIPSE")):
            if unit_exists(_u):
                wanted.append((_u, _l, [_u]))
        for _u, _l, _st in (("ws-slowdns", "SlowDNS", sdns_load), ("ws-slipstream", "QUICStorm", ss_load)):
            if unit_exists(_u) and _st()["domain"]:
                wanted.append((_u, _l, [_u]))
        out = []
        for key, label, units in wanted:
            state = "unknown"
            if key == "torrent-block":
                # the rules can be switched on from the menu without the boot unit running, so ask the rules themselves
                if os.path.exists(TORRENT_BLOCK):
                    state = "active" if run([TORRENT_BLOCK, "status"], timeout=10)[0] == 0 else "off"
                out.append({"key": key, "label": label, "state": state})
                continue
            for u in units:
                rc, text = run(["systemctl", "is-active", u], timeout=5)
                if rc == 127:
                    break
                if text == "active":
                    state = "active"
                    break
                if text in ("inactive", "failed", "activating", "deactivating"):
                    state = state if state == "active" else text
            out.append({"key": key, "label": label, "state": state})
        self.services, self.services_at = out, time.time()
        return out

    def snapshot(self):
        mem = self.memory()
        st = os.statvfs("/")
        disk_total = st.f_blocks * st.f_frsize
        disk_used = disk_total - st.f_bavail * st.f_frsize
        rx, tx = self.read_net()
        tcp, udp = self.count_sockets()
        if time.time() - self.ip_at > 300:
            self.ip, self.ip_at = primary_ip(), time.time()
        try:
            up = float(read_text("/proc/uptime").split()[0])
        except (ValueError, IndexError):
            up = 0.0
        with self.lock:
            hist = list(self.history)
            cpu, rxr, txr = self.cpu, self.rx_rate, self.tx_rate
        return {
            **self.static,
            "ip": self.ip,
            "uptime": int(up),
            "load": [round(x, 2) for x in os.getloadavg()],
            "cpu": cpu,
            "mem": mem,
            "disk": {"total": disk_total, "used": disk_used},
            "net": {"rx_rate": rxr, "tx_rate": txr, "rx_total": rx, "tx_total": tx},
            "tcp": tcp, "udp": udp,
            "history": hist,
            "services": self.service_states(),
        }


STATS = Stats()


# --------------------------------------------------------------------------- API actions

STORE_LOCK = threading.RLock()


def panel_info():
    ip = STATS.ip or primary_ip()
    domain = read_text(os.path.join(SSHWS_DIR, "domain"))
    host = domain or ip
    return {
        "host": host, "domain": domain, "ip": ip,
        "ws_port": read_text(os.path.join(SSHWS_DIR, "ws_port"), ""),
        "wss_port": read_text(os.path.join(SSHWS_DIR, "wss_port"), ""),
        "udpgw": read_text(os.path.join(SSHWS_DIR, "udpgw_port")),
        "payload": f"GET / HTTP/1.1[crlf]Host: {host}[crlf]Upgrade: websocket[crlf][crlf]",
    }


# ------------------------------------------------------------------ ports (chosen in the panel, nothing is automatic)
PORT_LABELS = {"ws": "WebSocket", "wss": "WebSocket (TLS)", "udpgw": "UDPGW"}
PORT_UNITS = {"ws": "ws-proxy", "wss": "ws-tls", "udpgw": "udpgw"}
UDPGW_DEFAULT = 7300         # fixed: installed automatically, not editable
INTERNAL_WS = 10080            # where the TLS front reaches the proxy when the public WebSocket port is off
PEM_FILE = os.path.join(SSHWS_DIR, "ssh-ws.pem")
PORT_LOCK = threading.Lock()


def ports_current():
    return {k: read_text(os.path.join(SSHWS_DIR, k + "_port"), "").strip() for k in PORT_LABELS}


def udpgw_installed():
    return os.path.exists("/etc/systemd/system/udpgw.service")


def port_bindable(port):
    with socket.socket() as s:
        try:
            s.bind(("0.0.0.0", port))
            return True
        except OSError:
            return False


def validate_ports(body):
    cur = ports_current()
    owned = {v for v in cur.values() if v}          # ports our own services hold now may be reassigned
    new = {}
    for k, label in PORT_LABELS.items():
        if k == "udpgw":          # fixed, never taken from the request
            new[k] = str(UDPGW_DEFAULT) if udpgw_installed() else ""
            continue
        raw = str(body.get(k, "") or "").strip()
        if not raw:
            new[k] = ""
            continue
        if not raw.isdigit() or not 1 <= int(raw) <= 65535:
            raise ApiError(f"{label} port must be a number from 1 to 65535")
        new[k] = str(int(raw))
    used = [v for v in new.values() if v]
    if len(used) != len(set(used)):
        raise ApiError("Each service needs its own port")
    conf = CONF or load_conf() or {}
    reserved = {str(conf.get("port", "")): "the panel", str(SSH_PORT): "OpenSSH", str(INTERNAL_WS): "the internal WebSocket link",
                str(UDPGW_DEFAULT): "UDPGW"}
    for k, v in ovpn_ports().items():
        if k != "udp":
            reserved[v] = OVPN_LABELS[k]
    for k, v in new.items():
        if not v or k == "udpgw":
            continue
        if v in reserved:
            raise ApiError(f"Port {v} is used by {reserved[v]}")
        if v not in owned and not port_bindable(int(v)):
            raise ApiError(f"Port {v} is already in use by another service")
    if new["udpgw"] and not udpgw_installed():
        raise ApiError("udpgw is not installed on this server")
    if new["wss"] and not os.path.exists(PEM_FILE):
        raise ApiError("No TLS certificate was found. Re-run the installer to create one.")
    return new


def ufw_active():
    rc, text = run(["ufw", "status"], timeout=10)
    return rc == 0 and "Status: active" in text


def apply_ports(new=None):
    """Writes the port files and the service settings from them, then (re)starts or stops each service."""
    with PORT_LOCK:
        old = ports_current()
        ports = dict(new if new is not None else old)
        if udpgw_installed():
            ports["udpgw"] = str(UDPGW_DEFAULT)      # always on, always this port
        for k, v in ports.items():
            path = os.path.join(SSHWS_DIR, k + "_port")
            if v:
                atomic_write(path, v + "\n", 0o644)
            elif os.path.exists(path):
                os.remove(path)
        ws, wss, ud = ports["ws"], ports["wss"], ports["udpgw"]
        listen = ws or (str(INTERNAL_WS) if wss else "")
        atomic_write(os.path.join(SSHWS_DIR, "ws.env"),
                     f"WS_PORT={listen or 80}\nWS_BIND={'0.0.0.0' if ws else '127.0.0.1'}\n", 0o644)
        atomic_write(os.path.join(SSHWS_DIR, "udpgw.env"), f"UDPGW_PORT={ud or 7300}\n", 0o644)
        atomic_write(os.path.join(SSHWS_DIR, "stunnel.conf"),
                     "foreground = yes\ncert = " + PEM_FILE + "\nclient = no\nsocket = a:SO_REUSEADDR=1\n"
                     "socket = l:TCP_NODELAY=1\nsocket = r:TCP_NODELAY=1\n\n[ws-tls]\n"
                     f"accept = {wss or 443}\nconnect = 127.0.0.1:{listen or 80}\n", 0o644)
        run(["systemctl", "daemon-reload"], timeout=20)
        # proxy first: the TLS front forwards to it
        for key, on in (("ws", bool(listen)), ("wss", bool(wss)), ("udpgw", bool(ud) and udpgw_installed())):
            unit = PORT_UNITS[key] if key != "ws" else "ws-proxy"
            if key == "udpgw" and not udpgw_installed():
                continue
            if on:
                run(["systemctl", "enable", unit], timeout=20)
                run(["systemctl", "restart", unit], timeout=30)
            else:
                run(["systemctl", "disable", "--now", unit], timeout=30)
        if new is not None and ufw_active():
            for k in ("ws", "wss"):
                if old[k] and old[k] != ports[k]:
                    run(["ufw", "delete", "allow", old[k] + "/tcp"], timeout=15)
                if ports[k] and old[k] != ports[k]:
                    run(["ufw", "allow", ports[k] + "/tcp"], timeout=15)
        log("ports applied: " + ", ".join(f"{k}={v or 'off'}" for k, v in ports.items()))
    return ports_current()


def ports_info():
    cur = ports_current()
    active = {}
    for key, unit in PORT_UNITS.items():
        active[key] = bool(cur[key]) and run(["systemctl", "is-active", unit], timeout=5)[1] == "active"
    conf = CONF or load_conf() or {}
    return {"ports": cur, "active": active, "internal": INTERNAL_WS, "panel_port": conf.get("port"),
            "ssh_port": SSH_PORT, "udpgw_installed": udpgw_installed(), "cert": os.path.exists(PEM_FILE)}


# ------------------------------------------------------------------ Xray inbounds (native Xray-core, no 3x-ui)
XRAY_BIN = "/usr/local/bin/xray"
XRAY_STORE = os.path.join(SSHWS_DIR, "xray.json")
XRAY_CONFIG = os.path.join(SSHWS_DIR, "xray-config.json")
XRAY_USAGE = os.path.join(SSHWS_DIR, "xray-usage.json")
XRAY_UNIT = "/etc/systemd/system/ws-xray.service"
def tls_defaults():
    """Certificate and key already issued for this server: Let's Encrypt (fullchain + privkey) when present, else the panel certificate."""
    domain = read_text(os.path.join(SSHWS_DIR, "domain")).strip()
    if domain and HOST_RE.match(domain):
        live = f"/etc/letsencrypt/live/{domain}"
        cert, key = os.path.join(live, "fullchain.pem"), os.path.join(live, "privkey.pem")
        if os.path.isfile(cert) and os.path.isfile(key):
            return {"cert": cert, "key": key, "source": "Let's Encrypt"}
    return {"cert": PEM_FILE, "key": PEM_FILE, "source": "panel certificate"}


XRAY_API_PORT = 10085
XRAY_API = f"127.0.0.1:{XRAY_API_PORT}"
XRAY_PROTOCOLS = ("vless", "vmess", "trojan", "shadowsocks")
XRAY_NETWORKS = ("tcp", "ws", "grpc", "xhttp")
SS_METHODS = ("chacha20-ietf-poly1305", "aes-256-gcm", "aes-128-gcm")
EMAIL_RE = re.compile(r"^[A-Za-z0-9_.-]{1,48}$")
HOST_RE = re.compile(r"^[A-Za-z0-9.-]{0,253}$")
PATH_RE = re.compile(r"^/[A-Za-z0-9._~/%-]{0,200}$")
SVC_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
XLOCK = threading.RLock()        # one inbound / client change at a time
SYNC_LOCK = threading.RLock()    # one config write / restart at a time
RUNNING = {"eff": None}          # what the running Xray process was started with
XINSTALL = {"running": False, "log": [], "ok": None}
XVER = {"v": None}


def xray_installed():
    return os.path.exists(XRAY_BIN)


def xray_active():
    return run(["systemctl", "is-active", "ws-xray"], timeout=5)[1] == "active"


def xray_version():
    if XVER["v"] is None and xray_installed():
        rc, out = run([XRAY_BIN, "version"], timeout=5)
        XVER["v"] = out.splitlines()[0] if rc == 0 and out else ""
    return XVER["v"] or ""


def xray_load():
    try:
        with open(XRAY_STORE) as f:
            data = json.load(f)
    except (OSError, ValueError):
        data = {}
    if not isinstance(data, dict):
        data = {}
    data.setdefault("next_id", 1)
    data.setdefault("inbounds", [])
    return data


def xray_save(store):
    os.makedirs(SSHWS_DIR, exist_ok=True)
    atomic_write(XRAY_STORE, json.dumps(store, indent=1), 0o600)


def xray_unit():
    text = ("[Unit]\nDescription=Xray-core (SSH Manager inbounds)\nAfter=network.target\n\n"
            "[Service]\nType=simple\nUser=root\n"
            f"ExecStart={XRAY_BIN} run -config {XRAY_CONFIG}\n"
            "Restart=on-failure\nRestartSec=3\nLimitNOFILE=1048576\n\n"
            "[Install]\nWantedBy=multi-user.target\n")
    if read_text(XRAY_UNIT) != text.strip():
        atomic_write(XRAY_UNIT, text, 0o644)
        run(["systemctl", "daemon-reload"], timeout=20)


class XrayTracker(threading.Thread):
    """Traffic per inbound and per client (read from Xray's stats API) and the rules that block clients."""

    def __init__(self):
        super().__init__(daemon=True)
        self.lock = threading.Lock()
        self.c, self.i = {}, {}
        self.active_at = {}
        self.dirty = False
        self.ok = None
        self.last_save = time.time()
        self.last_fail = 0
        try:
            with open(XRAY_USAGE) as f:
                data = json.load(f)
            for key, dst in (("clients", self.c), ("inbounds", self.i)):
                for n, v in data.get(key, {}).items():
                    dst[n] = {k: max(0, int(v.get(k, 0))) for k in ("up", "down", "all_up", "all_down")}
        except (OSError, ValueError, AttributeError):
            pass

    @staticmethod
    def _get(dst, key):
        return dst.setdefault(key, {"up": 0, "down": 0, "all_up": 0, "all_down": 0})

    def usage_client(self, email):
        with self.lock:
            return dict(self.c.get(email) or {"up": 0, "down": 0, "all_up": 0, "all_down": 0})

    def usage_inbound(self, iid):
        with self.lock:
            return dict(self.i.get(str(iid)) or {"up": 0, "down": 0, "all_up": 0, "all_down": 0})

    def reset_client(self, email):
        with self.lock:
            u = self._get(self.c, email)
            u["up"] = u["down"] = 0
            self.dirty = True

    def reset_inbound(self, iid):
        with self.lock:
            u = self._get(self.i, str(iid))
            u["up"] = u["down"] = 0
            self.dirty = True

    def forget_client(self, email):
        with self.lock:
            self.c.pop(email, None)
            self.active_at.pop(email, None)
            self.dirty = True

    def forget_inbound(self, iid):
        with self.lock:
            self.i.pop(str(iid), None)
            self.dirty = True

    def client_state(self, c):
        """'active', 'disabled', 'expired' or 'quota'."""
        if not c.get("enabled", True):
            return "disabled"
        exp = c.get("expires", "")
        if exp and valid_date(exp) and datetime.date.fromisoformat(exp) < today():
            return "expired"
        q = int(c.get("quota", 0) or 0)
        if q > 0:
            u = self.usage_client(c["email"])
            if u["up"] + u["down"] >= q:
                return "quota"
        return "active"

    def save(self):
        with self.lock:
            data = {"clients": self.c, "inbounds": self.i, "updated": int(time.time())}
            text = json.dumps(data)
            self.dirty = False
        try:
            atomic_write(XRAY_USAGE, text, 0o600)
        except OSError as e:
            log(f"could not save xray usage: {e}")
        self.last_save = time.time()

    def sample(self):
        rc, out = run([XRAY_BIN, "api", "statsquery", "-s", XRAY_API, "-reset"], timeout=10)
        if rc != 0:
            self.ok = False
            return
        try:
            stats = json.loads(out).get("stat") or []
        except (ValueError, AttributeError):
            self.ok = False
            return
        self.ok = True
        now = time.time()
        with self.lock:
            for s in stats:
                parts = str(s.get("name", "")).split(">>>")
                try:
                    val = int(s.get("value", 0))
                except (TypeError, ValueError):
                    continue
                if len(parts) != 4 or parts[2] != "traffic" or val <= 0:
                    continue
                kind, key, _, direction = parts
                if kind == "user":
                    dst = self._get(self.c, key)
                    self.active_at[key] = now
                elif kind == "inbound" and key.startswith("in-"):
                    dst = self._get(self.i, key[3:])
                else:
                    continue
                d = "up" if direction == "uplink" else "down"
                dst[d] += val
                dst["all_" + d] += val
                self.dirty = True

    def step(self):
        if not xray_installed():
            return
        active = xray_active()
        if active:
            self.sample()
        with XLOCK:
            store = xray_load()
            cfg, eff = xray_build(store)
            now = time.time()
            same = cfg == read_text(XRAY_CONFIG)
            if same and active and RUNNING["eff"] is None:
                RUNNING["eff"] = eff
            elif (not same or (eff and not active)) and now - self.last_fail > 30:
                try:
                    xray_sync(cfg, eff)
                except ApiError as e:
                    self.last_fail = now
                    log(f"xray problem: {e.message}")

    def run(self):
        while True:
            try:
                self.step()
            except Exception as e:
                log(f"xray tracker problem: {e!r}")
            if self.dirty and time.time() - self.last_save >= 5:
                self.save()
            time.sleep(6 if SMALL else 3)


XT = XrayTracker()


def xray_inbound_obj(ib, users):
    p = ib["protocol"]
    if p in ("vless", "vmess"):
        settings = {"clients": [{"id": c["id"], "email": c["email"]} for c in users]}
        if p == "vless":
            settings["decryption"] = "none"
    elif p == "trojan":
        settings = {"clients": [{"password": c["id"], "email": c["email"]} for c in users]}
    else:
        settings = {"method": ib["method"], "network": "tcp,udp",
                    "clients": [{"password": c["id"], "email": c["email"], "method": ib["method"]} for c in users]}
    net = ib["network"]
    stream = {"network": net, "security": ib["security"]}
    if net == "ws":
        ws = {"path": ib["path"]}
        if ib["host"]:
            ws["headers"] = {"Host": ib["host"]}
        stream["wsSettings"] = ws
    elif net == "grpc":
        stream["grpcSettings"] = {"serviceName": ib["service"]}
    elif net == "xhttp":
        xs = {"path": ib["path"], "mode": "auto"}
        if ib["host"]:
            xs["host"] = ib["host"]
        stream["xhttpSettings"] = xs
    if ib["security"] == "tls":
        tls = {"minVersion": "1.2", "certificates": [{"certificateFile": ib.get("cert_file") or tls_defaults()["cert"], "keyFile": ib.get("key_file") or tls_defaults()["key"]}]}
        stream["tlsSettings"] = tls
    return {"tag": f"in-{ib['id']}", "listen": "0.0.0.0", "port": ib["port"], "protocol": p,
            "settings": settings, "streamSettings": stream,
            "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic"]}}


def xray_build(store):
    """Config text for Xray plus a summary of who is allowed on which inbound ('eff')."""
    inbounds = [{"tag": "api", "listen": "127.0.0.1", "port": XRAY_API_PORT, "protocol": "dokodemo-door",
                 "settings": {"address": "127.0.0.1"}}]
    eff = {}
    restricted = []           # inbounds that may only reach the SSH port of this server (SSH over XHTTP)
    for ib in store["inbounds"]:
        if not ib.get("enabled", True):
            continue
        users = [c for c in ib["clients"] if XT.client_state(c) == "active"]
        if not users:
            continue          # Xray does not accept an inbound without users
        obj = xray_inbound_obj(ib, users)
        base_settings = {k: v for k, v in obj["settings"].items() if k != "clients"}
        base = dict(obj)
        base["settings"] = base_settings
        base["_ssh_only"] = int(SSH_PORT) if ib.get("ssh_only") else 0     # routing change: makes Xray restart
        if ib.get("ssh_only"):
            restricted.append(obj["tag"])
        eff[obj["tag"]] = {"base": json.dumps(base, sort_keys=True), "users": {c["email"] for c in users}}
        inbounds.append(obj)
    cfg = {
        "log": {"loglevel": "warning"},
        "stats": {},
        "api": {"tag": "api", "services": ["StatsService"]},
        "policy": {"levels": {"0": {"statsUserUplink": True, "statsUserDownlink": True}},
                   "system": {"statsInboundUplink": True, "statsInboundDownlink": True}},
        "inbounds": inbounds,
        "outbounds": [{"protocol": "freedom", "tag": "direct"}, {"protocol": "blackhole", "tag": "blocked"}] + (
            # current Xray blocks loopback and private targets in every freedom outbound; this one may reach only the SSH port
            [{"protocol": "freedom", "tag": "ssh-local", "settings": {"finalRules": [
                {"action": "allow", "network": "tcp", "ip": ["127.0.0.1"], "port": str(SSH_PORT)}]}}] if restricted else []),
        "routing": {"rules": [
            {"type": "field", "inboundTag": ["api"], "outboundTag": "api"},
            *[r for tag in restricted for r in (
                {"type": "field", "inboundTag": [tag], "ip": ["127.0.0.1"], "network": "tcp", "port": str(SSH_PORT), "outboundTag": "ssh-local"},
                {"type": "field", "inboundTag": [tag], "outboundTag": "blocked"})],
            {"type": "field", "protocol": ["bittorrent"], "outboundTag": "blocked"},
            {"type": "field", "domain": ["keyword:torrent", "keyword:tracker.", "keyword:transmissionbt", "keyword:opentrackr", "keyword:thepiratebay",
                                          "keyword:1337x", "keyword:rarbg", "keyword:nyaa.si", "keyword:eztv", "keyword:rutracker"],
             "outboundTag": "blocked"},
            {"type": "field", "network": "tcp,udp", "port": "6881-6999,6969,51413,2710,1337,6771", "outboundTag": "blocked"}]},
    }
    return json.dumps(cfg, indent=1, sort_keys=True), eff


def xray_remove_only(cur, eff):
    """If the only change is users that must go, remove them from the running Xray (no restart)."""
    for tag, e in eff.items():
        r = cur.get(tag)
        if r is None or r["base"] != e["base"] or not e["users"] <= r["users"]:
            return False
    new = {}
    for tag, r in cur.items():
        keep = eff[tag]["users"] if tag in eff else set()
        gone = sorted(r["users"] - keep)
        if gone:
            rc, _ = run([XRAY_BIN, "api", "rmu", "-s", XRAY_API, f"-tag={tag}"] + gone, timeout=20)
            if rc != 0:
                return False
        new[tag] = {"base": r["base"], "users": set(keep)}
    RUNNING["eff"] = new
    return True


def xray_sync(cfg, eff):
    """Test the new config, write it and make the running Xray follow it."""
    with SYNC_LOCK:
        if not xray_installed():
            raise ApiError("Xray-core is not installed. Install it first.")
        os.makedirs(SSHWS_DIR, exist_ok=True)
        tmp = os.path.splitext(XRAY_CONFIG)[0] + ".test.json"
        atomic_write(tmp, cfg, 0o600)
        rc, out = run([XRAY_BIN, "run", "-test", "-format=json", "-config", tmp], timeout=30)
        if rc != 0:
            try:
                os.remove(tmp)
            except OSError:
                pass
            raise ApiError("Xray rejected this configuration: " + (out[-300:] or "unknown error"))
        old_text = read_text(XRAY_CONFIG)
        os.replace(tmp, XRAY_CONFIG)
        xray_unit()
        active = xray_active()
        cur = RUNNING["eff"]
        if not eff:
            if active:
                run(["systemctl", "disable", "--now", "ws-xray"], timeout=30)
            RUNNING["eff"] = {}
            return
        if active and cur is None and old_text == cfg:
            RUNNING["eff"] = eff
            return
        if active and cur is not None and cur == eff:
            return
        if active and cur is not None and xray_remove_only(cur, eff):
            return
        run(["systemctl", "enable", "ws-xray"], timeout=20)
        run(["systemctl", "restart", "ws-xray"], timeout=30)
        time.sleep(1)
        if not xray_active():
            if old_text:
                atomic_write(XRAY_CONFIG, old_text, 0o600)
            else:
                try:
                    os.remove(XRAY_CONFIG)
                except OSError:
                    pass
            RUNNING["eff"] = None
            if active and old_text:
                run(["systemctl", "restart", "ws-xray"], timeout=30)
            else:
                run(["systemctl", "disable", "--now", "ws-xray"], timeout=30)
            raise ApiError("Xray-core did not start; previous configuration restored. Check: journalctl -u ws-xray -n 30")
        RUNNING["eff"] = eff


def xray_ports(store):
    return {ib["port"] for ib in store["inbounds"]}


def xray_ufw(old, new):
    if not ufw_active():
        return
    for p in old - new:
        run(["ufw", "delete", "allow", str(p)], timeout=15)
    for p in new - old:
        run(["ufw", "allow", str(p)], timeout=15)


def xray_commit(store, old_ports):
    cfg, eff = xray_build(store)
    xray_sync(cfg, eff)
    xray_save(store)
    xray_ufw(old_ports, xray_ports(store))


def xray_link(ib, c, host, ep=None):
    """Connection link. With an external proxy entry the link uses its address and port (and optionally forces TLS on or off)."""
    p, net, sec = ib["protocol"], ib["network"], ib["security"]
    addr, port, suffix = host, ib["port"], ""
    if ep:
        addr, port = ep["dest"], ep["port"]
        if p != "shadowsocks" and ep.get("tls") in ("tls", "none"):
            sec = ep["tls"]
        suffix = f"-{ep['remark']}" if ep.get("remark") else ""
    label = f"{ib['remark']}-{c['email']}{suffix}"
    name = urllib.parse.quote(label, safe="")
    sni = ib.get("sni") or ib["host"] or host
    q = {"type": net, "security": sec}
    if p == "vless":
        q["encryption"] = "none"
    if net in ("ws", "xhttp"):
        q["path"] = ib["path"]
        if ib["host"]:
            q["host"] = ib["host"]
        if net == "xhttp":
            q["mode"] = "auto"
    elif net == "grpc":
        q["serviceName"] = ib["service"]
        q["mode"] = "gun"
    if sec == "tls":
        q["sni"] = sni
    query = urllib.parse.urlencode(q)
    if p == "vless":
        return f"vless://{urllib.parse.quote(c['id'], safe='')}@{addr}:{port}?{query}#{name}"
    if p == "trojan":
        return f"trojan://{urllib.parse.quote(c['id'], safe='')}@{addr}:{port}?{query}#{name}"
    if p == "vmess":
        obj = {"v": "2", "ps": label, "add": addr, "port": str(port), "id": c["id"], "aid": "0",
               "scy": "auto", "net": net, "type": "none", "host": ib["host"],
               "path": ib["service"] if net == "grpc" else ib["path"],
               "tls": "tls" if sec == "tls" else "", "sni": sni if sec == "tls" else ""}
        return "vmess://" + base64.b64encode(json.dumps(obj).encode()).decode()
    cred = base64.urlsafe_b64encode(f"{ib['method']}:{c['id']}".encode()).decode().rstrip("=")
    return f"ss://{cred}@{addr}:{port}#{name}"


def xray_links(ib, c, host):
    """One link per external proxy entry when it is on, otherwise the direct link."""
    if ib.get("external_proxy_on") and ib.get("external_proxy"):
        return [xray_link(ib, c, host, ep) for ep in ib["external_proxy"]]
    return [xray_link(ib, c, host)]


def xray_overview():
    out = {"ok": True, "installed": xray_installed(), "installing": XINSTALL["running"],
           "install_log": XINSTALL["log"][-30:], "cert": os.path.exists(PEM_FILE),
           "host": panel_info()["host"], "ss_methods": list(SS_METHODS), "ssh_port": SSH_PORT}
    if not out["installed"]:
        return out
    out["version"] = xray_version()
    out["active"] = xray_active()
    host = out["host"]
    now = time.time()
    store = xray_load()
    rows = []
    tot = {"up": 0, "down": 0, "all": 0, "counts": {"total": 0, "active": 0, "disabled": 0, "depleted": 0, "online": 0}}
    for ib in store["inbounds"]:
        iu = XT.usage_inbound(ib["id"])
        n = {"total": 0, "active": 0, "disabled": 0, "depleted": 0, "online": 0}
        cl = []
        for c in ib["clients"]:
            cu = XT.usage_client(c["email"])
            st = XT.client_state(c)
            online = st == "active" and now - XT.active_at.get(c["email"], 0) < 15
            n["total"] += 1
            if st == "active":
                n["active"] += 1
            elif st == "disabled":
                n["disabled"] += 1
            else:
                n["depleted"] += 1
            if online:
                n["online"] += 1
            q = int(c.get("quota", 0) or 0)
            cl.append({
                "email": c["email"], "id": c["id"], "state": st, "enabled": c.get("enabled", True),
                "up": cu["up"], "down": cu["down"], "all": cu["all_up"] + cu["all_down"],
                "quota_bytes": q, "quota_gb": round(q / GB, 2), "expires": c.get("expires", ""),
                "days_left": days_left(c["expires"]) if c.get("expires") else None,
                "online": online, "link": xray_links(ib, c, host)[0], "links": xray_links(ib, c, host),
            })
        for k in n:
            tot["counts"][k] += n[k]
        tot["up"] += iu["up"]
        tot["down"] += iu["down"]
        tot["all"] += iu["all_up"] + iu["all_down"]
        rows.append({
            "id": ib["id"], "remark": ib["remark"], "enabled": ib.get("enabled", True), "port": ib["port"],
            "protocol": ib["protocol"], "network": ib["network"], "security": ib["security"],
            "host": ib["host"], "path": ib["path"], "service": ib["service"], "method": ib["method"],
            "cert_file": ib.get("cert_file") or tls_defaults()["cert"], "key_file": ib.get("key_file") or tls_defaults()["key"], "sni": ib.get("sni", ""),
            "external_proxy_on": bool(ib.get("external_proxy_on")), "external_proxy": ib.get("external_proxy") or [], "ssh_only": bool(ib.get("ssh_only")),
            "up": iu["up"], "down": iu["down"], "all": iu["all_up"] + iu["all_down"],
            "counts": n, "clients": cl,
        })
    out["inbounds"] = rows
    out["tls_defaults"] = tls_defaults()
    out["summary"] = {"inbounds": len(rows), **tot}
    return out


def xray_fields(body, ib=None):
    protocol = ib["protocol"] if ib else str(body.get("protocol", "vless"))
    if protocol not in XRAY_PROTOCOLS:
        raise ApiError("Unknown protocol")
    remark = "".join(ch for ch in str(body.get("remark", "")).strip() if ch >= " ")[:40] or protocol
    port = need_int(body, "port", 1, 65535)
    network = str(body.get("network", "tcp"))
    security = str(body.get("security", "none"))
    if protocol == "shadowsocks":
        network, security = "tcp", "none"
    if network not in XRAY_NETWORKS:
        raise ApiError("Unknown transport")
    if security not in ("none", "tls"):
        raise ApiError("Security must be none or tls")
    cert_file = str(body.get("cert_file", (ib or {}).get("cert_file", "")) or tls_defaults()["cert"]).strip()
    key_file = str(body.get("key_file", (ib or {}).get("key_file", "")) or tls_defaults()["key"]).strip()
    sni = str(body.get("sni", (ib or {}).get("sni", "")) or "").strip().lower()
    if not HOST_RE.match(sni):
        raise ApiError("SNI must be a domain name")
    if security == "tls":
        for path_value in (cert_file, key_file):
            if not os.path.isabs(path_value) or not os.path.isfile(path_value) or not os.access(path_value, os.R_OK):
                raise ApiError("TLS requires readable absolute certificate and private key file paths")
        try:
            ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(cert_file, key_file)
        except (OSError, ValueError):
            raise ApiError("Cannot load TLS certificate and private key; check PEM format and matching key")
        rc, _ = run(["openssl", "x509", "-in", cert_file, "-noout", "-checkend", "0"], timeout=10)
        if rc != 0:
            raise ApiError("TLS certificate is expired or invalid")
    host = str(body.get("host", "") or "").strip().lower()
    if not HOST_RE.match(host):
        raise ApiError("Host must be a domain name")
    path = str(body.get("path", "") or "/").strip()
    if not path.startswith("/"):
        path = "/" + path
    if not PATH_RE.match(path):
        raise ApiError("Path has invalid characters")
    service = str(body.get("service", "") or "grpc").strip()
    if not SVC_RE.match(service):
        raise ApiError("gRPC service name has invalid characters")
    method = str(body.get("method", "") or SS_METHODS[0])
    if method not in SS_METHODS:
        raise ApiError("Unknown cipher")
    ep_on = bool(body.get("external_proxy_on", (ib or {}).get("external_proxy_on", False)))
    ep_raw = body.get("external_proxy", (ib or {}).get("external_proxy", []))
    if not isinstance(ep_raw, list) or len(ep_raw) > 10:
        raise ApiError("External proxy: up to 10 entries")
    ext = []
    for e in ep_raw:
        if not isinstance(e, dict):
            raise ApiError("External proxy entry is invalid")
        dest = str(e.get("dest", "") or "").strip().lower()
        if not dest or not HOST_RE.match(dest):
            raise ApiError("External proxy address must be a domain name or an IPv4 address")
        try:
            eport = int(e.get("port"))
        except (TypeError, ValueError):
            eport = 0
        if not 1 <= eport <= 65535:
            raise ApiError("External proxy port must be 1-65535")
        etls = str(e.get("tls", "same") or "same")
        if etls not in ("same", "tls", "none"):
            raise ApiError("External proxy TLS must be same, tls or none")
        eremark = str(e.get("remark", "") or "").strip()
        if not re.match(r"^[A-Za-z0-9 ._-]{0,40}$", eremark):
            raise ApiError("External proxy remark: up to 40 letters, digits, spaces, . _ -")
        ext.append({"dest": dest, "port": eport, "tls": etls, "remark": eremark})
    if ep_on and not ext:
        raise ApiError("Add at least one external proxy, or turn it off")
    ssh_only = bool(body.get("ssh_only", (ib or {}).get("ssh_only", False)))
    return {"remark": remark, "protocol": protocol, "port": port, "network": network, "security": security,
            "host": host, "path": path, "service": service, "method": method,
            "cert_file": cert_file, "key_file": key_file, "sni": sni,
            "external_proxy_on": ep_on, "external_proxy": ext, "ssh_only": ssh_only}


def xray_check_port(store, port, self_id=None):
    conf = CONF or load_conf() or {}
    reserved = {str(conf.get("port", "")): "the panel", str(SSH_PORT): "OpenSSH",
                str(INTERNAL_WS): "the internal WebSocket link", str(XRAY_API_PORT): "the Xray API"}
    for k, v in ports_current().items():
        if v:
            reserved[v] = PORT_LABELS[k]
    for k, v in ovpn_ports().items():
        if k != "udp":
            reserved[v] = OVPN_LABELS[k]
    if str(port) in reserved:
        raise ApiError(f"Port {port} is used by {reserved[str(port)]}")
    for o in store["inbounds"]:
        if o["id"] != self_id and o["port"] == port:
            raise ApiError(f"Port {port} is already used by the inbound '{o['remark']}'")
    own = any(o["id"] == self_id and o["port"] == port for o in store["inbounds"])
    if not own and not port_bindable(port):
        raise ApiError(f"Port {port} is already in use by another service")


def xray_all_emails(store):
    return {c["email"] for ib in store["inbounds"] for c in ib["clients"]}


def xray_make_client(store, protocol, email, quota=0, days=0, custom_id=None):
    email = (email or "").strip()
    if not email:
        used = xray_all_emails(store)
        while True:
            email = "c" + rand_text(7, string.ascii_lowercase + string.digits)
            if email not in used:
                break
    if not EMAIL_RE.match(email):
        raise ApiError("Client name: 1-48 characters, letters, digits, . _ -")
    if email in xray_all_emails(store):
        raise ApiError("That client name already exists", 409)
    cid = str(uuid.uuid4()) if protocol in ("vless", "vmess") else rand_text(18, string.ascii_letters + string.digits)
    if custom_id not in (None, ""):
        if protocol != "vless" or not isinstance(custom_id, str):
            raise ApiError("Custom IDs are supported for VLESS only")
        if any(ord(ch) < 32 or ord(ch) == 127 for ch in custom_id):
            raise ApiError("ID cannot contain control characters")
        try:
            cid = str(uuid.UUID(custom_id)) if len(custom_id) == 36 else None
        except ValueError:
            cid = None
        if cid is None:
            if not 1 <= len(custom_id.encode("utf-8")) <= 30:
                raise ApiError("Use a UUID or a custom ID of 1–30 UTF-8 bytes")
            cid = custom_id
    exp = (today() + datetime.timedelta(days=days)).isoformat() if days else ""
    return {"id": cid, "email": email, "enabled": True, "quota": quota, "expires": exp,
            "created": today().isoformat()}


def xray_find(store, iid):
    for ib in store["inbounds"]:
        if ib["id"] == iid:
            return ib
    raise ApiError("No such inbound", 404)


def xray_find_client(ib, email):
    for c in ib["clients"]:
        if c["email"] == email:
            return c
    raise ApiError("No such client", 404)


def xray_add_inbound(body):
    with XLOCK:
        store = xray_load()
        old = xray_ports(store)
        f = xray_fields(body)
        xray_check_port(store, f["port"])
        ib = {"id": store["next_id"], "enabled": True, **f, "created": today().isoformat(), "clients": []}
        ib["clients"].append(xray_make_client(store, f["protocol"], body.get("email"), custom_id=body.get("client_id")))
        store["next_id"] += 1
        store["inbounds"].append(ib)
        xray_commit(store, old)
    return {"ok": True, "id": ib["id"]}


def xray_update_inbound(iid, body):
    with XLOCK:
        store = xray_load()
        old = xray_ports(store)
        ib = xray_find(store, iid)
        f = xray_fields(body, ib)
        xray_check_port(store, f["port"], iid)
        ib.update(f)
        xray_commit(store, old)
    return {"ok": True}


def xray_toggle_inbound(iid):
    with XLOCK:
        store = xray_load()
        old = xray_ports(store)
        ib = xray_find(store, iid)
        ib["enabled"] = not ib.get("enabled", True)
        xray_commit(store, old)
    return {"ok": True}


def xray_delete_inbound(iid):
    with XLOCK:
        store = xray_load()
        old = xray_ports(store)
        ib = xray_find(store, iid)
        store["inbounds"] = [o for o in store["inbounds"] if o["id"] != iid]
        xray_commit(store, old)
        for c in ib["clients"]:
            XT.forget_client(c["email"])
        XT.forget_inbound(iid)
    return {"ok": True}


def xray_reset_inbound(iid):
    with XLOCK:
        store = xray_load()
        ib = xray_find(store, iid)
        XT.reset_inbound(iid)
        for c in ib["clients"]:
            XT.reset_client(c["email"])
        xray_commit(store, xray_ports(store))
    return {"ok": True}


def xray_add_client(iid, body):
    with XLOCK:
        store = xray_load()
        ib = xray_find(store, iid)
        quota = need_quota(body)
        days = need_int(body, "days", 0, 3650, 0)
        client = xray_make_client(store, ib["protocol"], body.get("email"), quota, days, body.get("client_id"))
        if any(c["id"] == client["id"] for c in ib["clients"]):
            raise ApiError("This client ID already exists in this inbound", 409)
        ib["clients"].append(client)
        xray_commit(store, xray_ports(store))
    return {"ok": True}


def xray_update_client(iid, email, body):
    with XLOCK:
        store = xray_load()
        ib = xray_find(store, iid)
        c = xray_find_client(ib, email)
        if body.get("quota_gb") not in (None, ""):
            c["quota"] = need_quota(body)
        if "expires" in body:
            exp = str(body.get("expires") or "")
            if exp and not valid_date(exp):
                raise ApiError("Expiry must be a date like 2026-12-31")
            c["expires"] = exp
        if body.get("regen"):
            c["id"] = str(uuid.uuid4()) if ib["protocol"] in ("vless", "vmess") else rand_text(18, string.ascii_letters + string.digits)
        xray_commit(store, xray_ports(store))
    return {"ok": True}


def xray_toggle_client(iid, email):
    with XLOCK:
        store = xray_load()
        c = xray_find_client(xray_find(store, iid), email)
        c["enabled"] = not c.get("enabled", True)
        xray_commit(store, xray_ports(store))
    return {"ok": True}


def xray_delete_client(iid, email):
    with XLOCK:
        store = xray_load()
        ib = xray_find(store, iid)
        xray_find_client(ib, email)
        ib["clients"] = [c for c in ib["clients"] if c["email"] != email]
        xray_commit(store, xray_ports(store))
        XT.forget_client(email)
    return {"ok": True}


def xray_reset_client(iid, email):
    with XLOCK:
        store = xray_load()
        xray_find_client(xray_find(store, iid), email)
        XT.reset_client(email)
        xray_commit(store, xray_ports(store))
    return {"ok": True}


def xray_install_run(emit):
    """Installs Xray-core with the official installer, then hands the service over to this panel."""
    emit("Downloading and installing Xray-core ...")
    rc, out = run(["bash", "-c", "curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh "
                   "-o /tmp/xray-install.sh && bash /tmp/xray-install.sh install"], timeout=900)
    emit(out[-1500:])
    if rc != 0 or not xray_installed():
        emit("Installation failed. Check the server's internet access and try again.")
        return False
    XVER["v"] = None
    run(["systemctl", "disable", "--now", "xray"], timeout=30)    # the installer's own service is not used
    xray_unit()
    with XLOCK:
        cfg, eff = xray_build(xray_load())
        try:
            xray_sync(cfg, eff)
        except ApiError as e:
            emit(e.message)
    emit("Xray-core is installed: " + xray_version())
    return True


def xray_start_install():
    if XINSTALL["running"]:
        return {"ok": True}
    XINSTALL.update(running=True, log=[], ok=None)

    def job():
        try:
            XINSTALL["ok"] = xray_install_run(lambda s: XINSTALL["log"].extend(str(s).splitlines()))
        except Exception as e:
            XINSTALL["log"].append(f"error: {e}")
            XINSTALL["ok"] = False
        finally:
            XINSTALL["running"] = False

    threading.Thread(target=job, daemon=True).start()
    return {"ok": True}


def user_row(name, u):
    up, down, online = TRACKER.get(name)
    left = days_left(u["expires"])
    ex = EXTRAS.get(name)
    over = ex["quota"] > 0 and up + down >= ex["quota"]
    if ex["paused"]:
        status = "paused"
    elif over:
        status = "quota"
    elif left < 0:
        status = "expired"
    else:
        status = "online" if online else "offline"
    return {
        "username": name, "expires": u["expires"], "days_left": left, "expired": left < 0,
        "max_connections": u["max"], "speed_mbps": u["speed"],
        "online": online, "up": up, "down": down, "total": up + down,
        "paused": ex["paused"], "quota_bytes": ex["quota"], "quota_gb": round(ex["quota"] / GB, 2),
        "over_quota": over,
        "has_account": system_user_exists(name),
        "status": status,
    }


def list_users():
    with STORE_LOCK:
        users = read_users()
    rows = [user_row(n, u) for n, u in users.items()]
    return {
        "users": rows,
        "summary": {
            "total": len(rows),
            "online_users": sum(1 for r in rows if r["online"]),
            "connections": sum(r["online"] for r in rows),
            "expired": sum(1 for r in rows if r["expired"]),
            "paused": sum(1 for r in rows if r["paused"]),
            "over_quota": sum(1 for r in rows if r["over_quota"]),
            "up": sum(r["up"] for r in rows), "down": sum(r["down"] for r in rows),
        },
        "tracking": TRACKER.ok,
    }


def add_user(body):
    name = str(body.get("username", "")).strip()
    if not USERNAME_RE.match(name):
        raise ApiError("Username must be 3-32 characters: letters (any case), digits, _ or -, starting with a letter or _")
    password = need_password(body)
    days = need_int(body, "days", 1, 3650, 30)
    mx = need_int(body, "max_connections", 1, 1000, 1)
    speed = need_int(body, "speed_mbps", 0, 100000, 0)
    quota = need_quota(body)
    with STORE_LOCK:
        users = read_users()
        if name in users or system_user_exists(name):
            raise ApiError("That username already exists", 409)
        expires = (today() + datetime.timedelta(days=days)).isoformat()
        sys_add_user(name, expires, password=password)
        users[name] = {"expires": expires, "max": mx, "speed": speed}
        write_users(users)
        set_maxlogins(name, mx)
        TRACKER.forget(name)
        EXTRAS.set(name, paused=False, quota=quota)
    if speed > 0:
        apply_limits()
    info = panel_info()
    return {"ok": True, "user": user_row(name, users[name]), "connection": {
        **info, "username": name, "password": password, "expires": expires,
        "max_connections": mx, "speed_mbps": speed}}


def update_user(name, body):
    with STORE_LOCK:
        users = read_users()
        if name not in users:
            raise ApiError("No such user", 404)
        u = dict(users[name])
        old_speed = u["speed"]
        if body.get("expires"):
            if not valid_date(body["expires"]):
                raise ApiError("Expiry must be a date like 2026-12-31")
            u["expires"] = body["expires"]
        elif "days" in body and body["days"] not in (None, ""):
            u["expires"] = (today() + datetime.timedelta(days=need_int(body, "days", 1, 3650))).isoformat()
        if "max_connections" in body and body["max_connections"] not in (None, ""):
            u["max"] = need_int(body, "max_connections", 1, 1000)
        if "speed_mbps" in body and body["speed_mbps"] not in (None, ""):
            u["speed"] = need_int(body, "speed_mbps", 0, 100000)
        new_quota = need_quota(body) if body.get("quota_gb") not in (None, "") else None
        new_pw = body.get("password")
        if new_pw not in (None, ""):
            pw = need_password(body)
            rc, out = run(["chpasswd"], input_text=f"{name}:{pw}\n")
            if rc != 0:
                raise ApiError(f"Could not set the password: {out}", 500)
        rc, out = run(["usermod", "-e", u["expires"], name])
        if rc != 0 and system_user_exists(name):
            raise ApiError(f"Could not update the expiry: {out}", 500)
        users[name] = u
        write_users(users)
        set_maxlogins(name, u["max"])
        if new_quota is not None:
            EXTRAS.set(name, quota=new_quota)
        sync_lock(name)        # a new password must not unlock a paused user, a higher limit may unblock one
    if old_speed > 0 or u["speed"] > 0:
        apply_limits()
    return {"ok": True, "user": user_row(name, u)}


def delete_user(name):
    with STORE_LOCK:
        users = read_users()
        if name not in users:
            raise ApiError("No such user", 404)
        speed = users[name]["speed"]
        if not sys_delete_user(name):
            raise ApiError("Could not remove the system account", 500)
        del users[name]
        write_users(users)
        set_maxlogins(name, 0)
    TRACKER.forget(name)
    EXTRAS.forget(name)
    if speed > 0:
        apply_limits()
    return {"ok": True}


def set_paused(name, paused):
    with STORE_LOCK:
        users = read_users()
        if name not in users:
            raise ApiError("No such user", 404)
        EXTRAS.set(name, paused=paused)
        sync_lock(name)
        return {"ok": True, "user": user_row(name, users[name])}


# ------------------------------------------------------------------ more protocols (WireGuard, AmneziaWG, UDP Custom, QUICStorm, EtherNova) and overview
SS_DIR = os.path.join(SSHWS_DIR, "slipstream")
SS_STORE = os.path.join(SSHWS_DIR, "slipstream.json")
SS_BIN = "/usr/local/bin/slipstream-server"
SS_UNIT = "ws-slipstream"
SS_INTERNAL = 5301             # slipstream-server listens here; the public DNS port is redirected to it
SS_LOCK = threading.RLock()
UDPC_CFG = os.path.join(SSHWS_DIR, "udpcustom", "config.json")
WGC = {
    "wg": {"tool": "/usr/local/bin/wg-client", "unit": "ws-wg", "dir": "/etc/sshws/wg", "label": "WireGuard", "iface": "wg0"},
    "awg": {"tool": "/usr/local/bin/awg-client", "unit": "ws-awg", "dir": "/etc/sshws/awg", "label": "AmneziaWG", "iface": "awg0"},
    "ethernova": {"tool": "/usr/local/bin/ethernova-client", "unit": "ws-ethernova", "dir": "/etc/sshws/ethernova", "label": "EtherNova", "iface": ""},
}
CLIENT_NAME_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")
ECLIPSE_DIR = os.path.join(SSHWS_DIR, "eclipse")
ECLIPSE_PARAMS = os.path.join(ECLIPSE_DIR, "params.env")
ECLIPSE_TARGET_RE = re.compile(r"^[A-Za-z0-9.\-]+:\d{1,5}$")
ECLIPSE_LOCK = threading.RLock()


def env_file(path):
    d = {}
    for line in read_text(path).splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            d[k.strip()] = v.strip()
    return d


def unit_active(unit):
    return run(["systemctl", "is-active", unit], timeout=5)[1] == "active"


def unit_exists(unit):
    return os.path.exists(f"/etc/systemd/system/{unit}.service")


def dns_records(domain, ip):
    if not domain:
        return []
    parent = domain.split(".", 1)[1] if domain.count(".") >= 2 else domain
    host = "vps." + parent          # the server's own name; the nameserver (NS) points at it
    return [{"type": "A", "name": host, "value": ip or "your server IP"},
            {"type": "NS", "name": domain, "value": host}]


# ---- QUICStorm server (QUIC over DNS)
def ss_installed():
    return os.path.exists(SS_BIN) and unit_exists(SS_UNIT)


def ss_load():
    try:
        with open(SS_STORE) as f:
            d = json.load(f)
    except (OSError, ValueError):
        d = {}
    if not isinstance(d, dict):
        d = {}
    return {"domain": str(d.get("domain", "") or ""), "public_port": str(d.get("public_port") or "53")}


def ss_cert_pem():
    return read_text(os.path.join(SS_DIR, "cert.pem"))


def ss_fingerprint():
    rc, out = run(["openssl", "x509", "-in", os.path.join(SS_DIR, "cert.pem"), "-noout", "-fingerprint", "-sha256"], timeout=10)
    return out.split("=", 1)[1].strip() if rc == 0 and "=" in out else ""


def ss_validate(body):
    domain = str(body.get("domain", "") or "").strip().lower().strip(".")
    if domain and not SDNS_DOMAIN_RE.match(domain):
        raise ApiError("Enter the nameserver, for example ns.coldplay.com")
    try:
        public = int(body.get("public_port") or 53)
    except (TypeError, ValueError):
        raise ApiError("The port must be a number")
    if not 1 <= public <= 65535 or public in (SS_INTERNAL, SDNS_INTERNAL):
        raise ApiError("Public UDP port must be from 1 to 65535 (not %d or %d)" % (SS_INTERNAL, SDNS_INTERNAL))
    if str(public) == ovpn_ports().get("udp"):
        raise ApiError(f"UDP port {public} is used by OpenVPN UDP")
    sd = sdns_load()
    if domain and sd["domain"] and str(public) == sd["public_port"]:
        raise ApiError(f"UDP port {public} is already used by SlowDNS. Only one DNS tunnel can own port 53 on one IP address: "
                       "give one of them another port (direct mode in the app) or use a second IP.")
    return {"domain": domain, "public_port": str(public)}


def ss_apply(st=None, old=None):
    with SS_LOCK:
        if not ss_installed():
            raise ApiError("QUICStorm is not installed. Re-run the installer (it needs Rust to build the server).")
        cur = ss_load()
        st = st or cur
        old = old or cur
        os.makedirs(SS_DIR, mode=0o700, exist_ok=True)
        atomic_write(os.path.join(SS_DIR, "slipstream.env"),
                     f"SS_DOMAIN={st['domain'] or 'unset.invalid'}\nSS_TARGET=127.0.0.1:{SSH_PORT}\nSS_INTERNAL={SS_INTERNAL}\n", 0o644)
        atomic_write(os.path.join(SS_DIR, "nat.env"), f"PUBLIC_PORT={st['public_port']}\nINTERNAL_PORT={SS_INTERNAL}\n", 0o644)
        atomic_write(SS_STORE, json.dumps(st), 0o600)
        run(["systemctl", "daemon-reload"], timeout=20)
        if st["domain"]:
            run(["systemctl", "enable", SS_UNIT], timeout=20)
            run(["systemctl", "restart", SS_UNIT], timeout=40)
        else:
            run(["systemctl", "disable", "--now", SS_UNIT], timeout=30)
        if ufw_active():
            if old["domain"] and (not st["domain"] or old["public_port"] != st["public_port"]):
                run(["ufw", "delete", "allow", old["public_port"] + "/udp"], timeout=15)
            if st["domain"]:
                run(["ufw", "allow", st["public_port"] + "/udp"], timeout=15)
        log("QUICStorm applied: " + (st["domain"] or "off"))


def ss_save_settings(body):
    with SS_LOCK:
        old = ss_load()
        ss_apply(ss_validate(body), old)


def ss_regen():
    with SS_LOCK:
        if not ss_installed():
            raise ApiError("QUICStorm is not installed")
        key, crt = os.path.join(SS_DIR, "key.pem"), os.path.join(SS_DIR, "cert.pem")
        rc, out = run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "3650",
                       "-subj", "/CN=slipstream", "-keyout", key, "-out", crt], timeout=30)
        if rc != 0:
            raise ApiError("Could not create the certificate: " + out, 500)
        os.chmod(key, 0o600)
        os.chmod(crt, 0o644)
        if unit_active(SS_UNIT):
            run(["systemctl", "restart", SS_UNIT], timeout=40)


def ss_overview():
    st = ss_load()
    inst = ss_installed()
    info = panel_info()
    return {"ok": True, "installed": inst, **st, "enabled": bool(st["domain"]),
            "active": inst and unit_active(SS_UNIT), "cert": ss_cert_pem() if inst else "",
            "fingerprint": ss_fingerprint() if inst else "", "host": info["host"], "ip": info["ip"],
            "ssh_port": SSH_PORT, "internal": SS_INTERNAL, "records": dns_records(st["domain"], info["ip"])}


# ---- ECLIPSE (TLS-camouflaged tunnel; this project's own protocol, not a third-party one)
def eclipse_installed():
    return os.path.exists("/usr/local/bin/eclipse-server") and unit_exists("ws-eclipse")


def eclipse_load():
    env = env_file(ECLIPSE_PARAMS)
    return {"port": env.get("ECLIPSE_PORT", ""), "target": env.get("ECLIPSE_TARGET", ""), "sni": env.get("ECLIPSE_SNI", "")}


def eclipse_fingerprint():
    rc, out = run(["openssl", "x509", "-in", os.path.join(ECLIPSE_DIR, "fullchain.pem"), "-noout", "-fingerprint", "-sha256"], timeout=10)
    return out.split("=", 1)[1].strip().replace(":", "").lower() if rc == 0 and "=" in out else ""


def eclipse_validate(body):
    target = str(body.get("target", "") or "").strip()
    if not ECLIPSE_TARGET_RE.match(target):
        raise ApiError("Enter the forwarding target as host:port, for example 127.0.0.1:22")
    try:
        port = int(body.get("port") or 443)
    except (TypeError, ValueError):
        raise ApiError("The port must be a number")
    if not 1 <= port <= 65535:
        raise ApiError("Port must be from 1 to 65535")
    return {"target": target, "port": str(port)}


def eclipse_apply(st):
    with ECLIPSE_LOCK:
        if not eclipse_installed():
            raise ApiError("ECLIPSE is not installed. Re-run the installer (it needs Rust to build the server).")
        old = eclipse_load()
        os.makedirs(ECLIPSE_DIR, mode=0o700, exist_ok=True)
        sni = old.get("sni") or "eclipse.local"
        atomic_write(ECLIPSE_PARAMS, f"ECLIPSE_PORT={st['port']}\nECLIPSE_TARGET={st['target']}\nECLIPSE_SNI={sni}\n", 0o600)
        run(["systemctl", "daemon-reload"], timeout=20)
        run(["systemctl", "restart", "ws-eclipse"], timeout=40)
        if ufw_active() and old.get("port") != st["port"]:
            if old.get("port"):
                run(["ufw", "delete", "allow", old["port"] + "/tcp"], timeout=15)
            run(["ufw", "allow", st["port"] + "/tcp"], timeout=15)
        log("ECLIPSE applied: port " + st["port"] + " -> " + st["target"])


def eclipse_save_settings(body):
    eclipse_apply(eclipse_validate(body))


def eclipse_regen_psk():
    with ECLIPSE_LOCK:
        if not eclipse_installed():
            raise ApiError("ECLIPSE is not installed")
        atomic_write(os.path.join(ECLIPSE_DIR, "psk"), secrets.token_urlsafe(18) + "\n", 0o600)
        if unit_active("ws-eclipse"):
            run(["systemctl", "restart", "ws-eclipse"], timeout=40)


def eclipse_overview():
    st = eclipse_load()
    inst = eclipse_installed()
    info = panel_info()
    self_signed = (st["sni"] or "eclipse.local") == "eclipse.local"
    return {"ok": True, "installed": inst, "active": inst and unit_active("ws-eclipse"), "port": st["port"],
            "target": st["target"], "sni": st["sni"] or info["domain"], "self_signed": self_signed,
            "psk": read_text(os.path.join(ECLIPSE_DIR, "psk")).strip() if inst else "",
            "fingerprint": eclipse_fingerprint() if inst and self_signed else "",
            "host": info["host"], "ip": info["ip"]}


# ---- UDP Custom (read-only view of its config)
def udpc_overview():
    try:
        with open(UDPC_CFG) as f:
            c = json.load(f)
    except (OSError, ValueError):
        c = None
    inst = c is not None and os.path.exists("/usr/local/bin/udp-custom-server") and unit_exists("ws-udpcustom")
    c = c or {}
    pw = c.get("passwords") or [""]
    return {"ok": True, "installed": inst, "active": inst and unit_active("ws-udpcustom"), "host": c.get("host", ""),
            "range": c.get("port_range", ""), "listen": str(c.get("listen", "")).lstrip(":"),
            "password": pw[0] if pw else "", "target": c.get("target", "")}


# ---- WireGuard / AmneziaWG clients (through the wg-client / awg-client tools)
def wgc_api(body):
    kind = body.get("kind")
    action = body.get("action")
    w = WGC.get(kind)
    if not w:
        raise ApiError("Unknown protocol")
    if not os.path.exists(w["tool"]) or not unit_exists(w["unit"]):
        return {"ok": True, "installed": False, "label": w["label"], "clients": []}
    name = str(body.get("name", "") or "")
    if action in ("add", "show", "remove") and not CLIENT_NAME_RE.match(name):
        raise ApiError("Client name: 1-32 letters, digits, - or _")
    if action not in ("list", "add", "show", "remove"):
        raise ApiError("Unknown action")
    rc, out = run([w["tool"], action] + ([name] if action != "list" else []), timeout=60)
    if rc != 0:
        raise ApiError(out or "The client tool failed", 400)
    if action in ("add", "show"):
        return {"ok": True, "name": name, "config": out}
    if action == "remove":
        return {"ok": True}
    env = env_file(w["dir"] + "/params.env")
    port = env.get("WG_PORT") or env.get("AWG_PORT") or env.get("EN_PORT") or ""
    return {"ok": True, "installed": True, "label": w["label"], "active": unit_active(w["unit"]), "port": port,
            "host": panel_info()["host"], "clients": [l for l in out.splitlines() if l.strip()]}


def wgc_count(kind):
    w = WGC[kind]
    if not os.path.exists(w["tool"]):
        return 0
    if kind == "ethernova":
        try:
            with open(w["dir"] + "/users.json") as f:
                return len(json.load(f))
        except (OSError, ValueError, TypeError):
            return 0
    try:
        return len([f for f in os.listdir(w["dir"] + "/clients") if f.endswith(".conf")])
    except OSError:
        return 0


# ---- overview: protocols, ports in use, DNS records
def listening_ports():
    rc, out = run(["ss", "-H", "-lntup"], timeout=8)
    res = []
    if rc != 0:
        return res
    for line in out.splitlines():
        parts = line.split()
        if len(parts) < 5:
            continue
        addr, _, port = parts[4].rpartition(":")
        m = re.search(r'users:\(\("([^"]+)"', line)
        res.append({"proto": parts[0][:3], "addr": addr.strip("[]"), "port": port, "proc": m.group(1) if m else ""})
    return res


def _pe(port, proto, label, check=None):
    return {"port": str(port), "proto": proto, "label": label, "check": str(check) if check else ""}


_PS_CACHE = {"t": 0.0, "v": None}


def protocols_status():
    if _PS_CACHE["v"] is not None and time.time() - _PS_CACHE["t"] < 10:
        return _PS_CACHE["v"]
    v = _protocols_status()
    _PS_CACHE["t"], _PS_CACHE["v"] = time.time(), v
    return v


def _protocols_status():
    info = panel_info()
    cur = ports_current()
    out = []

    def add(key, label, installed, active, ports, page, configured=True, detail=""):
        state = "missing" if not installed else ("active" if active else ("off" if configured else "unset"))
        out.append({"key": key, "label": label, "installed": installed, "state": state, "ports": ports, "page": page, "detail": detail})

    ssh_ports = [_pe(SSH_PORT, "tcp", "OpenSSH")]
    if cur.get("ws"):
        ssh_ports.append(_pe(cur["ws"], "tcp", "SSH over WebSocket"))
    if cur.get("wss"):
        ssh_ports.append(_pe(cur["wss"], "tcp", "SSH over WebSocket (TLS)"))
    if info.get("udpgw"):
        ssh_ports.append(_pe(info["udpgw"], "tcp", "UDPGW (local, through the SSH tunnel)", info["udpgw"]))
    add("ssh", "SSH", True, unit_active("ssh") or unit_active("sshd"), ssh_ports, "ssh", detail="Accounts · WS · WSS · TLS")

    xi = xray_load()["inbounds"] if xray_installed() else []
    add("xray", "Xray", xray_installed(), xray_active(),
        [_pe(ib["port"], "tcp", f"Xray {ib['protocol']}/{ib['network']}" + (f" ({ib['remark']})" if ib.get("remark") else "")) for ib in xi],
        "xray", detail="VLESS · VMess · Trojan · Shadowsocks")

    op = ovpn_ports()
    oun = [u for u in OVPN_UNITS.values() if unit_exists(u)]
    ovp = []
    if op.get("udp"):
        ovp.append(_pe(op["udp"], "udp", "OpenVPN UDP"))
    if op.get("tcp"):
        ovp.append(_pe(op["tcp"], "tcp", "OpenVPN TCP"))
    if op.get("relay"):
        ovp.append(_pe(op["relay"], "tcp", "OpenVPN HTTP relay (payload / proxy / WS)"))
    if op.get("tls"):
        ovp.append(_pe(op["tls"], "tcp", "OpenVPN TLS front (SSL / SNI)"))
    add("openvpn", "OpenVPN", bool(oun), any(unit_active(u) for u in oun), ovp, "openvpn", configured=bool(ovp), detail="TCP · UDP · Payload · Proxy · TLS")

    for kind, key in (("wg", "wireguard"), ("awg", "amneziawg")):
        w = WGC[kind]
        env = env_file(w["dir"] + "/params.env")
        port = env.get("WG_PORT") or env.get("AWG_PORT") or ""
        inst = os.path.exists(w["tool"]) and unit_exists(w["unit"]) and bool(port)
        add(key, w["label"], inst, inst and unit_active(w["unit"]), [_pe(port, "udp", w["label"])] if port else [], key,
            detail=("Obfuscated WireGuard" if kind == "awg" else "Fast kernel VPN") + (f" · {wgc_count(kind)} clients" if inst else ""))

    uc = udpc_overview()
    ucp = []
    if uc["installed"]:
        if uc["listen"]:
            ucp.append(_pe(uc["listen"], "udp", "UDP Custom server"))
        if uc["range"]:
            ucp.append(_pe(uc["range"], "udp", "UDP Custom public range (redirected to " + (uc["listen"] or "?") + ")", uc["listen"]))
    add("udpcustom", "UDP Custom", uc["installed"], uc["active"], ucp, "udpcustom", detail="SSH over UDP")

    sd = sdns_load()
    sdp = [_pe(sd["public_port"], "udp", "SlowDNS public (redirected to %d)" % SDNS_INTERNAL, SDNS_INTERNAL)] if sd["domain"] else []
    add("slowdns", "SlowDNS", sdns_installed(), sdns_installed() and unit_active(SDNS_UNIT), sdp, "slowdns", configured=bool(sd["domain"]),
        detail=(sd["domain"] or "Set the nameserver") )

    ss = ss_load()
    ssp = [_pe(ss["public_port"], "udp", "QUICStorm public (redirected to %d)" % SS_INTERNAL, SS_INTERNAL)] if ss["domain"] else []
    add("slipstream", "QUICStorm", ss_installed(), ss_installed() and unit_active(SS_UNIT), ssp, "slipstream", configured=bool(ss["domain"]),
        detail=(ss["domain"] or "Set the nameserver"))
    enw = WGC["ethernova"]
    enenv = env_file(enw["dir"] + "/params.env")
    en_inst = os.path.exists(enw["tool"]) and unit_exists(enw["unit"]) and bool(enenv.get("EN_TCP"))
    enp = []
    if en_inst:
        enp.append(_pe(enenv["EN_TCP"], "tcp", "EtherNova TCP"))
        if enenv.get("EN_UDP", "0") not in ("", "0"):
            enp.append(_pe(enenv["EN_UDP"], "udp", "EtherNova UDP"))
    add("ethernova", "EtherNova", en_inst, en_inst and unit_active(enw["unit"]), enp, "ethernova",
        detail="Fast VPN with user accounts" + (f" · {wgc_count('ethernova')} users" if en_inst else ""))

    ve = env_file("/etc/sshws/eclipse/params.env")
    ve_inst = os.path.exists("/usr/local/bin/eclipse-server") and unit_exists("ws-eclipse") and bool(ve.get("ECLIPSE_PORT"))
    vep = [_pe(ve["ECLIPSE_PORT"], "tcp", "ECLIPSE (forwards to " + ve.get("ECLIPSE_TARGET", "?") + ")")] if ve_inst else []
    add("eclipse", "ECLIPSE", ve_inst, ve_inst and unit_active("ws-eclipse"), vep, "eclipse",
        detail=(ve.get("ECLIPSE_SNI", "") + " · real certificate" if ve.get("ECLIPSE_SNI") and ve.get("ECLIPSE_SNI") != "eclipse.local"
                else "self-signed certificate (pin via eclipse-info)") if ve_inst else "Not installed")
    return out


def settings_overview():
    protos = protocols_status()
    live = listening_ports()
    have = {(l["proto"], l["port"]) for l in live}
    rows, known = [], set()
    conf = CONF or load_conf() or {}
    if conf.get("port"):
        rows.append({"service": "Web panel", "label": "VPN Manager panel (HTTPS)", "port": str(conf["port"]), "proto": "tcp",
                     "listening": ("tcp", str(conf["port"])) in have})
        known.add(("tcp", str(conf["port"])))
    for p in protos:
        for e in p["ports"]:
            chk = e["check"] or e["port"]
            ok = ("-" not in chk) and ((e["proto"], chk) in have)
            if "-" in e["port"] and e["check"]:
                ok = (e["proto"], e["check"]) in have
            rows.append({"service": p["label"], "label": e["label"], "port": e["port"], "proto": e["proto"], "listening": ok})
            known.add((e["proto"], e["port"]))
            known.add((e["proto"], chk))
    seen = set()
    for l in live:
        k = (l["proto"], l["port"])
        if k in known or k in seen or l["addr"] in ("127.0.0.1", "::1", "127.0.0.53", "127.0.0.54"):
            continue
        seen.add(k)
        rows.append({"service": "Other", "label": l["proc"] or "unknown process", "port": l["port"], "proto": l["proto"], "listening": True})
    info = panel_info()
    dns = []
    sd = sdns_load()
    if sd["domain"]:
        dns.append({"label": "SlowDNS (dnstt)", "domain": sd["domain"], "port": sd["public_port"], "records": dns_records(sd["domain"], info["ip"]),
                    "pubkey": sdns_pubkey() if sdns_installed() else ""})
    ss = ss_load()
    if ss["domain"]:
        dns.append({"label": "QUICStorm", "domain": ss["domain"], "port": ss["public_port"], "records": dns_records(ss["domain"], info["ip"]),
                    "fingerprint": ss_fingerprint() if ss_installed() else ""})
    return {"ok": True, "protocols": [{k: v for k, v in p.items() if k != "ports"} for p in protos], "ports": rows, "dns": dns,
            "server": {"host": info["host"], "ip": info["ip"], "domain": info["domain"], "ssh_port": SSH_PORT, "ufw": ufw_active()}}


def report_text():
    s = settings_overview()
    L = ["", "Protocols"]
    for p in s["protocols"]:
        L.append(f"  {p['label']:<12} {p['state']:<10} {p['detail']}")
    L += ["", "Ports", f"  {'PORT':<14}{'PROTO':<7}{'STATE':<16}SERVICE"]
    for r in s["ports"]:
        L.append(f"  {r['port']:<14}{r['proto']:<7}{('listening' if r['listening'] else 'NOT listening'):<16}{r['service']}: {r['label']}")
    for d in s["dns"]:
        L += ["", f"DNS records for {d['label']} (UDP {d['port']})"]
        L += [f"  {r['type']:<3} {r['name']} -> {r['value']}" for r in d["records"]]
    L += ["", f"Server: {s['server']['host']} (IP {s['server']['ip']}), SSH port {s['server']['ssh_port']}", ""]
    return "\n".join(L)


# ---- backup of every protocol (files are stored base64 inside the same JSON as the users)
BACKUP_ITEMS = [(os.path.join(SSHWS_DIR, n), False) for n in
                ("xray.json", "xray-config.json", "xray-usage.json", "ovpn.json", "slowdns.json", "slipstream.json")] + \
               [(os.path.join(SSHWS_DIR, n), True) for n in ("ovpn", "slowdns", "slipstream", "udpcustom", "awg", "wg", "ethernova", "eclipse")] + \
               [("/etc/amnezia/amneziawg/awg0.conf", False), ("/etc/wireguard/wg0.conf", False), ("/opt/ethernova/vpn_server.config", False)]
BACKUP_RESTART = ("ws-xray", "ws-ovpn-udp", "ws-ovpn-tcp", "ws-ovpn-relay", "ws-ovpn-tls", "ws-udpcustom", "ws-awg", "ws-wg", "ws-eclipse")
BACKUP_FILE_MAX = 524288
BACKUP_TOTAL_MAX = 12 * 1024 * 1024


def backup_collect():
    files, total = {}, 0

    def add(path):
        nonlocal total
        try:
            if os.path.islink(path) or not os.path.isfile(path):
                return
            st = os.stat(path)
            if st.st_size > BACKUP_FILE_MAX or total + st.st_size > BACKUP_TOTAL_MAX:
                return
            with open(path, "rb") as f:
                data = f.read()
        except OSError:
            return
        total += len(data)
        files[path] = {"mode": st.st_mode & 0o777, "b64": base64.b64encode(data).decode("ascii")}

    for item, is_dir in BACKUP_ITEMS:
        if not is_dir:
            add(item)
            continue
        for root, dirs, names in os.walk(item):
            dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(root, d))]
            for n in names:
                add(os.path.join(root, n))
    return files


def backup_allowed(path):
    if not isinstance(path, str) or os.path.normpath(path) != path or not path.startswith("/"):
        return False
    return any(path == item or (is_dir and path.startswith(item + "/")) for item, is_dir in BACKUP_ITEMS)


def backup_restore_files(files):
    if not isinstance(files, dict) or len(files) > 5000:
        raise ApiError("The protocol data in this backup is not valid")
    n = 0
    en_stopped = False
    if "/opt/ethernova/vpn_server.config" in files and unit_exists("ws-ethernova"):
        run(["systemctl", "stop", "ws-ethernova"], timeout=40)
        en_stopped = True
    for path, meta in files.items():
        if not backup_allowed(path) or not isinstance(meta, dict):
            continue
        try:
            data = base64.b64decode(str(meta.get("b64", "")), validate=True)
        except Exception:
            continue
        if len(data) > BACKUP_FILE_MAX or os.path.islink(path):
            continue
        mode = meta.get("mode")
        mode = (mode & 0o755) if isinstance(mode, int) and 0 <= mode <= 0o777 else 0o600
        try:
            os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
            tmp = path + ".restore"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "wb") as f:
                f.write(data)
            os.chmod(tmp, mode)
            os.replace(tmp, path)
            n += 1
        except OSError as e:
            log(f"restore: could not write {path}: {e}")
    run(["systemctl", "daemon-reload"], timeout=20)
    if en_stopped:
        run(["systemctl", "start", "ws-ethernova"], timeout=40)
    for fn, ok in ((sdns_apply, sdns_installed), (ss_apply, ss_installed)):
        if ok():
            try:
                fn()
            except ApiError as e:
                log("restore: " + e.message)
    for u in BACKUP_RESTART:
        if unit_exists(u):
            run(["systemctl", "try-restart", u], timeout=60)
    return n


def make_backup():
    with STORE_LOCK:
        users = read_users()
    shadow = shadow_hashes()
    rows = []
    for name, u in users.items():
        up, down, _ = TRACKER.get(name)
        h = shadow.get(name, "")
        if h.startswith("!"):
            h = h[1:]          # a locked account (paused / over its limit): store the normal hash
        ex = EXTRAS.get(name)
        rows.append({
            "username": name, "password_hash": h if HASH_RE.match(h) else "",
            "expires": u["expires"], "max_connections": u["max"], "speed_mbps": u["speed"],
            "up": up, "down": down, "paused": ex["paused"], "quota_bytes": ex["quota"],
        })
    return {
        "app": "ssh-manager", "format": 2, "panel_version": VERSION,
        "created": datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0, tzinfo=None).isoformat() + "Z",
        "users": rows,
        "protocols": backup_collect(),
    }


def restore_backup(body):
    data = body.get("data")
    mode = body.get("mode", "merge")
    if mode not in ("merge", "replace"):
        raise ApiError("mode must be 'merge' or 'replace'")
    if not isinstance(data, dict) or data.get("app") != "ssh-manager" or not isinstance(data.get("users"), list):
        raise ApiError("This is not an SSH Manager backup file")
    if len(data["users"]) > 20000:
        raise ApiError("Backup has too many users")

    entries, seen = [], set()
    for i, r in enumerate(data["users"]):
        if not isinstance(r, dict):
            raise ApiError(f"Entry {i + 1} is not valid")
        name = str(r.get("username", ""))
        if not USERNAME_RE.match(name):
            raise ApiError(f"Entry {i + 1}: invalid username")
        if name in seen:
            raise ApiError(f"Entry {i + 1}: '{name}' appears twice")
        seen.add(name)
        expires = str(r.get("expires", ""))
        if not valid_date(expires):
            raise ApiError(f"'{name}': invalid expiry date")
        try:
            mx, sp = int(r.get("max_connections", 1)), int(r.get("speed_mbps", 0))
            up, down = int(r.get("up", 0)), int(r.get("down", 0))
        except (TypeError, ValueError):
            raise ApiError(f"'{name}': numbers are not valid")
        if not (1 <= mx <= 1000 and 0 <= sp <= 100000 and up >= 0 and down >= 0):
            raise ApiError(f"'{name}': value out of range")
        pw_hash = str(r.get("password_hash", ""))
        if pw_hash.startswith("!"):
            pw_hash = pw_hash[1:]
        paused = r.get("paused", False)
        if not isinstance(paused, bool):
            raise ApiError(f"'{name}': 'paused' must be true or false")
        try:
            quota = int(r.get("quota_bytes", 0))
        except (TypeError, ValueError):
            raise ApiError(f"'{name}': the data limit is not valid")
        if not 0 <= quota <= 10 ** 18:
            raise ApiError(f"'{name}': the data limit is out of range")
        entries.append({"name": name, "expires": expires, "max": mx, "speed": sp, "up": up, "down": down,
                        "paused": paused, "quota": quota,
                        "hash": pw_hash if HASH_RE.match(pw_hash) else ""})

    result = {"created": [], "updated": [], "skipped": [], "deleted": [], "no_password": []}
    with STORE_LOCK:
        users = read_users()
        speed_touched = False
        for e in entries:
            name = e["name"]
            if name not in users and system_user_exists(name):
                result["skipped"].append(f"{name} (a different system account with this name exists)")
                continue
            if name in users:
                if e["hash"]:
                    run(["usermod", "-p", e["hash"], name])
                rc, out = run(["usermod", "-e", e["expires"], name])
                if rc != 0 and not system_user_exists(name):
                    sys_add_user(name, e["expires"], pw_hash=e["hash"] or None)
                if users[name]["speed"] > 0:
                    speed_touched = True
                result["updated"].append(name)
            else:
                try:
                    sys_add_user(name, e["expires"], pw_hash=e["hash"] or None)
                except ApiError as err:
                    result["skipped"].append(f"{name} ({err.message})")
                    continue
                result["created"].append(name)
            if not e["hash"]:
                result["no_password"].append(name)
            users[name] = {"expires": e["expires"], "max": e["max"], "speed": e["speed"]}
            if e["speed"] > 0:
                speed_touched = True
            set_maxlogins(name, e["max"])
            TRACKER.set_totals(name, e["up"], e["down"])
            EXTRAS.set(name, paused=e["paused"], quota=e["quota"])
            sync_lock(name)
        if mode == "replace":
            for name in [n for n in users if n not in seen]:
                if users[name]["speed"] > 0:
                    speed_touched = True
                sys_delete_user(name)
                del users[name]
                set_maxlogins(name, 0)
                TRACKER.forget(name)
                EXTRAS.forget(name)
                result["deleted"].append(name)
        write_users(users)
    TRACKER.save()
    if speed_touched:
        apply_limits()
    if body.get("protocols", True) and isinstance(data.get("protocols"), dict):
        result["protocol_files"] = backup_restore_files(data["protocols"])
    result["ok"] = True
    return result


def change_credentials(conf, body):
    current = str(body.get("current_password", ""))
    if not verify_login(conf, conf["username"], current):
        raise ApiError("Current password is wrong", 403)
    new_user = str(body.get("username", "")).strip() or conf["username"]
    if not re.match(r"^[A-Za-z0-9_.-]{3,32}$", new_user):
        raise ApiError("Login name must be 3-32 characters (letters, digits, . _ -)")
    new_pw = body.get("new_password", "")
    updated = dict(conf)
    updated["username"] = new_user
    if new_pw:
        if not isinstance(new_pw, str) or len(new_pw) < 8 or len(new_pw) > 128:
            raise ApiError("New password must be 8-128 characters")
        updated.update(make_hash(new_pw))
    save_conf(updated)
    return updated


# ------------------------------------------------------------------ OpenVPN (native openvpn + PAM, same accounts as SSH)
OVPN_DIR = os.path.join(SSHWS_DIR, "ovpn")
OVPN_STORE = os.path.join(SSHWS_DIR, "ovpn.json")
OVPN_PORT_KEYS = ("udp", "tcp", "relay", "tls")
OVPN_LABELS = {"udp": "OpenVPN UDP", "tcp": "OpenVPN TCP", "relay": "HTTP relay (payload / proxy / WebSocket)",
               "tls": "TLS front (SSL / TLS proxy / Secure WebSocket / SNI)"}
OVPN_INT_TCP = 10195          # OpenVPN TCP daemon when it is only reached through the relay
OVPN_INT_RELAY = 10194        # relay <- TLS front
OVPN_NETS = {"udp": "10.8.0.0", "tcp": "10.9.0.0"}
OVPN_SOCK = {"udp": "/run/ws-ovpn-udp.sock", "tcp": "/run/ws-ovpn-tcp.sock"}
OVPN_UNITS = {"udp": "ws-ovpn-udp", "tcp": "ws-ovpn-tcp", "relay": "ws-ovpn-relay", "tls": "ws-ovpn-tls"}
OVPN_LOCK = threading.RLock()
OVPN_LIVE = {"sessions": [], "online": {}}
OVPN_SEEN = {}


def ovpn_installed():
    return os.path.exists("/etc/systemd/system/ws-ovpn-tcp.service") and os.path.exists(os.path.join(OVPN_DIR, "ca.crt"))


def ovpn_load():
    try:
        with open(OVPN_STORE) as f:
            d = json.load(f)
    except (OSError, ValueError):
        d = {}
    ports = d.get("ports") if isinstance(d.get("ports"), dict) else {}
    return {"ports": {k: str(ports.get(k, "") or "") for k in OVPN_PORT_KEYS},
            "sni": [s for s in d.get("sni", []) if isinstance(s, dict) and HOST_RE.match(str(s.get("name", "")))],
            "dns": [x for x in d.get("dns", ["1.1.1.1", "8.8.8.8"]) if re.match(r"^[0-9.]{7,15}$", str(x))] or ["1.1.1.1", "8.8.8.8"]}


def ovpn_save(st):
    atomic_write(OVPN_STORE, json.dumps(st, indent=2), 0o600)


def ovpn_ports():
    return {k: v for k, v in ovpn_load()["ports"].items() if v}


def ovpn_plugin():
    for base in ("/usr/lib/openvpn", "/usr/lib/x86_64-linux-gnu/openvpn", "/usr/lib/aarch64-linux-gnu/openvpn", "/usr/lib64/openvpn"):
        for root, _d, files in os.walk(base):
            if "openvpn-plugin-auth-pam.so" in files:
                return os.path.join(root, "openvpn-plugin-auth-pam.so")
    return None


def ovpn_group():
    import grp
    for g in ("nogroup", "nobody"):
        try:
            grp.getgrnam(g)
            return g
        except KeyError:
            pass
    return "nobody"


def ovpn_setup_pki():
    """Creates the CA, the server certificate and the tls-crypt key once. Re-running keeps them."""
    os.makedirs(os.path.join(OVPN_DIR, "sni"), mode=0o700, exist_ok=True)
    os.chmod(OVPN_DIR, 0o700)
    p = lambda n: os.path.join(OVPN_DIR, n)
    if not os.path.exists(p("ca.crt")):
        for cmd in (
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "3650", "-subj", "/CN=VPN-CA",
             "-keyout", p("ca.key"), "-out", p("ca.crt")],
            ["openssl", "req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=vpn-server", "-keyout", p("server.key"), "-out", p("server.csr")],
        ):
            rc, out = run(cmd, timeout=120)
            if rc != 0:
                raise ApiError("openssl failed: " + out, 500)
        ext = "basicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\nkeyUsage=digitalSignature,keyEncipherment\n"
        atomic_write(p("ext.cnf"), ext, 0o600)
        rc, out = run(["openssl", "x509", "-req", "-in", p("server.csr"), "-CA", p("ca.crt"), "-CAkey", p("ca.key"),
                       "-CAcreateserial", "-days", "3650", "-extfile", p("ext.cnf"), "-out", p("server.crt")], timeout=60)
        if rc != 0:
            raise ApiError("openssl failed: " + out, 500)
    if not os.path.exists(p("tc.key")):
        rc, out = run(["openvpn", "--genkey", "tls-crypt", p("tc.key")], timeout=30)
        if rc != 0:
            rc, out = run(["openvpn", "--genkey", "--secret", p("tc.key")], timeout=30)
        if rc != 0:
            raise ApiError("could not create the tls-crypt key: " + out, 500)
    for n in ("ca.key", "server.key", "tc.key"):
        os.chmod(p(n), 0o600)
    # the daemons run as nobody and re-read nothing after start, but persist-key needs them readable at start (root)


def ovpn_conf(proto, st):
    p = lambda n: os.path.join(OVPN_DIR, n)
    ports = st["ports"]
    if proto == "udp":
        port, local, kind = ports["udp"], "0.0.0.0", "udp"
    else:
        public = ports["tcp"]
        port, local, kind = (public, "0.0.0.0", "tcp-server") if public else (str(OVPN_INT_TCP), "127.0.0.1", "tcp-server")
    lines = [
        f"port {port}", f"proto {kind}", f"local {local}", "dev tun", f"server {OVPN_NETS[proto]} 255.255.255.0", "topology subnet",
        f"ca {p('ca.crt')}", f"cert {p('server.crt')}", f"key {p('server.key')}", "dh none", f"tls-crypt {p('tc.key')}",
        "tls-version-min 1.2", "verify-client-cert none", "username-as-common-name", "duplicate-cn",
        f"plugin {ovpn_plugin()} ws-ovpn", "cipher AES-256-GCM", "ncp-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305", "auth SHA256",
        "keepalive 10 60", "reneg-sec 0", "max-clients 1000",
        'push "redirect-gateway def1 bypass-dhcp"',
    ] + [f'push "dhcp-option DNS {d}"' for d in st["dns"]] + [
        "user nobody", f"group {ovpn_group()}", "persist-key", "persist-tun", f"management {OVPN_SOCK[proto]} unix", "verb 3",
    ]
    lines += ["explicit-exit-notify 1"] if proto == "udp" else ["tcp-nodelay"]
    return "\n".join(lines) + "\n"


def ovpn_stunnel(st):
    pem = PEM_FILE
    out = ["foreground = yes", "client = no", "socket = a:SO_REUSEADDR=1", "socket = l:TCP_NODELAY=1", "socket = r:TCP_NODELAY=1", "",
           "[ovpn-tls]", f"accept = {st['ports']['tls'] or 443}", f"connect = 127.0.0.1:{OVPN_INT_RELAY}", f"cert = {pem}"]
    for i, s in enumerate(st["sni"]):
        out += ["", f"[ovpn-sni-{i}]", f"sni = ovpn-tls:{s['name']}", f"connect = 127.0.0.1:{OVPN_INT_RELAY}",
                f"cert = {os.path.join(OVPN_DIR, 'sni', s['file'])}"]
    return "\n".join(out) + "\n"


def ovpn_ufw(old, new):
    if not ufw_active():
        return
    spec = lambda d: {(v, "udp" if k == "udp" else "tcp") for k, v in d.items() if v}
    o, n = spec(old), spec(new)
    for v, pr in o - n:
        run(["ufw", "delete", "allow", f"{v}/{pr}"], timeout=15)
    for v, pr in n - o:
        run(["ufw", "allow", f"{v}/{pr}"], timeout=15)


def ovpn_apply(st=None, old_ports=None):
    with OVPN_LOCK:
        if not ovpn_installed():
            raise ApiError("OpenVPN is not installed. Re-run the installer.")
        cur = ovpn_load()
        st = st or cur
        p = lambda n: os.path.join(OVPN_DIR, n)
        ports = st["ports"]
        if not ovpn_plugin():
            raise ApiError("The OpenVPN PAM plugin was not found (apt install openvpn).", 500)
        want_tcp = bool(ports["tcp"] or ports["relay"] or ports["tls"])
        want_relay = bool(ports["relay"] or ports["tls"])
        atomic_write(p("udp.conf"), ovpn_conf("udp", st), 0o600)
        atomic_write(p("tcp.conf"), ovpn_conf("tcp", st), 0o600)
        atomic_write(p("relay.env"), f"OVPN_RELAY_PORT={ports['relay'] or 0}\nOVPN_RELAY_INTERNAL={OVPN_INT_RELAY}\n"
                     f"OVPN_TCP_PORT={ports['tcp'] or OVPN_INT_TCP}\n", 0o644)
        atomic_write(p("stunnel.conf"), ovpn_stunnel(st), 0o600)
        ovpn_save(st)
        run(["systemctl", "daemon-reload"], timeout=20)
        plan = (("tcp", want_tcp), ("relay", want_relay), ("tls", bool(ports["tls"])), ("udp", bool(ports["udp"])))
        for key, on in plan:
            unit = OVPN_UNITS[key]
            if on:
                run(["systemctl", "enable", unit], timeout=20)
                run(["systemctl", "restart", unit], timeout=40)
            else:
                run(["systemctl", "disable", "--now", unit], timeout=30)
        if any(ports.values()):
            run(["systemctl", "enable", "--now", "ws-ovpn-nat"], timeout=30)
            run(["systemctl", "restart", "ws-ovpn-nat"], timeout=30)
        else:
            run(["systemctl", "disable", "--now", "ws-ovpn-nat"], timeout=30)
        ovpn_ufw({k: v for k, v in (old_ports if old_ports is not None else cur["ports"]).items()}, ports)
        log("openvpn applied: " + ", ".join(f"{k}={v or 'off'}" for k, v in ports.items()))


def ovpn_validate(body):
    conf = CONF or load_conf() or {}
    new = {}
    for k in OVPN_PORT_KEYS:
        raw = str(body.get(k, "") or "").strip()
        if not raw:
            new[k] = ""
            continue
        if not raw.isdigit() or not 1 <= int(raw) <= 65535:
            raise ApiError(f"{OVPN_LABELS[k]} port must be a number from 1 to 65535")
        new[k] = str(int(raw))
    tcp_like = [new[k] for k in ("tcp", "relay", "tls") if new[k]]
    if len(tcp_like) != len(set(tcp_like)):
        raise ApiError("TCP, relay and TLS each need their own port")
    if new["tls"] and not os.path.exists(PEM_FILE):
        raise ApiError("No TLS certificate was found. Re-run the installer to create one.")
    reserved = {str(conf.get("port", "")): "the panel", str(SSH_PORT): "OpenSSH", str(INTERNAL_WS): "the internal WebSocket link",
                str(XRAY_API_PORT): "the Xray API", str(OVPN_INT_TCP): "the internal OpenVPN link", str(OVPN_INT_RELAY): "the internal relay link",
                str(UDPGW_DEFAULT): "UDPGW"}
    for k, v in ports_current().items():
        if v:
            reserved[v] = PORT_LABELS[k]
    for ib in xray_load()["inbounds"]:
        reserved[str(ib["port"])] = "an Xray inbound"
    owned = ovpn_ports()
    for k, v in new.items():
        if not v:
            continue
        tcp = k != "udp"
        if tcp and v in reserved:
            raise ApiError(f"Port {v} is used by {reserved[v]}")
        if tcp and owned.get(k) != v and not port_bindable(int(v)):
            raise ApiError(f"Port {v} is already in use by another service")
        if not tcp and owned.get(k) != v:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
                try:
                    s.bind(("0.0.0.0", int(v)))
                except OSError:
                    raise ApiError(f"UDP port {v} is already in use by another service")
    return new


def ovpn_set_ports(body):
    with OVPN_LOCK:
        st = ovpn_load()
        old = dict(st["ports"])
        st["ports"] = ovpn_validate(body)
        ovpn_apply(st, old)


def ovpn_add_sni(body):
    name = str(body.get("name", "")).strip().lower()
    if not name or not re.match(r"^([a-z0-9*]([a-z0-9-]*[a-z0-9])?\.)*[a-z0-9]([a-z0-9-]*[a-z0-9])?$", name) or len(name) > 200:
        raise ApiError("Enter a valid server name, for example cdn.example.com")
    with OVPN_LOCK:
        st = ovpn_load()
        if any(s["name"] == name for s in st["sni"]):
            raise ApiError("That server name is already configured")
        fname = re.sub(r"[^a-z0-9.-]", "_", name) + ".pem"
        path = os.path.join(OVPN_DIR, "sni", fname)
        cert, key = str(body.get("cert", "")).strip(), str(body.get("key", "")).strip()
        if cert or key:
            if "BEGIN CERTIFICATE" not in cert or "PRIVATE KEY" not in key or len(cert) > 60000 or len(key) > 20000:
                raise ApiError("Paste both the certificate (full chain) and the private key in PEM format")
            atomic_write(path, key + "\n" + cert + "\n", 0o600)
            rc, out = run(["openssl", "x509", "-noout", "-in", path], timeout=10)
            if rc != 0:
                os.remove(path)
                raise ApiError("That certificate could not be read")
            source = "uploaded"
        else:
            tk, tc = path + ".key", path + ".crt"
            rc, out = run(["openssl", "req", "-new", "-x509", "-days", "3650", "-nodes", "-subj", f"/CN={name}",
                           "-addext", f"subjectAltName=DNS:{name}", "-keyout", tk, "-out", tc], timeout=60)
            if rc != 0:
                raise ApiError("Could not create a certificate: " + out, 500)
            atomic_write(path, read_text(tk) + "\n" + read_text(tc) + "\n", 0o600)
            os.remove(tk)
            os.remove(tc)
            source = "self-signed"
        st["sni"].append({"name": name, "file": fname, "source": source})
        ovpn_save(st)
        if st["ports"]["tls"]:
            ovpn_apply(st)


def ovpn_delete_sni(body):
    name = str(body.get("name", "")).strip().lower()
    with OVPN_LOCK:
        st = ovpn_load()
        gone = [s for s in st["sni"] if s["name"] == name]
        if not gone:
            raise ApiError("Unknown server name", 404)
        st["sni"] = [s for s in st["sni"] if s["name"] != name]
        for s in gone:
            try:
                os.remove(os.path.join(OVPN_DIR, "sni", s.get("file", "")))
            except OSError:
                pass
        ovpn_save(st)
        if st["ports"]["tls"]:
            ovpn_apply(st)


OVPN_METHODS = [
    ("tcp", "OpenVPN TCP", "tcp", "Standard OpenVPN TCP server."),
    ("udp", "OpenVPN UDP", "udp", "Standard OpenVPN UDP server."),
    ("payload", "OpenVPN + Payload", "relay", "Client app sends the payload to the relay port; the relay answers and tunnels to OpenVPN."),
    ("http_proxy", "OpenVPN + HTTP Proxy", "relay", "Use the relay as the HTTP proxy (CONNECT). Only OpenVPN is reachable through it."),
    ("tls_proxy", "OpenVPN + TLS Proxy", "tls", "HTTP proxy / payload inside TLS."),
    ("ssl", "OpenVPN + TLS/SSL", "tls", "TLS wrapper (stunnel). Raw OpenVPN inside TLS."),
    ("ws", "OpenVPN + WebSocket", "relay", "WebSocket-to-TCP bridge (HTTP Upgrade, plain or framed)."),
    ("wss", "OpenVPN + Secure WebSocket", "tls", "WebSocket-to-TCP bridge inside TLS."),
    ("smart", "OpenVPN + Smart Payload", "relay", "Payload-aware relay: extra requests and padding before OpenVPN are dropped."),
    ("sni", "Custom SNI", "tls", "TLS front with a certificate per server name; set the same name as SNI in the app."),
]


def ovpn_payload(mid, host):
    crlf = "[crlf]"
    if mid in ("ws", "wss"):
        return f"GET / HTTP/1.1{crlf}Host: {host}{crlf}Upgrade: websocket{crlf}Connection: Upgrade{crlf}{crlf}"
    if mid == "smart":
        return f"GET / HTTP/1.1{crlf}Host: {host}{crlf}Upgrade: websocket{crlf}{crlf}[split]GET / HTTP/1.1{crlf}Host: {host}{crlf}{crlf}"
    if mid in ("payload", "tls_proxy"):
        return f"GET / HTTP/1.1{crlf}Host: {host}{crlf}Connection: Keep-Alive{crlf}{crlf}"
    if mid == "http_proxy":
        return f"CONNECT {host}:443 HTTP/1.1{crlf}Host: {host}{crlf}{crlf}"
    return ""


def ovpn_overview():
    installed = ovpn_installed()
    st = ovpn_load()
    info = panel_info()
    host = info["host"]
    active = {k: bool(st["ports"][k]) and run(["systemctl", "is-active", OVPN_UNITS[k]], timeout=5)[1] == "active" for k in OVPN_PORT_KEYS}
    methods = []
    for mid, title, pk, desc in OVPN_METHODS:
        port = st["ports"].get(pk, "")
        methods.append({"id": mid, "title": title, "desc": desc, "port": port, "on": bool(port) and active[pk],
                        "payload": ovpn_payload(mid, host), "tls": pk == "tls",
                        "sni": [s["name"] for s in st["sni"]] if mid == "sni" else ([host] if pk == "tls" and host else [])})
    return {"ok": True, "installed": installed, "host": host, "ports": st["ports"], "active": active, "labels": OVPN_LABELS,
            "methods": methods, "sni": [{"name": s["name"], "source": s.get("source", "")} for s in st["sni"]], "dns": st["dns"],
            "sessions": OVPN_LIVE["sessions"], "plugin": bool(ovpn_plugin()), "has_cert": os.path.exists(PEM_FILE)}


def ovpn_profile(mid):
    st = ovpn_load()
    host = panel_info()["host"]
    meta = next((m for m in OVPN_METHODS if m[0] == mid), None)
    if not meta or not ovpn_installed():
        raise ApiError("Unknown connection method", 404)
    port = st["ports"].get(meta[2], "")
    if not port:
        raise ApiError(f"{meta[1]} is off. Choose a port first.")
    proto = "udp" if mid == "udp" else "tcp"
    lines = ["client", "dev tun", f"proto {proto}", f"remote {host} {port}", "nobind", "resolv-retry infinite", "persist-key", "persist-tun",
             "auth-user-pass", "setenv CLIENT_CERT 0", "remote-cert-tls server", "cipher AES-256-GCM", "auth SHA256", "reneg-sec 0",
             "verb 3"]
    if proto == "udp":
        lines.append("explicit-exit-notify 1")
    if mid == "http_proxy":
        lines.append(f"http-proxy {host} {port}")
    if mid in ("payload", "http_proxy", "tls_proxy", "ws", "wss", "smart"):
        lines.append("# Payload for the app (HTTP Injector / HTTP Custom style): " + ovpn_payload(mid, host))
    if meta[2] == "tls":
        lines.append("# SNI for the app: " + ", ".join(s["name"] for s in st["sni"]) if mid == "sni" and st["sni"] else f"# SNI for the app: {host}")
    body = "\n".join(lines) + "\n"
    body += "<ca>\n" + read_text(os.path.join(OVPN_DIR, "ca.crt")) + "\n</ca>\n"
    body += "<tls-crypt>\n" + read_text(os.path.join(OVPN_DIR, "tc.key")) + "\n</tls-crypt>\n"
    return {"ok": True, "filename": f"{mid}-{host}.ovpn", "text": body}


def ovpn_mgmt(proto, cmds, wait_end):
    """Talk to one daemon's management socket. Returns the output of the last command."""
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(3)
    try:
        s.connect(OVPN_SOCK[proto])
        buf = b""
        out = ""
        for c in cmds:
            s.sendall(c.encode() + b"\n")
            buf = b""
            while True:
                chunk = s.recv(65536)
                if not chunk:
                    break
                buf += chunk
                text = buf.decode(errors="replace")
                if (wait_end and "\nEND" in text) or re.search(r"^(SUCCESS|ERROR):", text, re.M):
                    break
            out = buf.decode(errors="replace")
        s.sendall(b"quit\n")
        return out
    finally:
        s.close()


def ovpn_tick():
    """Every few seconds: read sessions, add their traffic to the users' totals, drop sessions that must not continue."""
    if not ovpn_installed():
        return
    sessions, online = [], collections.Counter()
    users = read_users()
    for proto in ("udp", "tcp"):
        if not os.path.exists(OVPN_SOCK[proto]):
            continue
        try:
            text = ovpn_mgmt(proto, ["status 2"], True)
        except OSError:
            continue
        for line in text.splitlines():
            f = line.split(",")
            if len(f) < 12 or f[0] != "CLIENT_LIST":
                continue
            name, real, rx, tx, since, cid = f[1], f[2], int(f[5] or 0), int(f[6] or 0), int(f[8] or 0), f[10]
            if name not in users:
                try:
                    ovpn_mgmt(proto, [f"client-kill {cid}"], False)
                except OSError:
                    pass
                continue
            key = (proto, cid, since)
            prev = OVPN_SEEN.get(key)
            d_rx, d_tx = ((rx, tx) if OVPN_LIVE.get("init") else (0, 0)) if prev is None else (max(0, rx - prev[0]), max(0, tx - prev[1]))
            OVPN_SEEN[key] = (rx, tx)
            if d_rx or d_tx:
                with TRACKER.lock:
                    t = TRACKER.totals.setdefault(name, {"up": 0, "down": 0})
                    t["up"] += d_rx
                    t["down"] += d_tx
                    TRACKER.dirty = True
            online[name] += 1
            sessions.append({"user": name, "ip": real.rsplit(":", 1)[0], "proto": proto, "since": since, "rx": rx, "tx": tx, "cid": cid})
    live = {(s["proto"], s["cid"], s["since"]) for s in sessions}
    for k in [k for k in OVPN_SEEN if k not in live]:
        del OVPN_SEEN[k]
    # blocked (paused / over quota) users and users over their connection limit
    by_user = collections.defaultdict(list)
    for s in sessions:
        by_user[s["user"]].append(s)
    for name, ss in by_user.items():
        victims = []
        if blocked_reason(name):
            victims = ss
        elif len(ss) > users[name]["max"]:
            victims = sorted(ss, key=lambda s: s["since"], reverse=True)[:len(ss) - users[name]["max"]]
        for s in victims:
            try:
                ovpn_mgmt(s["proto"], [f"client-kill {s['cid']}"], False)
            except OSError:
                pass
    OVPN_LIVE["init"] = True
    OVPN_LIVE["sessions"] = sessions
    OVPN_LIVE["online"] = dict(online)


# ------------------------------------------------------------------ SlowDNS (dnstt: DoH / DoT / UDP resolvers, Noise public key)
SDNS_DIR = os.path.join(SSHWS_DIR, "slowdns")
SDNS_STORE = os.path.join(SSHWS_DIR, "slowdns.json")
SDNS_BIN = "/usr/local/bin/dnstt-server"
SDNS_UNIT = "ws-slowdns"
SDNS_INTERNAL = 5300           # dnstt listens here; the public DNS port is redirected to it
SDNS_LOCK = threading.RLock()
SDNS_DOMAIN_RE = re.compile(r"^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")


def sdns_installed():
    return os.path.exists(SDNS_BIN) and os.path.exists(f"/etc/systemd/system/{SDNS_UNIT}.service")


def sdns_load():
    try:
        with open(SDNS_STORE) as f:
            d = json.load(f)
    except (OSError, ValueError):
        d = {}
    if not isinstance(d, dict):
        d = {}
    return {"domain": str(d.get("domain", "") or ""), "engine": d.get("engine") if d.get("engine") in ("ssh", "xray") else "ssh",
            "xray_port": str(d.get("xray_port", "") or ""), "public_port": str(d.get("public_port", "") or "53"),
            "mtu": str(d.get("mtu", "") or "1232")}


def sdns_save(st):
    atomic_write(SDNS_STORE, json.dumps(st, indent=2), 0o600)


def sdns_pubkey():
    return read_text(os.path.join(SDNS_DIR, "server.pub"))


def sdns_genkey(force=False):
    os.makedirs(SDNS_DIR, exist_ok=True)
    priv, pub = os.path.join(SDNS_DIR, "server.key"), os.path.join(SDNS_DIR, "server.pub")
    if not force and os.path.exists(priv) and os.path.exists(pub):
        return
    for p in (priv, pub):
        if os.path.exists(p):
            os.remove(p)
    rc, out = run([SDNS_BIN, "-gen-key", "-privkey-file", priv, "-pubkey-file", pub], timeout=20)
    if rc != 0 or not os.path.exists(pub):
        raise ApiError("Could not create the SlowDNS key pair: " + out, 500)
    os.chmod(priv, 0o600)
    os.chmod(pub, 0o644)


def sdns_target(st):
    return f"127.0.0.1:{SSH_PORT if st['engine'] == 'ssh' else st['xray_port']}"


def sdns_validate(body):
    domain = str(body.get("domain", "") or "").strip().lower().strip(".")
    engine = str(body.get("engine", "ssh"))
    if engine not in ("ssh", "xray"):
        raise ApiError("Engine must be SSH or Xray")
    if domain and not SDNS_DOMAIN_RE.match(domain):
        raise ApiError("Enter the nameserver, for example ns.coldplay.com")
    try:
        mtu = int(body.get("mtu") or 1232)
        public = int(body.get("public_port") or 53)
    except (TypeError, ValueError):
        raise ApiError("Port and MTU must be numbers")
    if not 512 <= mtu <= 1400:
        raise ApiError("MTU must be between 512 and 1400")
    if not 1 <= public <= 65535 or public == SDNS_INTERNAL:
        raise ApiError("Public UDP port must be from 1 to 65535 (not %d)" % SDNS_INTERNAL)
    if str(public) == ovpn_ports().get("udp"):
        raise ApiError(f"UDP port {public} is used by OpenVPN UDP")
    sst = ss_load()
    if sst["domain"] and domain and str(public) == sst["public_port"]:
        raise ApiError(f"UDP port {public} is used by QUICStorm. Only one DNS tunnel can own port 53 on one IP address: give one of them another port.")
    xp = ""
    if engine == "xray":
        xp = str(body.get("xray_port", "") or "").strip()
        ports = {str(ib["port"]): ib for ib in xray_load()["inbounds"]}
        if xp not in ports:
            raise ApiError("Choose one of your Xray inbounds (create it in Xray Manager first)")
    return {"domain": domain, "engine": engine, "xray_port": xp, "public_port": str(public), "mtu": str(mtu)}


def sdns_apply(st=None, old=None):
    with SDNS_LOCK:
        if not sdns_installed():
            raise ApiError("SlowDNS is not installed. Re-run the installer (needs Go to build dnstt).")
        cur = sdns_load()
        st = st or cur
        old = old or cur
        sdns_genkey()
        atomic_write(os.path.join(SDNS_DIR, "slowdns.env"),
                     f"SDNS_DOMAIN={st['domain'] or 'unset.invalid'}\nSDNS_TARGET={sdns_target(st)}\nSDNS_MTU={st['mtu']}\n", 0o644)
        atomic_write(os.path.join(SDNS_DIR, "nat.env"), f"PUBLIC_PORT={st['public_port']}\nINTERNAL_PORT={SDNS_INTERNAL}\n", 0o644)
        sdns_save(st)
        run(["systemctl", "daemon-reload"], timeout=20)
        if st["domain"]:
            run(["systemctl", "enable", SDNS_UNIT], timeout=20)
            run(["systemctl", "restart", SDNS_UNIT], timeout=40)
        else:
            run(["systemctl", "disable", "--now", SDNS_UNIT], timeout=30)
        if ufw_active():
            if old["domain"] and (not st["domain"] or old["public_port"] != st["public_port"]):
                run(["ufw", "delete", "allow", old["public_port"] + "/udp"], timeout=15)
            if st["domain"]:
                run(["ufw", "allow", st["public_port"] + "/udp"], timeout=15)
                run(["ufw", "allow", f"{SDNS_INTERNAL}/udp"], timeout=15)
            elif old["domain"]:
                run(["ufw", "delete", "allow", f"{SDNS_INTERNAL}/udp"], timeout=15)
        log("slowdns applied: " + (st["domain"] or "off"))


def sdns_save_settings(body):
    with SDNS_LOCK:
        old = sdns_load()
        sdns_apply(sdns_validate(body), old)


def sdns_regen():
    with SDNS_LOCK:
        if not sdns_installed():
            raise ApiError("SlowDNS is not installed.")
        sdns_genkey(force=True)
        if sdns_load()["domain"]:
            run(["systemctl", "restart", SDNS_UNIT], timeout=40)


def sdns_overview():
    st = sdns_load()
    inst = sdns_installed()
    info = panel_info()
    return {"ok": True, "installed": inst, **st, "enabled": bool(st["domain"]),
            "active": inst and run(["systemctl", "is-active", SDNS_UNIT], timeout=5)[1] == "active",
            "pubkey": sdns_pubkey() if inst else "", "host": info["host"], "ip": info["ip"], "ssh_port": SSH_PORT,
            "inbounds": [{"port": ib["port"], "remark": ib.get("remark", ""), "protocol": ib["protocol"], "network": ib["network"]}
                         for ib in xray_load()["inbounds"]]}


# --------------------------------------------------------------------------- HTTP

CONF = load_conf() or {}
TLS_ON = False
CONTENT_TYPES = {".html": "text/html; charset=utf-8", ".js": "application/javascript; charset=utf-8",
                 ".css": "text/css; charset=utf-8"}


class Handler(BaseHTTPRequestHandler):
    server_version = "SSHManager"
    sys_version = ""
    timeout = 20

    def setup(self):
        if isinstance(self.request, ssl.SSLSocket):
            self.request.settimeout(15)
            self.request.do_handshake()
        super().setup()

    def log_message(self, *args):
        pass

    # -- helpers
    def security_headers(self):
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy",
                         "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; "
                         "script-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'")
        if TLS_ON:
            self.send_header("Strict-Transport-Security", "max-age=31536000")

    def reply(self, status, body, ctype, extra=None, cache="no-store"):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", cache)
        self.security_headers()
        for k, v in (extra or []):
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def json_reply(self, obj, status=200, extra=None):
        self.reply(status, json.dumps(obj).encode(), "application/json", extra)

    def fail(self, message, status=400):
        self.json_reply({"ok": False, "error": message}, status)

    def session(self):
        cookie = self.headers.get("Cookie", "")
        for part in cookie.split(";"):
            k, _, v = part.strip().partition("=")
            if k == "sshm":
                return v, SESSIONS.get(v)
        return None, None

    def read_json(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            raise ApiError("Bad request")
        if length < 0 or length > MAX_BODY:
            raise ApiError("Request is too large", 413)
        raw = self.rfile.read(length) if length else b"{}"
        try:
            data = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            raise ApiError("Request body is not valid JSON")
        if not isinstance(data, dict):
            raise ApiError("Request body must be a JSON object")
        return data

    def same_origin(self):
        origin = self.headers.get("Origin")
        if not origin:
            return True
        host = self.headers.get("Host", "")
        return origin.split("://", 1)[-1] == host

    # -- dispatch
    def do_GET(self):
        self.dispatch("GET")

    def do_HEAD(self):
        self.dispatch("GET")

    def do_POST(self):
        self.dispatch("POST")

    def dispatch(self, method):
        global CONF
        try:
            base = "/" + CONF["path"]
            path = self.path.split("?", 1)[0]
            if path == base:
                self.send_response(301)
                self.send_header("Location", base + "/")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            if not path.startswith(base + "/"):
                self.reply(404, b"404 page not found\n", "text/plain; charset=utf-8")
                return
            rel = path[len(base):]
            if method == "GET" and not rel.startswith("/api/"):
                return self.static(rel)
            if not rel.startswith("/api/"):
                return self.fail("Not found", 404)
            self.api(method, rel[4:])
        except ApiError as e:
            self.fail(e.message, e.status)
        except (BrokenPipeError, ConnectionResetError, ssl.SSLError, socket.timeout):
            pass
        except Exception as e:
            log(f"error handling {self.path}: {e!r}")
            try:
                self.fail("Internal error", 500)
            except OSError:
                pass

    def static(self, rel):
        files = {"/": "index.html", "/index.html": "index.html",
                 "/static/app.js": "app.js", "/static/app.css": "app.css"}
        name = files.get(rel)
        if not name:
            return self.reply(404, b"404 page not found\n", "text/plain; charset=utf-8")
        try:
            with open(os.path.join(WEB_DIR, name), "rb") as f:
                body = f.read()
        except OSError:
            return self.reply(500, b"panel files are missing\n", "text/plain; charset=utf-8")
        ctype = CONTENT_TYPES[os.path.splitext(name)[1]]
        self.reply(200, body, ctype, cache="no-cache" if name == "index.html" else "max-age=300")

    def api(self, method, rel):
        global CONF
        ip = self.client_address[0]

        if method == "POST" and rel == "/login":
            CONF = load_conf() or CONF
            if SESSIONS.locked(ip):
                return self.fail("Too many attempts. Try again in a few minutes.", 429)
            body = self.read_json()
            if verify_login(CONF, str(body.get("username", "")), str(body.get("password", ""))):
                SESSIONS.ok(ip)
                token, csrf = SESSIONS.create()
                cookie = f"sshm={token}; Path=/{CONF['path']}/; HttpOnly; SameSite=Strict; Max-Age={SESSION_TTL}"
                if TLS_ON:
                    cookie += "; Secure"
                log(f"login from {ip}")
                return self.json_reply({"ok": True, "csrf": csrf}, extra=[("Set-Cookie", cookie)])
            SESSIONS.failed(ip)
            log(f"failed login from {ip}")
            time.sleep(0.5)
            return self.fail("Wrong username or password", 401)

        token, sess = self.session()
        if rel == "/me":
            if not sess:
                return self.fail("Not signed in", 401)
            return self.json_reply({"ok": True, "csrf": sess["csrf"], "version": VERSION,
                                    "login": CONF["username"]})
        if not sess:
            return self.fail("Not signed in", 401)

        if method == "POST":
            if not self.same_origin() or not hmac.compare_digest(self.headers.get("X-CSRF-Token", ""), sess["csrf"]):
                return self.fail("Request rejected (security check failed). Reload the page.", 403)

        if method == "GET":
            if rel == "/status":
                return self.json_reply({"ok": True, **STATS.snapshot()})
            if rel == "/users":
                return self.json_reply({"ok": True, **list_users()})
            if rel == "/info":
                return self.json_reply({"ok": True, **panel_info(), "panel_port": CONF["port"],
                                        "panel_path": CONF["path"], "version": VERSION,
                                        "tracking": TRACKER.ok})
            if rel == "/ports":
                return self.json_reply({"ok": True, **ports_info()})
            if rel == "/xray":
                return self.json_reply(xray_overview())
            if rel == "/ovpn":
                return self.json_reply(ovpn_overview())
            if rel == "/slowdns":
                return self.json_reply(sdns_overview())
            if rel == "/slipstream":
                return self.json_reply(ss_overview())
            if rel == "/udpcustom":
                return self.json_reply(udpc_overview())
            if rel == "/eclipse":
                return self.json_reply(eclipse_overview())
            if rel == "/protocols":
                prs = protocols_status()
                return self.json_reply({"ok": True, "protocols": [{k: v for k, v in p.items() if k != "ports"} for p in prs],
                                        "counts": {"xray_inbounds": len(xray_load()["inbounds"]) if xray_installed() else 0,
                                                   "wg_clients": wgc_count("wg"), "awg_clients": wgc_count("awg")}})
            if rel == "/overview":
                return self.json_reply(settings_overview())
            if rel == "/backup":
                stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M")
                body = json.dumps(make_backup(), indent=2).encode()
                return self.reply(200, body, "application/json",
                                  [("Content-Disposition", f'attachment; filename="vpn-manager-backup-{stamp}.json"')])
            return self.fail("Not found", 404)

        if method == "POST":
            if rel == "/xray/export-qr":
                link = self.read_json().get("link")
                if not isinstance(link, str) or not link.startswith(("vless://", "vmess://", "trojan://", "ss://")) or len(link.encode("utf-8")) > 2000:
                    raise ApiError("Invalid or oversized connection link")
                import io
                import qrcode
                from qrcode.exceptions import DataOverflowError
                qr = qrcode.QRCode(error_correction=qrcode.constants.ERROR_CORRECT_M, box_size=8, border=4)
                try:
                    qr.add_data(link)
                    qr.make(fit=True)
                except DataOverflowError:
                    raise ApiError("Connection link is too long for a QR code")
                buf = io.BytesIO()
                qr.make_image(fill_color="black", back_color="white").save(buf, format="PNG")
                return self.json_reply({"ok": True, "png": base64.b64encode(buf.getvalue()).decode("ascii")})
            if rel == "/logout":
                SESSIONS.drop(token)
                return self.json_reply({"ok": True}, extra=[(
                    "Set-Cookie", f"sshm=; Path=/{CONF['path']}/; HttpOnly; SameSite=Strict; Max-Age=0")])
            if rel == "/users":
                return self.json_reply(add_user(self.read_json()))
            if rel == "/ports":
                apply_ports(validate_ports(self.read_json()))
                return self.json_reply({"ok": True, **ports_info()})
            if rel == "/restore":
                return self.json_reply(restore_backup(self.read_json()))
            if rel == "/password":
                CONF = change_credentials(CONF, self.read_json())
                SESSIONS.drop_all()
                return self.json_reply({"ok": True, "relogin": True})
            if rel == "/xray/install":
                return self.json_reply(xray_start_install())
            if rel == "/slowdns":
                sdns_save_settings(self.read_json())
                return self.json_reply(sdns_overview())
            if rel == "/slowdns/regen-key":
                sdns_regen()
                return self.json_reply(sdns_overview())
            if rel == "/slipstream":
                ss_save_settings(self.read_json())
                return self.json_reply(ss_overview())
            if rel == "/slipstream/regen-cert":
                ss_regen()
                return self.json_reply(ss_overview())
            if rel == "/eclipse":
                eclipse_save_settings(self.read_json())
                return self.json_reply(eclipse_overview())
            if rel == "/eclipse/regen-psk":
                eclipse_regen_psk()
                return self.json_reply(eclipse_overview())
            if rel == "/wgc":
                return self.json_reply(wgc_api(self.read_json()))
            if rel == "/ovpn/ports":
                ovpn_set_ports(self.read_json())
                return self.json_reply(ovpn_overview())
            if rel == "/ovpn/profile":
                return self.json_reply(ovpn_profile(str(self.read_json().get("method", ""))))
            if rel == "/ovpn/sni":
                ovpn_add_sni(self.read_json())
                return self.json_reply(ovpn_overview())
            if rel == "/ovpn/sni/delete":
                ovpn_delete_sni(self.read_json())
                return self.json_reply(ovpn_overview())
            if rel == "/xray/inbounds":
                return self.json_reply(xray_add_inbound(self.read_json()))
            m = re.match(r"^/xray/inbounds/(\d+)/(update|delete|toggle|reset-usage|clients)$", rel)
            if m:
                iid, action = int(m.group(1)), m.group(2)
                if action == "update":
                    return self.json_reply(xray_update_inbound(iid, self.read_json()))
                if action == "delete":
                    return self.json_reply(xray_delete_inbound(iid))
                if action == "toggle":
                    return self.json_reply(xray_toggle_inbound(iid))
                if action == "reset-usage":
                    return self.json_reply(xray_reset_inbound(iid))
                return self.json_reply(xray_add_client(iid, self.read_json()))
            m = re.match(r"^/xray/inbounds/(\d+)/clients/([A-Za-z0-9_.-]{1,48})/(update|delete|toggle|reset-usage)$", rel)
            if m:
                iid, email, action = int(m.group(1)), m.group(2), m.group(3)
                if action == "update":
                    return self.json_reply(xray_update_client(iid, email, self.read_json()))
                if action == "delete":
                    return self.json_reply(xray_delete_client(iid, email))
                if action == "toggle":
                    return self.json_reply(xray_toggle_client(iid, email))
                return self.json_reply(xray_reset_client(iid, email))
            m = re.match(r"^/users/([A-Za-z0-9_-]{3,32})/(update|delete|reset-usage|pause|resume)$", rel)
            if m:
                name, action = m.groups()
                if action == "update":
                    return self.json_reply(update_user(name, self.read_json()))
                if action == "delete":
                    return self.json_reply(delete_user(name))
                if action in ("pause", "resume"):
                    return self.json_reply(set_paused(name, action == "pause"))
                if name not in read_users():
                    raise ApiError("No such user", 404)
                TRACKER.reset(name)
                sync_lock(name)        # the user may have been blocked only because of the data limit
                return self.json_reply({"ok": True})
        return self.fail("Not found", 404)


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 64
    allow_reuse_address = True

    def handle_error(self, request, client_address):
        # plain-HTTP clients, scanners and broken TLS handshakes on the panel port are routine: no traceback spam
        pass


def serve():
    global CONF, TLS_ON
    CONF = load_conf()
    if not CONF:
        CONF, password = new_conf()
        save_conf(CONF)
        log(f"first start: login {CONF['username']} / {password}")
    httpd = Server(("0.0.0.0", int(CONF["port"])), Handler)
    if os.path.exists(CERT_PEM) and not os.environ.get("SSHM_NO_TLS"):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(CERT_PEM)
        httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True, do_handshake_on_connect=False)
        TLS_ON = True
    else:
        log("WARNING: no certificate found, serving plain HTTP")

    def stop(*_):
        TRACKER.save()
        XT.save()
        os._exit(0)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    TRACKER.start()
    XT.start()
    STATS.start()
    log(f"SSH Manager {VERSION} listening on port {CONF['port']} ({'https' if TLS_ON else 'http'})")
    httpd.serve_forever()


def cli(argv):
    cmd = argv[1] if len(argv) > 1 else "serve"
    if cmd == "serve":
        return serve()
    if cmd == "apply-ports":
        apply_ports()
        return 0
    if cmd == "set-ports":        # set-ports <ws> <wss> <udpgw>   (use "" or 0 to turn one off)
        vals = [("" if v in ("0", "off") else v) for v in (list(argv[2:5]) + ["", "", ""])[:3]]
        try:
            apply_ports(validate_ports(dict(zip(("ws", "wss", "udpgw"), vals))))
        except ApiError as e:
            print("error=" + str(e))
            return 1
        return 0
    if cmd == "setup-xray":
        if not xray_installed():
            print("error=Xray-core is not installed")
            return 1
        xray_unit()
        with XLOCK:
            cfg, eff = xray_build(xray_load())
            try:
                xray_sync(cfg, eff)
            except ApiError as e:
                print("error=" + e.message)
                return 1
        print("version=" + xray_version())
        return 0
    if cmd == "setup-ovpn":
        try:
            ovpn_setup_pki()
            if not os.path.exists(OVPN_STORE):
                ovpn_save(ovpn_load())
            ovpn_apply()
        except ApiError as e:
            print("error=" + e.message)
            return 1
        print("ok=1")
        return 0
    if cmd == "setup-slowdns":
        try:
            if not sdns_installed():
                print("error=dnstt is not installed")
                return 1
            sdns_genkey()
            if not os.path.exists(SDNS_STORE):
                sdns_save(sdns_load())
            sdns_apply()
        except ApiError as e:
            print("error=" + e.message)
            return 1
        print("ok=1")
        return 0
    if cmd == "setup-slipstream":
        try:
            if not ss_installed():
                print("error=the QUICStorm server is not installed")
                return 1
            if not os.path.exists(SS_STORE):
                atomic_write(SS_STORE, json.dumps(ss_load()), 0o600)
            ss_apply()
        except ApiError as e:
            print("error=" + e.message)
            return 1
        print("ok=1")
        return 0
    if cmd == "report":
        print(report_text())
        return 0
    if cmd == "backup" and len(argv) > 2:
        fd = os.open(argv[2], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(make_backup(), f, indent=2)
        print("ok=1")
        return 0
    if cmd == "restore" and len(argv) > 2:
        try:
            with open(argv[2]) as f:
                data = json.load(f)
            r = restore_backup({"data": data, "mode": "replace" if len(argv) > 3 and argv[3] == "replace" else "merge"})
        except (OSError, ValueError):
            print("error=cannot read the backup file")
            return 1
        except ApiError as e:
            print("error=" + e.message)
            return 1
        print("ok=1 users=%d protocol_files=%s" % (len(r["created"]) + len(r["updated"]), r.get("protocol_files", 0)))
        return 0
    if cmd == "install-xray":
        return 0 if xray_install_run(lambda s: print(s, flush=True)) else 1
    conf = load_conf()
    if cmd == "init":
        password = None
        if not conf:
            conf, password = new_conf()
            save_conf(conf)
    elif cmd == "reset":
        if not conf:
            conf, password = new_conf()
        else:
            password = rand_text(14, string.ascii_letters + string.digits)
            conf.update(make_hash(password))
        save_conf(conf)
    elif cmd == "set-port":
        if not conf:
            conf, _ = new_conf()
        try:
            port = int(argv[2])
            assert 1024 <= port <= 65535
        except (IndexError, ValueError, AssertionError):
            print("error=port must be a number between 1024 and 65535")
            return 1
        conf["port"] = port
        save_conf(conf)
        password = None
    elif cmd == "info":
        password = None
        if not conf:
            print("error=panel is not initialised")
            return 1
    else:
        print(__doc__)
        return 1
    print(f"port={conf['port']}")
    print(f"path={conf['path']}")
    print(f"username={conf['username']}")
    if password:
        print(f"password={password}")
    return 0


if __name__ == "__main__":
    sys.exit(cli(sys.argv))
PANEL_PY_EOF
chmod 755 /usr/local/bin/ssh-manager-panel.py
cat > /usr/local/share/ssh-manager/index.html << 'PANEL_HTML_EOF'
<!doctype html>
<html lang="en" data-theme="dark">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<meta name="color-scheme" content="dark light">
<title>VPN Manager by Coldplay</title>
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'%3E%3Crect width='32' height='32' rx='8' fill='%234f8cff'/%3E%3Cpath d='M9 11l6 5-6 5' fill='none' stroke='white' stroke-width='3' stroke-linecap='round' stroke-linejoin='round'/%3E%3Cpath d='M17 22h7' stroke='white' stroke-width='3' stroke-linecap='round'/%3E%3C/svg%3E">
<link rel="stylesheet" href="static/app.css">
</head>
<body>
<div id="app"></div>
<div id="toasts" aria-live="polite"></div>
<noscript><p style="padding:24px;font-family:sans-serif">VPN Manager needs JavaScript.</p></noscript>
<script src="static/app.js"></script>
</body>
</html>
PANEL_HTML_EOF
cat > /usr/local/share/ssh-manager/app.css << 'PANEL_CSS_EOF'
:root {
  --bg: #0a0f1e;
  --bg-2: #0e1427;
  --surface: #121a30;
  --surface-2: #17213c;
  --border: #223052;
  --text: #e8edf8;
  --muted: #8d99b8;
  --accent: #4f8cff;
  --accent-2: #8b5cf6;
  --good: #22c55e;
  --warn: #f59e0b;
  --bad: #ef4444;
  --shadow: 0 10px 30px rgba(0, 0, 0, .35);
  --radius: 14px;
  --sidebar: 248px;
  font-family: Inter, ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
}
[data-theme="light"] {
  --bg: #f3f6fc;
  --bg-2: #eaeff9;
  --surface: #ffffff;
  --surface-2: #f6f8fd;
  --border: #dfe6f3;
  --text: #0f172a;
  --muted: #62708c;
  --shadow: 0 10px 30px rgba(30, 50, 100, .10);
}
* { box-sizing: border-box; }
html, body { margin: 0; height: 100%; }
body {
  background: radial-gradient(1200px 600px at 80% -10%, rgba(79, 140, 255, .12), transparent 60%), var(--bg);
  color: var(--text);
  font-size: 14px;
  line-height: 1.45;
  -webkit-font-smoothing: antialiased;
}
button, input, select { font: inherit; color: inherit; }
a { color: var(--accent); text-decoration: none; }
.mono { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
.muted { color: var(--muted); }
.hidden { display: none !important; }

/* ---------- logo / brand ---------- */
.brand { display: flex; align-items: center; gap: 12px; }
.logo {
  width: 40px; height: 40px; border-radius: 11px; flex: none;
  display: grid; place-items: center; color: #fff;
  background: linear-gradient(135deg, var(--accent), var(--accent-2));
  box-shadow: 0 6px 18px rgba(79, 140, 255, .45);
}
.logo svg { width: 22px; height: 22px; }
.brand-name { font-weight: 700; font-size: 16px; letter-spacing: .2px; }
.brand-sub { font-size: 12px; color: var(--muted); }
.brand-sub b { color: var(--accent); font-weight: 600; }

/* ---------- login ---------- */
.login-wrap { min-height: 100vh; display: grid; place-items: center; padding: 24px; }
.login-card {
  width: 100%; max-width: 400px; padding: 32px; border-radius: 18px;
  background: var(--surface); border: 1px solid var(--border); box-shadow: var(--shadow);
}
.login-card .brand { justify-content: center; margin-bottom: 8px; flex-direction: column; text-align: center; gap: 12px; }
.login-card .logo { width: 56px; height: 56px; border-radius: 16px; }
.login-card .logo svg { width: 30px; height: 30px; }
.login-card h1 { margin: 0; font-size: 22px; }
.login-card .lead { margin: 4px 0 22px; text-align: center; color: var(--muted); font-size: 13px; }
.form-error { min-height: 20px; color: var(--bad); font-size: 13px; margin: 4px 0 10px; }

/* ---------- form controls ---------- */
.field { display: flex; flex-direction: column; gap: 6px; margin-bottom: 14px; }
.field > label { font-size: 12px; font-weight: 600; color: var(--muted); text-transform: uppercase; letter-spacing: .6px; }
.input {
  width: 100%; padding: 10px 12px; border-radius: 10px;
  background: var(--bg-2); border: 1px solid var(--border); outline: none;
  transition: border-color .15s, box-shadow .15s;
}
.input:focus { border-color: var(--accent); box-shadow: 0 0 0 3px rgba(79, 140, 255, .22); }
.input-row { display: flex; gap: 8px; }
.input-row .input { flex: 1; }
.hint { font-size: 12px; color: var(--muted); }
.grid-2 { display: grid; grid-template-columns: 1fr 1fr; gap: 12px; }

.btn {
  display: inline-flex; align-items: center; justify-content: center; gap: 8px;
  padding: 9px 14px; border-radius: 10px; border: 1px solid var(--border);
  background: var(--surface-2); cursor: pointer; font-weight: 600; white-space: nowrap;
  transition: transform .05s, background .15s, border-color .15s, opacity .15s;
}
.btn:hover { border-color: var(--accent); }
.btn:active { transform: translateY(1px); }
.btn:disabled { opacity: .55; cursor: not-allowed; }
.btn svg { width: 16px; height: 16px; flex: none; }
.btn-primary { background: linear-gradient(135deg, var(--accent), var(--accent-2)); border-color: transparent; color: #fff; box-shadow: 0 6px 16px rgba(79, 140, 255, .35); }
.btn-primary:hover { border-color: transparent; filter: brightness(1.08); }
.btn-danger { background: rgba(239, 68, 68, .12); border-color: rgba(239, 68, 68, .45); color: var(--bad); }
.btn-danger:hover { border-color: var(--bad); }
.btn-block { width: 100%; }
.btn-sm { padding: 6px 9px; border-radius: 8px; }
.icon-btn { padding: 7px; border-radius: 9px; }

/* ---------- shell ---------- */
.shell { display: grid; grid-template-columns: var(--sidebar) 1fr; min-height: 100vh; }
.sidebar {
  position: sticky; top: 0; height: 100vh; padding: 20px 14px;
  background: var(--bg-2); border-right: 1px solid var(--border);
  display: flex; flex-direction: column; gap: 22px;
}
.sidebar .brand { padding: 0 8px; }
.nav { display: flex; flex-direction: column; gap: 4px; }
.nav a {
  display: flex; align-items: center; gap: 12px; padding: 11px 12px; border-radius: 10px;
  color: var(--muted); font-weight: 600; cursor: pointer; transition: background .15s, color .15s;
}
.nav a svg { width: 18px; height: 18px; flex: none; }
.nav a[data-page="ssh"]:not(.active) svg { color: #60a5fa; }
.nav a[data-page="xray"]:not(.active) svg { color: #00d9ff; }
.nav a[data-page="openvpn"]:not(.active) svg { color: #ff983d; }
.nav a[data-page="wireguard"]:not(.active) svg { color: #ef5350; }
.nav a[data-page="amneziawg"]:not(.active) svg { color: #ff7043; }
.nav a[data-page="udpcustom"]:not(.active) svg { color: #ffca28; }
.nav a[data-page="slipstream"]:not(.active) svg { color: #26c6da; }
.nav a[data-page="ethernova"]:not(.active) svg { color: #7c4dff; }
.nav a[data-page="slowdns"]:not(.active) svg { color: #00e69a; }
.nav a:hover { background: var(--surface-2); color: var(--text); }
.nav a.active { color: #fff; background: linear-gradient(135deg, var(--accent), var(--accent-2)); box-shadow: 0 6px 16px rgba(79, 140, 255, .3); }
.sidebar-foot { margin-top: auto; padding: 0 8px; font-size: 12px; color: var(--muted); }
.sidebar-foot b { color: var(--text); }

.main { min-width: 0; display: flex; flex-direction: column; }
.topbar {
  position: sticky; top: 0; z-index: 20; display: flex; align-items: center; gap: 12px;
  padding: 14px 28px; background: color-mix(in srgb, var(--bg) 85%, transparent);
  backdrop-filter: blur(10px); border-bottom: 1px solid var(--border);
}
.topbar h2 { margin: 0; font-size: 18px; flex: 1; }
.menu-btn { display: none; }
.content { padding: 24px 28px 48px; max-width: 1400px; width: 100%; margin: 0 auto; }
.pill {
  display: inline-flex; align-items: center; gap: 8px; padding: 6px 12px; border-radius: 999px;
  background: var(--surface); border: 1px solid var(--border); font-size: 12px; color: var(--muted);
}
.pill b { color: var(--text); }

/* ---------- cards ---------- */
.cards { display: grid; gap: 16px; }
.cards.c4 { grid-template-columns: repeat(4, 1fr); }
.cards.c3 { grid-template-columns: repeat(3, 1fr); }
.cards.c2 { grid-template-columns: repeat(2, 1fr); }
.card {
  background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius);
  padding: 18px; box-shadow: var(--shadow); min-width: 0;
}
.card-title { display: flex; align-items: center; gap: 8px; margin: 0 0 14px; font-size: 12px; font-weight: 700; color: var(--muted); text-transform: uppercase; letter-spacing: .7px; }
.card-title svg { width: 16px; height: 16px; }
.section-gap { margin-top: 16px; }

.gauge { display: flex; flex-direction: column; align-items: center; gap: 10px; text-align: center; }
.gauge-ring { position: relative; width: 124px; height: 124px; }
.gauge-ring svg { width: 100%; height: 100%; transform: rotate(-90deg); }
.gauge-ring .track { stroke: var(--surface-2); }
.gauge-ring .value { transition: stroke-dashoffset .6s ease, stroke .3s; }
.gauge-num { position: absolute; inset: 0; display: grid; place-items: center; font-size: 24px; font-weight: 800; }
.gauge-num small { font-size: 13px; font-weight: 600; color: var(--muted); }
.gauge-label { font-weight: 700; }
.gauge-sub { font-size: 12px; color: var(--muted); }

.kv { display: flex; flex-direction: column; gap: 10px; }
.kv-row { display: flex; justify-content: space-between; gap: 16px; padding-bottom: 10px; border-bottom: 1px dashed var(--border); }
.kv-row:last-child { border-bottom: 0; padding-bottom: 0; }
.kv-row span:first-child { color: var(--muted); }
.kv-row span:last-child { font-weight: 600; text-align: right; word-break: break-word; }

.big { font-size: 26px; font-weight: 800; letter-spacing: -.3px; }
.big small { font-size: 13px; font-weight: 600; color: var(--muted); }
.net-rows { display: grid; grid-template-columns: 1fr 1fr; gap: 14px; }
.net-rows .lbl { font-size: 12px; color: var(--muted); display: flex; align-items: center; gap: 6px; }
.net-rows .lbl svg { width: 14px; height: 14px; }
.up { color: #38bdf8; }
.down { color: var(--good); }
.spark { width: 100%; height: 64px; display: block; margin-top: 12px; }
.spark path.line { fill: none; stroke-width: 2; stroke-linejoin: round; stroke-linecap: round; }

.svc { display: grid; grid-template-columns: 1fr 1fr; gap: 10px 18px; }
.svc div { display: flex; align-items: center; gap: 10px; }
.dot { width: 9px; height: 9px; border-radius: 50%; background: var(--muted); flex: none; }
.dot.good { background: var(--good); box-shadow: 0 0 0 3px rgba(34, 197, 94, .18); }
.dot.bad { background: var(--bad); box-shadow: 0 0 0 3px rgba(239, 68, 68, .18); }
.dot.warn { background: var(--warn); box-shadow: 0 0 0 3px rgba(245, 158, 11, .18); }

/* ---------- toolbar + table ---------- */
.toolbar { display: flex; flex-wrap: wrap; align-items: center; gap: 10px; margin-bottom: 16px; }
.toolbar .grow { flex: 1; min-width: 160px; }
.search { position: relative; max-width: 360px; flex: 1; min-width: 180px; }
.search svg { position: absolute; left: 11px; top: 50%; width: 16px; height: 16px; transform: translateY(-50%); color: var(--muted); }
.search .input { padding-left: 36px; }
.chips { display: flex; gap: 6px; }
.chip {
  padding: 7px 12px; border-radius: 999px; border: 1px solid var(--border); background: var(--surface);
  cursor: pointer; font-size: 12px; font-weight: 600; color: var(--muted);
}
.chip.active { color: #fff; border-color: transparent; background: linear-gradient(135deg, var(--accent), var(--accent-2)); }

.table-wrap { overflow-x: auto; border-radius: var(--radius); border: 1px solid var(--border); background: var(--surface); box-shadow: var(--shadow); }
table { width: 100%; border-collapse: collapse; min-width: 860px; }
th, td { padding: 13px 16px; text-align: left; white-space: nowrap; }
th { font-size: 11px; font-weight: 700; color: var(--muted); text-transform: uppercase; letter-spacing: .7px; background: var(--surface-2); border-bottom: 1px solid var(--border); }
td { border-bottom: 1px solid var(--border); }
tbody tr:last-child td { border-bottom: 0; }
tbody tr:hover td { background: color-mix(in srgb, var(--accent) 5%, transparent); }
.user-cell { display: flex; align-items: center; gap: 12px; font-weight: 700; }
.avatar {
  width: 34px; height: 34px; border-radius: 10px; display: grid; place-items: center; font-weight: 800; color: #fff; flex: none;
  background: linear-gradient(135deg, var(--accent), var(--accent-2));
}
.avatar.expired { background: linear-gradient(135deg, #6b7280, #4b5563); }
.usage { min-width: 190px; }
.usage-nums { display: flex; gap: 12px; font-size: 12px; margin-bottom: 6px; }
.bar { height: 6px; border-radius: 999px; background: var(--surface-2); overflow: hidden; display: flex; }
.bar i { display: block; height: 100%; }
.bar .u { background: #38bdf8; }
.bar .d { background: var(--good); }
.bar .q { background: var(--accent); transition: width .4s ease; }
.quick { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 8px; }
.actions { display: flex; gap: 6px; justify-content: flex-end; }
.badge { display: inline-flex; align-items: center; gap: 6px; padding: 3px 10px; border-radius: 999px; font-size: 12px; font-weight: 700; }
.badge.good { background: rgba(34, 197, 94, .14); color: var(--good); }
.badge.bad { background: rgba(239, 68, 68, .14); color: var(--bad); }
.badge.warn { background: rgba(245, 158, 11, .15); color: var(--warn); }
.badge.off { background: var(--surface-2); color: var(--muted); }
.empty { padding: 48px 16px; text-align: center; color: var(--muted); }
.empty svg { width: 40px; height: 40px; margin-bottom: 8px; opacity: .6; }

.stat-strip { display: grid; grid-template-columns: repeat(auto-fit, minmax(150px, 1fr)); gap: 16px; margin-bottom: 16px; }
.mini { background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); padding: 14px 16px; }
.mini .lbl { font-size: 12px; color: var(--muted); font-weight: 600; }
.mini .val { font-size: 22px; font-weight: 800; margin-top: 2px; }

/* ---------- modal / toast ---------- */
.overlay {
  position: fixed; inset: 0; z-index: 100; display: grid; place-items: center; padding: 20px;
  background: rgba(3, 7, 18, .62); backdrop-filter: blur(3px);
  animation: fade .15s ease;
}
.modal {
  width: 100%; max-width: 520px; max-height: calc(100vh - 40px); overflow-y: auto;
  background: var(--surface); border: 1px solid var(--border); border-radius: 16px; box-shadow: var(--shadow);
  animation: pop .18s ease;
}
.modal-head { display: flex; align-items: center; gap: 10px; padding: 18px 22px; border-bottom: 1px solid var(--border); }
.modal-head h3 { margin: 0; font-size: 16px; flex: 1; }
.modal-body { padding: 20px 22px; }
.modal-foot { display: flex; justify-content: flex-end; gap: 10px; padding: 14px 22px; border-top: 1px solid var(--border); background: var(--surface-2); border-radius: 0 0 16px 16px; }
.copy-box { display: flex; align-items: center; gap: 8px; padding: 8px 10px; border-radius: 10px; background: var(--bg-2); border: 1px solid var(--border); }
.copy-box code { flex: 1; word-break: break-all; font-size: 12.5px; }
.copy-list { display: flex; flex-direction: column; gap: 8px; }
.copy-list .row { display: grid; grid-template-columns: 110px 1fr; align-items: center; gap: 10px; }
.copy-list .row > span { color: var(--muted); font-size: 12px; font-weight: 600; text-transform: uppercase; letter-spacing: .5px; }
.callout { padding: 12px 14px; border-radius: 10px; font-size: 13px; background: rgba(245, 158, 11, .12); border: 1px solid rgba(245, 158, 11, .4); color: var(--text); }
.callout.info { background: rgba(79, 140, 255, .1); border-color: rgba(79, 140, 255, .4); }
.radio-cards { display: grid; gap: 10px; margin-bottom: 14px; }
.radio-card { display: flex; gap: 12px; padding: 12px 14px; border-radius: 12px; border: 1px solid var(--border); background: var(--bg-2); cursor: pointer; }
.radio-card.active { border-color: var(--accent); box-shadow: 0 0 0 3px rgba(79, 140, 255, .18); }
.radio-card b { display: block; }
.radio-card span { color: var(--muted); font-size: 12.5px; }
.result-list { margin: 8px 0 0; padding-left: 18px; color: var(--muted); font-size: 13px; }

#toasts { position: fixed; right: 18px; bottom: 18px; z-index: 200; display: flex; flex-direction: column; gap: 10px; }
.toast {
  min-width: 240px; max-width: 360px; padding: 12px 16px; border-radius: 12px; font-weight: 600;
  background: var(--surface); border: 1px solid var(--border); border-left: 4px solid var(--accent); box-shadow: var(--shadow);
  animation: pop .2s ease;
}
.toast.good { border-left-color: var(--good); }
.toast.bad { border-left-color: var(--bad); }

.spinner { width: 18px; height: 18px; border-radius: 50%; border: 2px solid var(--border); border-top-color: var(--accent); animation: spin .7s linear infinite; display: inline-block; }
.center-load { display: grid; place-items: center; padding: 60px; }

@keyframes spin { to { transform: rotate(360deg); } }
@keyframes fade { from { opacity: 0; } }
@keyframes pop { from { opacity: 0; transform: translateY(8px) scale(.98); } }

/* ---------- responsive ---------- */
@media (max-width: 1100px) {
  .cards.c4 { grid-template-columns: repeat(2, 1fr); }
  .cards.c3 { grid-template-columns: 1fr 1fr; }
  .stat-strip { grid-template-columns: repeat(2, 1fr); }
}
@media (max-width: 860px) {
  .shell { grid-template-columns: 1fr; }
  .sidebar {
    position: fixed; z-index: 60; left: 0; top: 0; width: var(--sidebar); transform: translateX(-100%);
    transition: transform .2s ease; box-shadow: var(--shadow);
  }
  .sidebar.open { transform: none; }
  .scrim { position: fixed; inset: 0; z-index: 50; background: rgba(3, 7, 18, .55); }
  .menu-btn { display: inline-flex; }
  .topbar, .content { padding-left: 16px; padding-right: 16px; }
  .cards.c2, .cards.c3 { grid-template-columns: 1fr; }
  .pill.hide-sm { display: none; }
}
@media (max-width: 520px) {
  .cards.c4 { grid-template-columns: 1fr; }
  .grid-2 { grid-template-columns: 1fr; }
  .stat-strip { grid-template-columns: 1fr 1fr; gap: 10px; }
  .copy-list .row { grid-template-columns: 1fr; gap: 4px; }
  .svc { grid-template-columns: 1fr; }
}
.section-title { margin: 26px 0 12px; font-size: 18px; font-weight: 700; }
.proto-grid { display: grid; grid-template-columns: repeat(2, 1fr); gap: 16px; }
.proto { display: flex; align-items: center; gap: 16px; padding: 20px; background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); color: var(--text); text-decoration: none; box-shadow: var(--shadow); }
.proto:hover { border-color: var(--accent); }
.proto .pico { width: 46px; height: 46px; border-radius: 12px; display: grid; place-items: center; background: var(--surface-2); flex: none; }
.proto .pico svg { width: 24px; height: 24px; }
.proto .ptxt { flex: 1; min-width: 0; }
.proto h3 { margin: 0 0 4px; font-size: 16px; }
.proto .psub, .proto .pstat { font-size: 13px; color: var(--muted); }
.proto .pstat { margin-top: 6px; }
.proto .pstat.on { color: var(--good); }
.tabbar { display: flex; gap: 12px; margin-bottom: 16px; flex-wrap: wrap; }
.port-row { display: grid; grid-template-columns: 1fr 160px; gap: 16px; align-items: center; padding: 14px 0; border-bottom: 1px solid var(--border); }
.port-label { display: flex; gap: 10px; align-items: flex-start; }
.port-name { font-weight: 600; }
@media (max-width: 800px) { .proto-grid { grid-template-columns: 1fr; } .port-row { grid-template-columns: 1fr; } }
.badge.info { background: rgba(56, 189, 248, .15); color: #38bdf8; }
.tag { display: inline-block; padding: 2px 10px; border-radius: 999px; font-size: 12px; font-weight: 700; border: 1px solid; margin-right: 6px; }
.tag.p { color: #e879f9; border-color: rgba(232, 121, 249, .5); background: rgba(232, 121, 249, .1); }
.tag.n { color: var(--good); border-color: rgba(34, 197, 94, .5); background: rgba(34, 197, 94, .1); }
.tag.t { color: #60a5fa; border-color: rgba(96, 165, 250, .5); background: rgba(96, 165, 250, .1); }
.switch { position: relative; width: 44px; height: 24px; padding: 0; border: 0; border-radius: 999px; background: var(--surface-2); box-shadow: inset 0 0 0 1px var(--border); cursor: pointer; transition: background .15s; }
.switch::after { content: ''; position: absolute; top: 3px; left: 3px; width: 18px; height: 18px; border-radius: 50%; background: #fff; transition: transform .15s; }
.switch.on { background: var(--good); }
.switch.on::after { transform: translateX(20px); }
.sub-row td { background: var(--surface-2); padding: 14px 20px; white-space: normal; }
.sub-table { min-width: 0; }
.sub-table th, .sub-table td { padding: 9px 12px; }
.chips .badge { cursor: default; }
.port-grid { display: grid; grid-template-columns: repeat(3, 1fr); gap: 16px; }
.port-card { display: flex; flex-direction: column; gap: 10px; }
.port-card.on { border-color: rgba(34, 197, 94, .55); }
.port-head { display: flex; align-items: center; justify-content: space-between; gap: 8px; }
.port-head h3 { margin: 0; font-size: 16px; }
.port-cap { font-size: 11px; font-weight: 700; color: var(--muted); text-transform: uppercase; letter-spacing: .7px; }
.port-big { font-size: 30px; font-weight: 800; text-align: center; letter-spacing: 1px; padding: 14px 12px; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
.port-fixed { border-style: dashed; color: var(--accent); }
@media (max-width: 1000px) { .port-grid { grid-template-columns: 1fr; } }
PANEL_CSS_EOF
cat > /usr/local/share/ssh-manager/app.js << 'PANEL_JS_EOF'
(() => {
'use strict';

const BASE = location.pathname.replace(/[^/]*$/, '');
const SVG_NS = 'http://www.w3.org/2000/svg';
const USERNAME_RE = /^[A-Za-z_][A-Za-z0-9_-]{2,31}$/;
let CSRF = '';
let ME = null;
let INFO = null;
const state = { timers: [], page: '' };

/* ------------------------------------------------------------------ helpers */

function h(tag, props, ...kids) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(props || {})) {
    if (v === null || v === undefined || v === false) continue;
    if (k === 'class') el.className = v;
    else if (k === 'text') el.textContent = v;
    else if (k.startsWith('on')) el.addEventListener(k.slice(2), v);
    else if (k === 'value') el.value = v;
    else if (k === 'checked') el.checked = !!v;
    else el.setAttribute(k, v === true ? '' : v);
  }
  for (const kid of kids.flat(Infinity)) {
    if (kid === null || kid === undefined || kid === false) continue;
    el.append(kid.nodeType ? kid : document.createTextNode(String(kid)));
  }
  return el;
}

function svgEl(tag, attrs, ...kids) {
  const el = document.createElementNS(SVG_NS, tag);
  for (const [k, v] of Object.entries(attrs || {})) el.setAttribute(k, v);
  for (const kid of kids) el.append(kid);
  return el;
}

const ICONS = {
  logo: '<path d="M5 8l5 4-5 4"/><path d="M13 17h6"/>',
  dashboard: '<rect x="3" y="3" width="7" height="9" rx="1.5"/><rect x="14" y="3" width="7" height="5" rx="1.5"/><rect x="14" y="12" width="7" height="9" rx="1.5"/><rect x="3" y="16" width="7" height="5" rx="1.5"/>',
  users: '<path d="M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/><path d="M22 21v-2a4 4 0 0 0-3-3.87"/><path d="M16 3.13a4 4 0 0 1 0 7.75"/>',
  backup: '<ellipse cx="12" cy="5" rx="9" ry="3"/><path d="M3 5v14c0 1.7 4 3 9 3s9-1.3 9-3V5"/><path d="M3 12c0 1.7 4 3 9 3s9-1.3 9-3"/>',
  settings: '<line x1="4" y1="21" x2="4" y2="14"/><line x1="4" y1="10" x2="4" y2="3"/><line x1="12" y1="21" x2="12" y2="12"/><line x1="12" y1="8" x2="12" y2="3"/><line x1="20" y1="21" x2="20" y2="16"/><line x1="20" y1="12" x2="20" y2="3"/><line x1="1" y1="14" x2="7" y2="14"/><line x1="9" y1="8" x2="15" y2="8"/><line x1="17" y1="16" x2="23" y2="16"/>',
  logout: '<path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/><polyline points="16 17 21 12 16 7"/><line x1="21" y1="12" x2="9" y2="12"/>',
  minus: '<line x1="5" y1="12" x2="19" y2="12"/>',
  plus: '<line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/>',
  trash: '<polyline points="3 6 5 6 21 6"/><path d="M19 6l-1 14a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2L5 6"/><path d="M10 11v6"/><path d="M14 11v6"/><path d="M9 6V4a1 1 0 0 1 1-1h4a1 1 0 0 1 1 1v2"/>',
  edit: '<path d="M12 20h9"/><path d="M16.5 3.5a2.1 2.1 0 0 1 3 3L7 19l-4 1 1-4Z"/>',
  info: '<circle cx="12" cy="12" r="10"/><line x1="12" y1="16" x2="12" y2="12"/><line x1="12" y1="8" x2="12.01" y2="8"/>',
  refresh: '<polyline points="23 4 23 10 17 10"/><path d="M20.5 15a9 9 0 1 1-2.1-9.4L23 10"/>',
  reset: '<polyline points="1 4 1 10 7 10"/><path d="M3.5 15a9 9 0 1 0 2.1-9.4L1 10"/>',
  copy: '<rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/>',
  download: '<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/>',
  upload: '<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="17 8 12 3 7 8"/><line x1="12" y1="3" x2="12" y2="15"/>',
  search: '<circle cx="11" cy="11" r="8"/><line x1="21" y1="21" x2="16.65" y2="16.65"/>',
  sun: '<circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/>',
  moon: '<path d="M21 12.8A9 9 0 1 1 11.2 3 7 7 0 0 0 21 12.8Z"/>',
  cpu: '<rect x="4" y="4" width="16" height="16" rx="2"/><rect x="9" y="9" width="6" height="6"/><path d="M9 1v3M15 1v3M9 20v3M15 20v3M20 9h3M20 14h3M1 9h3M1 14h3"/>',
  server: '<rect x="2" y="3" width="20" height="8" rx="2"/><rect x="2" y="13" width="20" height="8" rx="2"/><line x1="6" y1="7" x2="6.01" y2="7"/><line x1="6" y1="17" x2="6.01" y2="17"/>',
  activity: '<polyline points="22 12 18 12 15 21 9 3 6 12 2 12"/>',
  arrowup: '<line x1="12" y1="19" x2="12" y2="5"/><polyline points="5 12 12 5 19 12"/>',
  arrowdown: '<line x1="12" y1="5" x2="12" y2="19"/><polyline points="19 12 12 19 5 12"/>',
  menu: '<line x1="3" y1="6" x2="21" y2="6"/><line x1="3" y1="12" x2="21" y2="12"/><line x1="3" y1="18" x2="21" y2="18"/>',
  x: '<line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/>',
  eye: '<path d="M1 12s4-8 11-8 11 8 11 8-4 8-11 8S1 12 1 12Z"/><circle cx="12" cy="12" r="3"/>',
  key: '<circle cx="7.5" cy="15.5" r="4.5"/><path d="M10.7 12.3 21 2"/><path d="M16 7l3 3"/>',
  pause: '<rect x="6" y="4" width="4" height="16" rx="1"/><rect x="14" y="4" width="4" height="16" rx="1"/>',
  play: '<polygon points="6 3 20 12 6 21 6 3"/>',
  users2: '<path d="M17 21v-2a4 4 0 0 0-4-4H5a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/>',
  p_ssh: '<rect x="3" y="3" width="18" height="18" rx="3"/><path d="M7 8l4 4-4 4"/><path d="M13 16h4"/>',
  p_udpcustom: '<rect x="3" y="3" width="18" height="18" rx="3"/><path d="M7 8l4 4-4 4"/><path d="M13 16h4"/>',
  p_quicstorm: '<rect x="3" y="3" width="18" height="18" rx="3"/><path d="M7 8l4 4-4 4"/><path d="M13 16h4"/>',
  p_xray: '<path d="M12 7v4"/><path d="M5 11h14"/><path d="M5 11v5"/><path d="M19 11v5"/><circle cx="12" cy="4" r="3"/><circle cx="5" cy="19" r="3"/><circle cx="19" cy="19" r="3"/>',
  p_openvpn: '<path d="M12 2L21 6V12Q21 18 12 22Q3 18 3 12V6Z"/>',
  p_wireguard: '<rect x="3" y="3" width="18" height="18" rx="3"/><polyline points="7 15 10 10 13 14 17 9"/>',
  p_amneziawg: '<rect x="3" y="3" width="18" height="18" rx="3"/><polyline points="7 15 10 10 13 14 17 9"/>',
  p_ethernova: '<rect x="3" y="3" width="7" height="7" rx="1.5"/><rect x="14" y="14" width="7" height="7" rx="1.5"/><path d="M10 6.5h4a3 3 0 0 1 3 3V14"/><path d="M14 17.5h-4a3 3 0 0 1-3-3V10"/>',
  p_slowdns: '<circle cx="12" cy="12" r="10"/><ellipse cx="12" cy="12" rx="5" ry="10"/><line x1="2" y1="12" x2="22" y2="12"/>',
};

function icon(name) {
  return svgEl('svg', {
    viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor', 'stroke-width': '2',
    'stroke-linecap': 'round', 'stroke-linejoin': 'round', 'aria-hidden': 'true', 'data-icon': name,
  }, ...rawNodes(ICONS[name] || ''));
}

function rawNodes(markup) {
  const parts = [];
  const re = /<(\w+)([^>]*?)\/?>/g;
  let m;
  while ((m = re.exec(markup))) {
    const attrs = {};
    m[2].replace(/([\w-]+)="([^"]*)"/g, (_, k, v) => { attrs[k] = v; return ''; });
    parts.push(svgEl(m[1], attrs));
  }
  return parts;
}

function fmtBytes(n) {
  n = Number(n) || 0;
  const units = ['B', 'KB', 'MB', 'GB', 'TB', 'PB'];
  let i = 0;
  while (n >= 1024 && i < units.length - 1) { n /= 1024; i++; }
  const d = i === 0 ? 0 : (n < 10 ? 2 : n < 100 ? 1 : 0);
  return n.toFixed(d) + ' ' + units[i];
}
const fmtRate = (n) => fmtBytes(n) + '/s';
function fmtUptime(sec) {
  sec = Math.max(0, Math.floor(sec || 0));
  const d = Math.floor(sec / 86400), hr = Math.floor((sec % 86400) / 3600), m = Math.floor((sec % 3600) / 60);
  return d ? `${d}d ${hr}h ${m}m` : hr ? `${hr}h ${m}m` : `${m}m`;
}
const pct = (a, b) => (b > 0 ? Math.min(100, (100 * a) / b) : 0);
const level = (p) => (p < 70 ? 'var(--accent)' : p < 90 ? 'var(--warn)' : 'var(--bad)');

function toast(message, kind) {
  const el = h('div', { class: 'toast ' + (kind || ''), text: message });
  document.getElementById('toasts').append(el);
  setTimeout(() => el.remove(), kind === 'bad' ? 6500 : 3200);
}

async function copyText(text, quiet) {
  try {
    await navigator.clipboard.writeText(text);
  } catch (e) {
    const ta = h('textarea', { value: text, style: 'position:fixed;opacity:0' });
    document.body.append(ta);
    ta.select();
    try { document.execCommand('copy'); } catch (e2) { /* ignore */ }
    ta.remove();
  }
  if (!quiet) toast('Copied to clipboard', 'good');
}

function genPassword(len) {
  const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789';
  const buf = new Uint32Array(len);
  crypto.getRandomValues(buf);
  return Array.from(buf, (x) => chars[x % chars.length]).join('');
}

async function api(path, opts) {
  opts = opts || {};
  const init = { method: opts.method || 'GET', credentials: 'same-origin', headers: {} };
  if (init.method === 'POST') {
    init.headers['Content-Type'] = 'application/json';
    init.headers['X-CSRF-Token'] = CSRF;
    init.body = JSON.stringify(opts.body || {});
  }
  let res;
  try {
    res = await fetch(BASE + 'api' + path, init);
  } catch (e) {
    throw new Error('Cannot reach the server');
  }
  if (opts.raw) return res;
  let data = {};
  try { data = await res.json(); } catch (e) { /* not json */ }
  if (res.status === 401 && path !== '/login') {
    showLogin('Your session has ended. Please sign in again.');
    throw new Error('Session ended');
  }
  if (!res.ok || data.ok === false) throw new Error(data.error || `Request failed (${res.status})`);
  return data;
}

function stopTimers() {
  state.timers.forEach(clearInterval);
  state.timers = [];
}

/* ------------------------------------------------------------------ modal */

function openModal(title, body, buttons) {
  const overlay = h('div', { class: 'overlay' });
  const close = () => { overlay.remove(); document.removeEventListener('keydown', onKey); };
  const onKey = (e) => { if (e.key === 'Escape') close(); };
  const foot = buttons && buttons.length ? h('div', { class: 'modal-foot' }, buttons.map((b) => b(close))) : null;
  const box = h('div', { class: 'modal', role: 'dialog', 'aria-modal': 'true' },
    h('div', { class: 'modal-head' }, h('h3', { text: title }),
      h('button', { class: 'btn btn-sm icon-btn', 'aria-label': 'Close', onclick: close }, icon('x'))),
    h('div', { class: 'modal-body' }, body), foot);
  overlay.addEventListener('mousedown', (e) => { if (e.target === overlay) close(); });
  document.addEventListener('keydown', onKey);
  overlay.append(box);
  document.body.append(overlay);
  const first = box.querySelector ? box.querySelector('input') : null;
  if (first && first.focus) first.focus();
  return { close, box };
}

const btn = (label, cls, onclick, ic) => (close) => {
  const b = h('button', { class: 'btn ' + (cls || ''), type: 'button' }, ic ? icon(ic) : null, label);
  b.addEventListener('click', () => onclick(close, b));
  return b;
};
const closeBtn = (label) => btn(label || 'Close', '', (close) => close());

function confirmBox(title, message, label, danger) {
  return new Promise((resolve) => {
    let done = false;
    const finish = (v, close) => { if (!done) { done = true; resolve(v); } close(); };
    const m = openModal(title, h('p', { text: message, style: 'margin:0;line-height:1.6' }), [
      btn('Cancel', '', (close) => finish(false, close)),
      btn(label || 'Confirm', danger ? 'btn-danger' : 'btn-primary', (close) => finish(true, close)),
    ]);
    m.box.parentNode.addEventListener('mousedown', (e) => { if (e.target === m.box.parentNode && !done) { done = true; resolve(false); } });
  });
}

/* ------------------------------------------------------------------ small widgets */

function field(label, input, hint) {
  return h('div', { class: 'field' }, h('label', { text: label }), input, hint ? h('div', { class: 'hint', text: hint }) : null);
}

function copyRow(label, value, mono) {
  return h('div', { class: 'row' }, h('span', { text: label }),
    h('div', { class: 'copy-box' }, h('code', { class: mono === false ? '' : 'mono', text: value }),
      h('button', { class: 'btn btn-sm icon-btn', type: 'button', 'aria-label': 'Copy ' + label, onclick: () => copyText(value) }, icon('copy'))));
}

function gauge(label) {
  const C = 2 * Math.PI * 52;
  const value = svgEl('circle', { class: 'value', cx: 60, cy: 60, r: 52, fill: 'none', 'stroke-width': 10, 'stroke-linecap': 'round', 'stroke-dasharray': C, 'stroke-dashoffset': C });
  const track = svgEl('circle', { class: 'track', cx: 60, cy: 60, r: 52, fill: 'none', 'stroke-width': 10 });
  const num = h('div', { class: 'gauge-num' });
  const sub = h('div', { class: 'gauge-sub' });
  const root = h('div', { class: 'card gauge' },
    h('div', { class: 'gauge-ring' }, svgEl('svg', { viewBox: '0 0 120 120' }, track, value), num),
    h('div', { class: 'gauge-label', text: label }), sub);
  return {
    root,
    set(p, text) {
      p = Math.max(0, Math.min(100, p || 0));
      value.setAttribute('stroke-dashoffset', String(C * (1 - p / 100)));
      value.style.stroke = level(p);
      num.replaceChildren(String(Math.round(p)), h('small', { text: '%' }));
      sub.textContent = text || '';
    },
  };
}

function sparkline() {
  const W = 300, H = 64;
  const down = svgEl('path', { class: 'line', d: '' });
  down.style.stroke = 'var(--good)';
  const up = svgEl('path', { class: 'line', d: '' });
  up.style.stroke = '#38bdf8';
  const svg = svgEl('svg', { class: 'spark', viewBox: `0 0 ${W} ${H}`, preserveAspectRatio: 'none' }, down, up);
  const path = (vals, max) => {
    if (vals.length < 2) return '';
    const step = W / (vals.length - 1);
    return vals.map((v, i) => `${i ? 'L' : 'M'}${(i * step).toFixed(1)},${(H - 4 - (v / max) * (H - 8)).toFixed(1)}`).join('');
  };
  return {
    svg,
    set(rx, tx) {
      const max = Math.max(1, ...rx, ...tx);
      down.setAttribute('d', path(rx, max));
      up.setAttribute('d', path(tx, max));
    },
  };
}

function kvList(keys) {
  const refs = {};
  const rows = keys.map(([key, label]) => {
    refs[key] = h('span', { text: '-' });
    return h('div', { class: 'kv-row' }, h('span', { text: label }), refs[key]);
  });
  return { root: h('div', { class: 'kv' }, rows), set(key, value) { refs[key].textContent = value; } };
}

function cardTitle(ic, text) {
  return h('div', { class: 'card-title' }, icon(ic), text);
}

/* ------------------------------------------------------------------ login + shell */

function showLogin(message) {
  stopTimers();
  const err = h('div', { class: 'form-error', text: message || '' });
  const user = h('input', { class: 'input', id: 'login-user', autocomplete: 'username', autocapitalize: 'none', spellcheck: 'false', required: true });
  const pass = h('input', { class: 'input', id: 'login-pass', type: 'password', autocomplete: 'current-password', required: true });
  const submit = h('button', { class: 'btn btn-primary btn-block', type: 'submit' }, 'Sign in');
  const form = h('form', { novalidate: true },
    field('Username', user), field('Password', pass), err, submit);
  form.addEventListener('submit', async (e) => {
    e.preventDefault();
    err.textContent = '';
    submit.disabled = true;
    try {
      const d = await api('/login', { method: 'POST', body: { username: user.value, password: pass.value } });
      CSRF = d.csrf;
      await boot();
    } catch (ex) {
      err.textContent = ex.message;
      submit.disabled = false;
      pass.value = '';
    }
  });
  document.getElementById('app').replaceChildren(
    h('div', { class: 'login-wrap' }, h('div', { class: 'login-card' },
      h('div', { class: 'brand' }, h('div', { class: 'logo' }, icon('logo')),
        h('div', null, h('h1', { text: 'VPN Manager' }), h('div', { class: 'brand-sub' }, 'by ', h('b', { text: 'Coldplay' })))),
      h('p', { class: 'lead', text: 'Sign in to manage your SSH tunnel users' }), form)));
  user.focus();
}

const PAGES = {
  dashboard: { title: 'Dashboard', icon: 'dashboard', render: pageDashboard },
  ssh: { title: 'SSH Manager', icon: 'p_ssh', render: pageSsh },
  xray: { title: 'Xray Manager', icon: 'p_xray', render: pageXray },
  openvpn: { title: 'OpenVPN Manager', icon: 'p_openvpn', render: pageOvpn },
  wireguard: { title: 'WireGuard Manager', icon: 'p_wireguard', render: (r) => pageWgc(r, 'wg') },
  amneziawg: { title: 'AmneziaWG Manager', icon: 'p_amneziawg', render: (r) => pageWgc(r, 'awg') },
  udpcustom: { title: 'UDP Custom', icon: 'p_udpcustom', render: pageUdpc },
  ethernova: { title: 'EtherNova Manager', icon: 'p_ethernova', render: (r) => pageWgc(r, 'ethernova') },
  slipstream: { title: 'QUICStorm Manager', icon: 'p_quicstorm', render: pageSlipstream },
  slowdns: { title: 'SlowDNS Manager', icon: 'p_slowdns', render: pageSlowdns },
  eclipse: { title: 'ECLIPSE Manager', icon: 'server', render: pageEclipse },
  backup: { title: 'Backup & Restore', icon: 'backup', render: pageBackup },
  settings: { title: 'Settings', icon: 'settings', render: pageSettings },
};

function applyTheme(theme) {
  document.documentElement.setAttribute('data-theme', theme);
  try { localStorage.setItem('sshm-theme', theme); } catch (e) { /* ignore */ }
}

function renderShell() {
  const nav = h('nav', { class: 'nav' }, Object.entries(PAGES).map(([key, p]) =>
    h('a', { href: '#/' + key, 'data-page': key }, icon(p.icon), p.title)));
  const sidebar = h('aside', { class: 'sidebar', id: 'sidebar' },
    h('div', { class: 'brand' }, h('div', { class: 'logo' }, icon('logo')),
      h('div', null, h('div', { class: 'brand-name', text: 'VPN Manager' }), h('div', { class: 'brand-sub' }, 'by ', h('b', { text: 'Coldplay' })))),
    nav,
    h('div', { class: 'sidebar-foot' }, 'Signed in as ', h('b', { text: ME.login }), h('br'), 'Version ' + ME.version));
  const title = h('h2', { id: 'page-title', text: 'Dashboard' });
  const themeBtn = h('button', { class: 'btn icon-btn', type: 'button', 'aria-label': 'Toggle theme' });
  const syncThemeIcon = () => themeBtn.replaceChildren(icon(document.documentElement.getAttribute('data-theme') === 'dark' ? 'sun' : 'moon'));
  themeBtn.addEventListener('click', () => {
    applyTheme(document.documentElement.getAttribute('data-theme') === 'dark' ? 'light' : 'dark');
    syncThemeIcon();
  });
  syncThemeIcon();
  const scrim = h('div', { class: 'scrim hidden', id: 'scrim' });
  const toggleMenu = (open) => {
    sidebar.classList.toggle('open', open);
    scrim.classList.toggle('hidden', !open);
  };
  scrim.addEventListener('click', () => toggleMenu(false));
  nav.addEventListener('click', () => toggleMenu(false));
  const logout = h('button', { class: 'btn', type: 'button' }, icon('logout'), 'Sign out');
  logout.addEventListener('click', async () => {
    try { await api('/logout', { method: 'POST' }); } catch (e) { /* ignore */ }
    showLogin('You have been signed out.');
  });
  document.getElementById('app').replaceChildren(h('div', { class: 'shell' },
    sidebar, scrim,
    h('div', { class: 'main' },
      h('header', { class: 'topbar' },
        h('button', { class: 'btn icon-btn menu-btn', type: 'button', 'aria-label': 'Menu', onclick: () => toggleMenu(true) }, icon('menu')),
        title, h('span', { class: 'pill hide-sm', id: 'uptime-pill' }), themeBtn, logout),
      h('main', { class: 'content', id: 'content' }))));
}

function route() {
  stopTimers();
  let key = (location.hash.replace(/^#\/?/, '') || 'dashboard');
  if (key === 'users') key = 'ssh';
  const page = PAGES[key] || PAGES.dashboard;
  const pageKey = PAGES[key] ? key : 'dashboard';
  state.page = pageKey;
  document.getElementById('page-title').textContent = page.title;
  document.querySelectorAll('.nav a').forEach((a) => a.classList.toggle('active', a.getAttribute('data-page') === pageKey));
  const content = document.getElementById('content');
  content.replaceChildren(h('div', { class: 'center-load' }, h('span', { class: 'spinner' })));
  Promise.resolve(page.render(content, pageKey)).catch((e) => {
    if (e.message !== 'Session ended') toast(e.message, 'bad');
  });
}

async function boot() {
  const d = await api('/me');
  CSRF = d.csrf;
  ME = d;
  INFO = null;
  renderShell();
  route();
}

/* ------------------------------------------------------------------ dashboard */

async function pageDashboard(root) {
  const g = { cpu: gauge('CPU'), mem: gauge('Memory'), swap: gauge('Swap'), disk: gauge('Disk') };
  const spark = sparkline();
  const netUp = h('div', { class: 'big up', text: '0 B/s' });
  const netDown = h('div', { class: 'big down', text: '0 B/s' });
  const netTotals = h('div', { class: 'hint', text: '' });
  const sys = kvList([['host', 'Hostname'], ['os', 'Operating system'], ['kernel', 'Kernel'], ['cpu', 'Processor'],
    ['load', 'Load average'], ['uptime', 'Uptime'], ['ip', 'IP address'], ['conn', 'TCP / UDP sockets']]);
  const ssh = kvList([['users', 'User accounts (SSH, OpenVPN, UDP)'], ['xin', 'Xray inbounds'], ['wgc', 'WireGuard clients'], ['awgc', 'AmneziaWG clients'], ['online', 'Online now'], ['conns', 'Active connections'], ['expired', 'Expired accounts'], ['paused', 'Paused users'], ['overq', 'Over data limit'],
    ['up', 'Uploaded (all users)'], ['down', 'Downloaded (all users)']]);
  const services = h('div', { class: 'svc' });
  const protoBox = h('div');

  root.replaceChildren(
    h('div', { class: 'cards c4' }, g.cpu.root, g.mem.root, g.swap.root, g.disk.root),
    h('h3', { class: 'section-title', text: 'Protocols' }),
    protoBox,
    h('div', { class: 'cards c2 section-gap' },
      h('div', { class: 'card' }, cardTitle('activity', 'Network'),
        h('div', { class: 'net-rows' },
          h('div', null, h('div', { class: 'lbl' }, icon('arrowup'), 'Upload'), netUp),
          h('div', null, h('div', { class: 'lbl' }, icon('arrowdown'), 'Download'), netDown)),
        spark.svg, netTotals),
      h('div', { class: 'card' }, cardTitle('server', 'System'), sys.root)),
    h('div', { class: 'cards c2 section-gap' },
      h('div', { class: 'card' }, cardTitle('users', 'Accounts and clients'), ssh.root),
      h('div', { class: 'card' }, cardTitle('cpu', 'Services'), services)));

  const tick = async () => {
    const [s, u, pr] = await Promise.all([api('/status'), api('/users'), api('/protocols')]);
    protoBox.replaceChildren(protocolCards(pr.protocols));
    ssh.set('xin', String(pr.counts.xray_inbounds)); ssh.set('wgc', String(pr.counts.wg_clients)); ssh.set('awgc', String(pr.counts.awg_clients));
    g.cpu.set(s.cpu, `${s.cores} core${s.cores > 1 ? 's' : ''} · load ${s.load[0]}`);
    g.mem.set(pct(s.mem.used, s.mem.total), `${fmtBytes(s.mem.used)} / ${fmtBytes(s.mem.total)}`);
    g.swap.set(pct(s.mem.swap_used, s.mem.swap_total), s.mem.swap_total ? `${fmtBytes(s.mem.swap_used)} / ${fmtBytes(s.mem.swap_total)}` : 'No swap configured');
    g.disk.set(pct(s.disk.used, s.disk.total), `${fmtBytes(s.disk.used)} / ${fmtBytes(s.disk.total)}`);
    netUp.textContent = fmtRate(s.net.tx_rate);
    netDown.textContent = fmtRate(s.net.rx_rate);
    netTotals.textContent = `Since boot: ${fmtBytes(s.net.tx_total)} sent · ${fmtBytes(s.net.rx_total)} received`;
    spark.set(s.history.map((p) => p.rx), s.history.map((p) => p.tx));
    sys.set('host', s.hostname); sys.set('os', s.os); sys.set('kernel', s.kernel); sys.set('cpu', s.cpu_model);
    sys.set('load', s.load.join(' / ')); sys.set('uptime', fmtUptime(s.uptime)); sys.set('ip', s.ip || '-');
    sys.set('conn', `${s.tcp} / ${s.udp}`);
    const pill = document.getElementById('uptime-pill');
    if (pill) pill.replaceChildren('Uptime ', h('b', { text: fmtUptime(s.uptime) }));
    const sm = u.summary;
    ssh.set('users', String(sm.total)); ssh.set('online', String(sm.online_users)); ssh.set('conns', String(sm.connections));
    ssh.set('expired', String(sm.expired)); ssh.set('paused', String(sm.paused || 0)); ssh.set('overq', String(sm.over_quota || 0)); ssh.set('up', fmtBytes(sm.up)); ssh.set('down', fmtBytes(sm.down));
    services.replaceChildren(...s.services.map((v) => h('div', null,
      h('span', { class: 'dot ' + (v.state === 'active' ? 'good' : (v.state === 'unknown' || v.state === 'off') ? '' : 'bad') }),
      h('span', { text: v.label }))));
  };
  await tick();
  state.timers.push(setInterval(() => tick().catch(() => {}), 3000));
}


/* ------------------------------------------------------------------ protocols */

/* ------------------------------------------------------------------ protocols overview */

const STATE_TEXT = { active: 'Running', off: 'Stopped', unset: 'Not configured', missing: 'Not installed' };

function protocolCards(list) {
  const icons = { ssh: 'p_ssh', xray: 'p_xray', openvpn: 'p_openvpn', wireguard: 'p_wireguard', amneziawg: 'p_amneziawg', udpcustom: 'p_udpcustom', slowdns: 'p_slowdns', slipstream: 'p_quicstorm', ethernova: 'p_ethernova', eclipse: 'server' };
  const tints = { ssh: '#60a5fa', xray: '#00d9ff', openvpn: '#ff983d', wireguard: '#ef5350', amneziawg: '#ff7043', udpcustom: '#ffca28', slowdns: '#00e69a', slipstream: '#26c6da', ethernova: '#7c4dff', eclipse: '#ab47bc' };
  return h('div', { class: 'proto-grid' }, list.map((p) =>
    h('a', { class: 'proto', href: '#/' + p.page },
      h('div', { class: 'pico', style: tints[p.key] ? 'color:' + tints[p.key] : '' }, icon(icons[p.key] || 'server')),
      h('div', { class: 'ptxt' }, h('h3', { text: p.label }), h('div', { class: 'psub', text: p.detail || '' }),
        h('div', { class: 'pstat' + (p.state === 'active' ? ' on' : ''), text: STATE_TEXT[p.state] || p.state })))));
}

function stateBadge(state) {
  const cls = state === 'active' ? 'good' : state === 'off' ? 'bad' : 'off';
  return h('span', { class: 'badge ' + cls }, h('span', { class: 'dot ' + (cls === 'off' ? '' : cls) }), STATE_TEXT[state] || state);
}

function textBox(text, rows) {
  const ta = h('textarea', { class: 'input mono', rows: String(rows || 8), spellcheck: 'false' });
  ta.value = text;
  ta.readOnly = true;
  return h('div', null, ta, h('div', { class: 'section-gap' },
    h('button', { class: 'btn btn-sm', type: 'button', onclick: () => copyText(text) }, icon('copy'), 'Copy')));
}

function downloadText(name, text) {
  const a = h('a', { href: URL.createObjectURL(new Blob([text], { type: 'text/plain' })), download: name });
  document.body.append(a); a.click(); a.remove();
}

function recordsCard(title, d) {
  return h('div', { class: 'card section-gap' }, cardTitle('server', title),
    h('div', { class: 'table-wrap' }, h('table', { style: 'min-width:0' },
      h('thead', null, h('tr', null, ['Type', 'Name', 'Value'].map((t) => h('th', { text: t })))),
      h('tbody', null, d.records.map((r) => h('tr', null, h('td', { text: r.type }), h('td', { class: 'mono', text: r.name }), h('td', { class: 'mono', text: r.value })))))),
    h('p', { class: 'hint', text: `Create these at your DNS provider (turn the CDN proxy / orange cloud OFF). Resolvers then send queries for ${d.domain} to this server on UDP ${d.port}.` }));
}

/* ------------------------------------------------------------------ WireGuard / AmneziaWG */

async function pageWgc(root, kind) {
  const call = (body) => api('/wgc', { method: 'POST', body: Object.assign({ kind }, body) });
  const d = await call({ action: 'list' });
  const label = d.label;
  if (!d.installed) {
    root.replaceChildren(h('div', { class: 'card' }, cardTitle('key', label + ' Manager'),
      h('p', { text: `${label} is not installed on this server. Re-run the installer to add it.` })));
    return;
  }
  const name = h('input', { class: 'input', placeholder: 'client name, for example phone1', maxlength: '32', spellcheck: 'false', autocapitalize: 'none' });
  const result = h('div');
  const showConfig = (n, text) => result.replaceChildren(h('div', { class: 'card section-gap' }, cardTitle('key', `Profile: ${n}`),
    h('p', { class: 'hint', text: `Import this in the app (Settings > ${label}) or in the official ${label} app.` }), textBox(text, 14),
    h('div', { class: 'section-gap' }, h('button', { class: 'btn btn-sm', type: 'button', onclick: () => downloadText(n + (kind === 'ethernova' ? '.txt' : '.conf'), text) }, icon('download'), kind === 'ethernova' ? 'Download .txt' : 'Download .conf'))));
  const add = h('button', { class: 'btn btn-primary', type: 'button' }, icon('plus'), 'Create client');
  add.addEventListener('click', async () => {
    add.disabled = true;
    try {
      const r = await call({ action: 'add', name: name.value.trim() });
      toast('Client created', 'good');
      showConfig(r.name, r.config);
      const l = await call({ action: 'list' });
      renderList(l.clients);
      name.value = '';
    } catch (e) { toast(e.message, 'bad'); }
    add.disabled = false;
  });
  const listBox = h('div');
  const renderList = (clients) => listBox.replaceChildren(clients.length ? h('div', { class: 'table-wrap' }, h('table', { style: 'min-width:0' },
    h('thead', null, h('tr', null, h('th', { text: 'Client' }), h('th', { text: '' }))),
    h('tbody', null, clients.map((n) => h('tr', null, h('td', { text: n }), h('td', { style: 'text-align:right;white-space:nowrap' },
      h('button', { class: 'btn btn-sm', type: 'button', onclick: async () => { try { showConfig(n, (await call({ action: 'show', name: n })).config); } catch (e) { toast(e.message, 'bad'); } } }, 'Show'), ' ',
      h('button', { class: 'btn btn-sm btn-danger', type: 'button', onclick: async () => {
        if (!(await confirmBox('Delete client', `Remove ${n}? Its profile stops working.`, 'Delete', true))) return;
        try { await call({ action: 'remove', name: n }); toast('Client removed', 'good'); result.replaceChildren(); renderList((await call({ action: 'list' })).clients); } catch (e) { toast(e.message, 'bad'); }
      } }, 'Delete'))))))) : h('p', { class: 'hint', text: 'No clients yet.' }));
  renderList(d.clients);
  root.replaceChildren(
    h('div', { class: 'card' }, h('div', { class: 'port-head' }, cardTitle(kind === 'ethernova' ? 'p_ethernova' : 'key', `${label} server`), stateBadge(d.active ? 'active' : 'off')),
      copyRow('Server', d.host || '-'), copyRow(kind === 'ethernova' ? 'TCP port' : 'UDP port', String(d.port)),
      h('p', { class: 'hint', text: kind === 'ethernova' ? 'Open this port in your VPS provider firewall too. Each user signs in with their own username and password.' : 'Open this UDP port in your VPS provider firewall too. Each client gets its own key and address.' })),
    h('div', { class: 'card section-gap' }, cardTitle('users', 'Clients'), field(kind === 'ethernova' ? 'New user' : 'New client', name), add, h('div', { class: 'section-gap' }, listBox)),
    result);
}

/* ------------------------------------------------------------------ UDP Custom */

async function pageUdpc(root) {
  const d = await api('/udpcustom');
  if (!d.installed) {
    root.replaceChildren(h('div', { class: 'card' }, cardTitle('activity', 'UDP Custom'),
      h('p', { text: 'UDP Custom is not installed. Re-run the installer. Build log: /tmp/udpcustom-build.log' })));
    return;
  }
  root.replaceChildren(h('div', { class: 'card' }, h('div', { class: 'port-head' }, cardTitle('activity', 'UDP Custom server'), stateBadge(d.active ? 'active' : 'off')),
    copyRow('Server host', d.host), copyRow('Port range', d.range), copyRow('Server listens on UDP', d.listen), copyRow('Password', d.password), copyRow('Forwards to', d.target),
    h('p', { class: 'hint', text: 'In the app choose UDP Custom, enter the host, the port range and this password, then sign in with an SSH account. Shell: udpcustom-info' })));
}

/* ------------------------------------------------------------------ ECLIPSE */

async function pageEclipse(root) {
  const d = await api('/eclipse');
  if (!d.installed) {
    root.replaceChildren(h('div', { class: 'card' }, cardTitle('server', 'ECLIPSE'),
      h('p', { text: 'ECLIPSE is not installed. The installer builds it with Rust (this project\'s own protocol, native/eclipse). Build log: /tmp/eclipse-build.log. Re-run the installer to retry.' })));
    return;
  }
  const target = h('input', { class: 'input mono', placeholder: '127.0.0.1:22', spellcheck: 'false', autocapitalize: 'none' });
  target.value = d.target || '';
  const port = h('input', { class: 'input', type: 'number', min: '1', max: '65535', inputmode: 'numeric' });
  port.value = d.port || '443';
  const save = h('button', { class: 'btn btn-primary', type: 'button' }, icon('server'), 'Apply');
  save.addEventListener('click', async () => {
    save.disabled = true;
    try { await api('/eclipse', { method: 'POST', body: { target: target.value.trim(), port: port.value } }); toast('ECLIPSE applied', 'good'); await pageEclipse(root); }
    catch (e) { toast(e.message, 'bad'); save.disabled = false; }
  });
  const regen = h('button', { class: 'btn btn-danger', type: 'button' }, icon('refresh'), 'New passphrase');
  regen.addEventListener('click', async () => {
    if (!(await confirmBox('New passphrase', 'Clients using the old passphrase can no longer connect until they are updated.', 'Create', true))) return;
    try { await api('/eclipse/regen-psk', { method: 'POST' }); toast('New passphrase created', 'good'); await pageEclipse(root); } catch (e) { toast(e.message, 'bad'); }
  });
  root.replaceChildren(
    h('div', { class: 'card' }, h('div', { class: 'port-head' }, cardTitle('server', 'ECLIPSE server'), stateBadge(d.active ? 'active' : 'off')),
      h('p', { class: 'hint', text: 'SSH or Xray carried inside a real TLS connection to a real certificate, with a short authenticated step inside that tunnel. Anyone without the passphrase is handed to an ordinary local web page instead of any sign a tunnel exists.' }),
      copyRow('Server', `${d.host}:${d.port}`), copyRow('Camouflage domain (SNI)', d.sni), copyRow('Passphrase', d.psk),
      d.self_signed ? copyRow('Certificate pin (self-signed)', d.fingerprint) : h('p', { class: 'hint', text: 'Using the real certificate for ' + d.sni + ' — no pin needed in the app.' }),
      h('p', { class: 'hint', text: 'In the app choose ECLIPSE, enter the server, domain and passphrase above, then sign in with an SSH account (or point an Xray profile at it).' })),
    h('div', { class: 'card section-gap' }, cardTitle('settings', 'Change port / forwarding target'),
      h('div', { class: 'field' }, h('label', { text: 'Public port' }), port),
      h('div', { class: 'field' }, h('label', { text: 'Forwards to (host:port)' }), target),
      h('p', { class: 'hint', text: 'Point this at an SSH port for SSH over ECLIPSE, or at a local Xray inbound\'s port to carry Xray/V2Ray over ECLIPSE instead.' }),
      h('div', { class: 'btn-row' }, save, regen)));
}

/* ------------------------------------------------------------------ Slipstream */

async function pageSlipstream(root) {
  const d = await api('/slipstream');
  if (!d.installed) {
    root.replaceChildren(h('div', { class: 'card' }, cardTitle('p_quicstorm', 'QUICStorm Manager'),
      h('p', { text: 'QUICStorm is not installed. The installer builds it with Rust (needs about 1 GB of free RAM). Build log: /tmp/slipstream-build.log. Re-run the installer to retry.' })));
    return;
  }
  const domain = h('input', { class: 'input', placeholder: 'ns.coldplay.com (empty = off)', spellcheck: 'false', autocapitalize: 'none' });
  domain.value = d.domain || '';
  const pub = h('input', { class: 'input', type: 'number', min: '1', max: '65535', inputmode: 'numeric' });
  pub.value = d.public_port || '53';
  const save = h('button', { class: 'btn btn-primary', type: 'button' }, icon('server'), 'Apply');
  save.addEventListener('click', async () => {
    save.disabled = true;
    try { await api('/slipstream', { method: 'POST', body: { domain: domain.value.trim(), public_port: pub.value } }); toast('QUICStorm applied', 'good'); await pageSlipstream(root); }
    catch (e) { toast(e.message, 'bad'); save.disabled = false; }
  });
  const regen = h('button', { class: 'btn btn-danger', type: 'button' }, icon('refresh'), 'New certificate');
  regen.addEventListener('click', async () => {
    if (!(await confirmBox('New certificate', 'Clients that pin the old certificate must be updated, otherwise they cannot connect.', 'Create', true))) return;
    try { await api('/slipstream/regen-cert', { method: 'POST' }); toast('New certificate created', 'good'); await pageSlipstream(root); } catch (e) { toast(e.message, 'bad'); }
  });
  root.replaceChildren(
    d.enabled ? recordsCard('DNS records for ' + d.domain, { records: d.records, domain: d.domain, port: d.public_port })
      : h('div', { class: 'callout info' }, 'Enter the nameserver (a name you control, for example ns.coldplay.com), apply, then create the DNS records shown here. Clients put this same nameserver in the app.'),
    h('div', { class: 'card section-gap' }, h('div', { class: 'port-head' }, cardTitle('p_quicstorm', 'QUICStorm server (QUIC over DNS)'), stateBadge(d.active ? 'active' : (d.enabled ? 'off' : 'unset'))),
      field('Nameserver (NS)', domain, 'For example ns.coldplay.com. Clients enter this same name in the app.'), field('Public UDP port', pub, 'Resolvers use 53. SlowDNS and QUICStorm cannot both own port 53 on one IP: give one of them another port and use direct mode in the app.'), save),
    d.enabled ? h('div', { class: 'card section-gap' }, cardTitle('key', 'App settings (Settings > QUICStorm)'),
      copyRow('Nameserver (NS)', d.domain), copyRow('DNS resolver', 'for example 8.8.8.8 (or ' + (d.ip || 'server IP') + ':' + d.public_port + ' with Direct to server)'),
      copyRow('Certificate SHA-256', d.fingerprint || '-'), h('p', { class: 'hint', text: 'Server certificate (paste into the app to pin the server, optional):' }), textBox(d.cert, 8),
      h('p', { class: 'hint', text: `The tunnel forwards to SSH on port ${d.ssh_port}: sign in with an SSH account.` }), h('div', { class: 'section-gap' }, regen)) : null);
}

/* ------------------------------------------------------------------ Xray inbounds */

const XRAY_PROTOS = [['vless', 'VLESS'], ['vmess', 'VMess'], ['trojan', 'Trojan'], ['shadowsocks', 'Shadowsocks']];
const XRAY_NETS = [['tcp', 'TCP'], ['ws', 'WebSocket'], ['grpc', 'gRPC'], ['xhttp', 'XHTTP']];

function selectEl(opts, value) {
  const s = h('select', { class: 'input' }, opts.map(([v, l]) => h('option', { value: v, text: l })));
  s.value = value;
  return s;
}
const randPort = () => 20000 + Math.floor(Math.random() * 40000);
const numBadge = (cls, n, title) => h('span', { class: 'badge ' + cls, title, text: String(n) });
const countBadges = (n) => h('span', { class: 'chips' },
  numBadge('good', n.active, 'Active'), numBadge('off', n.disabled, 'Disabled'),
  numBadge('bad', n.depleted, 'Expired or over the data limit'), numBadge('info', n.online, 'Online now'));

function xrayInstallView(root, d) {
  const log = h('pre', { class: 'mono hint', style: 'white-space:pre-wrap;max-height:260px;overflow:auto;margin:14px 0 0' });
  const b = h('button', { class: 'btn btn-primary', type: 'button' }, icon('download'), 'Retry installation');
  const paint = (x) => { log.textContent = (x.install_log || []).join('\n'); b.disabled = !!x.installing; };
  const poll = () => {
    const t = setInterval(async () => {
      try {
        const x = await api('/xray');
        paint(x);
        if (!x.installing) { clearInterval(t); if (x.installed) route(); }
      } catch (e) { clearInterval(t); }
    }, 2000);
    state.timers.push(t);
  };
  b.addEventListener('click', async () => {
    b.disabled = true;
    try { await api('/xray/install', { method: 'POST' }); poll(); } catch (e) { toast(e.message, 'bad'); b.disabled = false; }
  });
  paint(d);
  if (d.installing) poll();
  root.replaceChildren(h('div', { class: 'card' }, cardTitle('activity', 'Xray Manager'),
    h('p', { text: 'Xray-core is not installed. The installer normally does this automatically, so the download probably failed during setup.' }),
    h('div', { class: 'callout info', text: 'Check that the server has internet access, then try again here (or use menu option 13).' }),
    h('div', { class: 'section-gap' }, b), log));
}

async function pageXray(root) {
  let d = await api('/xray');
  if (!d.installed) { xrayInstallView(root, d); return; }
  const expanded = new Set();
  let query = '';
  const strip = h('div', { class: 'stat-strip' });
  const tbody = h('tbody');
  const note = h('div', { class: 'callout hidden section-gap' });
  const search = h('input', { class: 'input', placeholder: 'Search remark, port or client...', 'aria-label': 'Search inbounds' });
  const act = (ic, label, fn, danger) => h('button', { class: 'btn btn-sm icon-btn' + (danger ? ' btn-danger' : ''), type: 'button', title: label, 'aria-label': label, onclick: fn }, icon(ic));

  async function load() { d = await api('/xray'); render(); }
  async function post(path, body, msg) {
    try {
      await api(path, { method: 'POST', body: body || {} });
      if (msg) toast(msg, 'good');
      await load();
    } catch (e) { if (e.message !== 'Session ended') toast(e.message, 'bad'); }
  }

  function render() {
    const s = d.summary;
    const mini = (label, ...kids) => h('div', { class: 'mini' }, h('div', { class: 'lbl', text: label }), h('div', { class: 'val', style: 'font-size:18px' }, ...kids));
    strip.replaceChildren(
      mini('Total Sent / Received', `${fmtBytes(s.up)} / ${fmtBytes(s.down)}`),
      mini('Total Usage', fmtBytes(s.up + s.down)),
      mini('All Time Total Usage', fmtBytes(s.all)),
      mini('Total Inbounds', String(s.inbounds)),
      mini('Clients', countBadges(s.counts)));
    note.textContent = 'Xray-core is not running although clients are active. Check: journalctl -u ws-xray -n 30';
    note.classList.toggle('hidden', d.active || !s.counts.active);
    const q = query.toLowerCase();
    const list = d.inbounds.filter((ib) => !q || ib.remark.toLowerCase().includes(q) || String(ib.port).includes(q)
      || ib.clients.some((c) => c.email.toLowerCase().includes(q)));
    if (!list.length) {
      tbody.replaceChildren(h('tr', null, h('td', { colspan: '9' }, h('div', { class: 'empty' }, icon('activity'),
        h('div', { text: d.inbounds.length ? 'No inbounds match your search.' : 'No inbounds yet. Click "Add inbound" to create the first one.' })))));
      return;
    }
    tbody.replaceChildren(...list.flatMap((ib) => inboundRows(ib)));
  }

  function inboundRows(ib) {
    const open = expanded.has(ib.id);
    const toggleBtn = h('button', { class: 'btn btn-sm icon-btn', type: 'button', 'aria-label': 'Show clients', onclick: () => { if (open) expanded.delete(ib.id); else expanded.add(ib.id); render(); } }, icon(open ? 'minus' : 'plus'));
    const tags = [h('span', { class: 'tag p', text: ib.protocol }), ib.protocol === 'shadowsocks' ? null : h('span', { class: 'tag n', text: ib.network }),
      ib.security === 'tls' ? h('span', { class: 'tag t', text: 'TLS' }) : null];
    const row = h('tr', null,
      h('td', null, h('div', { class: 'user-cell' }, toggleBtn, h('span', { text: String(ib.id) }))),
      h('td', null, h('button', { class: 'switch' + (ib.enabled ? ' on' : ''), type: 'button', 'aria-label': 'Enable or disable inbound', onclick: () => post(`/xray/inbounds/${ib.id}/toggle`) })),
      h('td', { text: ib.remark }),
      h('td', { text: String(ib.port) }),
      h('td', null, tags),
      h('td', null, countBadges(ib.counts)),
      h('td', null, h('span', { class: 'badge off' }, h('span', { class: 'up' }, '↑ ' + fmtBytes(ib.up)), ' ', h('span', { class: 'down' }, '↓ ' + fmtBytes(ib.down)))),
      h('td', null, h('span', { class: 'badge off', text: fmtBytes(ib.all) })),
      h('td', null, h('div', { class: 'actions' },
        act('edit', 'Edit inbound', () => inboundModal(ib)),
        act('plus', 'Add client', () => clientModal(ib, null)),
        act('reset', 'Reset traffic', () => resetInbound(ib)),
        act('trash', 'Delete inbound', () => deleteInbound(ib), true))));
    const out = [row];
    if (open) {
      const clients = ib.clients.length ? h('div', { class: 'table-wrap' }, h('table', { class: 'sub-table' },
        h('thead', null, h('tr', null, ['Client', 'Status', 'Traffic', 'All time', 'Expires', ''].map((t) => h('th', { text: t })))),
        h('tbody', null, ib.clients.map((c) => clientRow(ib, c))))) : h('div', { class: 'hint', text: 'This inbound has no clients. An inbound without clients is not started.' });
      out.push(h('tr', { class: 'sub-row' }, h('td', { colspan: '9' }, clients)));
    }
    return out;
  }

  function clientRow(ib, c) {
    const badge = c.state === 'disabled' ? h('span', { class: 'badge off', text: 'Disabled' })
      : c.state === 'expired' ? h('span', { class: 'badge bad', text: 'Expired' })
        : c.state === 'quota' ? h('span', { class: 'badge bad', text: 'Limit reached' })
          : c.online ? h('span', { class: 'badge good' }, h('span', { class: 'dot good' }), 'Online')
            : h('span', { class: 'badge info', text: 'Active' });
    const exp = c.expires ? `${c.expires} (${c.days_left < 0 ? 'expired' : c.days_left + ' d'})` : 'Never';
    const base = `/xray/inbounds/${ib.id}/clients/${encodeURIComponent(c.email)}`;
    return h('tr', null,
      h('td', { text: c.email }), h('td', null, badge),
      h('td', null, h('span', { class: 'up' }, '↑ ' + fmtBytes(c.up)), ' ', h('span', { class: 'down' }, '↓ ' + fmtBytes(c.down)),
        c.quota_bytes > 0 ? h('span', { class: 'muted', text: ` / ${fmtBytes(c.quota_bytes)}` }) : null),
      h('td', { text: fmtBytes(c.all) }), h('td', { text: exp }),
      h('td', null, h('div', { class: 'actions' },
        act('copy', 'Copy connection link', () => copyText((c.links || [c.link]).join('\n'))),
        h('button', { class: 'btn btn-sm', type: 'button', onclick: () => exportQr(c) }, 'QR Code'),
        act('edit', 'Edit client', () => clientModal(ib, c)),
        act(c.enabled ? 'pause' : 'play', c.enabled ? 'Disable client' : 'Enable client', () => post(`${base}/toggle`)),
        act('reset', 'Reset traffic', () => post(`${base}/reset-usage`, {}, 'Traffic reset')),
        act('trash', 'Delete client', async () => {
          if (await confirmBox('Delete client', `Delete ${c.email}? Their connections are dropped.`, 'Delete', true)) post(`${base}/delete`, {}, `${c.email} deleted`);
        }, true))));
  }

  async function exportQr(c) {
    const status = h('p', { text: 'Generating QR code…' });
    const content = h('div', null, status, h('p', { class: 'hint', text: 'Scan with your VPN app on another phone. This code contains private connection credentials.' + ((c.links || []).length > 1 ? ' The code holds the first external proxy; Copy all links has every one.' : '') }));
    const modal = openModal('Export configuration — ' + c.email, content, [btn((c.links || []).length > 1 ? 'Copy all links' : 'Copy link', '', () => copyText((c.links || [c.link]).join('\n'))), closeBtn('Close')]);
    try {
      const result = await api('/xray/export-qr', { method: 'POST', body: { link: c.link } });
      if (!modal.box.isConnected) return;
      const src = 'data:image/png;base64,' + result.png;
      status.replaceChildren(h('img', { src, alt: 'Connection configuration QR code', style: 'display:block;width:100%;max-width:420px;height:auto;margin:auto;background:white' }));
      content.append(h('a', { class: 'btn', href: src, download: 'xray-config.png' }, 'Download QR image'));
    } catch (e) { status.textContent = e.message; }
  }

  async function resetInbound(ib) {
    if (await confirmBox('Reset traffic', `Set the traffic counters of ${ib.remark} and all its clients back to zero?`, 'Reset', false)) post(`/xray/inbounds/${ib.id}/reset-usage`, {}, 'Traffic reset');
  }
  async function deleteInbound(ib) {
    if (await confirmBox('Delete inbound', `Delete ${ib.remark} (port ${ib.port}) with its ${ib.clients.length} client(s)? Their connections are dropped.`, 'Delete', true)) post(`/xray/inbounds/${ib.id}/delete`, {}, `${ib.remark} deleted`);
  }

  function idInput(value = '') {
    const input = h('input', { class: 'input mono', autocomplete: 'off', value, placeholder: 'Blank = random UUID; e.g. coldplay' });
    const row = h('div', { class: 'input-row' }, input, h('button', { class: 'btn', type: 'button', onclick: () => {
      const a = crypto.getRandomValues(new Uint8Array(16)); a[6] = (a[6] & 15) | 64; a[8] = (a[8] & 63) | 128;
      const x = Array.from(a, n => n.toString(16).padStart(2, '0')).join('');
      input.value = [x.slice(0,8),x.slice(8,12),x.slice(12,16),x.slice(16,20),x.slice(20)].join('-');
    } }, 'Generate UUID'));
    return { input, row };
  }

  function inboundModal(ib, imported = null) {
    const edit = !!ib;
    const f = ib || imported || { remark: '', protocol: 'vless', port: randPort(), network: 'ws', security: 'none', host: '', path: '/', service: 'grpc', method: d.ss_methods[0] };
    const err = h('div', { class: 'form-error' });
    const remark = h('input', { class: 'input', autocomplete: 'off', placeholder: 'e.g. v2ray', value: f.remark });
    const proto = selectEl(XRAY_PROTOS, f.protocol);
    proto.disabled = edit;
    const port = h('input', { class: 'input', type: 'number', min: '1', max: '65535', value: String(f.port) });
    const net = selectEl(XRAY_NETS, f.network);
    const sec = selectEl([['none', 'None'], ['tls', 'TLS']], f.security);
    const host = h('input', { class: 'input', autocomplete: 'off', placeholder: 'optional', value: f.host });
    const path = h('input', { class: 'input mono', value: f.path });
    const service = h('input', { class: 'input mono', value: f.service });
    const method = selectEl(d.ss_methods.map((m) => [m, m]), f.method);
    const certFile = h('input', { class: 'input mono', value: f.cert_file || '', placeholder: '/etc/letsencrypt/live/example.com/fullchain.pem' });
    const keyFile = h('input', { class: 'input mono', value: f.key_file || '', placeholder: '/etc/letsencrypt/live/example.com/privkey.pem' });
    const sni = h('input', { class: 'input', value: f.sni || '', placeholder: 'example.com' });
    const tlsFields = h('div', { class: 'card section-gap' }, field('TLS certificate file (public key)', certFile, 'Filled from the certificate installed with SSH. You can change it.'), field('TLS private key file (privkey.pem)', keyFile, 'Filled from the certificate installed with SSH. You can change it.'), field('TLS SNI', sni, 'Client server name; blank uses Host or panel address.'));
    const ext = { on: !!f.external_proxy_on, rows: (f.external_proxy || []).map((r) => ({ dest: r.dest, port: r.port, tls: r.tls, remark: r.remark || '' })) };
    const extList = h('div', { class: 'ext-list' });
    const extSwitch = h('button', { class: 'switch' + (ext.on ? ' on' : ''), type: 'button', 'aria-label': 'External proxy' });
    const extAdd = h('button', { class: 'btn btn-sm icon-btn', type: 'button', 'aria-label': 'Add external proxy' }, icon('plus'));
    const newExt = () => ({ dest: '', port: Number(port.value) || 443, tls: 'same', remark: '' });
    const drawExt = () => {
      extSwitch.classList.toggle('on', ext.on);
      extList.classList.toggle('hidden', !ext.on);
      extList.replaceChildren(...ext.rows.map((r, i) => {
        const dest = h('input', { class: 'input', placeholder: 'Address or IP', value: r.dest, 'aria-label': 'External proxy address' });
        const eport = h('input', { class: 'input', type: 'number', min: '1', max: '65535', value: String(r.port), style: 'max-width:96px', 'aria-label': 'External proxy port' });
        const etls = selectEl([['same', 'Same'], ['tls', 'TLS'], ['none', 'None']], r.tls);
        etls.style.maxWidth = '96px';
        const remarkIn = h('input', { class: 'input', placeholder: 'Remark', value: r.remark, style: 'max-width:140px', 'aria-label': 'External proxy remark' });
        dest.addEventListener('input', () => { r.dest = dest.value.trim(); });
        eport.addEventListener('input', () => { r.port = Number(eport.value); });
        etls.addEventListener('change', () => { r.tls = etls.value; });
        remarkIn.addEventListener('input', () => { r.remark = remarkIn.value.trim(); });
        const del = h('button', { class: 'btn btn-sm icon-btn', type: 'button', 'aria-label': 'Remove external proxy' }, icon('trash'));
        del.addEventListener('click', () => { ext.rows.splice(i, 1); if (!ext.rows.length) ext.on = false; drawExt(); });
        return h('div', { class: 'input-row', style: 'flex-wrap:wrap;margin-bottom:8px' }, dest, eport, etls, remarkIn, del);
      }));
    };
    extSwitch.addEventListener('click', () => { ext.on = !ext.on; if (ext.on && !ext.rows.length) ext.rows.push(newExt()); drawExt(); });
    extAdd.addEventListener('click', () => { ext.on = true; ext.rows.push(newExt()); drawExt(); });
    drawExt();
    const extField = field('External proxy', h('div', null, h('div', { class: 'input-row', style: 'align-items:center;margin-bottom:8px' }, extSwitch, extAdd), extList),
      'Client links use these addresses and ports instead of this server\'s (for example a CDN or a fronting IP). TLS: Same keeps the inbound setting.');
    const sshOnly = { on: !!f.ssh_only };
    const sshOnlySwitch = h('button', { class: 'switch' + (sshOnly.on ? ' on' : ''), type: 'button', 'aria-label': 'SSH only' });
    sshOnlySwitch.addEventListener('click', () => { sshOnly.on = !sshOnly.on; sshOnlySwitch.classList.toggle('on', sshOnly.on); });
    const sshOnlyField = field('SSH only (SSH over XHTTP)', sshOnlySwitch,
      'Clients of this inbound can only reach the SSH port of this server (127.0.0.1:' + (d.ssh_port || 22) + '). Use it for the app\'s SSH over XHTTP mode.');
    const custom = idInput(f.client_id || '');
    const customField = field('Initial client UUID / custom ID', custom.row, 'VLESS only. Blank generates a random UUID.');
    const fPath = field('Path', path), fSvc = field('gRPC service name', service), fMethod = field('Cipher', method);
    const sync = () => {
      const ss = proto.value === 'shadowsocks';
      if (ss) { net.value = 'tcp'; sec.value = 'none'; }
      net.disabled = ss; sec.disabled = ss;
      tlsFields.classList.toggle('hidden', sec.value !== 'tls');
      if (sec.value === 'tls' && d.tls_defaults) {
        if (!certFile.value.trim()) certFile.value = d.tls_defaults.cert;
        if (!keyFile.value.trim()) keyFile.value = d.tls_defaults.key;
      }
      customField.classList.toggle('hidden', edit || proto.value !== 'vless');
      fPath.classList.toggle('hidden', !(net.value === 'ws' || net.value === 'xhttp'));
      fSvc.classList.toggle('hidden', net.value !== 'grpc');
      fMethod.classList.toggle('hidden', !ss);
    };
    [proto, net, sec].forEach((el) => el.addEventListener('change', sync));
    sync();
    const body = h('div', null,
      field('Remark', remark),
      h('div', { class: 'grid-2' }, field('Protocol', proto, edit ? 'The protocol cannot change after creation.' : ''),
        field('Port', h('div', { class: 'input-row' }, port, h('button', { class: 'btn', type: 'button', onclick: () => { port.value = String(randPort()); } }, 'Random')))),
      h('div', { class: 'grid-2' }, field('Transport', net), field('Security', sec)),
      imported ? h('p',{class:'hint',text:'Original remote address: '+imported.source+' (local inbound uses this VPS address)'}) : null, customField, fMethod, field('Transport Host', host, 'Optional transport host; also used as fallback SNI.'), fPath, fSvc, tlsFields, extField, sshOnlyField, err);
    openModal(edit ? `Edit ${f.remark}` : 'Add inbound', body, [closeBtn('Cancel'), btn(edit ? 'Save changes' : 'Create inbound', 'btn-primary', async (close, b) => {
      err.textContent = '';
      b.disabled = true;
      try {
        const payload = { remark: remark.value, protocol: proto.value, port: Number(port.value), network: net.value, security: sec.value, host: host.value, path: path.value, service: service.value, method: method.value, cert_file: certFile.value, key_file: keyFile.value, sni: sni.value, external_proxy_on: ext.on, external_proxy: ext.rows, ssh_only: sshOnly.on, client_id: !edit && proto.value === "vless" ? custom.input.value : "" };
        await api(edit ? `/xray/inbounds/${ib.id}/update` : '/xray/inbounds', { method: 'POST', body: payload });
        close();
        toast(edit ? 'Inbound updated' : 'Inbound created', 'good');
        await load();
      } catch (e) { err.textContent = e.message; b.disabled = false; }
    }, edit ? null : 'plus')]);
  }

  function clientModal(ib, c) {
    const edit = !!c;
    const err = h('div', { class: 'form-error' });
    const email = h('input', { class: 'input', autocomplete: 'off', placeholder: 'Leave empty for a random name', value: c ? c.email : '' });
    email.disabled = edit;
    const quota = h('input', { class: 'input', type: 'number', min: '0', step: 'any', value: String(c ? c.quota_gb : 0) });
    const quick = [50, 100, 200, 500].map((g) => h('button', { class: 'btn btn-sm', type: 'button', onclick: () => { quota.value = String(g); } }, `${g} GB`));
    quick.push(h('button', { class: 'btn btn-sm', type: 'button', onclick: () => { quota.value = '0'; } }, 'Unlimited'));
    const days = h('input', { class: 'input', type: 'number', min: '0', max: '3650', value: '30' });
    const exp = h('input', { class: 'input', type: 'date', value: c ? c.expires : '' });
    const regen = h('input', { type: 'checkbox' });
    const custom = idInput();
    const body = h('div', null,
      field('Client name', email, edit ? 'The name cannot change (traffic is counted by name).' : ''),
      !edit && ib.protocol === 'vless' ? field('UUID / custom ID', custom.row, 'Blank generates a random UUID; custom IDs up to 30 UTF-8 bytes.') : null,
      field('Data limit (GB)', h('div', null, quota, h('div', { class: 'quick' }, quick)), '0 = unlimited. The client is blocked when upload + download reaches it.'),
      edit ? field('Expiry date', exp, 'Empty = never expires.') : field('Valid for (days)', days, '0 = never expires.'),
      edit ? h('label', { class: 'hint', style: 'display:flex;gap:8px;align-items:center;margin-bottom:14px' }, regen, 'Generate a new ID / password (the old link stops working)') : null, err);
    openModal(edit ? `Edit ${c.email}` : `Add client to ${ib.remark}`, body, [closeBtn('Cancel'), btn(edit ? 'Save changes' : 'Add client', 'btn-primary', async (close, b) => {
      err.textContent = '';
      b.disabled = true;
      try {
        if (edit) await api(`/xray/inbounds/${ib.id}/clients/${encodeURIComponent(c.email)}/update`, { method: 'POST', body: { quota_gb: Number(quota.value), expires: exp.value, regen: regen.checked } });
        else await api(`/xray/inbounds/${ib.id}/clients`, { method: 'POST', body: { email: email.value.trim(), quota_gb: Number(quota.value), days: Number(days.value), client_id: ib.protocol === "vless" ? custom.input.value : "" } });
        close();
        toast(edit ? 'Client updated' : 'Client added', 'good');
        expanded.add(ib.id);
        await load();
      } catch (e) { err.textContent = e.message; b.disabled = false; }
    })]);
  }

  search.addEventListener('input', () => { query = search.value; render(); });
  root.replaceChildren(strip, note,
    h('div', { class: 'toolbar section-gap' },
      h('button', { class: 'btn btn-primary', type: 'button', onclick: () => inboundModal(null) }, icon('plus'), 'Add inbound'),
      h('div', { class: 'search' }, icon('search'), search), h('div', { class: 'grow' }),
      h('span', { class: 'pill' }, 'Xray ', h('b', { text: d.active ? 'running' : 'stopped' })),
      h('button', { class: 'btn', type: 'button', onclick: () => load().then(() => toast('Refreshed')).catch((e) => toast(e.message, 'bad')) }, icon('refresh'), 'Refresh')),
    h('div', { class: 'table-wrap' }, h('table', null,
      h('thead', null, h('tr', null, ['ID', 'Enabled', 'Remark', 'Port', 'Protocol', 'Clients', 'Traffic', 'All-time traffic', ''].map((t) => h('th', { text: t })))), tbody)));
  render();
  state.timers.push(setInterval(() => load().catch(() => {}), 4000));
}

/* ------------------------------------------------------------------ SSH manager (ports and accounts on one screen) */

async function pageSsh(root) {
  stopTimers();
  const spinner = () => h('div', { class: 'center-load' }, h('span', { class: 'spinner' }));
  const portsBody = h('div', null, spinner());
  const usersBody = h('div', null, spinner());
  root.replaceChildren(
    h('h3', { text: 'Ports', style: 'margin:0 0 12px' }), portsBody,
    h('h3', { text: 'Accounts', style: 'margin:28px 0 12px' }), usersBody);
  const failed = (e) => { if (e.message !== 'Session ended') toast(e.message, 'bad'); };
  Promise.resolve(pagePorts(portsBody)).catch(failed);
  Promise.resolve(pageUsers(usersBody)).catch(failed);
}

async function pagePorts(root) {
  const d = await api('/ports');
  const inputs = {};
  const QUICK = { ws: [80, 8080, 2052, 2082], wss: [443, 8443, 2053, 2083] };
  const status = (on) => h('span', { class: 'badge ' + (on ? 'good' : 'off') }, h('span', { class: 'dot ' + (on ? 'good' : '') }), on ? 'Running' : 'Off');

  const portCard = (k, title, desc, off) => {
    const input = h('input', { class: 'input port-big', type: 'number', min: '1', max: '65535', placeholder: 'Off', inputmode: 'numeric', 'aria-label': title + ' port' });
    input.value = d.ports[k] || '';
    input.disabled = off;
    inputs[k] = input;
    const quick = QUICK[k].map((p) => h('button', { class: 'btn btn-sm', type: 'button', disabled: off, onclick: () => { input.value = String(p); } }, String(p)));
    quick.push(h('button', { class: 'btn btn-sm', type: 'button', disabled: off, onclick: () => { input.value = ''; } }, 'Off'));
    return h('div', { class: 'card port-card' + (d.active[k] ? ' on' : '') },
      h('div', { class: 'port-head' }, h('h3', { text: title }), status(d.active[k])),
      h('div', { class: 'hint', text: desc }),
      h('div', { class: 'port-cap', text: 'Port' }), input,
      h('div', { class: 'quick' }, quick));
  };

  const udpCard = h('div', { class: 'card port-card' + (d.active.udpgw ? ' on' : '') },
    h('div', { class: 'port-head' }, h('h3', { text: 'UDPGW' }), status(d.active.udpgw)),
    h('div', { class: 'hint', text: d.udpgw_installed ? 'UDP gateway for calls and games. Installed automatically; clients reach it through the SSH tunnel.' : 'udpgw could not be installed on this server.' }),
    h('div', { class: 'port-cap', text: 'Port (fixed)' }),
    h('div', { class: 'input port-big port-fixed', text: d.ports.udpgw || 'n/a' }),
    h('div', { class: 'hint', text: d.ports.udpgw ? `Listens on 127.0.0.1:${d.ports.udpgw} only. This port cannot be changed.` : '' }));

  const fixed = kvList([['ssh', 'OpenSSH'], ['panel', 'This panel'], ['internal', 'Internal link (TLS front to WebSocket)']]);
  fixed.set('ssh', String(d.ssh_port));
  fixed.set('panel', String(d.panel_port));
  fixed.set('internal', `127.0.0.1:${d.internal}`);

  const save = h('button', { class: 'btn btn-primary', type: 'button' }, icon('server'), 'Apply ports');
  save.addEventListener('click', async () => {
    save.disabled = true;
    try {
      const body = {};
      Object.keys(inputs).forEach((k) => { body[k] = inputs[k].value.trim(); });
      await api('/ports', { method: 'POST', body });
      INFO = null;
      toast('Ports applied', 'good');
      await pagePorts(root);
    } catch (e) {
      toast(e.message, 'bad');
      save.disabled = false;
    }
  });

  root.replaceChildren(
    h('div', { class: 'callout info', text: 'Choose the public ports for your users here. Nothing is opened until you enter a port; leave a field empty to turn that service off.' }),
    h('div', { class: 'port-grid section-gap' },
      portCard('ws', 'WebSocket (HTTP)', 'Plain WebSocket / payload connection.', false),
      portCard('wss', 'WebSocket (TLS)', d.cert ? 'WebSocket over TLS (stunnel).' : 'Needs a TLS certificate. Re-run the installer to create one.', !d.cert),
      udpCard),
    h('div', { class: 'section-gap' }, save),
    h('div', { class: 'card section-gap' }, cardTitle('server', 'Fixed ports'), fixed.root,
      h('p', { class: 'hint', text: 'Applying restarts the changed services, so connected users reconnect. If WebSocket is off but WebSocket (TLS) is on, the proxy listens on the internal link only.' })));
}

/* ------------------------------------------------------------------ OpenVPN */

async function pageOvpn(root) {
  const d = await api('/ovpn');
  if (!d.installed || !d.plugin) {
    root.replaceChildren(h('div', { class: 'card' }, cardTitle('server', 'OpenVPN Manager'),
      h('p', { text: d.installed ? 'The OpenVPN PAM plugin is missing. Run: apt install openvpn, then re-run the installer.' : 'OpenVPN is not installed. Re-run the installer to set it up.' })));
    return;
  }
  const inputs = {};
  const QUICK = { udp: [1194, 53, 443], tcp: [1194, 8443], relay: [80, 8080, 2052], tls: [443, 8443, 2053] };
  const status = (on) => h('span', { class: 'badge ' + (on ? 'good' : 'off') }, h('span', { class: 'dot ' + (on ? 'good' : '') }), on ? 'Running' : 'Off');
  const portCard = (k) => {
    const input = h('input', { class: 'input port-big', type: 'number', min: '1', max: '65535', placeholder: 'Off', inputmode: 'numeric', 'aria-label': d.labels[k] + ' port' });
    input.value = d.ports[k] || '';
    input.disabled = k === 'tls' && !d.has_cert;
    inputs[k] = input;
    const quick = QUICK[k].map((p) => h('button', { class: 'btn btn-sm', type: 'button', onclick: () => { input.value = String(p); } }, String(p)));
    quick.push(h('button', { class: 'btn btn-sm', type: 'button', onclick: () => { input.value = ''; } }, 'Off'));
    return h('div', { class: 'card port-card' + (d.active[k] ? ' on' : '') },
      h('div', { class: 'port-head' }, h('h3', { text: d.labels[k] }), status(d.active[k])),
      h('div', { class: 'port-cap', text: k === 'udp' ? 'UDP port' : 'TCP port' }), input, h('div', { class: 'quick' }, quick));
  };
  const save = h('button', { class: 'btn btn-primary', type: 'button' }, icon('server'), 'Apply ports');
  save.addEventListener('click', async () => {
    save.disabled = true;
    try {
      const body = {};
      Object.keys(inputs).forEach((k) => { body[k] = inputs[k].value.trim(); });
      await api('/ovpn/ports', { method: 'POST', body });
      toast('OpenVPN ports applied', 'good');
      await pageOvpn(root);
    } catch (e) { toast(e.message, 'bad'); save.disabled = false; }
  });

  const download = async (m) => {
    try {
      const r = await api('/ovpn/profile', { method: 'POST', body: { method: m.id } });
      const a = h('a', { href: URL.createObjectURL(new Blob([r.text], { type: 'application/x-openvpn-profile' })), download: r.filename });
      document.body.append(a); a.click(); a.remove();
    } catch (e) { toast(e.message, 'bad'); }
  };
  const details = (m) => {
    const rows = [copyRow('Server', d.host), copyRow('Port', m.port || 'off')];
    if (m.payload) rows.push(copyRow('Payload', m.payload));
    (m.sni || []).forEach((s) => rows.push(copyRow('SNI', s)));
    openModal(m.title, h('div', null, h('p', { class: 'hint', text: m.desc }), rows,
      h('p', { class: 'hint', text: 'Login: the same username and password as the SSH account.' })), [closeBtn()]);
  };
  const mrows = d.methods.map((m) => h('tr', null,
    h('td', { text: m.title }), h('td', { text: m.port || '-' }),
    h('td', null, status(m.on)),
    h('td', null, h('div', { class: 'row-actions' },
      h('button', { class: 'btn btn-sm', type: 'button', disabled: !m.port, onclick: () => details(m) }, icon('info'), 'Details'),
      h('button', { class: 'btn btn-sm', type: 'button', disabled: !m.port, onclick: () => download(m) }, icon('download'), '.ovpn')))));

  const sniName = h('input', { class: 'input', placeholder: 'cdn.example.com', spellcheck: 'false', autocapitalize: 'none' });
  const sniCert = h('textarea', { class: 'input', rows: '4', placeholder: 'Optional: certificate chain (PEM). Leave empty for a self-signed one.' });
  const sniKey = h('textarea', { class: 'input', rows: '4', placeholder: 'Optional: private key (PEM)' });
  const addSni = h('button', { class: 'btn btn-primary', type: 'button' }, icon('plus'), 'Add server name');
  addSni.addEventListener('click', async () => {
    addSni.disabled = true;
    try {
      await api('/ovpn/sni', { method: 'POST', body: { name: sniName.value.trim(), cert: sniCert.value, key: sniKey.value } });
      toast('Server name added', 'good');
      await pageOvpn(root);
    } catch (e) { toast(e.message, 'bad'); addSni.disabled = false; }
  });
  const sniList = d.sni.length ? d.sni.map((s) => h('div', { class: 'kv-row' }, h('span', { text: s.name + ' (' + s.source + ')' }),
    h('button', { class: 'btn btn-sm btn-danger', type: 'button', onclick: async () => {
      if (!(await confirmBox('Remove server name', `Stop answering TLS for ${s.name}?`, 'Remove', true))) return;
      try { await api('/ovpn/sni/delete', { method: 'POST', body: { name: s.name } }); await pageOvpn(root); } catch (e) { toast(e.message, 'bad'); }
    } }, icon('trash')))) : [h('p', { class: 'hint', text: 'No custom server names yet. The TLS port uses the default certificate.' })];

  const srows = d.sessions.length ? d.sessions.map((s) => h('tr', null, h('td', { text: s.user }), h('td', { text: s.proto.toUpperCase() }),
    h('td', { text: s.ip }), h('td', { text: '↑ ' + fmtBytes(s.rx) + '  ↓ ' + fmtBytes(s.tx) }))) :
    [h('tr', null, h('td', { colspan: '4', text: 'Nobody is connected.' }))];

  root.replaceChildren(
    h('div', { class: 'callout info', text: 'OpenVPN uses the same accounts as SSH (username and password, expiry, data limit, pause and connection limit apply). Pick a port per transport; leave empty to turn it off. One relay port and one TLS port serve several methods at once.' }),
    h('div', { class: 'port-grid section-gap' }, ['udp', 'tcp', 'relay', 'tls'].map(portCard)),
    h('div', { class: 'section-gap' }, save),
    h('div', { class: 'card section-gap' }, cardTitle('activity', 'Connection methods'),
      h('div', { class: 'table-wrap' }, h('table', { class: 'sub-table' },
        h('thead', null, h('tr', null, ['Method', 'Port', 'Status', ''].map((t) => h('th', { text: t })))), h('tbody', null, mrows)))),
    h('div', { class: 'card section-gap' }, cardTitle('key', 'Custom SNI certificates'), sniList,
      field('Server name', sniName), field('Certificate', sniCert), field('Private key', sniKey), addSni),
    h('div', { class: 'card section-gap' }, cardTitle('users', 'Connected now'),
      h('div', { class: 'table-wrap' }, h('table', { class: 'sub-table' },
        h('thead', null, h('tr', null, ['User', 'Type', 'Address', 'Traffic'].map((t) => h('th', { text: t })))), h('tbody', null, srows)))));
  state.timers.push(setInterval(async () => {
    if (state.page !== 'openvpn' || document.querySelector('.overlay')) return;
    try { const n = await api('/ovpn'); const tb = root.querySelectorAll('tbody')[1]; if (tb) { tb.replaceChildren(...(n.sessions.length ? n.sessions.map((s) => h('tr', null, h('td', { text: s.user }), h('td', { text: s.proto.toUpperCase() }), h('td', { text: s.ip }), h('td', { text: '↑ ' + fmtBytes(s.rx) + '  ↓ ' + fmtBytes(s.tx) }))) : [h('tr', null, h('td', { colspan: '4', text: 'Nobody is connected.' }))])); } } catch (e) { /* ignore */ }
  }, 5000));
}

/* ------------------------------------------------------------------ SlowDNS */

async function pageSlowdns(root) {
  const d = await api('/slowdns');
  if (!d.installed) {
    root.replaceChildren(h('div', { class: 'card' }, cardTitle('activity', 'SlowDNS Manager'),
      h('p', { text: 'SlowDNS (dnstt) is not installed. The installer needs Go to build it: apt install golang-go git, then re-run the installer. Build log: /tmp/dnstt-build.log' })));
    return;
  }
  const domain = h('input', { class: 'input', placeholder: 'ns.coldplay.com (empty = off)', spellcheck: 'false', autocapitalize: 'none' });
  domain.value = d.domain || '';
  const engine = selectEl([['ssh', 'SSH (port ' + d.ssh_port + ')'], ['xray', 'Xray (V2Ray) inbound']], d.engine);
  const xr = selectEl(d.inbounds.length ? d.inbounds.map((i) => [String(i.port), `${i.remark || i.protocol} · ${i.protocol}/${i.network} · ${i.port}`]) : [['', 'No Xray inbounds yet']], d.xray_port || (d.inbounds[0] ? String(d.inbounds[0].port) : ''));
  const pub = h('input', { class: 'input', type: 'number', min: '1', max: '65535', inputmode: 'numeric' });
  pub.value = d.public_port || '53';
  const mtu = h('input', { class: 'input', type: 'number', min: '512', max: '1400', inputmode: 'numeric' });
  mtu.value = d.mtu || '1232';
  const sync = () => { xr.parentNode.style.display = engine.value === 'xray' ? '' : 'none'; };
  const save = h('button', { class: 'btn btn-primary', type: 'button' }, icon('server'), 'Apply');
  save.addEventListener('click', async () => {
    save.disabled = true;
    try {
      await api('/slowdns', { method: 'POST', body: { domain: domain.value.trim(), engine: engine.value, xray_port: xr.value, public_port: pub.value, mtu: mtu.value } });
      toast('SlowDNS applied', 'good');
      await pageSlowdns(root);
    } catch (e) { toast(e.message, 'bad'); save.disabled = false; }
  });
  const regen = h('button', { class: 'btn btn-danger', type: 'button' }, icon('refresh'), 'New key pair');
  regen.addEventListener('click', async () => {
    if (!(await confirmBox('New key pair', 'All clients must update the server public key, otherwise they cannot connect any more.', 'Create', true))) return;
    try { await api('/slowdns/regen-key', { method: 'POST' }); toast('New key created', 'good'); await pageSlowdns(root); } catch (e) { toast(e.message, 'bad'); }
  });
  const status = h('span', { class: 'badge ' + (d.active ? 'good' : 'off') }, h('span', { class: 'dot ' + (d.active ? 'good' : '') }), d.active ? 'Running' : 'Off');
  const engRow = d.engine === 'ssh' ? [copyRow('SSH host', d.host), copyRow('SSH port', String(d.ssh_port)), h('p', { class: 'hint', text: 'Username and password: the SSH account (as for the other SSH methods).' })]
    : [h('p', { class: 'hint', text: `The tunnel leads to the Xray inbound on port ${d.xray_port}. Use that inbound's client settings in the app's Xray engine.` })];
  root.replaceChildren(
    h('div', { class: 'callout info' }, 'DNS records at your DNS provider: 1) an A record, for example vps.coldplay.com → ' + (d.ip || 'server IP') + '. 2) an NS record for your nameserver (for example ns.coldplay.com) pointing to vps.coldplay.com. Resolvers then send the queries for the nameserver name to this server. Clients enter the same nameserver in the app.'),
    h('div', { class: 'card section-gap' }, h('div', { class: 'port-head' }, cardTitle('activity', 'SlowDNS server (dnstt)'), status),
      field('Nameserver (NS)', domain, 'For example ns.coldplay.com. Clients enter this same name in the app.'), field('Tunnel engine', engine), h('div', null, field('Xray inbound', xr)),
      field('Public UDP port', pub, 'Queries arriving on this port are handed to the tunnel. 53 is what resolvers use.'),
      field('MTU', mtu, 'Maximum size of server replies. 1232 works almost everywhere.'), save),
    d.enabled ? h('div', { class: 'card section-gap' }, cardTitle('key', 'App settings'),
      copyRow('Nameserver (NS)', d.domain), copyRow('Server public key', d.pubkey || 'missing'), engRow,
      h('p', { class: 'hint', text: 'Resolver type is chosen in the app and works with every kind: DoH (for example https://dns.google/dns-query), DoT (dns.google) or UDP (for example 8.8.8.8). The server needs no change for it.' }), regen) : null);
  engine.addEventListener('change', sync);
  sync();
}

/* ------------------------------------------------------------------ users */

async function getInfo() {
  if (!INFO) INFO = await api('/info');
  return INFO;
}

function connectionRows(info, user, password) {
  const host = info.host || '';
  return [
    ['Host', host],
    info.ws_port ? ['WS port', String(info.ws_port)] : null,
    info.wss_port ? ['WSS (TLS) port', String(info.wss_port)] : null,
    info.udpgw ? ['UDPGW', `127.0.0.1:${info.udpgw}`] : null,
    ['Username', user.username], ['Password', password],
    ['Expires', user.expires], ['Max connections', String(user.max_connections)],
    ['Speed limit', user.speed_mbps > 0 ? `${user.speed_mbps} Mbps` : 'Unlimited'],
    ['Data limit', user.quota_gb > 0 ? `${user.quota_gb} GB` : 'Unlimited'],
  ].filter(Boolean);
}

function showConnection(info, user, password, heading) {
  const rows = connectionRows(info, user, password || '(hidden - set a new one with Edit)');
  const payload = `GET / HTTP/1.1[crlf]Host: ${info.host}[crlf]Upgrade: websocket[crlf][crlf]`;
  const text = rows.map(([k, v]) => `${k}: ${v}`).join('\n') + `\nPayload: ${payload}`;
  openModal(heading, h('div', null,
    h('div', { class: 'copy-list' }, rows.map(([k, v]) => (k === 'Password' && !password ? h('div', { class: 'row' }, h('span', { text: k }), h('span', { class: 'muted', text: v })) : copyRow(k, v)))),
    h('div', { class: 'field section-gap' }, h('label', { text: 'Payload' }),
      h('div', { class: 'copy-box' }, h('code', { class: 'mono', text: payload }),
        h('button', { class: 'btn btn-sm icon-btn', type: 'button', 'aria-label': 'Copy payload', onclick: () => copyText(payload) }, icon('copy'))))),
  [btn('Copy all', '', () => copyText(text), 'copy'), closeBtn('Done')]);
}

async function pageUsers(root) {
  let users = [], summary = {};
  let filter = 'all', query = '', sort = 'name';

  const search = h('input', { class: 'input', placeholder: 'Search users...', 'aria-label': 'Search users' });
  const sortSel = h('select', { class: 'input', style: 'width:auto', 'aria-label': 'Sort' },
    h('option', { value: 'name', text: 'Sort: Name' }), h('option', { value: 'usage', text: 'Sort: Usage' }),
    h('option', { value: 'expiry', text: 'Sort: Expiry' }), h('option', { value: 'online', text: 'Sort: Online first' }));
  const FILTERS = [['all', 'All'], ['online', 'Online'], ['paused', 'Paused'], ['limit', 'Over limit'], ['expired', 'Expired']];
  const chips = FILTERS.map(([k, label]) => {
    const c = h('button', { class: 'chip' + (k === filter ? ' active' : ''), type: 'button', text: label });
    c.addEventListener('click', () => { filter = k; chips.forEach((x, i) => x.classList.toggle('active', FILTERS[i][0] === k)); render(); });
    return c;
  });
  const strip = h('div', { class: 'stat-strip' });
  const tbody = h('tbody');
  const trackNote = h('div', { class: 'callout hidden section-gap', text: 'Bandwidth tracking is not available on this server (the kernel connection counters could not be read). Users still work normally.' });

  const mini = (label, value) => h('div', { class: 'mini' }, h('div', { class: 'lbl', text: label }), h('div', { class: 'val', text: value }));

  function render() {
    strip.replaceChildren(mini('Total users', String(summary.total || 0)), mini('Online now', `${summary.online_users || 0} (${summary.connections || 0} conn)`),
      mini('Paused / over limit', `${summary.paused || 0} / ${summary.over_quota || 0}`),
      mini('Uploaded', fmtBytes(summary.up)), mini('Downloaded', fmtBytes(summary.down)));
    let rows = users.filter((u) => (filter === 'all' || (filter === 'online' && u.online > 0) || (filter === 'paused' && u.paused)
      || (filter === 'limit' && u.over_quota) || (filter === 'expired' && u.expired))
      && u.username.toLowerCase().includes(query.toLowerCase()));
    const by = {
      name: (a, b) => a.username.toLowerCase().localeCompare(b.username.toLowerCase()),
      usage: (a, b) => b.total - a.total,
      expiry: (a, b) => a.days_left - b.days_left,
      online: (a, b) => b.online - a.online || a.username.toLowerCase().localeCompare(b.username.toLowerCase()),
    };
    rows = rows.slice().sort(by[sort]);
    const maxTotal = Math.max(1, ...users.map((u) => u.total));
    if (!rows.length) {
      tbody.replaceChildren(h('tr', null, h('td', { colspan: '7' }, h('div', { class: 'empty' }, icon('users'), h('div', { text: users.length ? 'No users match your search.' : 'No users yet. Click "Add user" to create the first one.' })))));
      return;
    }
    tbody.replaceChildren(...rows.map((u) => userRow(u, maxTotal)));
  }

  function userRow(u, maxTotal) {
    const statusBadge = u.paused ? h('span', { class: 'badge warn' }, h('span', { class: 'dot warn' }), 'Paused')
      : u.over_quota ? h('span', { class: 'badge bad' }, 'Limit reached')
        : u.expired ? h('span', { class: 'badge bad' }, 'Expired')
          : u.online ? h('span', { class: 'badge good' }, h('span', { class: 'dot good' }), 'Online')
            : h('span', { class: 'badge off' }, 'Offline');
    const left = u.expired ? 'expired' : u.days_left === 0 ? 'today' : `${u.days_left} day${u.days_left === 1 ? '' : 's'}`;
    const leftBadge = h('span', { class: 'badge ' + (u.expired ? 'bad' : u.days_left <= 3 ? 'warn' : 'good'), text: left });
    let bar, total;
    if (u.quota_bytes > 0) {
      // with a data limit the bar shows how much of it is used
      const frac = Math.min(100, (100 * u.total) / u.quota_bytes);
      bar = h('div', { class: 'bar' }, h('i', { class: 'q' }));
      bar.children[0].style.width = frac.toFixed(1) + '%';
      bar.children[0].style.background = level(frac);
      total = h('span', { class: 'muted', text: `${fmtBytes(u.total)} / ${fmtBytes(u.quota_bytes)}` });
    } else {
      const upW = (100 * u.up) / maxTotal, downW = (100 * u.down) / maxTotal;
      bar = h('div', { class: 'bar' }, h('i', { class: 'u' }), h('i', { class: 'd' }));
      bar.children[0].style.width = upW.toFixed(1) + '%';
      bar.children[1].style.width = downW.toFixed(1) + '%';
      total = h('span', { class: 'muted', text: fmtBytes(u.total) });
    }
    return h('tr', null,
      h('td', null, h('div', { class: 'user-cell' }, h('div', { class: 'avatar' + (u.expired || u.paused ? ' expired' : ''), text: u.username[0].toUpperCase() }),
        h('div', null, h('div', { text: u.username }), u.has_account ? null : h('div', { class: 'hint', text: 'system account missing' })))),
      h('td', null, statusBadge),
      h('td', { text: `${u.online} / ${u.max_connections}` }),
      h('td', null, h('div', { class: 'usage' },
        h('div', { class: 'usage-nums' }, h('span', { class: 'up' }, '↑ ' + fmtBytes(u.up)), h('span', { class: 'down' }, '↓ ' + fmtBytes(u.down)), total), bar)),
      h('td', { text: u.speed_mbps > 0 ? `${u.speed_mbps} Mbps` : 'Unlimited' }),
      h('td', null, h('div', null, u.expires), leftBadge),
      h('td', null, h('div', { class: 'actions' },
        iconAction('info', 'Connection details', () => showInfo(u)),
        iconAction('edit', 'Edit user', () => editUser(u)),
        iconAction(u.paused ? 'play' : 'pause', u.paused ? 'Resume user' : 'Pause user', () => togglePause(u)),
        iconAction('reset', 'Reset usage', () => resetUsage(u)),
        iconAction('trash', 'Delete user', () => deleteUser(u), true))));
  }

  const iconAction = (ic, label, fn, danger) => h('button', { class: 'btn btn-sm icon-btn' + (danger ? ' btn-danger' : ''), type: 'button', title: label, 'aria-label': label, onclick: fn }, icon(ic));

  async function load() {
    const d = await api('/users');
    users = d.users; summary = d.summary;
    trackNote.classList.toggle('hidden', d.tracking !== false);
    render();
  }

  async function showInfo(u) {
    showConnection(await getInfo(), u, null, `Connection details - ${u.username}`);
  }

  function quotaField(input, usedText) {
    const quick = [50, 100, 200, 500].map((g) => h('button', { class: 'btn btn-sm', type: 'button', onclick: () => { input.value = String(g); } }, `${g} GB`));
    quick.push(h('button', { class: 'btn btn-sm', type: 'button', onclick: () => { input.value = '0'; } }, 'Unlimited'));
    return field('Data limit (GB)', h('div', null, input, h('div', { class: 'quick' }, quick)),
      '0 = unlimited. The user is blocked when upload + download reaches this amount.' + (usedText ? ` Used so far: ${usedText}.` : ''));
  }

  function addUser() {
    const err = h('div', { class: 'form-error' });
    const name = h('input', { class: 'input', autocomplete: 'off', autocapitalize: 'none', spellcheck: 'false', placeholder: 'e.g. Alice01' });
    const pass = h('input', { class: 'input mono', type: 'text', autocomplete: 'off', value: genPassword(12) });
    const days = h('input', { class: 'input', type: 'number', min: '1', max: '3650', value: '30' });
    const max = h('input', { class: 'input', type: 'number', min: '1', max: '1000', value: '1' });
    const speed = h('input', { class: 'input', type: 'number', min: '0', max: '100000', value: '0' });
    const quota = h('input', { class: 'input', type: 'number', min: '0', step: 'any', value: '0' });
    const body = h('div', null,
      field('Username', name, '3-32 characters: letters (any case), digits, _ or -'),
      field('Password', h('div', { class: 'input-row' }, pass,
        h('button', { class: 'btn', type: 'button', onclick: () => { pass.value = genPassword(12); } }, icon('key'), 'Generate'))),
      h('div', { class: 'grid-2' }, field('Valid for (days)', days), field('Max connections', max)),
      field('Speed limit (Mbps)', speed, '0 = unlimited'), quotaField(quota), err);
    openModal('Add user', body, [closeBtn('Cancel'), btn('Create user', 'btn-primary', async (close, b) => {
      err.textContent = '';
      if (!USERNAME_RE.test(name.value.trim())) { err.textContent = 'Invalid username.'; return; }
      if (!pass.value) { err.textContent = 'Enter a password.'; return; }
      b.disabled = true;
      try {
        const d = await api('/users', { method: 'POST', body: {
          username: name.value.trim(), password: pass.value, days: Number(days.value),
          max_connections: Number(max.value), speed_mbps: Number(speed.value), quota_gb: Number(quota.value) } });
        close();
        toast(`User ${d.user.username} created`, 'good');
        await load();
        showConnection(d.connection, d.user, d.connection.password, 'User created');
      } catch (e) { err.textContent = e.message; b.disabled = false; }
    }, 'plus')]);
  }

  function editUser(u) {
    const err = h('div', { class: 'form-error' });
    const exp = h('input', { class: 'input', type: 'date', value: u.expires });
    const max = h('input', { class: 'input', type: 'number', min: '1', max: '1000', value: String(u.max_connections) });
    const speed = h('input', { class: 'input', type: 'number', min: '0', max: '100000', value: String(u.speed_mbps) });
    const quota = h('input', { class: 'input', type: 'number', min: '0', step: 'any', value: String(u.quota_gb || 0) });
    const pass = h('input', { class: 'input mono', type: 'text', autocomplete: 'off', placeholder: 'Leave empty to keep the current password' });
    const addDays = (n) => {
      const base = new Date(Math.max(Date.now(), Date.parse(exp.value || u.expires) || Date.now()));
      base.setDate(base.getDate() + n);
      exp.value = base.toISOString().slice(0, 10);
    };
    const body = h('div', null,
      field('Expiry date', h('div', { class: 'input-row' }, exp,
        h('button', { class: 'btn', type: 'button', onclick: () => addDays(30) }, '+30 d'),
        h('button', { class: 'btn', type: 'button', onclick: () => addDays(90) }, '+90 d'))),
      h('div', { class: 'grid-2' }, field('Max connections', max), field('Speed limit (Mbps)', speed, '0 = unlimited')),
      quotaField(quota, fmtBytes(u.total)),
      field('New password', h('div', { class: 'input-row' }, pass,
        h('button', { class: 'btn', type: 'button', onclick: () => { pass.value = genPassword(12); } }, icon('key'), 'Generate'))), err);
    openModal(`Edit ${u.username}`, body, [closeBtn('Cancel'), btn('Save changes', 'btn-primary', async (close, b) => {
      err.textContent = '';
      b.disabled = true;
      try {
        const payload = { expires: exp.value, max_connections: Number(max.value), speed_mbps: Number(speed.value), quota_gb: Number(quota.value) };
        if (pass.value) payload.password = pass.value;
        await api(`/users/${encodeURIComponent(u.username)}/update`, { method: 'POST', body: payload });
        close();
        toast(`${u.username} updated` + (pass.value ? ` - new password: ${pass.value}` : ''), 'good');
        await load();
      } catch (e) { err.textContent = e.message; b.disabled = false; }
    })]);
  }

  async function resetUsage(u) {
    if (!(await confirmBox('Reset usage', `Set the traffic counters of ${u.username} back to zero?`, 'Reset', false))) return;
    await api(`/users/${encodeURIComponent(u.username)}/reset-usage`, { method: 'POST' });
    toast('Usage reset', 'good');
    await load();
  }

  async function deleteUser(u) {
    if (!(await confirmBox('Delete user', `Delete ${u.username}? Their connections are dropped and the account is removed.`, 'Delete', true))) return;
    await api(`/users/${encodeURIComponent(u.username)}/delete`, { method: 'POST' });
    toast(`${u.username} deleted`, 'good');
    await load();
  }

  async function togglePause(u) {
    if (!u.paused && !(await confirmBox('Pause user', `Pause ${u.username}? Their connections are dropped and they cannot connect until you resume the account.`, 'Pause', false))) return;
    await api(`/users/${encodeURIComponent(u.username)}/${u.paused ? 'resume' : 'pause'}`, { method: 'POST' });
    if (u.paused && u.over_quota) toast(`${u.username} resumed, but is still over the data limit: reset the usage or raise the limit`, 'bad');
    else toast(u.paused ? `${u.username} resumed` : `${u.username} paused`, 'good');
    await load();
  }

  search.addEventListener('input', () => { query = search.value; render(); });
  sortSel.addEventListener('change', () => { sort = sortSel.value; render(); });

  root.replaceChildren(strip,
    h('div', { class: 'toolbar' },
      h('div', { class: 'search' }, icon('search'), search), h('div', { class: 'chips' }, chips), sortSel, h('div', { class: 'grow' }),
      h('button', { class: 'btn', type: 'button', onclick: () => load().then(() => toast('Refreshed')).catch((e) => toast(e.message, 'bad')) }, icon('refresh'), 'Refresh'),
      h('button', { class: 'btn btn-primary', type: 'button', onclick: addUser }, icon('plus'), 'Add user')),
    h('div', { class: 'table-wrap' }, h('table', null,
      h('thead', null, h('tr', null, ['User', 'Status', 'Connections', 'Bandwidth usage', 'Speed', 'Expires', ''].map((t) => h('th', { text: t })))), tbody)),
    trackNote);
  await load();
  state.timers.push(setInterval(() => load().catch(() => {}), 5000));
}

/* ------------------------------------------------------------------ backup */

async function pageBackup(root) {
  let parsed = null;
  let mode = 'merge';
  const fileInput = h('input', { type: 'file', accept: 'application/json,.json', class: 'input' });
  const fileInfo = h('div', { class: 'hint', text: 'No file selected.' });
  const restoreBtn = h('button', { class: 'btn btn-primary', type: 'button', disabled: true }, icon('upload'), 'Restore backup');

  const cards = ['merge', 'replace'].map((k) => {
    const c = h('div', { class: 'radio-card' + (k === mode ? ' active' : ''), role: 'radio' },
      h('div', null, h('b', { text: k === 'merge' ? 'Merge (recommended)' : 'Replace everything' }),
        h('span', { text: k === 'merge' ? 'Add users from the file and update the ones that already exist. Other users stay.' : 'Make this server match the file exactly. Users that are not in the file are deleted.' })));
    c.addEventListener('click', () => { mode = k; cards.forEach((x, i) => x.classList.toggle('active', ['merge', 'replace'][i] === k)); });
    return c;
  });

  const download = async (b) => {
    b.disabled = true;
    try {
      const res = await api('/backup', { raw: true });
      if (!res.ok) throw new Error('Could not create the backup');
      const blob = await res.blob();
      const m = (res.headers.get('Content-Disposition') || '').match(/filename="([^"]+)"/);
      const a = h('a', { href: URL.createObjectURL(blob), download: m ? m[1] : 'ssh-manager-backup.json' });
      document.body.append(a);
      a.click();
      a.remove();
      setTimeout(() => URL.revokeObjectURL(a.href), 4000);
      toast('Backup downloaded', 'good');
    } catch (e) { toast(e.message, 'bad'); }
    b.disabled = false;
  };

  fileInput.addEventListener('change', async () => {
    parsed = null;
    restoreBtn.disabled = true;
    const f = fileInput.files && fileInput.files[0];
    if (!f) { fileInfo.textContent = 'No file selected.'; return; }
    try {
      const data = JSON.parse(await f.text());
      if (data.app !== 'ssh-manager' || !Array.isArray(data.users)) throw new Error('This is not an SSH Manager backup file');
      parsed = data;
      fileInfo.textContent = `${f.name} - ${data.users.length} user${data.users.length === 1 ? '' : 's'} - created ${data.created || 'unknown'}`;
      restoreBtn.disabled = false;
    } catch (e) {
      fileInfo.textContent = '';
      toast(e instanceof SyntaxError ? 'That file is not valid JSON' : e.message, 'bad');
    }
  });

  restoreBtn.addEventListener('click', async () => {
    if (!parsed) return;
    const msg = mode === 'replace'
      ? `This makes the server match the backup: users that are not in the file will be DELETED. Continue with ${parsed.users.length} users?`
      : `Add or update ${parsed.users.length} users from the backup?`;
    if (!(await confirmBox('Restore backup', msg, 'Restore', mode === 'replace'))) return;
    restoreBtn.disabled = true;
    try {
      const r = await api('/restore', { method: 'POST', body: { mode, data: parsed } });
      const list = (title, items) => (items.length ? h('div', { class: 'section-gap' }, h('b', { text: `${title} (${items.length})` }),
        h('ul', { class: 'result-list' }, items.slice(0, 15).map((x) => h('li', { text: x })), items.length > 15 ? h('li', { text: `... and ${items.length - 15} more` }) : null)) : null);
      openModal('Restore finished', h('div', null,
        h('div', { class: 'stat-strip', style: 'grid-template-columns:repeat(2,1fr)' },
          h('div', { class: 'mini' }, h('div', { class: 'lbl', text: 'Created' }), h('div', { class: 'val', text: String(r.created.length) })),
          h('div', { class: 'mini' }, h('div', { class: 'lbl', text: 'Updated' }), h('div', { class: 'val', text: String(r.updated.length) }))),
        list('Deleted', r.deleted), list('Skipped', r.skipped),
        r.no_password.length ? h('div', { class: 'callout section-gap', text: `${r.no_password.length} user(s) had no password hash in the file and cannot log in until you set a new password with Edit.` }) : null),
      [closeBtn('Done')]);
      INFO = null;
    } catch (e) { toast(e.message, 'bad'); }
    restoreBtn.disabled = !parsed;
  });

  const dl = h('button', { class: 'btn btn-primary', type: 'button' }, icon('download'), 'Download backup');
  dl.addEventListener('click', () => download(dl));

  root.replaceChildren(h('div', { class: 'cards c2' },
    h('div', { class: 'card' }, cardTitle('download', 'Download backup'),
      h('p', { class: 'muted', style: 'margin-top:0', text: 'Saves every user (password, expiry, limits, usage) and the setup of every protocol (Xray inbounds, OpenVPN, SlowDNS, QUICStorm, EtherNova, UDP Custom, WireGuard and AmneziaWG with their keys, certificates and client profiles) in one file. Use it to move to a new server or as a safety copy.' }),
      h('div', { class: 'callout' }, 'The file contains password hashes and private keys. Keep it private.'),
      h('div', { class: 'section-gap' }, dl)),
    h('div', { class: 'card' }, cardTitle('upload', 'Restore backup'),
      field('Backup file', fileInput), fileInfo,
      h('div', { class: 'section-gap radio-cards' }, cards),
      restoreBtn)));
}

/* ------------------------------------------------------------------ settings */

async function pageSettings(root) {
  const info = await getInfo();
  const err = h('div', { class: 'form-error' });
  const cur = h('input', { class: 'input', type: 'password', autocomplete: 'current-password' });
  const login = h('input', { class: 'input', autocomplete: 'username', value: ME.login });
  const np = h('input', { class: 'input', type: 'password', autocomplete: 'new-password' });
  const np2 = h('input', { class: 'input', type: 'password', autocomplete: 'new-password' });
  const save = h('button', { class: 'btn btn-primary', type: 'button' }, icon('key'), 'Update login');
  save.addEventListener('click', async () => {
    err.textContent = '';
    if (np.value && np.value !== np2.value) { err.textContent = 'The new passwords do not match.'; return; }
    save.disabled = true;
    try {
      await api('/password', { method: 'POST', body: { current_password: cur.value, username: login.value, new_password: np.value } });
      toast('Login updated. Please sign in again.', 'good');
      showLogin('Login updated. Please sign in again.');
    } catch (e) { err.textContent = e.message; save.disabled = false; }
  });
  const rows = kvList([['version', 'Panel version'], ['port', 'Panel port'], ['host', 'Server host'], ['ws', 'WebSocket port'],
    ['wss', 'WebSocket TLS port'], ['udp', 'UDP gateway'], ['track', 'Bandwidth tracking']]);
  rows.set('version', info.version); rows.set('port', String(info.panel_port)); rows.set('host', info.host || '-');
  rows.set('ws', info.ws_port || 'off'); rows.set('wss', info.wss_port || 'off'); rows.set('udp', info.udpgw ? `127.0.0.1:${info.udpgw}` : 'not installed');
  rows.set('track', info.tracking === false ? 'unavailable' : 'active');
  root.replaceChildren(h('div', { class: 'cards c2' },
    h('div', { class: 'card' }, cardTitle('key', 'Panel login'),
      field('Current password', cur), field('Login name', login),
      h('div', { class: 'grid-2' }, field('New password', np, 'At least 8 characters. Leave empty to keep it.'), field('Repeat new password', np2)),
      err, save),
    h('div', { class: 'card' }, cardTitle('server', 'About'), rows.root)));
  const extra = h('div');
  root.prepend(extra);
  settingsExtras(extra).catch((e) => { if (e.message !== 'Session ended') toast(e.message, 'bad'); });
}

async function settingsExtras(box) {
  const d = await api('/overview');
  const tag = (r) => h('span', { class: 'badge ' + (r.listening ? 'good' : 'off') }, h('span', { class: 'dot ' + (r.listening ? 'good' : '') }), r.listening ? 'Listening' : 'Not listening');
  const table = h('div', { class: 'table-wrap' }, h('table', { style: 'min-width:0' },
    h('thead', null, h('tr', null, ['Service', 'Port', 'Proto', 'Used for', 'Status'].map((t) => h('th', { text: t })))),
    h('tbody', null, d.ports.map((r) => h('tr', null, h('td', { text: r.service }), h('td', { class: 'mono', text: r.port }), h('td', { text: r.proto.toUpperCase() }),
      h('td', { text: r.label }), h('td', null, tag(r)))))));
  const srv = kvList([['host', 'Server host'], ['ip', 'IP address'], ['ssh', 'SSH port'], ['ufw', 'Firewall (ufw)']]);
  srv.set('host', d.server.host || '-'); srv.set('ip', d.server.ip || '-'); srv.set('ssh', String(d.server.ssh_port)); srv.set('ufw', d.server.ufw ? 'active (ports are opened automatically)' : 'not active');
  box.replaceChildren(
    h('div', { class: 'card section-gap' }, cardTitle('server', 'Ports and services'),
      h('p', { class: 'hint', text: 'Every port this server uses and what runs on it. Open the same ports in your VPS provider firewall. A DNS tunnel port shows Listening when its internal port is up (the public port is redirected to it).' }), table),
    ...d.dns.map((x) => h('div', null, recordsCard(x.label + ' records for ' + x.domain, { records: x.records, domain: x.domain, port: x.port }),
      h('div', { class: 'card section-gap' }, cardTitle('key', x.label + ' keys'),
        x.pubkey ? copyRow('Server public key', x.pubkey) : null, x.fingerprint ? copyRow('Certificate SHA-256', x.fingerprint) : null))),
    h('div', { class: 'card section-gap' }, cardTitle('server', 'Server'), srv.root),
    h('div', { class: 'section-gap' }));
}

/* ------------------------------------------------------------------ start */

(async function start() {
  let theme = 'dark';
  try { theme = localStorage.getItem('sshm-theme') || (matchMedia('(prefers-color-scheme: light)').matches ? 'light' : 'dark'); } catch (e) { /* ignore */ }
  applyTheme(theme);
  window.addEventListener('hashchange', () => { if (ME && document.getElementById('content')) route(); });
  try {
    await boot();
  } catch (e) {
    if (e.message !== 'Session ended') showLogin('');
  }
})();
})();
PANEL_JS_EOF
    chmod 644 /usr/local/share/ssh-manager/*

    # login: created on the first install only, kept on every re-run
    PANEL_INFO=$(SSH_PORT=$SSH_PORT python3 /usr/local/bin/ssh-manager-panel.py init)
    PANEL_PORT=$(echo "$PANEL_INFO" | awk -F= '$1=="port"{print $2}')
    PANEL_PATH=$(echo "$PANEL_INFO" | awk -F= '$1=="path"{print $2}')
    PANEL_USER=$(echo "$PANEL_INFO" | awk -F= '$1=="username"{print $2}')
    PANEL_PASS=$(echo "$PANEL_INFO" | awk -F= '$1=="password"{print $2}')

    cat > /etc/systemd/system/ws-panel.service << EOF
[Unit]
Description=VPN Manager by Coldplay (web panel)
After=network.target ssh.service

[Service]
Type=simple
User=root
Environment=SSH_PORT=${SSH_PORT}
ExecStart=/usr/bin/python3 /usr/local/bin/ssh-manager-panel.py serve
Restart=always
RestartSec=3
ProtectHome=yes
PrivateTmp=yes
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable ws-panel >/dev/null 2>&1
    systemctl restart ws-panel
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "${PANEL_PORT}/tcp" >/dev/null 2>&1
    fi
    sleep 1
    systemctl is-active --quiet ws-panel && PANEL_OK=1
else
    PANEL_OK=skipped
    echo -e "${YELLOW}Python 3.7 or newer is needed for the web panel, so it was skipped.${NC}"
fi

# ---------- menu ----------
echo -e "${YELLOW}[10/20] Installing menu...${NC}"
cat_uninstaller > /usr/local/bin/ws-uninstall
chmod 700 /usr/local/bin/ws-uninstall

cat > /usr/local/bin/wsmenu << 'MENU_EOF'
#!/bin/bash
# VPN Manager menu - Script by Coldplay

RED='\033[1;31m'; GREEN='\033[1;32m'; YELLOW='\033[1;33m'
CYAN='\033[1;36m'; WHITE='\033[1;37m'; NC='\033[0m'

DB=/etc/sshws/users.db
LIMITS=/etc/security/limits.d/sshws.conf
BANNER=/etc/sshws/banner
WS_PORT=$(cat /etc/sshws/ws_port 2>/dev/null || echo off)
WSS_PORT=$(cat /etc/sshws/wss_port 2>/dev/null || echo off)
DOMAIN=$(cat /etc/sshws/domain 2>/dev/null)
UDPGW=$(cat /etc/sshws/udpgw_port 2>/dev/null)

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}Run as root.${NC}"
    exit 1
fi
touch "$DB" "$LIMITS"

pause() { echo; read -r -p " Press Enter to continue..."; }

# usernames: 3-32 chars, letters (any case), digits, _ and -, must start with a letter or _
valid_username() {
    local LC_ALL=C
    [[ $1 =~ ^[A-Za-z_][A-Za-z0-9_-]{2,31}$ ]]
}

reload_ssh() {
    sshd -t 2>/dev/null && { systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null; }
}

count_online() { ps -u "$1" -o args= 2>/dev/null | grep -c '^sshd:'; }

apply_limits() {
    local out rc
    out=$(/usr/local/bin/ws-limit apply 2>&1)
    rc=$?
    if (( rc != 0 )); then
        echo -e " ${YELLOW}Speed limits are saved, but could not be fully enforced here:${NC}"
        echo -e " ${RED}${out}${NC}"
    fi
    return $rc
}

set_limit() {
    sed -i "/^$1[[:space:]]/d" "$LIMITS"
    echo "$1 hard maxlogins $2" >> "$LIMITS"
}

db_set() {   # db_set <user> <field-number> <value>
    awk -F'|' -v u="$1" -v f="$2" -v v="$3" 'BEGIN{OFS="|"} $1==u{$f=v} {print}' "$DB" > "$DB.tmp" && mv "$DB.tmp" "$DB"
}

choose_user() {
    mapfile -t U < <(cut -d'|' -f1 "$DB" | grep .)
    if [[ ${#U[@]} -eq 0 ]]; then
        echo -e " ${RED}No users yet.${NC}"
        return 1
    fi
    local i=1 x
    for x in "${U[@]}"; do
        echo -e "  ${GREEN}${i})${NC} $x"
        i=$((i + 1))
    done
    echo
    read -r -p " Select user number: " n
    if [[ ! $n =~ ^[0-9]+$ || $n -lt 1 || $n -gt ${#U[@]} ]]; then
        echo -e " ${RED}Invalid choice.${NC}"
        return 1
    fi
    SEL=${U[$((n - 1))]}
}

header() {
    clear
    local total=0 users u
    while IFS='|' read -r u _ _; do
        [[ -z $u ]] && continue
        total=$((total + $(count_online "$u")))
    done < "$DB"
    users=$(grep -c . "$DB")
    echo -e "${CYAN}╔════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║${WHITE}                VPN Manager                 ${CYAN}║${NC}"
    echo -e "${CYAN}║${RED}             Script by Coldplay             ${CYAN}║${NC}"
    echo -e "${CYAN}╠════════════════════════════════════════════╣${NC}"
    printf "${CYAN}║${NC} WS: ${GREEN}%-5s${NC} WSS: ${GREEN}%-5s${NC} Users: ${GREEN}%-3s${NC} Online: ${GREEN}%-3s${CYAN}║${NC}\n" "$WS_PORT" "$WSS_PORT" "$users" "$total"
    echo -e "${CYAN}╚════════════════════════════════════════════╝${NC}"
    echo
}

add_user() {
    header
    echo -e " ${YELLOW}--- Add user ---${NC}"
    echo
    read -r -p " Username          : " u
    if ! valid_username "$u"; then
        echo -e " ${RED}Invalid username (3-32 chars: letters A-Z a-z, 0-9, _ -).${NC}"; pause; return
    fi
    if id "$u" &>/dev/null; then
        echo -e " ${RED}User already exists.${NC}"; pause; return
    fi
    IFS= read -r -s -p " Password          : " p; echo
    if [[ -z $p ]]; then
        echo -e " ${RED}Password cannot be empty.${NC}"; pause; return
    fi
    read -r -p " Days (expiry)    : " d
    if [[ ! $d =~ ^[0-9]+$ || $d -lt 1 ]]; then
        echo -e " ${RED}Days must be a number above 0.${NC}"; pause; return
    fi
    read -r -p " Max users        : " m
    if [[ ! $m =~ ^[0-9]+$ || $m -lt 1 ]]; then
        echo -e " ${RED}Max users must be a number above 0.${NC}"; pause; return
    fi
    read -r -p " Speed Mbps (0=off) : " s
    s=${s:-0}
    if [[ ! $s =~ ^[0-9]+$ ]]; then
        echo -e " ${RED}Speed must be a whole number (0 = unlimited).${NC}"; pause; return
    fi
    s=$((10#$s))

    local exp ip
    exp=$(date -d "+$d days" +%Y-%m-%d)
    if ! useradd -M -s /bin/false -e "$exp" "$u" 2>/dev/null \
       && ! useradd --badname -M -s /bin/false -e "$exp" "$u"; then
        echo -e " ${RED}Could not create user.${NC}"; pause; return
    fi
    printf '%s:%s\n' "$u" "$p" | chpasswd
    set_limit "$u" "$m"
    sed -i "/^$u|/d" "$DB"
    echo "$u|$exp|$m|$s" >> "$DB"
    (( s > 0 )) && apply_limits

    ip=$(curl -s -m 3 ifconfig.me 2>/dev/null)
    [[ -z $ip ]] && ip=$(hostname -I | awk '{print $1}')
    echo
    echo -e " ${GREEN}User created successfully${NC}"
    echo -e " ${CYAN}------------------------------${NC}"
    echo -e " Host      : ${WHITE}${DOMAIN:-$ip}${NC}"
    [[ -n $DOMAIN ]] && echo -e " Server IP : ${WHITE}$ip${NC}"
    echo -e " WS port   : ${WHITE}$WS_PORT${NC}"
    echo -e " WSS port  : ${WHITE}$WSS_PORT${NC}"
    [[ -n $UDPGW ]] && echo -e " UDPGW     : ${WHITE}127.0.0.1:$UDPGW${NC}"
    echo -e " Username  : ${WHITE}$u${NC}"
    printf ' Password  : %b%s%b\n' "$WHITE" "$p" "$NC"
    echo -e " Expires   : ${WHITE}$exp${NC}"
    echo -e " Max users : ${WHITE}$m${NC}"
    if (( s > 0 )); then
        echo -e " Speed     : ${WHITE}$s Mbps${NC}"
    else
        echo -e " Speed     : ${WHITE}unlimited${NC}"
    fi
    echo -e " ${CYAN}------------------------------${NC}"
    echo -e " Payload   :"
    echo -e " ${WHITE}GET / HTTP/1.1[crlf]Host: ${DOMAIN:-$ip}[crlf]Upgrade: websocket[crlf][crlf]${NC}"
    pause
}

delete_user() {
    header
    echo -e " ${YELLOW}--- Delete user ---${NC}"
    echo
    choose_user || { pause; return; }
    read -r -p " Delete '$SEL'? [y/N]: " c
    if [[ $c =~ ^[Yy]$ ]]; then
        local old_s
        old_s=$(awk -F'|' -v u="$SEL" '$1==u{print $4}' "$DB")
        pkill -KILL -u "$SEL" 2>/dev/null
        userdel "$SEL" 2>/dev/null
        sed -i "/^$SEL[[:space:]]/d" "$LIMITS"
        sed -i "/^$SEL|/d" "$DB"
        [[ $old_s =~ ^[0-9]+$ ]] && (( 10#$old_s > 0 )) && apply_limits
        echo -e " ${GREEN}User '$SEL' deleted.${NC}"
    else
        echo -e " Cancelled."
    fi
    pause
}

list_users() {
    header
    echo -e " ${YELLOW}--- All users ---${NC}"
    echo
    printf " ${WHITE}%-16s %-12s %-10s %-5s %-10s${NC}\n" "USERNAME" "EXPIRES" "DAYS LEFT" "MAX" "SPEED"
    echo -e " ${CYAN}----------------------------------------------------------${NC}"
    local u exp m s left col sp
    while IFS='|' read -r u exp m s; do
        [[ -z $u ]] && continue
        left=$(( ( $(date -d "$exp" +%s) - $(date +%s) ) / 86400 ))
        col=$GREEN
        (( left <= 3 )) && col=$YELLOW
        (( left < 0 )) && { col=$RED; left="expired"; }
        sp="unlimited"
        [[ $s =~ ^[0-9]+$ ]] && (( 10#$s > 0 )) && sp="$((10#$s)) Mbps"
        printf " %-16s %-12s ${col}%-10s${NC} %-5s %-10s\n" "$u" "$exp" "$left" "$m" "$sp"
    done < "$DB"
    pause
}

online_users() {
    header
    echo -e " ${YELLOW}--- Online users ---${NC}"
    echo
    printf " ${WHITE}%-16s %-12s %-8s${NC}\n" "USERNAME" "CONNECTIONS" "LIMIT"
    echo -e " ${CYAN}-------------------------------------${NC}"
    local u m c any=0
    while IFS='|' read -r u _ m _; do
        [[ -z $u ]] && continue
        c=$(count_online "$u")
        if (( c > 0 )); then
            printf " %-16s ${GREEN}%-12s${NC} %-8s\n" "$u" "$c" "$m"
            any=1
        fi
    done < "$DB"
    (( any == 0 )) && echo -e " ${YELLOW}Nobody is online right now.${NC}"
    pause
}

change_expiry() {
    header
    echo -e " ${YELLOW}--- Change expiry ---${NC}"
    echo
    choose_user || { pause; return; }
    read -r -p " New expiry in days from today: " d
    if [[ ! $d =~ ^[0-9]+$ || $d -lt 1 ]]; then
        echo -e " ${RED}Days must be a number above 0.${NC}"; pause; return
    fi
    local exp
    exp=$(date -d "+$d days" +%Y-%m-%d)
    usermod -e "$exp" "$SEL"
    db_set "$SEL" 2 "$exp"
    echo -e " ${GREEN}'$SEL' now expires on $exp.${NC}"
    pause
}

change_limit() {
    header
    echo -e " ${YELLOW}--- Change connection limit ---${NC}"
    echo
    choose_user || { pause; return; }
    read -r -p " New max users (connections) for '$SEL': " m
    if [[ ! $m =~ ^[0-9]+$ || $m -lt 1 ]]; then
        echo -e " ${RED}Must be a number above 0.${NC}"; pause; return
    fi
    set_limit "$SEL" "$m"
    db_set "$SEL" 3 "$m"
    echo -e " ${GREEN}'$SEL' can now have $m connection(s) (enforced within a few seconds).${NC}"
    pause
}

change_speed() {
    header
    echo -e " ${YELLOW}--- Change speed limit ---${NC}"
    echo
    choose_user || { pause; return; }
    read -r -p " New speed limit in Mbps for '$SEL' (0 = unlimited): " s
    if [[ ! $s =~ ^[0-9]+$ ]]; then
        echo -e " ${RED}Enter a whole number (0 = unlimited).${NC}"; pause; return
    fi
    s=$((10#$s))
    db_set "$SEL" 4 "$s"
    if apply_limits; then
        if (( s > 0 )); then
            echo -e " ${GREEN}'$SEL' is now limited to $s Mbps.${NC}"
        else
            echo -e " ${GREEN}'$SEL' is now unlimited.${NC}"
        fi
    fi
    pause
}

torrent_toggle() {
    header
    echo -e " ${YELLOW}--- Torrent blocking ---${NC}"
    echo
    local out
    if /usr/local/bin/torrent-block status >/dev/null 2>&1; then
        echo -e " Torrent blocking is ${GREEN}ON${NC}."
        read -r -p " Turn it off? [y/N]: " c
        if [[ $c =~ ^[Yy]$ ]]; then
            systemctl disable torrent-block >/dev/null 2>&1
            /usr/local/bin/torrent-block clear
            echo -e " ${YELLOW}Torrent blocking is now OFF.${NC}"
        fi
    else
        echo -e " Torrent blocking is ${RED}OFF${NC}."
        read -r -p " Turn it on? [y/N]: " c
        if [[ $c =~ ^[Yy]$ ]]; then
            systemctl enable torrent-block >/dev/null 2>&1
            if out=$(/usr/local/bin/torrent-block apply 2>&1); then
                echo -e " ${GREEN}Torrent blocking is now ON.${NC}"
            else
                echo -e " ${RED}${out}${NC}"
            fi
        fi
    fi
    pause
}

panel_menu() {
    header
    echo -e " ${YELLOW}--- Web panel (VPN Manager) ---${NC}"
    echo
    local info port path user host out o np
    info=$(python3 /usr/local/bin/ssh-manager-panel.py info 2>/dev/null)
    if [[ -z $info || $info == error=* ]]; then
        echo -e " ${RED}The web panel is not installed. Re-run the installer to add it.${NC}"
        pause; return
    fi
    port=$(echo "$info" | awk -F= '$1=="port"{print $2}')
    path=$(echo "$info" | awk -F= '$1=="path"{print $2}')
    user=$(echo "$info" | awk -F= '$1=="username"{print $2}')
    host=${DOMAIN:-$(curl -s -m 3 ifconfig.me 2>/dev/null)}
    [[ -z $host ]] && host=$(hostname -I | awk '{print $1}')
    if systemctl is-active --quiet ws-panel; then
        echo -e " Status   : ${GREEN}running${NC}"
    else
        echo -e " Status   : ${RED}stopped${NC}"
    fi
    echo -e " URL      : ${WHITE}https://${host}:${port}/${path}/${NC}"
    echo -e " Username : ${WHITE}${user}${NC}"
    echo -e " Password : ${WHITE}(hidden - option 1 creates a new one)${NC}"
    echo
    echo -e "  ${GREEN}1)${NC} Reset password (random)"
    echo -e "  ${GREEN}2)${NC} Change panel port"
    echo -e "  ${GREEN}3)${NC} Restart panel"
    echo -e "  ${RED}0)${NC} Back"
    echo
    read -r -p " Select: " o
    case $o in
        1)
            out=$(python3 /usr/local/bin/ssh-manager-panel.py reset)
            systemctl restart ws-panel
            echo
            echo -e " New password : ${WHITE}$(echo "$out" | awk -F= '$1=="password"{print $2}')${NC}"
            ;;
        2)
            read -r -p " New port (1024-65535): " np
            if [[ ! $np =~ ^[0-9]+$ ]]; then
                echo -e " ${RED}Enter a number.${NC}"
            else
                np=$((10#$np))
                if (( np < 1024 || np > 65535 )); then
                    echo -e " ${RED}The port must be between 1024 and 65535.${NC}"
                elif ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${np}$"; then
                    echo -e " ${RED}Port $np is already in use.${NC}"
                else
                    python3 /usr/local/bin/ssh-manager-panel.py set-port "$np" >/dev/null
                    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
                        ufw allow "${np}/tcp" >/dev/null 2>&1
                        ufw delete allow "${port}/tcp" >/dev/null 2>&1
                    fi
                    systemctl restart ws-panel
                    echo -e " ${GREEN}Done. New URL: https://${host}:${np}/${path}/${NC}"
                fi
            fi
            ;;
        3) systemctl restart ws-panel && echo -e " ${GREEN}Panel restarted.${NC}" ;;
    esac
    pause
}

autoreboot_toggle() {
    header
    if systemctl is-enabled --quiet ws-autoreboot.timer 2>/dev/null; then
        /usr/local/bin/ws-autoreboot off; touch /etc/sshws/autoreboot.off
    else
        rm -f /etc/sshws/autoreboot.off; /usr/local/bin/ws-autoreboot on
    fi
    pause
}

protocols_report() {
    header
    echo -e " ${YELLOW}--- Protocols, ports and DNS records ---${NC}"
    python3 /usr/local/bin/ssh-manager-panel.py report 2>/dev/null || echo -e " ${RED}The web panel is not installed.${NC}"
    pause
}

backup_menu() {
    header
    echo -e " ${YELLOW}--- Backup / restore (all users and protocols) ---${NC}"
    echo
    echo -e "  ${GREEN}1)${NC} Create a backup now"
    echo -e "  ${GREEN}2)${NC} Restore from a backup file (merge)"
    echo -e "  ${GREEN}3)${NC} Restore from a backup file (replace: users missing from the file are deleted)"
    echo -e "  ${RED}0)${NC} Back"
    echo
    local o f out
    read -r -p " Select: " o
    case $o in
        1)
            f=/root/vpn-manager-backup-$(date +%Y%m%d-%H%M).json
            out=$(python3 /usr/local/bin/ssh-manager-panel.py backup "$f" 2>&1)
            if [[ $out == *ok=1* ]]; then
                echo -e " ${GREEN}Saved: ${WHITE}$f${NC}"
                echo -e " It holds password hashes and private keys: keep it private."
            else
                echo -e " ${RED}Backup failed: $out${NC}"
            fi ;;
        2|3)
            read -r -p " Backup file path: " f
            if [[ ! -f $f ]]; then
                echo -e " ${RED}File not found.${NC}"
            else
                systemctl stop ws-panel 2>/dev/null
                if [[ $o == 3 ]]; then out=$(python3 /usr/local/bin/ssh-manager-panel.py restore "$f" replace 2>&1)
                else out=$(python3 /usr/local/bin/ssh-manager-panel.py restore "$f" 2>&1); fi
                systemctl start ws-panel 2>/dev/null
                if [[ $out == *ok=1* ]]; then echo -e " ${GREEN}Restored: $out${NC}"; else echo -e " ${RED}Restore failed: $out${NC}"; fi
            fi ;;
    esac
    pause
}

install_xray() {
    header
    echo -e " ${YELLOW}--- Xray-core (inbound manager) ---${NC}"
    echo
    if [[ -x /usr/local/bin/xray ]]; then
        echo -e " Xray-core is already installed: ${WHITE}$(/usr/local/bin/xray version 2>/dev/null | head -n1)${NC}"
        echo -e " Manage inbounds in the web panel: ${WHITE}Xray Manager${NC}."
        pause; return
    fi
    echo " This downloads Xray-core with the official installer."
    echo " Inbounds and clients are then managed in the web panel (Xray Manager)."
    echo
    read -r -p " Install Xray-core now? [y/N]: " c
    if [[ ! $c =~ ^[Yy]$ ]]; then
        echo " Cancelled."
        pause; return
    fi
    echo
    python3 /usr/local/bin/ssh-manager-panel.py install-xray
    pause
}

set_banner() {
    header
    echo -e " ${YELLOW}--- Login banner ---${NC}"
    echo
    echo -e "  ${GREEN}1)${NC} Set / change banner"
    echo -e "  ${GREEN}2)${NC} Remove banner"
    echo
    read -r -p " Select: " b
    case $b in
        1)
            echo -e " Type the banner text. Use ${WHITE}\\\\n${NC} for a new line."
            read -r -p " > " text
            if [[ -z $text ]]; then
                echo -e " ${RED}Banner cannot be empty.${NC}"; pause; return
            fi
            printf '%b\n' "$text" > "$BANNER"
            sed -i '/^\s*#\?\s*Banner\s/d' /etc/ssh/sshd_config
            sed -i "1i Banner $BANNER" /etc/ssh/sshd_config
            reload_ssh
            echo -e " ${GREEN}Banner saved.${NC}"
            ;;
        2)
            rm -f "$BANNER"
            sed -i '/^\s*Banner\s/d' /etc/ssh/sshd_config
            reload_ssh
            echo -e " ${GREEN}Banner removed.${NC}"
            ;;
        *) echo -e " ${RED}Invalid choice.${NC}" ;;
    esac
    pause
}

remove_expired() {
    header
    echo -e " ${YELLOW}--- Remove expired users ---${NC}"
    echo
    local today u exp m s n=0 limited=0
    today=$(date +%Y-%m-%d)
    while IFS='|' read -r u exp m s; do
        [[ -z $u ]] && continue
        if [[ $exp < $today ]]; then
            pkill -KILL -u "$u" 2>/dev/null
            userdel "$u" 2>/dev/null
            sed -i "/^$u[[:space:]]/d" "$LIMITS"
            sed -i "/^$u|/d" "$DB"
            echo -e " Removed ${RED}$u${NC} (expired $exp)"
            [[ $s =~ ^[0-9]+$ ]] && (( 10#$s > 0 )) && limited=1
            n=$((n + 1))
        fi
    done < <(cat "$DB")
    echo
    (( limited )) && apply_limits
    echo -e " ${GREEN}$n expired user(s) removed.${NC}"
    pause
}

service_status() {
    header
    echo -e " ${YELLOW}--- Services ---${NC}"
    echo
    local s
    local svcs=(ws-proxy ws-tls ssh udpgw ws-connlimit ws-panel ws-xray)
    for s in ws-ovpn-udp ws-ovpn-tcp ws-slowdns ws-udpcustom ws-awg ws-wg ws-slipstream ws-ethernova ws-eclipse ws-eclipse-decoy; do
        [[ -f /etc/systemd/system/$s.service ]] && svcs+=("$s")
    done
    for s in "${svcs[@]}"; do
        if systemctl is-active --quiet "$s" 2>/dev/null || { [[ $s == ssh ]] && systemctl is-active --quiet sshd 2>/dev/null; }; then
            echo -e " $s : ${GREEN}running${NC}"
        else
            echo -e " $s : ${RED}stopped${NC}"
        fi
    done
    if /usr/local/bin/torrent-block status >/dev/null 2>&1; then
        echo -e " torrent block : ${GREEN}active${NC}"
    else
        echo -e " torrent block : ${YELLOW}off${NC}"
    fi
    local lim rules
    lim=$(awk -F'|' '$4+0>0{n++} END{print n+0}' "$DB")
    rules=$(iptables -t mangle -S WSLIMIT 2>/dev/null | grep -c 'MARK --set')
    if (( lim == 0 )); then
        echo -e " speed limits : ${YELLOW}none set${NC}"
    elif (( rules >= lim )); then
        echo -e " speed limits : ${GREEN}active for $lim user(s)${NC}"
    else
        echo -e " speed limits : ${RED}$lim user(s) set but NOT enforced${NC}"
    fi
    echo
    read -r -p " Restart ws-proxy, ws-tls and udpgw now? [y/N]: " c
    if [[ $c =~ ^[Yy]$ ]]; then
        systemctl restart ws-proxy && echo -e " ${GREEN}ws-proxy restarted.${NC}"
        systemctl restart ws-tls && echo -e " ${GREEN}ws-tls restarted.${NC}"
        systemctl restart udpgw 2>/dev/null && echo -e " ${GREEN}udpgw restarted.${NC}"
        systemctl restart ws-connlimit 2>/dev/null && echo -e " ${GREEN}ws-connlimit restarted.${NC}"
        systemctl restart ws-panel 2>/dev/null && echo -e " ${GREEN}ws-panel restarted.${NC}"
        apply_limits && echo -e " ${GREEN}speed limits re-applied.${NC}"
    fi
    pause
}

while true; do
    header
    echo -e "  ${GREEN}1)${NC} Add user"
    echo -e "  ${GREEN}2)${NC} Delete user"
    echo -e "  ${GREEN}3)${NC} List users"
    echo -e "  ${GREEN}4)${NC} Online users"
    echo -e "  ${GREEN}5)${NC} Change expiry"
    echo -e "  ${GREEN}6)${NC} Change connection limit"
    echo -e "  ${GREEN}7)${NC} Login banner"
    echo -e "  ${GREEN}8)${NC} Remove expired users"
    echo -e "  ${GREEN}9)${NC} Service status / restart"
    echo -e " ${GREEN}10)${NC} Change speed limit"
    echo -e " ${GREEN}11)${NC} Torrent blocking on/off"
    echo -e " ${GREEN}12)${NC} Web panel (URL / password)"
    echo -e " ${GREEN}13)${NC} Install Xray-core (inbound manager)"
    echo -e " ${GREEN}14)${NC} Protocols: ports and DNS (NS) records"
    echo -e " ${GREEN}15)${NC} Backup / restore (all users and protocols)"
    echo -e " ${GREEN}17)${NC} Auto reboot every 48 hours on/off"
    echo -e " ${RED}16)${NC} Uninstall VPN Manager (all protocols)"
    echo -e "  ${RED}0)${NC} Exit"
    echo
    read -r -p " Select option: " opt
    case $opt in
        1) add_user ;;
        2) delete_user ;;
        3) list_users ;;
        4) online_users ;;
        5) change_expiry ;;
        6) change_limit ;;
        7) set_banner ;;
        8) remove_expired ;;
        9) service_status ;;
        10) change_speed ;;
        11) torrent_toggle ;;
        12) panel_menu ;;
        13) install_xray ;;
        14) protocols_report ;;
        15) backup_menu ;;
        16) /usr/local/bin/ws-uninstall; exit $? ;;
        17) autoreboot_toggle ;;
        0) clear; exit 0 ;;
        *) echo -e " ${RED}Invalid option.${NC}"; sleep 1 ;;
    esac
done
MENU_EOF
chmod +x /usr/local/bin/wsmenu

# ---------- OpenVPN ----------
echo -e "${YELLOW}[11/20] Installing OpenVPN...${NC}"
OVPN_OK=0
if apt-get install -y openvpn openssl iptables >/dev/null 2>&1 && command -v openvpn >/dev/null 2>&1 \
   && [[ -f /usr/local/bin/ssh-manager-panel.py ]]; then
    systemctl disable --now openvpn openvpn@server openvpn-server@server >/dev/null 2>&1   # the distribution's own units are not used
    # PAM service: only panel-managed accounts (uid >= 1000, shell /bin/false) may log in. Locked / expired accounts are refused by pam_unix.
    cat > /etc/pam.d/ws-ovpn << 'EOF'
auth     requisite  pam_succeed_if.so uid >= 1000 quiet
auth     requisite  pam_succeed_if.so shell = /bin/false quiet
@include common-auth
account  requisite  pam_succeed_if.so uid >= 1000 quiet
@include common-account
EOF
    cat > /usr/local/bin/ovpn-relay.py << 'OVPN_RELAY_EOF'
#!/usr/bin/env python3
# OpenVPN transport relay - Script by Coldplay
#
# One TCP listener that understands every plain-TCP way of reaching OpenVPN:
#   raw OpenVPN-TCP (also what stunnel hands over after removing TLS),
#   HTTP payload (any request, answered once, extra requests/junk dropped),
#   HTTP proxy (CONNECT host:port -> 200, target is ignored, never an open proxy),
#   WebSocket: fake upgrade (101 then raw stream) and real RFC 6455 binary frames.
# Everything is relayed to the local OpenVPN TCP server.

import asyncio, base64, hashlib, os, re, struct

HOST = os.environ.get("OVPN_RELAY_BIND", "127.0.0.1")
PUBLIC_PORT = int(os.environ.get("OVPN_RELAY_PORT", "0") or 0)      # 0 = off
INTERNAL_PORT = int(os.environ.get("OVPN_RELAY_INTERNAL", "10194"))  # used by the TLS front
TARGET = ("127.0.0.1", int(os.environ.get("OVPN_TCP_PORT", "1194")))

BUF = 65536
HDR_TIMEOUT = 10
SYNC_TIMEOUT = 30
MAX_HEADER = 262144
MAX_JUNK = 1 << 20
HDR_END = re.compile(rb"\r?\n\r?\n")
HTTP_START = re.compile(rb"^[A-Za-z]{3,10} ")
# OpenVPN TCP framing: 2-byte length, then opcode<<3|keyid. Client hello = P_CONTROL_HARD_RESET_CLIENT_V2 (0x38)
OVPN_START = re.compile(rb"\x00[\x0e-\xff]\x38")
GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def close(w):
    try:
        w.close()
    except Exception:
        pass


def ws_encode(data):
    n = len(data)
    if n < 126:
        head = struct.pack("!BB", 0x82, n)
    elif n < 65536:
        head = struct.pack("!BBH", 0x82, 126, n)
    else:
        head = struct.pack("!BBQ", 0x82, 127, n)
    return head + data


class WSDecoder:
    """Streaming decoder for client->server frames. feed() returns (payload, control_replies, closed)."""

    def __init__(self):
        self.buf = b""

    def feed(self, data):
        self.buf += data
        out, ctl, closed = [], [], False
        while True:
            b = self.buf
            if len(b) < 2:
                break
            op, masked, n, pos = b[0] & 0x0F, b[1] & 0x80, b[1] & 0x7F, 2
            if n == 126:
                if len(b) < 4:
                    break
                n, pos = struct.unpack("!H", b[2:4])[0], 4
            elif n == 127:
                if len(b) < 10:
                    break
                n, pos = struct.unpack("!Q", b[2:10])[0], 10
            if n > (1 << 24):
                raise ValueError("frame too large")
            key = b""
            if masked:
                if len(b) < pos + 4:
                    break
                key, pos = b[pos:pos + 4], pos + 4
            if len(b) < pos + n:
                break
            payload = b[pos:pos + n]
            self.buf = b[pos + n:]
            if masked:
                payload = bytes(c ^ key[i & 3] for i, c in enumerate(payload))
            if op in (0, 1, 2):
                out.append(payload)
            elif op == 8:
                closed = True
            elif op == 9:
                ctl.append(b"\x8a" + bytes([len(payload)]) + payload)
        return b"".join(out), ctl, closed


def parse_request(raw):
    head = raw.split(b"\r\n\r\n", 1)[0].split(b"\n\n", 1)[0]
    lines = head.replace(b"\r\n", b"\n").split(b"\n")
    method = lines[0].split(b" ", 1)[0].upper()
    hdrs = {}
    for ln in lines[1:]:
        if b":" in ln:
            k, v = ln.split(b":", 1)
            hdrs[k.strip().lower()] = v.strip()
    return method, hdrs


def response_for(method, hdrs):
    """Returns (bytes, framed_ws)."""
    if hdrs.get(b"upgrade", b"").lower() == b"websocket":
        key = hdrs.get(b"sec-websocket-key")
        if key:
            acc = base64.b64encode(hashlib.sha1(key + GUID).digest())
            return (b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                    b"Sec-WebSocket-Accept: " + acc + b"\r\n\r\n"), True
        return b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n", False
    if method == b"CONNECT":
        return b"HTTP/1.1 200 Connection established\r\n\r\n", False
    return b"HTTP/1.1 200 OK\r\nConnection: keep-alive\r\nContent-Length: 0\r\n\r\n", False


async def pipe(r, w, st=None):
    try:
        while True:
            d = await r.read(BUF)
            if not d:
                break
            w.write(ws_encode(d) if st and st["framed"] else d)
            await w.drain()
    except Exception:
        pass
    finally:
        close(w)


async def client_to_server(reader, writer, cw, pending, ws_ok, st):
    """Waits for the first OpenVPN frame (dropping any junk before it), then forwards raw or de-framed data."""
    buf, junk, dec, framed = pending, 0, None, False
    try:
        while True:
            if not framed and dec is None:
                if ws_ok and buf and buf[0] in (0x81, 0x82) and len(buf) > 1 and buf[1] & 0x80:
                    dec, framed = WSDecoder(), True
                    st["framed"] = True
                else:
                    m = OVPN_START.search(buf)
                    if m:
                        buf = buf[m.start():]
                        dec = False       # raw mode, in sync
                    elif len(buf) > 2:
                        junk += len(buf) - 2
                        buf = buf[-2:]
                        if junk > MAX_JUNK:
                            return
            if framed:
                payload, ctl, closed = dec.feed(buf)
                buf = b""
                for c in ctl:
                    cw.write(c)
                if payload:
                    writer.write(payload)
                    await writer.drain()
                if closed:
                    return
            elif dec is False and buf:
                writer.write(buf)
                await writer.drain()
                buf = b""
            d = await asyncio.wait_for(reader.read(BUF), SYNC_TIMEOUT if dec is None else None)
            if not d:
                break
            buf += d
    except Exception:
        pass
    finally:
        close(writer)


async def handle(cr, cw):
    sw = None
    try:
        first = await asyncio.wait_for(cr.read(BUF), HDR_TIMEOUT)
        if not first:
            return
        pending, ws_ok = first, False
        if HTTP_START.match(first):
            buf = first
            while not HDR_END.search(buf):
                if len(buf) > MAX_HEADER:
                    return
                more = await asyncio.wait_for(cr.read(BUF), HDR_TIMEOUT)
                if not more:
                    return
                buf += more
            m = HDR_END.search(buf)
            method, hdrs = parse_request(buf[:m.end()])
            resp, ws_ok = response_for(method, hdrs)
            cw.write(resp)
            await cw.drain()
            pending = buf[m.end():]
        sr, sw = await asyncio.open_connection(*TARGET)
        st = {"framed": False}
        await asyncio.gather(client_to_server(cr, sw, cw, pending, ws_ok, st), pipe(sr, cw, st))
    except Exception:
        pass
    finally:
        close(cw)
        if sw is not None:
            close(sw)


async def main():
    servers = [await asyncio.start_server(handle, "127.0.0.1", INTERNAL_PORT, backlog=1024)]
    if PUBLIC_PORT:
        servers.append(await asyncio.start_server(handle, "0.0.0.0", PUBLIC_PORT, backlog=1024))
    await asyncio.gather(*(s.serve_forever() for s in servers))


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
OVPN_RELAY_EOF
    chmod 755 /usr/local/bin/ovpn-relay.py

    cat > /usr/local/bin/ovpn-nat << 'OVPN_NAT_EOF'
#!/bin/bash
# NAT + forwarding for the OpenVPN client subnets - Script by Coldplay
SUBNETS="10.8.0.0/24 10.9.0.0/24"
CHAIN=WSOVPN
clear_rules() {
    iptables -t nat -D POSTROUTING -j $CHAIN 2>/dev/null
    iptables -t nat -F $CHAIN 2>/dev/null; iptables -t nat -X $CHAIN 2>/dev/null
    iptables -D FORWARD -j $CHAIN 2>/dev/null
    iptables -F $CHAIN 2>/dev/null; iptables -X $CHAIN 2>/dev/null
}
case "$1" in
apply)
    clear_rules
    IFACE=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    [[ -n $IFACE ]] || { echo "no default interface"; exit 1; }
    sysctl -qw net.ipv4.ip_forward=1
    iptables -t nat -N $CHAIN; iptables -N $CHAIN
    for s in $SUBNETS; do
        iptables -t nat -A $CHAIN -s "$s" -o "$IFACE" -j MASQUERADE
        iptables -A $CHAIN -s "$s" -j ACCEPT
        iptables -A $CHAIN -d "$s" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    done
    iptables -t nat -I POSTROUTING 1 -j $CHAIN
    iptables -I FORWARD 1 -j $CHAIN ;;
clear) clear_rules ;;
*) echo "usage: ovpn-nat apply|clear"; exit 1 ;;
esac
OVPN_NAT_EOF
    chmod 755 /usr/local/bin/ovpn-nat
    echo 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/99-sshws-ovpn.conf
    sysctl -qw net.ipv4.ip_forward=1

    OVPN_BIN=$(command -v openvpn)
    for proto in udp tcp; do
        cat > /etc/systemd/system/ws-ovpn-$proto.service << EOF
[Unit]
Description=OpenVPN ($proto) managed by the VPN panel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${OVPN_BIN} --config /etc/sshws/ovpn/$proto.conf
Restart=on-failure
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    done
    # root is kept (no User=) so the PAM helper can read /etc/shadow; openvpn itself drops to nobody (see conf)
    cat > /etc/systemd/system/ws-ovpn-relay.service << 'EOF'
[Unit]
Description=OpenVPN transport relay (payload / HTTP proxy / WebSocket)
After=network.target ws-ovpn-tcp.service

[Service]
Type=simple
User=nobody
EnvironmentFile=-/etc/sshws/ovpn/relay.env
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=/usr/bin/python3 /usr/local/bin/ovpn-relay.py
Restart=always
RestartSec=2
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    STUNNEL_BIN=$(command -v stunnel4 || command -v stunnel)
    cat > /etc/systemd/system/ws-ovpn-tls.service << EOF
[Unit]
Description=TLS front for OpenVPN (stunnel, SNI aware)
After=network.target ws-ovpn-relay.service

[Service]
Type=simple
ExecStart=${STUNNEL_BIN} /etc/sshws/ovpn/stunnel.conf
Restart=always
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    cat > /etc/systemd/system/ws-ovpn-nat.service << 'EOF'
[Unit]
Description=NAT for OpenVPN clients
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/ovpn-nat apply
ExecStop=/usr/local/bin/ovpn-nat clear

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl disable ws-ovpn-udp ws-ovpn-tcp ws-ovpn-relay ws-ovpn-tls ws-ovpn-nat >/dev/null 2>&1
    OVPN_INFO=$(SSH_PORT=$SSH_PORT python3 /usr/local/bin/ssh-manager-panel.py setup-ovpn 2>&1)
    if [[ $OVPN_INFO == *ok=1* ]]; then
        OVPN_OK=1
        echo -e "  Ready. Choose ports in the panel: OpenVPN Manager."
    else
        echo -e "${RED}  OpenVPN setup failed: ${OVPN_INFO}${NC}"
    fi
else
    echo -e "${RED}  OpenVPN could not be installed. Everything else is installed; re-run the installer to retry.${NC}"
fi

# ---------- Xray-core ----------
echo -e "${YELLOW}[12/20] Installing Xray-core...${NC}"
XRAY_OK=0
if [[ -x /usr/local/bin/xray ]]; then
    XRAY_OK=1
    echo -e "  Already installed."
else
    if curl -fsSL -m 60 https://github.com/XTLS/Xray-install/raw/main/install-release.sh -o /tmp/xray-install.sh \
       && bash /tmp/xray-install.sh install >/tmp/xray-install.log 2>&1 && [[ -x /usr/local/bin/xray ]]; then
        XRAY_OK=1
    else
        echo -e "${RED}  Xray-core could not be installed (see /tmp/xray-install.log).${NC}"
        echo -e "${YELLOW}  Everything else is installed. Retry from the panel (Xray Manager) or menu option 13.${NC}"
    fi
    rm -f /tmp/xray-install.sh
fi

echo -e "${YELLOW}[13/20] Setting up the Xray inbound manager...${NC}"
XRAY_VER=""
if [[ $XRAY_OK == 1 ]]; then
    systemctl disable --now xray >/dev/null 2>&1      # the installer's own service is not used
    XRAY_INFO=$(SSH_PORT=$SSH_PORT python3 /usr/local/bin/ssh-manager-panel.py setup-xray 2>&1)
    XRAY_VER=$(echo "$XRAY_INFO" | awk -F= '$1=="version"{print $2}')
    if [[ -z $XRAY_VER ]]; then
        echo -e "${RED}  Xray service setup failed: ${XRAY_INFO}${NC}"
    else
        echo -e "  Ready. Add inbounds in the panel: Xray Manager."
    fi
else
    echo -e "  Skipped (Xray-core is not installed)."
fi

# ---------- SlowDNS (dnstt) ----------
# ---------- small-VPS friendly builds: one job at a time, low priority, temporary swap, build files on disk (not RAM) ----------
MEM_MB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
CPUS=$(nproc 2>/dev/null || echo 1)
if (( MEM_MB < 2000 || CPUS < 2 )); then BUILD_JOBS=1; else BUILD_JOBS=$(( CPUS > 4 ? 4 : CPUS )); fi
BUILD_SWAP=""
build_swap_on() {
    local swp free
    swp=$(awk '/SwapTotal/{print int($2/1024)}' /proc/meminfo)
    (( MEM_MB + swp >= 2500 )) && return 0
    [[ -x /usr/local/bin/dnstt-server && -x /usr/local/bin/udp-custom-server && -x /usr/local/bin/amneziawg-go && -x /usr/local/bin/slipstream-server ]] && return 0
    free=$(df -Pm /var/tmp 2>/dev/null | awk 'NR==2{print $4}')
    (( ${free:-0} >= 3000 )) || return 0
    local f=/var/tmp/ws-build.swap
    { fallocate -l 2048M "$f" 2>/dev/null || dd if=/dev/zero of="$f" bs=1M count=2048 status=none; } || { rm -f "$f"; return 0; }
    chmod 600 "$f"
    if mkswap "$f" >/dev/null 2>&1 && swapon "$f" 2>/dev/null; then
        BUILD_SWAP=$f
        echo -e "  Low memory (${MEM_MB} MB): using a temporary 2 GB swap file while compiling."
    else
        rm -f "$f"
    fi
}
build_swap_off() {
    [[ -n $BUILD_SWAP ]] || return 0
    swapoff "$BUILD_SWAP" 2>/dev/null; rm -f "$BUILD_SWAP"; BUILD_SWAP=""
}
trap build_swap_off EXIT

echo -e "${YELLOW}[14/20] Installing SlowDNS (dnstt)...${NC}"
build_swap_on
SDNS_OK=0
if [[ ! -x /usr/local/bin/dnstt-server && -f /usr/local/bin/ssh-manager-panel.py ]]; then
    apt-get install -y --no-install-recommends golang-go git ca-certificates >/dev/null 2>&1
    sdns_tmp=$(mktemp -d -p /var/tmp)
    (
        cd "$sdns_tmp" || exit 1
        export HOME=/root GOPATH="$sdns_tmp/gopath" GOCACHE="$sdns_tmp/gocache" GOFLAGS="-mod=mod -p=$BUILD_JOBS"
        git clone -q https://www.bamsoftware.com/git/dnstt.git || exit 1
        cd dnstt/dnstt-server || exit 1
        nice -n 15 go build -ldflags="-s -w" -o /usr/local/bin/dnstt-server . || exit 1
    ) >/tmp/dnstt-build.log 2>&1
    rm -rf "$sdns_tmp"
fi
if [[ -x /usr/local/bin/dnstt-server && -f /usr/local/bin/ssh-manager-panel.py ]]; then
    mkdir -p /etc/sshws/slowdns
    cat > /usr/local/bin/slowdns-nat << 'SDNS_NAT_EOF'
#!/bin/bash
# Redirects the public DNS port to the local dnstt server - Script by Coldplay
CHAIN=WSSDNS
[[ -f /etc/sshws/slowdns/nat.env ]] && . /etc/sshws/slowdns/nat.env
PUBLIC_PORT=${PUBLIC_PORT:-53}; INTERNAL_PORT=${INTERNAL_PORT:-5300}
clear_rules() {
    for ipt in iptables ip6tables; do
        command -v $ipt >/dev/null 2>&1 || continue
        $ipt -t nat -D PREROUTING -j $CHAIN 2>/dev/null
        $ipt -t nat -F $CHAIN 2>/dev/null; $ipt -t nat -X $CHAIN 2>/dev/null
    done
}
case "$1" in
apply)
    clear_rules
    for ipt in iptables ip6tables; do
        command -v $ipt >/dev/null 2>&1 || continue
        $ipt -t nat -N $CHAIN 2>/dev/null || continue
        $ipt -t nat -A $CHAIN -p udp --dport "$PUBLIC_PORT" -j REDIRECT --to-ports "$INTERNAL_PORT"
        $ipt -t nat -I PREROUTING 1 -j $CHAIN
    done ;;
clear) clear_rules ;;
*) echo "usage: slowdns-nat apply|clear"; exit 1 ;;
esac
exit 0
SDNS_NAT_EOF
    chmod 755 /usr/local/bin/slowdns-nat
    # the key is copied to a private runtime directory so the server itself can run as nobody
    cat > /etc/systemd/system/ws-slowdns.service << 'EOF'
[Unit]
Description=SlowDNS (dnstt server) managed by the VPN panel
After=network-online.target ws-proxy.service

[Service]
Type=simple
User=nobody
RuntimeDirectory=ws-dnstt
Environment=GOGC=50 GOMEMLIMIT=96MiB
Nice=-10
RuntimeDirectoryMode=0700
EnvironmentFile=-/etc/sshws/slowdns/slowdns.env
ExecStartPre=+/usr/bin/install -m 0600 -o nobody /etc/sshws/slowdns/server.key /run/ws-dnstt/server.key
ExecStart=/usr/local/bin/dnstt-server -udp :5300 -privkey-file /run/ws-dnstt/server.key -mtu ${SDNS_MTU} ${SDNS_DOMAIN} ${SDNS_TARGET}
ExecStartPost=+/usr/local/bin/slowdns-nat apply
ExecStopPost=+/usr/local/bin/slowdns-nat clear
NoNewPrivileges=true
Restart=always
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    # servers with 1 GB or more of RAM get a looser memory cap: less garbage collection, steadier speed
    if (( $(awk '/^MemTotal:/ {print $2}' /proc/meminfo) >= 900000 )); then
        sed -i 's/^Environment=GOGC=50 GOMEMLIMIT=96MiB/Environment=GOGC=100 GOMEMLIMIT=256MiB/' /etc/systemd/system/ws-slowdns.service
    fi
    systemctl daemon-reload
    systemctl disable ws-slowdns >/dev/null 2>&1
    SDNS_INFO=$(SSH_PORT=$SSH_PORT python3 /usr/local/bin/ssh-manager-panel.py setup-slowdns 2>&1)
    if [[ $SDNS_INFO == *ok=1* ]]; then
        SDNS_OK=1
        echo -e "  Ready. Set the nameserver (for example ns.coldplay.com) in the panel: SlowDNS Manager."
    else
        echo -e "${RED}  SlowDNS setup failed: ${SDNS_INFO}${NC}"
    fi
else
    echo -e "${RED}  dnstt could not be built (see /tmp/dnstt-build.log). Everything else is installed; re-run the installer to retry.${NC}"
fi

# ---------- modern Go toolchain (udp_custom and amneziawg-go need Go 1.25+; the distro Go is often older) ----------
GO_BIN=""
ensure_modern_go() {
    if [[ -x /usr/local/go-ws/bin/go ]]; then GO_BIN=/usr/local/go-ws/bin/go; return 0; fi
    local arch names=() n url ok=0 code
    case $(uname -m) in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) return 1 ;; esac
    # newest stable release that really has a Linux archive for this CPU (go.dev publishes the list as JSON)
    n=$(curl -fsSL -m 30 'https://go.dev/dl/?mode=json' 2>/dev/null | python3 -c '
import json, sys
arch = sys.argv[1]
try:
    for rel in json.load(sys.stdin):
        if not rel.get("stable"):
            continue
        for f in rel.get("files", []):
            if f.get("os") == "linux" and f.get("arch") == arch and f.get("kind") == "archive":
                print(f["filename"]); sys.exit(0)
except Exception:
    pass' "$arch" 2>/dev/null)
    [[ $n =~ ^go[0-9.]+\.linux-${arch}\.tar\.gz$ ]] && names+=("$n")
    names+=("go1.25.5.linux-${arch}.tar.gz" "go1.25.0.linux-${arch}.tar.gz")
    rm -f /var/tmp/go-ws.tgz
    for n in "${names[@]}"; do
        for url in "https://go.dev/dl/$n" "https://dl.google.com/go/$n" "https://golang.google.cn/dl/$n"; do
            code=$(curl -sSL -m 900 -w '%{http_code}' "$url" -o /var/tmp/go-ws.tgz 2>>/tmp/go-fetch.log)
            if [[ $code == 200 ]] && tar -tzf /var/tmp/go-ws.tgz >/dev/null 2>&1; then ok=1; break 2; fi
            echo "  Go download failed (HTTP ${code:-none}): $url" | tee -a /tmp/go-fetch.log >&2
            rm -f /var/tmp/go-ws.tgz
        done
    done
    if (( ! ok )); then
        # last resort: the same official builds, republished on GitHub (github.com is reachable when go.dev's download hosts are not)
        local garch=x64 gurl
        [[ $arch == arm64 ]] && garch=arm64
        gurl=$(curl -fsSL -m 60 'https://raw.githubusercontent.com/actions/go-versions/main/versions-manifest.json' 2>/dev/null | python3 -c '
import json, sys
arch = sys.argv[1]
def key(v):
    try:
        return tuple(int(x) for x in v.split("-")[0].split("."))
    except ValueError:
        return (0,)
try:
    rels = [r for r in json.load(sys.stdin) if r.get("stable") and key(r["version"]) >= (1, 25)]
    rels.sort(key=lambda r: key(r["version"]), reverse=True)
    for r in rels:
        for f in r.get("files", []):
            if f.get("platform") == "linux" and f.get("arch") == arch and f.get("download_url", "").endswith(".tar.gz"):
                print(f["download_url"]); sys.exit(0)
except Exception:
    pass' "$garch" 2>/dev/null)
        if [[ $gurl == https://github.com/* ]]; then
            code=$(curl -sSL -m 900 -w '%{http_code}' "$gurl" -o /var/tmp/go-ws.tgz 2>>/tmp/go-fetch.log)
            if [[ $code == 200 ]] && tar -tzf /var/tmp/go-ws.tgz >/dev/null 2>&1; then ok=1
            else echo "  Go download failed (HTTP ${code:-none}): $gurl" | tee -a /tmp/go-fetch.log >&2; rm -f /var/tmp/go-ws.tgz; fi
        else
            echo "  No Go build found in the GitHub list either." | tee -a /tmp/go-fetch.log >&2
        fi
    fi
    (( ok )) || { echo "  Could not download a Go toolchain (tried ${names[*]}). Details: /tmp/go-fetch.log" | tee -a /tmp/go-fetch.log /tmp/udpcustom-build.log /tmp/awg-build.log >&2; return 1; }
    rm -rf /usr/local/go-ws.new && mkdir -p /usr/local/go-ws.new || return 1
    tar -xzf /var/tmp/go-ws.tgz -C /usr/local/go-ws.new $(tar -tzf /var/tmp/go-ws.tgz | grep -qE '^(\./)?go/bin/go$' && echo --strip-components=1) || { rm -rf /usr/local/go-ws.new /var/tmp/go-ws.tgz; return 1; }
    rm -rf /usr/local/go-ws && mv /usr/local/go-ws.new /usr/local/go-ws
    rm -f /var/tmp/go-ws.tgz
    GO_BIN=/usr/local/go-ws/bin/go
    [[ -x $GO_BIN ]]
}
public_host() {
    local h=${DOMAIN:-}
    [[ -z $h ]] && h=$(curl -s -m 5 ifconfig.me 2>/dev/null)
    [[ -z $h ]] && h=$(hostname -I | awk '{print $1}')
    echo "$h"
}

# ---------- UDP Custom (udp_custom server) ----------
echo -e "${YELLOW}[15/20] Installing UDP Custom...${NC}"
UDPC_OK=0
UDPC_COMMIT=1a2fd5e331ba864d65860a4b9d65ef83122eee26
UDPC_LISTEN=36712
UDPC_RANGE=1-65500
if [[ ! -x /usr/local/bin/udp-custom-server ]]; then
    apt-get install -y --no-install-recommends git ca-certificates >/dev/null 2>&1
    if ensure_modern_go; then
        udpc_tmp=$(mktemp -d -p /var/tmp)
        (
            cd "$udpc_tmp" || exit 1
            export HOME=/root GOPATH="$udpc_tmp/gopath" GOCACHE="$udpc_tmp/gocache" GOTOOLCHAIN=local CGO_ENABLED=0
            git clone -q https://github.com/NNdroid/udp_custom.git src || exit 1
            cd src && git checkout -q "$UDPC_COMMIT" || exit 1
            GOFLAGS="-p=$BUILD_JOBS" nice -n 15 "$GO_BIN" build -trimpath -ldflags="-s -w" -o /usr/local/bin/udp-custom-server . || exit 1
        ) >/tmp/udpcustom-build.log 2>&1
        rm -rf "$udpc_tmp"
    fi
fi
if [[ -x /usr/local/bin/udp-custom-server ]]; then
    mkdir -p /etc/sshws/udpcustom
    chmod 700 /etc/sshws/udpcustom
    if [[ ! -s /etc/sshws/udpcustom/config.json ]]; then
        UDPC_PASS=$(openssl rand -base64 24 | tr -d '/+=\n' | cut -c1-24)
        UDPC_HOST=$(public_host) UDPC_PASS=$UDPC_PASS UDPC_LISTEN=$UDPC_LISTEN UDPC_RANGE=$UDPC_RANGE SSH_PORT=$SSH_PORT python3 - << 'PY'
import json, os
cfg = {
    "listen": ":" + os.environ["UDPC_LISTEN"],
    "port_range": os.environ["UDPC_RANGE"],
    "host": os.environ["UDPC_HOST"],
    "target": "tcp://127.0.0.1:" + os.environ["SSH_PORT"],
    "passwords": [os.environ["UDPC_PASS"]],
    "magic": "UDPC",
    "origdst": True,
    "sendsock_max": 512,
    "log_level": "warn",
}
p = "/etc/sshws/udpcustom/config.json"
fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(cfg, f, indent=2)
PY
    fi
    python3 - << 'PY'
import json
p = "/etc/sshws/udpcustom/config.json"
try:
    c = json.load(open(p))
    if c.get("port_range") == "25000-25499":
        c["port_range"] = "1-65500"
        json.dump(c, open(p, "w"), indent=2)
except Exception:
    pass
PY
    cat > /usr/local/bin/udpcustom-nat << 'UDPC_NAT_EOF'
#!/bin/bash
# Redirects the public UDP Custom port range (default 1-65500) to the local server port - Script by Coldplay
# Ports used by anything else (listening services, WireGuard, DNS tunnels, OpenVPN, ...) are skipped automatically.
CHAIN=WSUDPC
CFG=/etc/sshws/udpcustom/config.json
STATE=/run/udpcustom-nat.state
RANGE=$(python3 -c 'import json;print(json.load(open("'$CFG'")).get("port_range",""))' 2>/dev/null)
LISTEN=$(python3 -c 'import json;print(json.load(open("'$CFG'")).get("listen",":36712").split(":")[-1])' 2>/dev/null)
clear_rules() {
    for ipt in iptables ip6tables; do
        command -v $ipt >/dev/null 2>&1 || continue
        $ipt -t nat -D PREROUTING -j $CHAIN 2>/dev/null
        $ipt -t nat -F $CHAIN 2>/dev/null; $ipt -t nat -X $CHAIN 2>/dev/null
    done
}
skip_ports() {   # UDP ports that must not be redirected (one per line)
    {
        echo -e "53\n67\n68\n123\n$LISTEN"
        ss -H -lnu 2>/dev/null | awk '{n=split($5,a,":"); print a[n]}'
        python3 - << 'PY' 2>/dev/null
import json
def j(p):
    try:
        return json.load(open(p))
    except Exception:
        return {}
def env(p):
    d = {}
    try:
        for l in open(p):
            if "=" in l:
                k, v = l.strip().split("=", 1); d[k] = v
    except OSError:
        pass
    return d
for f in ("slowdns.json", "slipstream.json"):
    d = j("/etc/sshws/" + f)
    if d.get("domain"):
        print(d.get("public_port", "53"))
for p, k in (("/etc/sshws/awg/params.env", "AWG_PORT"), ("/etc/sshws/wg/params.env", "WG_PORT")):
    v = env(p).get(k)
    if v:
        print(v)
u = j("/etc/sshws/ovpn.json").get("ports", {}).get("udp")
if u:
    print(u)
PY
    } | grep -E '^[0-9]+$' | sort -un
}
build() {
    [[ $RANGE =~ ^([0-9]+)-([0-9]+)$ ]] || return 0
    local lo=${BASH_REMATCH[1]} hi=${BASH_REMATCH[2]} skip p ipt
    skip=$(skip_ports | awk -v lo="$lo" -v hi="$hi" '$1>=lo && $1<=hi')
    clear_rules
    for ipt in iptables ip6tables; do
        command -v $ipt >/dev/null 2>&1 || continue
        $ipt -t nat -N $CHAIN 2>/dev/null || continue
        for p in $skip; do $ipt -t nat -A $CHAIN -p udp --dport "$p" -j RETURN; done
        $ipt -t nat -A $CHAIN -p udp --dport "$lo:$hi" -j REDIRECT --to-ports "$LISTEN"
        $ipt -t nat -I PREROUTING 1 -j $CHAIN
    done
    echo "$RANGE $LISTEN $(echo $skip)" > $STATE
}
case "$1" in
apply) build ;;
watch)   # cheap: only rebuild when the set of used ports changed
    [[ $RANGE =~ ^([0-9]+)-([0-9]+)$ ]] || exit 0
    now="$RANGE $LISTEN $(skip_ports | awk -v lo="${BASH_REMATCH[1]}" -v hi="${BASH_REMATCH[2]}" '$1>=lo && $1<=hi' | tr '\n' ' ' | sed 's/ $//')"
    if [[ $(cat $STATE 2>/dev/null) != "$now" ]] || ! iptables -t nat -C PREROUTING -j $CHAIN 2>/dev/null; then build; fi ;;
clear) clear_rules; rm -f $STATE ;;
*) echo "usage: udpcustom-nat apply|watch|clear"; exit 1 ;;
esac
exit 0
UDPC_NAT_EOF
    chmod 755 /usr/local/bin/udpcustom-nat
    cat > /usr/local/bin/udpcustom-info << 'UDPC_INFO_EOF'
#!/bin/bash
# Shows what to enter in the app: Settings > UDP Custom
python3 - << 'PY'
import json
c = json.load(open("/etc/sshws/udpcustom/config.json"))
print("Server host :", c.get("host"))
print("Port range  :", c.get("port_range"), "(server listens on UDP", c.get("listen", "").lstrip(":") + ")")
print("Password    :", c["passwords"][0])
print("Forwards to :", c.get("target"))
PY
UDPC_INFO_EOF
    chmod 755 /usr/local/bin/udpcustom-info
    cat > /etc/systemd/system/ws-udpcustom.service << 'EOF'
[Unit]
Description=UDP Custom (udp_custom server) managed by the VPN panel
After=network-online.target ssh.service

[Service]
Type=simple
User=nobody
RuntimeDirectory=ws-udpcustom
Environment=GOGC=50 GOMEMLIMIT=96MiB
RuntimeDirectoryMode=0700
ExecStartPre=+/usr/bin/install -m 0600 -o nobody /etc/sshws/udpcustom/config.json /run/ws-udpcustom/config.json
ExecStart=/usr/local/bin/udp-custom-server -c /run/ws-udpcustom/config.json
ExecStartPost=+/usr/local/bin/udpcustom-nat apply
ExecStopPost=+/usr/local/bin/udpcustom-nat clear
NoNewPrivileges=true
Restart=always
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    cat > /etc/systemd/system/ws-udpcustom-watch.service << 'EOF'
[Unit]
Description=Skip newly used UDP ports in the UDP Custom redirect

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'systemctl is-active --quiet ws-udpcustom && exec /usr/local/bin/udpcustom-nat watch || exit 0'
EOF
    cat > /etc/systemd/system/ws-udpcustom-watch.timer << 'EOF'
[Unit]
Description=Check UDP Custom port skipping every 2 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=2min
AccuracySec=15s

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now ws-udpcustom-watch.timer >/dev/null 2>&1
    systemctl enable ws-udpcustom >/dev/null 2>&1
    systemctl restart ws-udpcustom
    sleep 1
    if systemctl is-active --quiet ws-udpcustom; then
        UDPC_OK=1
        echo -e "  Ready. Show the app settings with: udpcustom-info"
    else
        echo -e "${RED}  UDP Custom did not start (check: journalctl -u ws-udpcustom).${NC}"
    fi
else
    echo -e "${RED}  udp_custom could not be built (see /tmp/udpcustom-build.log). Everything else is installed; re-run the installer to retry.${NC}"
fi

# ---------- AmneziaWG (amneziawg-go + amneziawg-tools) ----------
echo -e "${YELLOW}[16/20] Installing AmneziaWG...${NC}"
AWG_OK=0
AWG_GO_COMMIT=08fe3d33bbb116be09a6183d02609311b8b0c9e8
AWG_TOOLS_COMMIT=ee0f0a9aa34ff0a0da4b3433b9512781cfe02843
AWG_PORT=51820
AWG_NET=10.66.66
if [[ ! -x /usr/local/bin/amneziawg-go || ! -x /usr/local/bin/awg-quick || ! -x /usr/local/bin/awg ]]; then
    apt-get install -y --no-install-recommends git ca-certificates build-essential iptables iproute2 >/dev/null 2>&1
    if ensure_modern_go; then
        awg_tmp=$(mktemp -d -p /var/tmp)
        (
            cd "$awg_tmp" || exit 1
            export HOME=/root GOPATH="$awg_tmp/gopath" GOCACHE="$awg_tmp/gocache" GOTOOLCHAIN=local
            git clone -q https://github.com/amnezia-vpn/amneziawg-go.git go || exit 1
            ( cd go && git checkout -q "$AWG_GO_COMMIT" && GOFLAGS="-p=$BUILD_JOBS" PATH="$(dirname "$GO_BIN"):$PATH" nice -n 15 make -j"$BUILD_JOBS" && install -m 0755 amneziawg-go /usr/local/bin/amneziawg-go ) || exit 1
            git clone -q https://github.com/amnezia-vpn/amneziawg-tools.git tools || exit 1
            ( cd tools && git checkout -q "$AWG_TOOLS_COMMIT" && nice -n 15 make -j"$BUILD_JOBS" -C src PREFIX=/usr/local WITH_BASHCOMPLETION=no WITH_SYSTEMDUNITS=no install ) || exit 1
        ) >/tmp/awg-build.log 2>&1
        rm -rf "$awg_tmp"
    fi
fi
if [[ -x /usr/local/bin/amneziawg-go && -x /usr/local/bin/awg-quick && -x /usr/local/bin/awg ]]; then
    mkdir -p /etc/amnezia/amneziawg /etc/sshws/awg/clients
    chmod 700 /etc/amnezia/amneziawg /etc/sshws/awg /etc/sshws/awg/clients
    if [[ ! -s /etc/amnezia/amneziawg/awg0.conf ]]; then
        rnd() { shuf -i "$1-$2" -n 1; }
        AWG_PRIV=$(/usr/local/bin/awg genkey)
        AWG_PUB=$(echo "$AWG_PRIV" | /usr/local/bin/awg pubkey)
        JC=$(rnd 4 8); JMIN=$(rnd 40 64); JMAX=$(rnd 90 200)
        S1=$(rnd 15 120); S2=$(rnd 15 120)
        while [[ $((S1 + 56)) -eq $S2 ]]; do S2=$(rnd 15 120); done
        mapfile -t HS < <(shuf -i 5-2147483647 -n 4)
        umask 077
        cat > /etc/sshws/awg/params.env << EOF
AWG_PORT=${AWG_PORT}
AWG_NET=${AWG_NET}
AWG_PUBLIC_KEY=${AWG_PUB}
JC=${JC}
JMIN=${JMIN}
JMAX=${JMAX}
S1=${S1}
S2=${S2}
H1=${HS[0]}
H2=${HS[1]}
H3=${HS[2]}
H4=${HS[3]}
EOF
        cat > /etc/amnezia/amneziawg/awg0.conf << EOF
[Interface]
PrivateKey = ${AWG_PRIV}
Address = ${AWG_NET}.1/24
ListenPort = ${AWG_PORT}
Jc = ${JC}
Jmin = ${JMIN}
Jmax = ${JMAX}
S1 = ${S1}
S2 = ${S2}
H1 = ${HS[0]}
H2 = ${HS[1]}
H3 = ${HS[2]}
H4 = ${HS[3]}
PostUp = iptables -t nat -A POSTROUTING -s ${AWG_NET}.0/24 ! -d ${AWG_NET}.0/24 -j MASQUERADE
PostUp = iptables -I FORWARD -i awg0 -j ACCEPT
PostUp = iptables -I FORWARD -o awg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
PostDown = iptables -t nat -D POSTROUTING -s ${AWG_NET}.0/24 ! -d ${AWG_NET}.0/24 -j MASQUERADE
PostDown = iptables -D FORWARD -i awg0 -j ACCEPT
PostDown = iptables -D FORWARD -o awg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
EOF
        umask 022
    fi
    echo 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/99-sshws-awg.conf
    sysctl -qw net.ipv4.ip_forward=1
    cat > /usr/local/bin/awg-client << 'AWG_CLIENT_EOF'
#!/usr/bin/env python3
"""AmneziaWG client manager - Script by Coldplay
usage: awg-client add NAME | show NAME | list | remove NAME"""
import os, re, subprocess, sys, urllib.request

CONF = "/etc/amnezia/amneziawg/awg0.conf"
DIR = "/etc/sshws/awg"
CLIENTS = DIR + "/clients"
NAME_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")

def env():
    d = {}
    for line in open(DIR + "/params.env"):
        if "=" in line:
            k, v = line.strip().split("=", 1)
            d[k] = v
    return d

def host():
    try:
        h = open("/etc/sshws/domain").read().strip()
        if h:
            return h
    except OSError:
        pass
    try:
        return urllib.request.urlopen("https://ifconfig.me", timeout=5).read().decode().strip()
    except Exception:
        return subprocess.check_output(["hostname", "-I"]).decode().split()[0]

def awg(*a, inp=None):
    return subprocess.run(["/usr/local/bin/awg", *a], input=inp, capture_output=True, text=True, check=True).stdout.strip()

def used_ips():
    return {int(m.group(1)) for m in re.finditer(r"AllowedIPs\s*=\s*[0-9.]+\.(\d+)/32", open(CONF).read())}

def render(priv, ip, e):
    return (
        "[Interface]\n"
        f"PrivateKey = {priv}\nAddress = {e['AWG_NET']}.{ip}/32\nDNS = 1.1.1.1\nMTU = 1280\n"
        f"Jc = {e['JC']}\nJmin = {e['JMIN']}\nJmax = {e['JMAX']}\nS1 = {e['S1']}\nS2 = {e['S2']}\n"
        f"H1 = {e['H1']}\nH2 = {e['H2']}\nH3 = {e['H3']}\nH4 = {e['H4']}\n\n"
        "[Peer]\n"
        f"PublicKey = {e['AWG_PUBLIC_KEY']}\nAllowedIPs = 0.0.0.0/0\nEndpoint = {host()}:{e['AWG_PORT']}\nPersistentKeepalive = 25\n"
    )

def live():
    return subprocess.run(["/usr/local/bin/awg", "show", "awg0"], capture_output=True).returncode == 0

def main():
    if os.geteuid() != 0:
        sys.exit("Run as root.")
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    name = sys.argv[2] if len(sys.argv) > 2 else ""
    e = env()
    if cmd == "list":
        for f in sorted(os.listdir(CLIENTS)):
            print(f[:-5])
    elif cmd == "show" and NAME_RE.match(name):
        sys.stdout.write(open(f"{CLIENTS}/{name}.conf").read())
    elif cmd == "add" and NAME_RE.match(name):
        path = f"{CLIENTS}/{name}.conf"
        if os.path.exists(path):
            sys.exit("A client with that name already exists.")
        free = [i for i in range(2, 255) if i not in used_ips()]
        if not free:
            sys.exit("No free addresses.")
        ip = free[0]
        priv = awg("genkey"); pub = awg("pubkey", inp=priv + "\n"); psk = awg("genpsk")
        text = render(priv, ip, e).replace("PublicKey =", f"PresharedKey = {psk}\nPublicKey =", 1)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(text)
        with open(CONF, "a") as f:
            f.write(f"\n# client: {name}\n[Peer]\nPublicKey = {pub}\nPresharedKey = {psk}\nAllowedIPs = {e['AWG_NET']}.{ip}/32\n")
        if live():
            pf = f"/run/awg-psk-{os.getpid()}"
            fd = os.open(pf, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w") as f:
                f.write(psk + "\n")
            try:
                awg("set", "awg0", "peer", pub, "preshared-key", pf, "allowed-ips", f"{e['AWG_NET']}.{ip}/32")
            finally:
                os.unlink(pf)
        sys.stdout.write(text)
    elif cmd == "remove" and NAME_RE.match(name):
        path = f"{CLIENTS}/{name}.conf"
        if not os.path.exists(path):
            sys.exit("No such client.")
        s = open(CONF).read()
        blocks = re.split(r"(?m)^(?=# client: )", s)
        keep, pub = [], None
        for b in blocks:
            if b.startswith(f"# client: {name}\n"):
                pub = re.search(r"PublicKey = (\S+)", b).group(1)
            else:
                keep.append(b)
        open(CONF, "w").write("".join(keep))
        if pub and live():
            awg("set", "awg0", "peer", pub, "remove")
        os.unlink(path)
        print("Removed.")
    else:
        sys.exit(__doc__)

main()
AWG_CLIENT_EOF
    chmod 755 /usr/local/bin/awg-client
    cat > /etc/systemd/system/ws-awg.service << 'EOF'
[Unit]
Description=AmneziaWG server (awg0) managed by the VPN panel
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=WG_QUICK_USERSPACE_IMPLEMENTATION=/usr/local/bin/amneziawg-go
Environment=GOGC=50 GOMEMLIMIT=64MiB
Environment=PATH=/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/awg-quick up awg0
ExecStop=/usr/local/bin/awg-quick down awg0

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable ws-awg >/dev/null 2>&1
    systemctl restart ws-awg
    sleep 1
    if systemctl is-active --quiet ws-awg && /usr/local/bin/awg show awg0 >/dev/null 2>&1; then
        AWG_OK=1
        echo -e "  Ready. Create a client profile with: awg-client add NAME  (import the output in the app)"
    else
        echo -e "${RED}  AmneziaWG did not start (check: journalctl -u ws-awg).${NC}"
    fi
else
    echo -e "${RED}  AmneziaWG could not be built (see /tmp/awg-build.log). Everything else is installed; re-run the installer to retry.${NC}"
fi

# ---------- QUICStorm (QUIC over DNS) server ----------
echo -e "${YELLOW}[17/20] Installing QUICStorm (QUIC over DNS)...${NC}"
SS_OK=0
SS_COMMIT=7de506b222c83ae97a19a618e33fe26899af1bd5
# remove lines an earlier run of the Rust installer left in shell startup files (they pointed at a deleted temp folder)
sed -i -E '\|/var/tmp/tmp\.[A-Za-z0-9]+/cargo/env|d' /root/.bashrc /root/.profile /root/.bash_profile /root/.zshenv /root/.zprofile 2>/dev/null
if [[ ! -x /usr/local/bin/slipstream-server ]]; then
    apt-get install -y --no-install-recommends git ca-certificates curl build-essential cmake pkg-config libssl-dev perl >/dev/null 2>&1
    ss_tmp=$(mktemp -d -p /var/tmp)
    (
        cd "$ss_tmp" || exit 1
        export HOME=/root CARGO_HOME="$ss_tmp/cargo" RUSTUP_HOME="$ss_tmp/rustup"
        curl -fsSL -m 120 https://sh.rustup.rs -o rustup.sh || exit 1
        sh rustup.sh -y --no-modify-path --profile minimal --default-toolchain stable >/dev/null 2>&1 || exit 1
        export PATH="$CARGO_HOME/bin:$PATH"
        git clone -q https://github.com/Mygod/slipstream-rust.git src || exit 1
        cd src && git checkout -q "$SS_COMMIT" && git submodule update --init --recursive -q || exit 1
        export CARGO_BUILD_JOBS=$BUILD_JOBS CMAKE_BUILD_PARALLEL_LEVEL=$BUILD_JOBS CARGO_INCREMENTAL=0 CARGO_PROFILE_RELEASE_DEBUG=0
        (( BUILD_JOBS == 1 )) && export CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16
        nice -n 15 cargo build --release -p slipstream-server || exit 1
        install -m 0755 target/release/slipstream-server /usr/local/bin/slipstream-server
    ) >/tmp/slipstream-build.log 2>&1
    rm -rf "$ss_tmp"
fi
if [[ -x /usr/local/bin/slipstream-server && -f /usr/local/bin/ssh-manager-panel.py ]]; then
    mkdir -p /etc/sshws/slipstream
    chmod 700 /etc/sshws/slipstream
    if [[ ! -s /etc/sshws/slipstream/cert.pem || ! -s /etc/sshws/slipstream/key.pem ]]; then
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -subj "/CN=slipstream" \
            -keyout /etc/sshws/slipstream/key.pem -out /etc/sshws/slipstream/cert.pem >/dev/null 2>&1
        chmod 600 /etc/sshws/slipstream/key.pem; chmod 644 /etc/sshws/slipstream/cert.pem
    fi
    [[ -s /etc/sshws/slipstream/reset-seed ]] || { openssl rand -hex 16 > /etc/sshws/slipstream/reset-seed; chmod 600 /etc/sshws/slipstream/reset-seed; }
    cat > /usr/local/bin/slipstream-nat << 'SS_NAT_EOF'
#!/bin/bash
# Redirects the public DNS port to the local QUICStorm server - Script by Coldplay
CHAIN=WSSLIP
[[ -f /etc/sshws/slipstream/nat.env ]] && . /etc/sshws/slipstream/nat.env
PUBLIC_PORT=${PUBLIC_PORT:-53}; INTERNAL_PORT=${INTERNAL_PORT:-5301}
clear_rules() {
    for ipt in iptables ip6tables; do
        command -v $ipt >/dev/null 2>&1 || continue
        $ipt -t nat -D PREROUTING -j $CHAIN 2>/dev/null
        $ipt -t nat -F $CHAIN 2>/dev/null; $ipt -t nat -X $CHAIN 2>/dev/null
    done
}
case "$1" in
apply)
    clear_rules
    for ipt in iptables ip6tables; do
        command -v $ipt >/dev/null 2>&1 || continue
        $ipt -t nat -N $CHAIN 2>/dev/null || continue
        $ipt -t nat -A $CHAIN -p udp --dport "$PUBLIC_PORT" -j REDIRECT --to-ports "$INTERNAL_PORT"
        $ipt -t nat -I PREROUTING 1 -j $CHAIN
    done ;;
clear) clear_rules ;;
*) echo "usage: slipstream-nat apply|clear"; exit 1 ;;
esac
exit 0
SS_NAT_EOF
    chmod 755 /usr/local/bin/slipstream-nat
    cat > /usr/local/bin/slipstream-info << 'SS_INFO_EOF'
#!/bin/bash
# Shows what to enter in the app: Settings > QUICStorm
D=/etc/sshws/slipstream
[[ -f $D/slipstream.env ]] && . $D/slipstream.env
PORT=$(python3 -c 'import json;print(json.load(open("/etc/sshws/slipstream.json")).get("public_port","53"))' 2>/dev/null)
echo "Nameserver (NS): ${SS_DOMAIN:-not set (panel > QUICStorm Manager)}"
echo "Public UDP    : ${PORT:-53}"
echo "Forwards to   : ${SS_TARGET:-127.0.0.1:22}"
echo "Fingerprint   : $(openssl x509 -in $D/cert.pem -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2)"
echo
echo "Server certificate (paste into the app, optional but recommended):"
cat $D/cert.pem
SS_INFO_EOF
    chmod 755 /usr/local/bin/slipstream-info
    ln -sf /usr/local/bin/slipstream-info /usr/local/bin/quicstorm-info
    cat > /etc/systemd/system/ws-slipstream.service << 'EOF'
[Unit]
Description=QUICStorm server (QUIC over DNS) managed by the VPN panel
After=network-online.target ssh.service

[Service]
Type=simple
User=nobody
RuntimeDirectory=ws-slipstream
RuntimeDirectoryMode=0700
EnvironmentFile=-/etc/sshws/slipstream/slipstream.env
ExecStartPre=+/usr/bin/install -m 0600 -o nobody /etc/sshws/slipstream/key.pem /run/ws-slipstream/key.pem
ExecStartPre=+/usr/bin/install -m 0600 -o nobody /etc/sshws/slipstream/cert.pem /run/ws-slipstream/cert.pem
ExecStartPre=+/usr/bin/install -m 0600 -o nobody /etc/sshws/slipstream/reset-seed /run/ws-slipstream/reset-seed
ExecStart=/usr/local/bin/slipstream-server --dns-listen-port ${SS_INTERNAL} --target-address ${SS_TARGET} --domain ${SS_DOMAIN} --cert /run/ws-slipstream/cert.pem --key /run/ws-slipstream/key.pem --reset-seed /run/ws-slipstream/reset-seed
ExecStartPost=+/usr/local/bin/slipstream-nat apply
ExecStopPost=+/usr/local/bin/slipstream-nat clear
NoNewPrivileges=true
Restart=always
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl disable ws-slipstream >/dev/null 2>&1
    SS_INFO=$(SSH_PORT=$SSH_PORT python3 /usr/local/bin/ssh-manager-panel.py setup-slipstream 2>&1)
    if [[ $SS_INFO == *ok=1* ]]; then
        SS_OK=1
        echo -e "  Ready. Set the nameserver (for example ns.coldplay.com) in the panel: QUICStorm Manager."
    else
        echo -e "${RED}  QUICStorm setup failed: ${SS_INFO}${NC}"
    fi
else
    echo -e "${RED}  The QUICStorm server could not be built (see /tmp/slipstream-build.log). Everything else is installed; re-run the installer to retry.${NC}"
fi

build_swap_off
apt-get clean >/dev/null 2>&1

# ---------- WireGuard (kernel module + wireguard-tools) ----------
echo -e "${YELLOW}[18/20] Installing WireGuard...${NC}"
WG_OK=0
WG_PORT=51821
WG_NET=10.77.77
apt-get install -y wireguard wireguard-tools iptables iproute2 >/dev/null 2>&1
if command -v wg >/dev/null 2>&1 && command -v wg-quick >/dev/null 2>&1; then
    mkdir -p /etc/wireguard /etc/sshws/wg/clients
    chmod 700 /etc/wireguard /etc/sshws/wg /etc/sshws/wg/clients
    echo 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/99-sshws-wg.conf
    sysctl -qw net.ipv4.ip_forward=1
    if [[ ! -s /etc/wireguard/wg0.conf ]]; then
        umask 077
        WG_PRIV=$(wg genkey)
        WG_PUB=$(echo "$WG_PRIV" | wg pubkey)
        cat > /etc/sshws/wg/params.env << EOF
WG_PORT=${WG_PORT}
WG_NET=${WG_NET}
WG_PUBLIC_KEY=${WG_PUB}
EOF
        cat > /etc/wireguard/wg0.conf << EOF
[Interface]
PrivateKey = ${WG_PRIV}
Address = ${WG_NET}.1/24
ListenPort = ${WG_PORT}
PostUp = iptables -t nat -A POSTROUTING -s ${WG_NET}.0/24 ! -d ${WG_NET}.0/24 -j MASQUERADE
PostUp = iptables -I FORWARD -i wg0 -j ACCEPT
PostUp = iptables -I FORWARD -o wg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
PostDown = iptables -t nat -D POSTROUTING -s ${WG_NET}.0/24 ! -d ${WG_NET}.0/24 -j MASQUERADE
PostDown = iptables -D FORWARD -i wg0 -j ACCEPT
PostDown = iptables -D FORWARD -o wg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
EOF
        umask 022
    fi
    cat > /usr/local/bin/wg-client << 'WG_CLIENT_EOF'
#!/usr/bin/env python3
"""WireGuard client manager - Script by Coldplay
usage: wg-client add NAME | show NAME | list | remove NAME"""
import os, re, subprocess, sys, urllib.request

CONF = "/etc/wireguard/wg0.conf"
DIR = "/etc/sshws/wg"
CLIENTS = DIR + "/clients"
NAME_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")

def env():
    d = {}
    for line in open(DIR + "/params.env"):
        if "=" in line:
            k, v = line.strip().split("=", 1)
            d[k] = v
    return d

def host():
    try:
        h = open("/etc/sshws/domain").read().strip()
        if h:
            return h
    except OSError:
        pass
    try:
        return urllib.request.urlopen("https://ifconfig.me", timeout=5).read().decode().strip()
    except Exception:
        return subprocess.check_output(["hostname", "-I"]).decode().split()[0]

def awg(*a, inp=None):
    return subprocess.run(["/usr/bin/wg", *a], input=inp, capture_output=True, text=True, check=True).stdout.strip()

def used_ips():
    return {int(m.group(1)) for m in re.finditer(r"AllowedIPs\s*=\s*[0-9.]+\.(\d+)/32", open(CONF).read())}

def render(priv, ip, e):
    return (
        "[Interface]\n"
        f"PrivateKey = {priv}\nAddress = {e['WG_NET']}.{ip}/32\nDNS = 1.1.1.1\nMTU = 1380\n\n"
        "[Peer]\n"
        f"PublicKey = {e['WG_PUBLIC_KEY']}\nAllowedIPs = 0.0.0.0/0\nEndpoint = {host()}:{e['WG_PORT']}\nPersistentKeepalive = 25\n"
    )

def live():
    return subprocess.run(["/usr/bin/wg", "show", "wg0"], capture_output=True).returncode == 0

def main():
    if os.geteuid() != 0:
        sys.exit("Run as root.")
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    name = sys.argv[2] if len(sys.argv) > 2 else ""
    e = env()
    if cmd == "list":
        for f in sorted(os.listdir(CLIENTS)):
            print(f[:-5])
    elif cmd == "show" and NAME_RE.match(name):
        sys.stdout.write(open(f"{CLIENTS}/{name}.conf").read())
    elif cmd == "add" and NAME_RE.match(name):
        path = f"{CLIENTS}/{name}.conf"
        if os.path.exists(path):
            sys.exit("A client with that name already exists.")
        free = [i for i in range(2, 255) if i not in used_ips()]
        if not free:
            sys.exit("No free addresses.")
        ip = free[0]
        priv = awg("genkey"); pub = awg("pubkey", inp=priv + "\n"); psk = awg("genpsk")
        text = render(priv, ip, e).replace("PublicKey =", f"PresharedKey = {psk}\nPublicKey =", 1)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(text)
        with open(CONF, "a") as f:
            f.write(f"\n# client: {name}\n[Peer]\nPublicKey = {pub}\nPresharedKey = {psk}\nAllowedIPs = {e['WG_NET']}.{ip}/32\n")
        if live():
            pf = f"/run/wg-psk-{os.getpid()}"
            fd = os.open(pf, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w") as f:
                f.write(psk + "\n")
            try:
                awg("set", "wg0", "peer", pub, "preshared-key", pf, "allowed-ips", f"{e['WG_NET']}.{ip}/32")
            finally:
                os.unlink(pf)
        sys.stdout.write(text)
    elif cmd == "remove" and NAME_RE.match(name):
        path = f"{CLIENTS}/{name}.conf"
        if not os.path.exists(path):
            sys.exit("No such client.")
        s = open(CONF).read()
        blocks = re.split(r"(?m)^(?=# client: )", s)
        keep, pub = [], None
        for b in blocks:
            if b.startswith(f"# client: {name}\n"):
                pub = re.search(r"PublicKey = (\S+)", b).group(1)
            else:
                keep.append(b)
        open(CONF, "w").write("".join(keep))
        if pub and live():
            awg("set", "wg0", "peer", pub, "remove")
        os.unlink(path)
        print("Removed.")
    else:
        sys.exit(__doc__)

main()
WG_CLIENT_EOF
    chmod 755 /usr/local/bin/wg-client
    cat > /etc/systemd/system/ws-wg.service << 'EOF'
[Unit]
Description=WireGuard server (wg0) managed by the VPN panel
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/wg-quick up wg0
ExecStop=/usr/bin/wg-quick down wg0

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable ws-wg >/dev/null 2>&1
    systemctl restart ws-wg
    sleep 1
    if systemctl is-active --quiet ws-wg && wg show wg0 >/dev/null 2>&1; then
        WG_OK=1
        echo -e "  Ready. Create a client profile with: wg-client add NAME  (or in the panel: WireGuard Manager)"
    else
        echo -e "${RED}  WireGuard did not start (check: journalctl -u ws-wg).${NC}"
    fi
else
    echo -e "${RED}  WireGuard tools could not be installed. Everything else is installed; re-run the installer to retry.${NC}"
fi

# ---------- EtherNova (VPN server with its own user accounts) ----------
echo -e "${YELLOW}[19/20] Installing EtherNova...${NC}"
EN_OK=0
EN_TCP=992
EN_UDP=1195
EN_HOME=/opt/ethernova
EN_VER=v4.44-9807-rtm
EN_DATE=2025.04.16
case "$(uname -m)" in
    x86_64|amd64)  EN_ARCH=x64;   EN_SHA=e423e7f94a9f1f97a77b6dd425ba54505f69978964ff97843c90cc619fb70599 ;;
    aarch64|arm64) EN_ARCH=arm64; EN_SHA=9ca568a8fc62e166370d3988c592830665a51b4d1a3874e9cb80e45c51083eae ;;
    *)             EN_ARCH="" ;;
esac
en_port_free() {   # en_port_free <tcp|udp> <port>
    if [[ $1 == tcp ]]; then ! ss -H -lnt "sport = :$2" 2>/dev/null | grep -q .; else ! ss -H -lnu "sport = :$2" 2>/dev/null | grep -q .; fi
}
if [[ -z $EN_ARCH ]]; then
    echo -e "${RED}  EtherNova supports x86_64 and arm64 servers only. Everything else is installed.${NC}"
else
    # keep the ports of an earlier install; otherwise take the first free ones
    if [[ -s /etc/sshws/ethernova/params.env ]]; then
        EN_TCP=$(awk -F= '$1=="EN_TCP"{print $2}' /etc/sshws/ethernova/params.env)
        EN_UDP=$(awk -F= '$1=="EN_UDP"{print $2}' /etc/sshws/ethernova/params.env)
    else
        while ! en_port_free tcp "$EN_TCP"; do EN_TCP=$((EN_TCP + 1)); done
        while ! en_port_free udp "$EN_UDP"; do EN_UDP=$((EN_UDP + 1)); done
    fi
    if [[ ! -x $EN_HOME/vpnserver || ! -x $EN_HOME/vpncmd ]]; then
        apt-get install -y gcc make libc6-dev ca-certificates curl >/dev/null 2>&1
        EN_TMP=$(mktemp -d /var/tmp/ethernova.XXXXXX)
        EN_FILE="softether-vpnserver-${EN_VER}-${EN_DATE}-linux-${EN_ARCH}-64bit.tar.gz"
        if curl -fsSL -m 300 -o "$EN_TMP/en.tar.gz" "https://github.com/SoftEtherVPN/SoftEtherVPN_Stable/releases/download/${EN_VER}/${EN_FILE}" \
           && [[ $(sha256sum "$EN_TMP/en.tar.gz" | awk '{print $1}') == "$EN_SHA" ]] \
           && tar -xzf "$EN_TMP/en.tar.gz" -C "$EN_TMP" \
           && mkdir -p "$EN_HOME" && cp -a "$EN_TMP/vpnserver/." "$EN_HOME/" \
           && ( cd "$EN_HOME" && make main >/tmp/ethernova-build.log 2>&1 ); then
            :
        else
            echo -e "${RED}  EtherNova could not be downloaded or prepared (see /tmp/ethernova-build.log). Everything else is installed; re-run the installer to retry.${NC}"
            rm -rf "$EN_HOME"
        fi
        rm -rf "$EN_TMP"
    fi
    if [[ -x $EN_HOME/vpnserver && -x $EN_HOME/vpncmd ]]; then
        id ethernova >/dev/null 2>&1 || useradd -r -M -s /usr/sbin/nologin ethernova
        chown -R ethernova:ethernova "$EN_HOME"
        mkdir -p /etc/sshws/ethernova
        chmod 700 /etc/sshws/ethernova
        cat > /usr/local/bin/ethernova-client << 'EN_CLIENT_EOF'
#!/usr/bin/env python3
"""EtherNova server manager - Script by Coldplay
usage: ethernova-client add NAME [DAYS] | show NAME | list | remove NAME | passwd NAME | info | setup TCP UDP"""
import csv, datetime, io, json, os, re, secrets, subprocess, sys, time

HOME = os.environ.get("EN_HOME", "/opt/ethernova")
DIR = os.environ.get("EN_CONF", "/etc/sshws/ethernova")
PWFILE, USERS, PARAMS = DIR + "/admin.pw", DIR + "/users.json", DIR + "/params.env"
HUB = "NOVA"
NAME_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")
PASS_RE = re.compile(r"^[A-Za-z0-9._~@%^+=-]{6,64}$")


def die(msg):
    print("error: " + msg, file=sys.stderr)
    sys.exit(1)


def params():
    d = {}
    try:
        for line in open(PARAMS):
            if "=" in line:
                k, v = line.strip().split("=", 1)
                d[k] = v
    except OSError:
        pass
    return d


def write(path, text, mode=0o600):
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.replace(tmp, path)


def vpncmd(lines, port, password=None, csv_out=False, timeout=60):
    """Runs one command script against the local server and returns the output."""
    os.makedirs(DIR, mode=0o700, exist_ok=True)
    path = os.path.join(DIR, ".cmd-" + secrets.token_hex(6))
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write("\n".join(lines) + "\n")
    cmd = [HOME + "/vpncmd", "127.0.0.1:" + str(port), "/SERVER"]
    if password:
        cmd.append("/PASSWORD:" + password)
    if csv_out:
        cmd.append("/CSV")
    cmd.append("/IN:" + path)
    try:
        p = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout, cwd=DIR)
        out = p.stdout + p.stderr
    except (OSError, subprocess.TimeoutExpired) as e:
        die("the EtherNova server did not respond (%s)" % e)
    finally:
        try:
            os.remove(path)
        except OSError:
            pass
    if "Connection to the server failed" in out or "Access has been denied" in out:
        die("cannot reach the EtherNova server (check: systemctl status ws-ethernova)")
    return out


def errors(out):
    return [(int(m.group(1)), m.group(2).strip()) for m in re.finditer(r"Error occurred\. \(Error code: (\d+)\)\r?\n([^\r\n]*)", out)]


def admin(lines, csv_out=False):
    p = params()
    return vpncmd(["Hub " + HUB] + lines, p.get("EN_TCP", "992"), open(PWFILE).read().strip(), csv_out)


def table(out, first_col):
    """Rows of a CSV table printed by vpncmd, as lists of fields."""
    rows, on = [], False
    for line in out.splitlines():
        if line.startswith(first_col + ","):
            on = True
            rows.append(next(csv.reader([line])))
            continue
        if on:
            if not line.strip() or line.startswith("VPN Server") or line.startswith("The command"):
                break
            rows.append(next(csv.reader([line])))
    return rows


def load_users():
    try:
        d = json.load(open(USERS))
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def host_name():
    for p in ("/etc/sshws/domain",):
        try:
            v = open(p).read().strip()
            if v:
                return v
        except OSError:
            pass
    try:
        return subprocess.run(["curl", "-s", "-m", "5", "ifconfig.me"], capture_output=True, text=True, timeout=8).stdout.strip() or "SERVER_IP"
    except (OSError, subprocess.TimeoutExpired):
        return "SERVER_IP"


def cert_pem():
    path = os.path.join(DIR, "en-cert.pem")
    pw = open(PWFILE).read().strip()
    out = ""
    for _ in range(3):
        try:
            os.remove(path)
        except OSError:
            pass
        out = vpncmd(["ServerCertGet en-cert.pem"], params().get("EN_TCP", "992"), pw)
        try:
            with open(path) as f:
                pem = f.read().strip()
            os.remove(path)
            if pem.startswith("-----BEGIN CERTIFICATE-----"):
                return pem
        except OSError:
            pass
        time.sleep(1)
    die("could not read the server certificate: " + out[-120:].strip())


def profile_text(name, password):
    p = params()
    lines = ["EtherNova profile (app: Settings > EtherNova)", "",
             "Server:    " + host_name(), "TCP port:  " + p.get("EN_TCP", "992")]
    if p.get("EN_UDP", "0") not in ("", "0"):
        lines.append("UDP port:  " + p["EN_UDP"] + " (optional, choose UDP in the app)")
    lines += ["Hub:       " + HUB + " (optional)", "Username:  " + name, "Password:  " + password, "",
              "Server certificate (paste into the app):", cert_pem()]
    return "\n".join(lines)


def cmd_list():
    out = admin(["UserList"], True)
    for r in table(out, "User Name")[1:]:
        print(r[0])


def cmd_add(name, days="0", password=None):
    if not NAME_RE.match(name):
        die("name: 1-32 letters, digits, - or _")
    if not days.isdigit() or int(days) > 3650:
        die("days must be a number from 0 (never) to 3650")
    password = password or secrets.token_urlsafe(9)
    if not PASS_RE.match(password):
        die("password: 6-64 letters, digits or . _ ~ @ % ^ + = -")
    lines = ["UserCreate %s /GROUP:none /REALNAME:none /NOTE:none" % name,
             "UserPasswordSet %s /PASSWORD:%s" % (name, password)]
    lines += ["UserPolicySet %s /NAME:%s /VALUE:yes" % (name, n) for n in ("PrivacyFilter", "DHCPFilter", "DHCPNoServer", "NoBridge")]
    if int(days):
        when = (datetime.datetime.now() + datetime.timedelta(days=int(days))).strftime("%Y/%m/%d 00:00:00")
        lines.append('UserExpiresSet %s /EXPIRES:"%s"' % (name, when))
    out = admin(lines)
    errs = errors(out)
    if any(c == 66 for c, _ in errs):
        die("that user already exists")
    if errs:
        die(errs[0][1])
    users = load_users()
    users[name] = {"password": password}
    write(USERS, json.dumps(users))
    print(profile_text(name, password))


def cmd_show(name):
    users = load_users()
    if name not in users:
        die("unknown user (its password is only known for users created with this tool)")
    print(profile_text(name, users[name]["password"]))


def kick(name):
    out = admin(["SessionList"], True)
    rows = table(out, "Session Name")
    if len(rows) < 2 or "User Name" not in rows[0]:
        return
    ui = rows[0].index("User Name")
    for r in rows[1:]:
        if len(r) > ui and r[ui] == name and re.match(r"^[A-Za-z0-9_.-]+$", r[0]):
            admin(["SessionDisconnect " + r[0]])


def cmd_remove(name):
    if not NAME_RE.match(name):
        die("invalid name")
    out = admin(["UserDelete " + name])
    errs = errors(out)
    if errs and not all(c == 29 for c, _ in errs):
        die(errs[0][1])
    kick(name)
    users = load_users()
    if users.pop(name, None) is not None:
        write(USERS, json.dumps(users))
    print("removed " + name)


def cmd_passwd(name):
    if not NAME_RE.match(name):
        die("invalid name")
    password = secrets.token_urlsafe(9)
    errs = errors(admin(["UserPasswordSet %s /PASSWORD:%s" % (name, password)]))
    if errs:
        die(errs[0][1])
    kick(name)
    users = load_users()
    users[name] = {"password": password}
    write(USERS, json.dumps(users))
    print(profile_text(name, password))


def cmd_info():
    p = params()
    print("EtherNova server")
    print("  Server:     " + host_name())
    print("  TCP port:   " + p.get("EN_TCP", "?"))
    print("  UDP port:   " + (p.get("EN_UDP", "0") if p.get("EN_UDP", "0") not in ("", "0") else "off"))
    print("  Hub:        " + HUB + " (optional in the app)")
    print("  Users:      ethernova-client add NAME [DAYS]   (also in the panel: EtherNova Manager)")
    print("  Certificate (paste into the app):")
    print(cert_pem())


def wait_ready(port, password=None, tries=30):
    for _ in range(tries):
        try:
            out = subprocess.run([HOME + "/vpncmd", "127.0.0.1:%s" % port, "/SERVER"] + (["/PASSWORD:" + password] if password else []) + ["/CMD", "ListenerList"],
                                 stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15, cwd=DIR).stdout
            if "TCP " in out:
                return True
        except (OSError, subprocess.TimeoutExpired):
            pass
        time.sleep(1)
    return False


def patch_config():
    """Turns off the vendor's dynamic DNS, NAT traversal and web console. The server must be stopped."""
    path = HOME + "/vpn_server.config"
    text = open(path, "rb").read().decode("latin-1")
    for pat in (r"(declare DDnsClient\r?\n\s*\{\r?\n\s*bool Disabled )false", r"(bool DisableNatTraversal )false", r"(bool DisableJsonRpcWebApi )false"):
        text = re.sub(pat, r"\1true", text)
    with open(path, "r+b") as f:
        f.write(text.encode("latin-1"))
        f.truncate()


def systemctl(*args):
    if not os.environ.get("EN_NOSYSTEMD"):
        subprocess.run(["systemctl"] + list(args), stdin=subprocess.DEVNULL, capture_output=True, timeout=60)


def cmd_setup(tcp, udp):
    if not (tcp.isdigit() and 1 <= int(tcp) <= 65535 and udp.isdigit() and 0 <= int(udp) <= 65535):
        die("usage: setup TCP_PORT UDP_PORT (0 = no UDP)")
    os.makedirs(DIR, mode=0o700, exist_ok=True)
    fresh = not os.path.exists(PWFILE)
    if fresh:
        port0, pw = "5555", secrets.token_hex(16)
        if not wait_ready(port0):
            die("the EtherNova server did not start")
        out = vpncmd(["ServerPasswordSet " + pw], port0)
        if "completed successfully" not in out:
            die("could not set the administrator password")
        write(PWFILE, pw + "\n")
    else:
        pw = open(PWFILE).read().strip()
        port0 = params().get("EN_TCP", tcp)
        if not wait_ready(port0, pw):
            die("the EtherNova server did not start")
    lines = ["ListenerCreate " + tcp]
    lines += ["ListenerDelete " + p for p in ("443", "992", "1194") if p != tcp]
    lines += [
        "HubCreate %s /PASSWORD:%s" % (HUB, secrets.token_hex(12)), "HubDelete DEFAULT",
        "OpenVpnEnable yes /PORTS:" + udp, "SstpEnable no", "VpnOverIcmpDnsEnable /ICMP:no /DNS:no", "VpnAzureSetEnable no",
        "IPsecEnable /L2TP:no /L2TPRAW:no /ETHERIP:no /PSK:%s /DEFAULTHUB:%s" % (secrets.token_hex(8), HUB),
        "Hub " + HUB, "SecureNatEnable",
        "DhcpSet /START:192.168.30.10 /END:192.168.30.200 /MASK:255.255.255.0 /EXPIRE:7200 /GW:192.168.30.1 /DNS:1.1.1.1 /DNS2:8.8.8.8 /DOMAIN:none /LOG:no",
        "NatSet /MTU:1500 /TCPTIMEOUT:7200 /UDPTIMEOUT:60 /LOG:no", "LogDisable packet", "LogDisable security"]
    vpncmd(lines, port0, pw if not fresh else pw)
    if fresh and tcp != port0:
        vpncmd(["ListenerDelete " + port0, "ServerCertRegenerate " + host_name()], tcp, pw)
    elif fresh:
        vpncmd(["ServerCertRegenerate " + host_name()], tcp, pw)
    write(PARAMS, "EN_TCP=%s\nEN_UDP=%s\nEN_PORT=%s\n" % (tcp, udp, tcp), 0o600)
    if fresh and not os.environ.get("EN_NOPATCH"):
        systemctl("stop", "ws-ethernova")
        patch_config()
        systemctl("start", "ws-ethernova")
        wait_ready(tcp, pw)
    out = vpncmd(["ListenerList"], tcp, pw)
    if ("TCP " + tcp) not in out:
        die("the EtherNova listener was not created")
    print("ok=1")


def main():
    a = sys.argv[1:]
    if not a:
        print(__doc__)
        return
    c = a[0]
    if c == "list":
        cmd_list()
    elif c == "add" and len(a) >= 2:
        cmd_add(a[1], a[2] if len(a) > 2 else "0")
    elif c == "show" and len(a) == 2:
        cmd_show(a[1])
    elif c == "remove" and len(a) == 2:
        cmd_remove(a[1])
    elif c == "passwd" and len(a) == 2:
        cmd_passwd(a[1])
    elif c == "info":
        cmd_info()
    elif c == "setup" and len(a) == 3:
        cmd_setup(a[1], a[2])
    else:
        print(__doc__)
        sys.exit(1)


main()
EN_CLIENT_EOF
        chmod 755 /usr/local/bin/ethernova-client
        ln -sf /usr/local/bin/ethernova-client /usr/local/bin/ethernova-info
        # its sockets may not open new connections to this server (loopback or its own addresses): VPN users cannot reach local services
        cat > /usr/local/bin/ethernova-guard << 'EN_GUARD_EOF'
#!/bin/bash
# EtherNova guard: VPN users cannot reach services on this server through it - Script by Coldplay
U=$(id -u ethernova 2>/dev/null) || exit 0
for m in xt_owner xt_conntrack; do modprobe "$m" 2>/dev/null; done
for ipt in iptables ip6tables; do
    command -v "$ipt" >/dev/null 2>&1 || continue
    while "$ipt" -D OUTPUT -o lo -m owner --uid-owner "$U" -m conntrack --ctstate NEW -j DROP 2>/dev/null; do :; done
    [[ ${1:-apply} == apply ]] && { "$ipt" -I OUTPUT 1 -o lo -m owner --uid-owner "$U" -m conntrack --ctstate NEW -j DROP 2>/dev/null || true; }
done
exit 0
EN_GUARD_EOF
        chmod 755 /usr/local/bin/ethernova-guard
        cat > /etc/systemd/system/ws-ethernova.service << 'EOF'
[Unit]
Description=EtherNova VPN server managed by the VPN panel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=ethernova
Group=ethernova
WorkingDirectory=/opt/ethernova
AmbientCapabilities=CAP_NET_BIND_SERVICE CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_BIND_SERVICE CAP_NET_RAW
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=full
ExecStartPre=+/bin/chown -R ethernova:ethernova /opt/ethernova
ExecStartPre=+/bin/sh -c 'find /opt/ethernova/server_log /opt/ethernova/security_log /opt/ethernova/packet_log -type f -mtime +3 -delete 2>/dev/null; exit 0'
ExecStart=/opt/ethernova/vpnserver execsvc
ExecStartPost=+/usr/local/bin/ethernova-guard apply
ExecStopPost=+/usr/local/bin/ethernova-guard clear
Restart=on-failure
RestartSec=5
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable ws-ethernova >/dev/null 2>&1
        systemctl restart ws-ethernova
        EN_RES=$(/usr/local/bin/ethernova-client setup "$EN_TCP" "$EN_UDP" 2>&1)
        if [[ $EN_RES == *ok=1* ]] && systemctl is-active --quiet ws-ethernova; then
            EN_OK=1
            echo -e "  Ready. TCP ${EN_TCP}, UDP ${EN_UDP}. Create users in the panel (EtherNova Manager) or with: ethernova-client add NAME [DAYS]"
        else
            echo -e "${RED}  EtherNova setup failed: ${EN_RES} (check: journalctl -u ws-ethernova). Re-run the installer to retry.${NC}"
        fi
    fi
fi

# ---------- ECLIPSE (TLS-camouflaged tunnel; this project's own protocol) ----------
echo -e "${YELLOW}[20/20] Installing ECLIPSE (TLS-camouflaged tunnel)...${NC}"
ECLIPSE_OK=0
eclipse_port_free() { ! ss -H -lnt "sport = :$1" 2>/dev/null | grep -q .; }
mkdir -p /etc/sshws/eclipse
chmod 700 /etc/sshws/eclipse
if [[ -s /etc/sshws/eclipse/params.env ]]; then
    . /etc/sshws/eclipse/params.env
else
    ECLIPSE_PORT=443
    while ! eclipse_port_free "$ECLIPSE_PORT"; do ECLIPSE_PORT=$((ECLIPSE_PORT + 1)); done
    ECLIPSE_TARGET=127.0.0.1:${SSH_PORT:-22}
fi
cat > /etc/sshws/eclipse/params.env << ENV
ECLIPSE_PORT=$ECLIPSE_PORT
ECLIPSE_TARGET=$ECLIPSE_TARGET
ENV
if [[ ! -s /etc/sshws/eclipse/psk ]]; then
    openssl rand -base64 24 > /etc/sshws/eclipse/psk
    chmod 600 /etc/sshws/eclipse/psk
fi
# Prefer the real Let's Encrypt certificate already issued for $DOMAIN (so clients do normal certificate
# validation, no pin needed); fall back to a self-signed certificate, same as QUICStorm's own certificate.
if [[ -n $DOMAIN && -f $LE_DIR/fullchain.pem && -f $LE_DIR/privkey.pem ]]; then
    ln -sf "$LE_DIR/fullchain.pem" /etc/sshws/eclipse/fullchain.pem
    ln -sf "$LE_DIR/privkey.pem" /etc/sshws/eclipse/privkey.pem
    ECLIPSE_SNI=$DOMAIN
else
    ECLIPSE_SNI=eclipse.local
    if [[ ! -s /etc/sshws/eclipse/fullchain.pem || ! -s /etc/sshws/eclipse/privkey.pem ]]; then
        rm -f /etc/sshws/eclipse/fullchain.pem /etc/sshws/eclipse/privkey.pem
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -subj "/CN=eclipse.local" \
            -keyout /etc/sshws/eclipse/privkey.pem -out /etc/sshws/eclipse/fullchain.pem >/dev/null 2>&1
        chmod 600 /etc/sshws/eclipse/privkey.pem; chmod 644 /etc/sshws/eclipse/fullchain.pem
    fi
fi
sed -i '/^ECLIPSE_SNI=/d' /etc/sshws/eclipse/params.env
echo "ECLIPSE_SNI=$ECLIPSE_SNI" >> /etc/sshws/eclipse/params.env

# A boring, real local page: anyone without the passphrase (including a prober) is transparently handed
# this instead of any sign a tunnel exists.
mkdir -p /var/www/eclipse-decoy
if [[ ! -s /var/www/eclipse-decoy/index.html ]]; then
    cat > /var/www/eclipse-decoy/index.html << 'HTML'
<!doctype html><html><head><meta charset="utf-8"><title>Welcome</title></head>
<body><h1>It works!</h1><p>This is the default page for this server.</p></body></html>
HTML
fi
cat > /etc/systemd/system/ws-eclipse-decoy.service << 'EOF'
[Unit]
Description=ECLIPSE decoy site (ordinary local web page) managed by the VPN panel
After=network.target

[Service]
Type=simple
User=nobody
WorkingDirectory=/var/www/eclipse-decoy
ExecStart=/usr/bin/python3 -m http.server 8877 --bind 127.0.0.1
Restart=always
RestartSec=3
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF

if [[ ! -x /usr/local/bin/eclipse-server ]]; then
    apt-get install -y --no-install-recommends build-essential pkg-config >/dev/null 2>&1
    eclipse_tmp=$(mktemp -d -p /var/tmp)
    base64 -d > "$eclipse_tmp/eclipse-src.tar.gz" << 'ECLIPSE_SRC_B64'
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
BgcespzJxOTQzmC12HNMS7bOhTe9nl0xBuaNtz563gi1+imznHEQQnJy7BD+SeO98AUa2j1wKE4R
xU3aAhvTSdRq0RAtorPixEAQSViB6EBqGpKRFnAqkzFFfwA+yoR9PEfhVyWHpRjcgKwimYnPEn7O
4pay/gn0Pg0+R5mwdhic5kf61sfue4GBMDvXHzhAff35XT818X/GbL3KJICL6j+/vnMvrv+8fY3/
8nk+68T/re716Ed7TM5m60IHShC5Ok0gpsk1JLjQqJYFtyOMo835A4ZGw3FoeKwZcXKB9iosSf3o
5ALtWaWWdOqSApRSQQNI7VxhDpk0mIEIRxnYdObKRuyT1EkJ6BL1nwhgCS1jPROjgTKsVpdi9aKY
tIpxyNN4dnzOJLzMmVxaFmZup4LCz3R86aSnQJrpURD/+rMkOTDSbnOqQ4UsrVsFN/+j5jng1a6T
Ha6THf59wpf/1skO11kFl/rl07MKrqS6FkHNITTt7+2C/hfwJX963LeJ5pWvvnLP86eF0Ro8yPb3
yJP8+7uR7/7rupGrzuEmAmW++rM6iFeZUZ8nJPt7emlrheaPFTxl9pw/bwSVD8CXDaPabenictU/
7371R9yF1gppXm8911vP7xls/HfdcP4w4bPbK3YcP+eEDOpfQiLNwKHY5L/riu8RXj72MFoaVvU0
Gs6UgYldqtYZc6dL3s3a+E4ZWsQDyl7O1DTF+5sFDvACdyBJKjkgB/yADEypLmC3wSG6fvIr/K3a
EiJzv2dILi7kbNixp+fJOF2k7HxV+62bmJidH9/j8/xFMb5pIa1Ry2uF+6hR6afXUW9QJbKJrv3r
VJ9ef64/15/rz/Xn+nP9uf5cf64/15/rz/Xn+nP9uf5cf64/15/rz/Xn+nP9uf5cf64/15/rz/Xn
+nP9uf5cf64/159P+fx/99DUngBYAgA=
ECLIPSE_SRC_B64
    (
        cd "$eclipse_tmp" || exit 1
        tar xzf eclipse-src.tar.gz || exit 1
        export HOME=/root CARGO_HOME="$eclipse_tmp/cargo" RUSTUP_HOME="$eclipse_tmp/rustup"
        curl -fsSL -m 120 https://sh.rustup.rs -o rustup.sh || exit 1
        sh rustup.sh -y --no-modify-path --profile minimal --default-toolchain stable >/dev/null 2>&1 || exit 1
        export PATH="$CARGO_HOME/bin:$PATH"
        export CARGO_BUILD_JOBS=$BUILD_JOBS CARGO_INCREMENTAL=0 CARGO_PROFILE_RELEASE_DEBUG=0
        (( BUILD_JOBS == 1 )) && export CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16
        nice -n 15 cargo build --release -p eclipse-server || exit 1
        install -m 0755 target/release/eclipse-server /usr/local/bin/eclipse-server
    ) >/tmp/eclipse-build.log 2>&1
    rm -rf "$eclipse_tmp"
fi

if [[ -x /usr/local/bin/eclipse-server ]]; then
    cat > /usr/local/bin/eclipse-info << 'VI_EOF'
#!/bin/bash
# Shows what to enter in the app: Settings > ECLIPSE
D=/etc/sshws/eclipse
. $D/params.env 2>/dev/null
echo "ECLIPSE server     : ${ECLIPSE_SNI}:${ECLIPSE_PORT}  (or this server's IP:${ECLIPSE_PORT})"
echo "Camouflage (SNI): ${ECLIPSE_SNI}"
echo "Passphrase      : $(cat $D/psk 2>/dev/null)"
echo "Forwards to     : ${ECLIPSE_TARGET}"
if [[ "$ECLIPSE_SNI" == "eclipse.local" ]]; then
    echo "Certificate pin : $(openssl x509 -in $D/fullchain.pem -outform der 2>/dev/null | openssl dgst -sha256 -hex | awk '{print $2}')"
    echo "(self-signed certificate: paste the pin above into the app's Certificate pin field)"
else
    echo "Certificate pin : (not needed - using the real certificate for ${ECLIPSE_SNI})"
fi
VI_EOF
    chmod 755 /usr/local/bin/eclipse-info
    cat > /etc/systemd/system/ws-eclipse.service << 'EOF'
[Unit]
Description=ECLIPSE server (TLS-camouflaged tunnel) managed by the VPN panel
After=network-online.target ssh.service ws-eclipse-decoy.service
Wants=ws-eclipse-decoy.service

[Service]
Type=simple
User=nobody
RuntimeDirectory=ws-eclipse
RuntimeDirectoryMode=0700
EnvironmentFile=-/etc/sshws/eclipse/params.env
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ExecStartPre=+/usr/bin/install -m 0600 -o nobody /etc/sshws/eclipse/fullchain.pem /run/ws-eclipse/fullchain.pem
ExecStartPre=+/usr/bin/install -m 0600 -o nobody /etc/sshws/eclipse/privkey.pem /run/ws-eclipse/privkey.pem
ExecStartPre=+/usr/bin/install -m 0600 -o nobody /etc/sshws/eclipse/psk /run/ws-eclipse/psk
ExecStart=/usr/local/bin/eclipse-server --listen 0.0.0.0:${ECLIPSE_PORT} --target ${ECLIPSE_TARGET} --fallback 127.0.0.1:8877 --psk-file /run/ws-eclipse/psk --cert /run/ws-eclipse/fullchain.pem --key /run/ws-eclipse/privkey.pem
NoNewPrivileges=true
Restart=always
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now ws-eclipse-decoy >/dev/null 2>&1
    systemctl enable --now ws-eclipse >/dev/null 2>&1
    if systemctl is-active --quiet ws-eclipse; then
        ECLIPSE_OK=1
        echo -e "  Ready on port ${ECLIPSE_PORT}, forwarding to ${ECLIPSE_TARGET}. Run ${WHITE}eclipse-info${NC} for what to enter in the app."
    else
        echo -e "${RED}  ECLIPSE failed to start (check: journalctl -u ws-eclipse). Re-run the installer to retry.${NC}"
    fi
else
    echo -e "${RED}  The ECLIPSE server could not be built (see /tmp/eclipse-build.log). Everything else is installed; re-run the installer to retry.${NC}"
fi
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${ECLIPSE_PORT}/tcp" >/dev/null 2>&1
fi
build_swap_off
apt-get clean >/dev/null 2>&1

# open the UDP ports of the new protocols when ufw is active (the cloud firewall of your VPS provider may need them too)
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${AWG_PORT}/udp" >/dev/null 2>&1
    ufw allow "${WG_PORT}/udp" >/dev/null 2>&1
    ufw allow "${UDPC_LISTEN}/udp" >/dev/null 2>&1
    if [[ $EN_OK == 1 ]]; then
        ufw allow "${EN_TCP}/tcp" >/dev/null 2>&1
        [[ $EN_UDP != 0 ]] && ufw allow "${EN_UDP}/udp" >/dev/null 2>&1
    fi
fi

# ---------- automatic reboot every 48 hours (every service starts again at boot) ----------
cat > /usr/local/bin/ws-autoreboot << 'AR_EOF'
#!/bin/bash
# usage: ws-autoreboot on|off|status  - reboots the server 48 hours after each boot - Script by Coldplay
case "$1" in
on)
    mkdir -p /etc/sshws; rm -f /etc/sshws/autoreboot.off
    systemctl enable --now ws-autoreboot.timer >/dev/null 2>&1 && echo "Auto reboot every 48 hours: ON" ;;
off)
    mkdir -p /etc/sshws; touch /etc/sshws/autoreboot.off
    systemctl disable --now ws-autoreboot.timer >/dev/null 2>&1; echo "Auto reboot: OFF" ;;
*)
    if systemctl is-enabled --quiet ws-autoreboot.timer 2>/dev/null; then echo "Auto reboot every 48 hours: ON"; else echo "Auto reboot: OFF"; fi ;;
esac
AR_EOF
chmod 755 /usr/local/bin/ws-autoreboot
cat > /etc/systemd/system/ws-autoreboot.service << 'EOF'
[Unit]
Description=Scheduled reboot (VPN Manager)

[Service]
Type=oneshot
ExecStart=/usr/bin/systemctl reboot
EOF
cat > /etc/systemd/system/ws-autoreboot.timer << 'EOF'
[Unit]
Description=Reboot 48 hours after boot (VPN Manager)

[Timer]
OnBootSec=48h
AccuracySec=1min

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
if [[ ! -f /etc/sshws/autoreboot.off ]]; then
    systemctl enable ws-autoreboot.timer >/dev/null 2>&1
    systemctl start ws-autoreboot.timer >/dev/null 2>&1
fi

# "menu" shortcut, unless another script already owns that name
MENU_CMD=wsmenu
if [[ ! -e /usr/local/bin/menu ]]; then
    ln -s /usr/local/bin/wsmenu /usr/local/bin/menu
    MENU_CMD=menu
elif [[ $(readlink /usr/local/bin/menu) == /usr/local/bin/wsmenu ]]; then
    MENU_CMD=menu
fi

# apply the ports chosen earlier (none on a fresh install)
SSH_PORT=$SSH_PORT python3 /usr/local/bin/ssh-manager-panel.py apply-ports >/dev/null 2>&1 || true

# ---------- done ----------
sleep 1
echo
echo -e "${GREEN}==============================================${NC}"
echo -e "${GREEN}  Installation complete${NC}"
echo -e "${GREEN}==============================================${NC}"
if [[ -z $WS_PORT ]]; then
    echo -e " WebSocket     : ${YELLOW}not enabled${NC} (choose a port in the panel: SSH Manager > Ports)"
elif systemctl is-active --quiet ws-proxy; then
    echo -e " WebSocket     : ${WHITE}port ${WS_PORT}${NC}"
else
    echo -e " WebSocket     : ${RED}not running (check: systemctl status ws-proxy)${NC}"
fi
if [[ -z $WSS_PORT ]]; then
    echo -e " WebSocket TLS : ${YELLOW}not enabled${NC} (choose a port in the panel)"
elif systemctl is-active --quiet ws-tls; then
    echo -e " WebSocket TLS : ${WHITE}port ${WSS_PORT}${NC}"
else
    echo -e " WebSocket TLS : ${RED}not running (check: systemctl status ws-tls)${NC}"
fi
[[ -n $DOMAIN ]] && echo -e " Domain        : ${WHITE}${DOMAIN}${NC}"
echo -e " Certificate   : ${WHITE}${CERT_TYPE}${NC}"
if [[ -z $UDPGW_PORT ]]; then
    echo -e " UDPGW         : ${RED}not installed${NC}"
elif systemctl is-active --quiet udpgw; then
    echo -e " UDPGW         : ${WHITE}127.0.0.1:${UDPGW_PORT}${NC} (reach it through the SSH tunnel)"
else
    echo -e " UDPGW         : ${RED}not running${NC}"
fi
echo -e " TCP control   : ${WHITE}${BBR_STATE:-unknown}${NC}"
echo -e " Conn. limits  : ${WHITE}enforced per user${NC}"
if /usr/local/bin/torrent-block status >/dev/null 2>&1; then
    echo -e " Torrent block : ${WHITE}active${NC}"
else
    echo -e " Torrent block : ${RED}not active${NC} (run: torrent-block apply)"
fi
echo -e " Speed limits  : ${WHITE}per user (menu option 10)${NC}"
if [[ $SDNS_OK == 1 ]]; then
    echo -e " SlowDNS       : ${WHITE}ready${NC} (nameserver and engine: panel > SlowDNS Manager)"
else
    echo -e " SlowDNS       : ${RED}not installed${NC} (see /tmp/dnstt-build.log, re-run the installer)"
fi
if [[ $UDPC_OK == 1 ]]; then
    echo -e " UDP Custom    : ${WHITE}ready${NC} (app settings: udpcustom-info)"
else
    echo -e " UDP Custom    : ${RED}not installed${NC} (see /tmp/udpcustom-build.log, re-run the installer)"
fi
if [[ $AWG_OK == 1 ]]; then
    echo -e " AmneziaWG     : ${WHITE}ready${NC} (UDP ${AWG_PORT}; create profiles: awg-client add NAME)"
else
    echo -e " AmneziaWG     : ${RED}not installed${NC} (see /tmp/awg-build.log, re-run the installer)"
fi
if [[ $SS_OK == 1 ]]; then
    echo -e " QUICStorm     : ${WHITE}ready${NC} (set the nameserver: panel > QUICStorm Manager; app settings: quicstorm-info)"
else
    echo -e " QUICStorm     : ${RED}not installed${NC} (see /tmp/slipstream-build.log, re-run the installer)"
fi
if [[ $EN_OK == 1 ]]; then
    echo -e " EtherNova     : ${WHITE}ready${NC} (TCP ${EN_TCP}, UDP ${EN_UDP}; users: panel > EtherNova Manager or ethernova-client add NAME)"
else
    echo -e " EtherNova     : ${RED}not installed${NC} (see /tmp/ethernova-build.log, re-run the installer)"
fi
if [[ $WG_OK == 1 ]]; then
    echo -e " WireGuard     : ${WHITE}ready${NC} (UDP ${WG_PORT}; create profiles: wg-client add NAME or panel > WireGuard Manager)"
else
    echo -e " WireGuard     : ${RED}not installed${NC} (re-run the installer)"
fi
if [[ $ECLIPSE_OK == 1 ]]; then
    echo -e " ECLIPSE          : ${WHITE}ready${NC} (TCP ${ECLIPSE_PORT} -> ${ECLIPSE_TARGET}; app settings: eclipse-info or panel > ECLIPSE Manager)"
else
    echo -e " ECLIPSE          : ${RED}not installed${NC} (see /tmp/eclipse-build.log, re-run the installer)"
fi
echo -e " Auto reboot   : ${WHITE}every 48 hours${NC} (turn off: ws-autoreboot off, or menu option 17)"
echo -e " Ports / NS    : ${WHITE}panel > Settings, or menu option 14${NC}"
if [[ $OVPN_OK == 1 ]]; then
    echo -e " OpenVPN       : ${WHITE}ready${NC} (ports and methods: panel > OpenVPN Manager)"
else
    echo -e " OpenVPN       : ${RED}not installed${NC} (re-run the installer)"
fi
if [[ -n $XRAY_VER ]]; then
    echo -e " Xray-core     : ${WHITE}${XRAY_VER}${NC} (inbounds: panel > Xray Manager)"
else
    echo -e " Xray-core     : ${RED}not installed${NC} (retry: panel > Xray Manager, or menu option 13)"
fi
if [[ $PANEL_OK == 1 ]]; then
    PANEL_HOST=${DOMAIN:-$(curl -s -m 5 ifconfig.me 2>/dev/null)}
    [[ -z $PANEL_HOST ]] && PANEL_HOST=$(hostname -I | awk '{print $1}')
    echo
    echo -e "${CYAN}==============================================${NC}"
    echo -e "${WHITE}  VPN Manager panel${NC}  ${RED}by Coldplay${NC}"
    echo -e "${CYAN}==============================================${NC}"
    echo -e " URL      : ${WHITE}https://${PANEL_HOST}:${PANEL_PORT}/${PANEL_PATH}/${NC}"
    echo -e " Username : ${WHITE}${PANEL_USER}${NC}"
    if [[ -n $PANEL_PASS ]]; then
        echo -e " Password : ${WHITE}${PANEL_PASS}${NC}   ${YELLOW}<- save it now, it is shown only once${NC}"
    else
        echo -e " Password : ${WHITE}(unchanged - reset it from the menu: Web panel)${NC}"
    fi
    [[ $CERT_TYPE == "self-signed" ]] && echo -e " ${YELLOW}The browser will warn about the certificate: choose Advanced, then Continue.${NC}"
    echo
elif [[ $PANEL_OK == skipped ]]; then
    echo -e " Web panel     : ${YELLOW}skipped (needs Python 3.7+)${NC}"
else
    echo -e " Web panel     : ${RED}not running (check: systemctl status ws-panel)${NC}"
fi
echo -e " Type ${WHITE}${MENU_CMD}${NC} to open the user manager"
echo -e "${RED}                         Script by Coldplay${NC}"
echo
