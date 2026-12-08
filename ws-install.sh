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
H4sIAAAAAAAAA+xc/3PTSJbnZ/8Vja4qyDu2HIcEKAOZYoA7uJsFljA7MxVSiiy3Y21kSaOWYrIh
VfdH3F94f8l93uuW1JIdYGDI7dbirR1iqfv16/f99Xttb3Tjq3+28bm7t8f/4tP9l/8e793evrM9
3hvfvYPnd++O926Iva+P2o0bpSqCXIgbeZoWHxr3sff/pB9v9DjIT1KvSJfx11qDGHxnd/dK/u/s
3GH+793d292h5+Pxnd2dG2L7ayFkf/7F+X+4SvNTlQWhPOrlUqXxmczFQ+HsOL2lXE5lrvDt0JFh
HGVKDsM0l85A1N+zPC1S+4GSOSA4R73eId7No1h6uYxloAA/LlIAK/JS9sJ0Jk9kMiyTqKAVxj1V
5FFWvf7/psq/zscbtTn3NdzBp9p/0v/xXdiJ8c6dvd1v9v86Pmv8V3n4R8vA7+f/7d3d29/4fx2f
jfxfBlHi5eqPWuPD/n+8a/t/zf/du9/8//V8RqOb4unjH5+/OngqtARMRCHzZZQEhVSiWEgRBsu0
nMfBiRRvfjwQYZokMiyiNBmIoMSApIhCGtwjWDQhwoC8hroIkplaBKcSw5OZQDQQnKvWzBmcfjCf
R6FAgEAAchnEDC1OwyAWv+TB+eivO6+Dc4CepiWguMfDIfh2IovjviceJefFIkpOMDkoRKSSW4UI
xFkQR7MKDQYHScea4n//+3/EKk8xPguUQgA0G2DJDHgNRJpjJq0vziIVFWk+QhiDMEisFqn4G4SF
Ac0ZCUI1S3MNMFLYaT4brqIcG0I0E0QniwJj8rQ8WdDOgPI8iONpEJ4eM5QoUYUMsPhqEYULoRZp
Gc/EVBoMBmKa5rQrTYWVnBoOeTSbIfykwJUJ/ylEW5HFcBhHgJ+IbY//N4FNFRXVxHjnLj8eT355
/ejXVy9fvzFQ7E+DsDX+3jaeZ+p0SMGdePXozbONM0MJwszLOA4XZE0yucTDU3kusjw6w7/0ZMPE
Q2CYB4liui6KInv/WxmFR/Q8SYdFrI7qzR/bQ2nUsVCrqAgXJLdakJTMghwSJv7y0/PHo2dv3rwa
3h4++vHVC1HPZFDusSGezwHtZMLg+hWHRDpncDM5D8q4EARoNPbGwxSEHr55/GpIipEmkjkjnhci
kXIGIRczSENYiJ+evIKsFQvhsnw9fvJCi6rKZBhB8EFlIkz6LgLuhGufZEoLCQm0ePHyDeapcqqK
qCixoTkAEUqEilgimr6lCOxwDrkuSGhUmdH2tNIhyK5IVosgBG0RnEVpmQNz1kcxD6K4zCUtuJLQ
2Fy49EhBcVIlZyMFjieaYqDqQhIKQcKIn9OaRnNmMkyxHYgmbwNckGIjgYFzukoY3iwNYVmWS9JP
2ttqce610QVSQRjKjOzFtCxEmZTACSwCEnhHNPBs2dDicixcJlEjKWkCWhNaRGcRxCsyR7kEQsh/
yMINQC5gBsnB4Hlt1RjxMIVaqlQvGdG8v4G/QAOCt9ggkX2hTrFtAsuAyOTBAp4zV1hRsVAMBWFG
3icIpDjHo2NWlmMRgB1kKUWSFhWWMy1mWiaQRck8iIdZmWdgUldGSDCv4sEBG4qXGdlyBWZsZIR8
F4QFEF6RvPK2ZymQJvzpDzK1BA5U0KK2ArJGcG8Rx4qShTvIMAqqT8rowtKBQFhbYeWJ5gjNA2WX
UlvyMoMJlYE2Eax+WBkgQqnUQEjvxNN6hEVjjJud216LpZB2XmmJRsNwYGb7gUSesXGXSc1TmsAo
LdLMGJJl3+v1SqJuMZtMIASx9oBqMnkWqMWfg+x+83qu7uvBOdxFrPzsNPKL80xi8MVjMJcVvpBP
ZD4Qr2AM8fd/yXN8vdRANmgKZioZzwfiL/jSYtvmORd5mfjaDwxEa3z19U1MU3vzhOQcE+EVlNsX
w31hNvTgoCDng/H877646JF9juE7ltA+Go9s3QyeTBK5cvv36yF4fTYRf5Xhg2r6Q00cmZxNJnox
j1TDHfc9Q097Pi0RYc62fgQHCV8TiQcM2IMVAq4aoWoGuZaH/PowOvKw6NKnyK7wlwG7BNcZDp2+
V6S+Yoyq1egzGolHcLZpLGHNKNIRbpJS/FDCgkEiYNlFBJWYkfhCMOZAOF2RHSJFTskS2rCwEgFx
KJjACBpAIk3ixoJbGyex7sGWFGJYsEjt1Sqg9VrmBZZBWVYOqsboei2aJPJd4UfK5y1p4nhw/m4k
vhOg+zLI/DR36cRlIN6r90J5TDLlkzXTBLOoRBB5EYCK5m3gDS/o4xBIx6Z1/fpSyBjy2h4PfB6K
8f3Ws4qTcD2JtAE0w0iMPLho6JQL9g8Mx5oBNtzLXjWld8lyX1Ls5Ms8BwmW6mQitoAsa8BNg56E
vUqKOLnpdo63JuICMy4ds1Qzrl7ZYeiTz43JKB67Mvp629CpE4h9Ytj1CUGWw2uY/bHiGtsLDX4X
Fe4OXmkyxmkw82lVn1d0KcyxaBkk54t0NZm8lgqR0wOyCG0b+OAWZA55wP6+bWJmQRFAzOZYj6w7
Q+1/39gHWlBNhAXV3x8In8xMZXXlkugCa01D3S2yKATVC5Sv4iiETK1ZnpenLo/+vm9vDlT7yK5a
VrzZ0Cfup4twpqHxuhvR/r4WAC89hQb7pFLu+/c1WvpfiC2smIHG9lGnLQg2Lmh9yC/v898Oi/Q0
gtegtP+oF6jzJBTYPH11N23X7VdbgxSF0G+fgo4wj5Anwf0tC0tdPTIlvhZwBJNAtPMuLQu/iJa2
ikOnI+aJ7U7I29iuqpEFo1IPtXLXQGhBR79zLNhsT2b2amWyytkS1nS0TYNT62xUh4mz2i7S+kZ7
N66v333h+maBq9avrcRGDKq3X4hDvchVWMAQ+WyINmJRmakvxKK2dl0sGjSQ0WeLPFDSVretCrsP
LCbbq20hdkToACUKOS3X8TdyQQuLiwrsJTyCJH2yCWJj0nxpEOCKB1RnPo/euVPnbUtM4ZvdyiW3
h+WIYmrcXdXftCVsuF7Qeg+HfCbDlmYlqU+BiGYa7GFSQOsV2x5H+wLHFvXaa5gJWsirp07fwptC
MLcVcFl4+yaVrnGhgEKjsrVlL/NQOOSbHCti6MiECaX0qY/JequErBtfCfeqpE+f4Vh5Xyfn4zis
zk44VeDAJ0TESHFsvyLTpd4PQjftjEfa/VIeV0ksUtcYrhQ59i1KthNRb6LO5r2G5MydhjwNHV5A
ffSS3Ziq8pA+nzl0FLJRShpiydxmpfw0xeSww1JK4Zo9Vlvrr4WSoMpH8MOIPwg94sDvw66JaIBf
N8bZqolb+XBrU9V4dt/VJu1xBxAj123ADWiWUeNLow6ctDR6wN6/yFtJj+OI98Kh6M0RD/c7EXWT
/7mt9K8zjNFm7zZYe669zvrzyhOsv2lszgZoMcI1/EcbiLXdv2/SUnEhOm/FZb8N8LLD/2AVRE3W
dNmQSJuONeoQp9ZQoNoz8JPvMooIHeSM4SlEJZimZwjkaxVlu8K2pDp4qM6AnH47g9GJu8WJteT9
D+DGh2hu7XDtHeVLn0VTznaJpJudpW1xKZel4+y3LKVvOR9+yzx56wzECSzqW+eC4V2+daCBA2NA
L7/V/6/ts1b/+wrtQB/r/7lzd7db/7szvv2t/ncdn8MMphyKfNRLgiVFqt1Onp45pqVX297Y23Z6
chYV5snO9s7Y6VFemnCc6zwCvIUc7tC43uFMZjKZySSMpDrqtZqGMPhCGP/veI0Y6o4iWAGdFg9N
Wmx6kqqHp9GQj1TpMRDgBJYhWtiOYWTmMijKXOomprwYLhFzYuqCLDe1LS2DME+Vc4T1TC5r9ulU
34dNbttdYNu7DRgmkh1aS3Ge21kcaTEtCNsY8XI6pzb49w4Pp8i9r2ZCRSirOu/8IVayQ/iv0g36
+/o/9qj/Z2+8863/4zo+Xf5/hfafz+n/uY1H3/h/DZ9N/KdobXxt/T87O3d3u/zfvfvN/1/Ph0qi
j+DDYnJwurq1jJJoSe0n1LkzzOmIfFa3PPAZGMLEVR4V8Ih0akJdMUIm1Oaii+WpCIM8P69ab3SV
X8zzYEn+NYIHnEnkArMoCfLzYZzCeeM5n31Qhi5VwfVl3WcgkUsgtlBcdtetE0gjcirbKqlbD3Qv
BZdsS0QbOTiazExdnYEQaPegz1W9n+X0IEVmV4gyO8mxl+rMqK/Pcooojg3+dAJUlEkiY0+8SGtI
pnw8MjWdkBtMIiW4HQGRganET/Qp0amUmeKKDHVOFSCnLmmfSV2a5vq6mJ5T3TpN+BG1EAl3wYQm
OlERNwwUV2ODqUI4JemAChGEbpKKpjkRsmomEeBi3G91aEQJ/oy4L4Tq+FzzXmsdaDYIAoanYJsJ
baizKcuoQp4K4hZWPLV6LZ7YwpOWfHimwjSrmlSoOUOLlIiDc6qehYsyQW6tpYXSxbnMh9hWOuM9
ZlEGkInebzKjjepjt6k8T5MZl2ONoIwq+WBYAbV9UTFBZMSYulHNE0+xY0i2VJS0ChBDEruoQ6eR
kuPH4A8YO/xRJifF4rjqy5I8lwRP96/ZkledASwC6jliMEacePOVkItXLw/eiCn2Z1on/vPg5Qvx
6NXzRr5Ng4EpxdD/Lx5RJeY1d4jVfz59V5hvP5MG2n/jFR0fYdvQxz8/+sV/9vTRk6ev/R9+ffP0
YIL9Rn+n2PKe+JMYb+/s3rdG/vDyya/dcTtmXD28l5VTamwrIa+vNfnNAQa9oKPRdDYx7QKD+rmu
nHWfauFWukXAbbca9PebcSDZuR5U3jOPR6OReNNRnIDO9kIZnZEGzueWFhk5gchCaL6r1hXf1aBo
Bd2mdCqzQhsZanqSs1GZtLsUK1hkJ6bStAxCjGtQwGUItg/pj6oFrS6cKGaXrZVAmThABAX0eZ4u
a1CBrnXNhrT+MOdEIApicGYm3ED3HuYSa1EHIgltRF029fRZpEjZy0gtgmks+7r95h10kBM3KGhU
eDWR82Bl0fiyw2gtnxanqbxZgnXl+E7DKKiBol6eLVP9pPlfzG6gEi2zeIO0zRMD093SjTGUOFkF
Wn3A9oC+24d/NNYzyLSPu8ibdY+V51Eyc9+7pwPh99+LU0/+5kcnCWjuByqMIh82Wbq0cL8zUZ9x
+gNxhnln9eFtvz7fqra1RlvsizppbBJvJC1v8gC7sTbX+cr7ZTjtgz4Nrv3M5o/p5WkPqBmz9vbS
rnqYLXDN1/CHCthdFplOjYlgMjxPirRqE9q0L5tpXlaqhctEtytLBqAXAZTbt8/yafJVGNKmLPxa
wnclIjQK1pH+2bgK1iENJFutG4fsuGZi2psbmzSoTVJZNZuJaRwkp/otw+L+v6oPr+ulGBNjBt1t
KhRxiKC729j5stPVjW4MDm8JNWrto6NuVbljUXngvgf0izJPlDh+eepSnal/zE2iCH2oRerpy39n
SFNtgeCfKzuc57DBsFBsTIcwWPjW+GFdU5Pkm7mhlIEkdHRMLYJTWaykTOoYsO+xIar7EcjT+ubl
g9eTxifCrv+UZFGy7+rgFEJGXH29qXfBGAZjUVo9GlyXgS1kyaVyAC9YwrbG/iwtYUf9MI/nZpG+
PiH/vlt7y5lyoqLb/aqsU61CwKtmOIjvZEJ23y+L+T13q17c6nShnZAo0CkSvfNUFkeF67zNqWDc
jDOE8dnRPdRTPOrRcu1yseN0muyo2ql4r810vUTi3h6IW+KWPYF9vG7EKDZDX2+w07VwPr76PdMg
yHo5L1K+XGbFudsX798zKPtRQ/mK01N475uuA6GiqoTlt2lvTZnWZoi+5qjbS8x3lynY6jnSiufH
rHiGHTL3KSQuM3fLTBwIx4wc6pFrZf0zcgq82GTygMOtfdcu45sKCpyL3erT0Gu7IVEHp/1ONHc1
dSqasPUoUgT2VGBapw7JiDF5ZzK8ebhd3rvfWfXoamy2W4pB5PFYqdiY6eYmjr+MLm1aHDpB4mk0
w3RMBSsPQgQ75rP26MaoLQZVd3KxOrcjB/pooWr8F8lT863iYf2AYDbfsLApUunWqY2W3jh1vn9A
x7mr4FwYj942+dq6bzToMME/Kd1gyldwdMMyJ85wEtyHou83UArKndsjjkcjSiQ2WU2N1GebTZcj
kco3/vFWsyOdlsvQnqJ2NQ19ta+pq67XYGI1Dz/XwlqzrzSwflNdsG1lFwUODKsxjYXQg5vvH2kO
bAykJZxOq72QjZRr0+pf1VoaofuHNZcweMbG6EBW26eWJeAjuzqA+nliHR00poCB6cM9Yw9+1hav
yu+3msSu7onV3xcpBbjNd0hjHvh1arF16OrYn5O0Iz1Gx9xbh+U9PPhwr2lFXjpheijqhoMLjdil
6WmtDypJeZ8xRheE2KWtzHQ0Q2ndGd3wauNpcQALcbrByduplVO0XjgT4Vz17uzKSTY2moHt922f
0CzRGsUOT1+GaLXZbRjKCz6ureqEjyV1fE5vbHQ08z0tLQjMXQKEFJYjfGris4UPUnyTsdgYka2B
+pD0fkBijfO6QmQ70soeAt+q7PqzpKo+7r6AYGnZ0YC9Ssn4i86lN0rVFg/4Z5QqRvwfQ7QaVD5N
vhrcPyxl9bUnw58Ht4J97cKqM4mCDrTT/AH+WEIwtm4FdOyyf9WdhrUzra58NX6zOURpxIZDCgiN
jkKaDYIGHC9s3D19Qr7tWcpGIppOLe5y0/Koo5X2IRXHIH6aIHK+NbnVOcH65NDBVCmq0KHBo31g
c7qhHRiYbWoS7ndYZgBVfGuFEcy3xsOASYddThxdeTZoWGoo2j0V7J4IftZp4NUnga3kgQ+Op+dD
/W85n0tqUuVjGSU4lBbHlS7xRVglZTIwRw3YJIPiMoWuk3B+oFIxD3JdRxpAuMK4nOneZVnflUwR
kNtnPNG8OnAS3RDcdD7+XeapOezhVVx9ItToPB0O9b1eO/9YSwe+9PzGZCJragbiVSrGR3xhkAVh
BMXZG+904nI+pH8odIg2NlEZxCrrNFInJqcxwZgJwzC5bWKMuibUsr7d0VJzJoTXwO9qZTYCz7xo
vdh4aY4+H02bltFsaCS700p9uclkEHqssLS/w+2jfmtv9FZfvdxfqy91kOsgVlm/tci5vbxZg84n
9RXEqdO4kM00rRJ9zOuvwbzU15vC+YkLgS36R71lisSZC8waGl/aLTO6t/Sn+1Xnvq4vHVPYSBew
T0q+DE2/4NAKoY+ry8Kc9x8/4+F6p02limo13AcbB1y5bEpTgarPdLl+ra9W8jWEpOqb4wvoFai6
ckvXFQ5ePDc/zhHHeMS1Z2BI94Q62ptmZCu4lFmD0reeqagLL1hfoZ+XCU+he9tm14prqnGsi0X1
TTEi4RE/qvWcqGXcKd0Ktfbgp3O/wt1XSeSvYAYJ4bU7vKRZTJt1L0mfFvXdljRsVVPbZQuH6q5O
59koyKLR2c6IMO++K9KCzqKHs4iNMGIl2pcHRiEqoF8+o+KaXe+mS/hEcPCjjdAhhVugFv9cmopm
D4NpON657VSZT/WZOllwThcGLFQsB9JuwzZpbX1rpiLch048iCp9a2I1L1B0cfZmm458/FHdAkIY
zAnUh4mitbNDR5pYxQZVG3jrlwQgA9y7zr/gwM3gk7fJBc24dBo6NNjSFW0okBZc/TsUdBEbeMF9
UnkVwk/3c0x/ekSCB7svdFjhre36ZmenVRcUSbbHP7jiNJHIR4W/Oj2Hjtfpip/TbUufb2+ZX4HB
v9LnwDO/Btn/j6dXin6WxnH3nWGnl+YnnVfrsjwD8aZSztekeevw6AvEmDYSlrlK80qYid6P+Ymm
CAtz+8oNaFKdOlbk2WoAGSddr1jf7wgqpjlrOuHL325S44Bnzoo1Ka8exkfIHeJePdrUReGsmaII
g9mBdej68fmkg81sm3uN4H78JsWm/j/+iabr6v8bb+/s3blt/f7rDvf/7d351v93HR/qWPoh0j9T
BNcfxPoHuupirGmQMr9B9ebxK1hZ7p5zTSyjSxO68wlWd9KEKc3PdvHPav1fe2/f38SVrIvO33yK
jvK7RGIk+Q1IRsTMzwFnYCcBNiaZmcvxkVtSW+5tuVtRSxhv4H72W09VrbfuliyDwyQz1jk7g6Xu
1avXS616eeopBHIODp60o1EaTxiyA+rPhiF60VhG44HA4zIvvqENG2YwjxXM8IG1BCfmMZkVcKML
6RcCBUjkKhwcK8QaKiIxLtGbmXC88Hsod4yDvb0SYBvyn0QNPCKT+DyejV4wPQcJBbKyMktcgxwx
UqzoEJvl6Qi6l0DWFEDGaDS4Ag4m+fnjZwf8QgfYmTw6PX3dQk/A4UmcjQF2ko5NmeNkpEmsgsgk
VRAK94T1Qoy5xyLxLRBqDwVd5+xGpTqi0/ksPlXytxmbXWw3KkebRQCGw3nAuKQ2clvpt1serxy9
9XE6KyzhT7s0D3fMRNwRRp4ajGZb1lcOFF6x4UPwUu6ngX8KbtMRKgH0WUJ16kumRUtRjU7/VYoL
w/rlpvrvJ+Ul48O4Yl7abE6ayWKc6leFuYm7KxMleFVHVYQlR/sAQBMxEJhehtcRXowGXt+P1QZa
xA6lqZMtC4J1KWALSXUfpHMAQv0uWR46ssTzBdaKcEg94t3beagbjWkqZrQZeH8yaNELFNNYP9At
2XmoIUncIUBdc9ckz8YdnIERnZoO3xg1sZzwFZjyElqWMExMc9iA3Ix4O7gfqbgYLoSTD7BOOGlJ
Ok0ZDsyomDgrztlZwpx+DNdMCyXXK4HgGGBHDUFbTBhBF2NDniXMx1WAYIdDq+jviNHGqYg14XKj
ZckAW9pHMqTU9IZBzljMJz/CwFXTzIjRlltL3yXDGFZnuJ6wSIc5TnCaMsXQMvIXCEZSIfHCvKi4
Dc5iomvfirPHQKaRygTf0Bugeu17OoFWkLYAFLZSNcpmiREAmU7SYYqYHQ0/nhmwhYHzGRYF3Xik
gpaT2bHizmhgRzreRlzO0nGa2WHS1xB+tLDJWcK/HZng7iAxQgja7jyxElgEvhw8S4m43ikXFYep
H2NQPnikXNDUe714np8xm9Ye/+O7HKn9z9EJenL18r3Z0PsOK5BufbyYxcJ++TQD0pxBt47uq9fz
+L4k2/cZjdyD60H3eo1kyZxaeTWc/sgpwwCJ0x8HPOjhlfIy735azJO37ehZPk+PL8Ir5NV0i3m/
9M07vXs1KfaYfS/HcyaFOvxzkJaxz3A/ZYkYO/I13weha4rRbSlYE94kLLOjI5FAmhBNb8UsB0fc
5EZ0FKRLUw/pp5bRSXDWJNlwdsGUgFBNAMKAIBjkb5OR0PTxCTbn5gyL3Fk+WpA4MOx12N6as5CI
COki94+2Aw/+gYp031tZjULR/x5gs737wNDOb1+tecND/yFC2Ic2Ak43b/9ZHrjv8dcrWmTgc2Nd
57FR4UqMcHK3JWGlFtg2EPEtFGltlcKlv+j/aKG09YzYW8xPXoinwnDIhV8xNvWp2t1iBNL5v//s
Vf/J/o8/Pu//uP+Mrtp/+cv+S++bW7XdVckAry//4zv2iddfCRA2LsT//m1B56ZuR87LoDdHMhMY
8TwDsR2iYtqhdd0uxR3bBn/ctohdh7N/svfs8cGTvR/2+6+e/rT//GeaeCMgyCo1/1SHTJEMi+Y3
LYO8//H5s7/1Xzz/8ce1793etDcf7B8cPH3+rP/08Y/rP/sv3v1PH2MCHN5/6/4D3ibPWJ/AghHH
ylnOFJSx4dl0aM8cEIazQZrxCTiQowWnXhwhWWUCbPpkYlWArol4gCH0TTpMrErZhG4+nebqxGTN
H5hQdseLd4dPOO7AOSvycsbQwc0sv4Dnc+vxGO4czeWBJ1tUCWtkHMc2V4kVgDYDZqWfRh1kWcD0
G9QPmvgFqV3HcwXPMkXMYJFOoJvyhiWNIp231euqo8EQEHRhtkCkkZ55pOswRJwc8XGqTttb4uTN
J4mxX6grZEGMkD3F5+dSHEo3ekSdN9Gd0Qz6ryQeSfKKlyWzgV5Sv+ekE2m+lCiYk/QshTdlTFuI
yVFoepGhPFiQ7i4wNDuMKSmC1s4zgvQ4FTlLUuSikIEbyfuBMJSVGrHquEsAK/G4mzQbD+eWFsUC
K8mjXHQzcJxmpNFZFh4j80naG6JFYJ5zbFdjCglUjFQjhDyNnjQ/zz3t1DH9ylmRJTSmlYGqncSo
uR39lH7X4vSohE42dnzO8lwEOqxcL/+t66Xd8N5/uX/w4vmzg/1y/k2Ye0N9CvKshBraJs/BBVWo
+eRRYRdnCRykbK3F0S8vnonBqGYIb1jU/2jLMGFE6Eya5ik7/iU/jLYn8pSEBItkLHUP43FC72le
BdSD/YN/PnskQVbkqQc+9gf+dXjn6nXsMzPXPXr+/Ien+/1nez/tuyvJQmiEOUiB5uDlULC22Bci
lTDzCDP7d+GxtWvNMtSS0d3RCiiSo0UaxQbpMR3VY1gwgJXZtEQ6njI3S1piMhqDhTkejWaOpPaI
LID0NO7SpgPZ45HLutFTFpdXe4kAlAnzMJo/la0j7/yEZjUHQlR6bpGmoxzcADASTTtH3lNAEnrC
+4KkM0nfM/joYVDTi41iEhI5SIMHF5JglNOGy2w7ypwE3YupibDC0DfWthZzyZ3y41acR1UkcxKS
LLrSuesUdoMgZwrxTeBwj5pC6ptFT1/Qgp2zDUMvE7xBS2i+bEu0v4ZyZnCvvMHN0vpBrcbqZHxJ
NBlRqWd9GIXD23a9loQqONZMq6EJ37EBONfJk8QLS/ms9jpMfNvQGXuJIMWGoh1jISGZ0PiFRmRy
jpD0RfNCXWgrp6wKFTc/NHdsDJJmW7AkUidCkHCCAMk5EsfE8yPxEj5KbUM8ZZzLir4qf3I64zl7
k86wVzj6A0kGUyLp4Za5Fcfz3DVl6dJy5yzRWJkOF91whwTWHd2QZFGmQ3s/XbaBieqcpYXwYTV0
gRuS8wZpEClpBxhZXs1n8f9Qj7GmbSvNR5N8MTqmc5Le+ns6iiek0u6dxtSQgiKSUYvFmaMHQwcx
QBzF8t5IeiG7Z3tz65uQv50GfUCy51RE7zwZnmTpr6DWxV5wbZiX4SRUpA2zw0zuhzB2JQNOkjPv
PHaL2wu11uVbGkKoUt4k/4jSDKM+WQLb9+73DBLmNRAQO9uHXoLl3uhNTG9Jen0+Fb9wjw0pGu65
Xd+eMELnTXwPJzL4zk1b6vYjWQhkw5E4gjS1uIV0TWyAAa2RaKu7zeO+1d1pi0TDTnCL0/oNB7P8
vEAhBPNiIFC1fOL6WmoAsP1KFusv8vOLWXJ8yYuif1wkwND/aTjxOBUMA4n4N+CwxR5xnSuJZ5Vn
RwwDHjROthuWfrEdDZgRCwBD9+3hUcsJmD0SR8CIAEVcGjBJ38py6SKnQbCu6AfqGUU5mWZ98waa
emlgM3Xvj4FHNBtZqaB/h9TB/ueNJWKhx1SHPPc+kb3b8dMkPvXcr10WuVgPk2SczpF+mqjkZ8Hv
ePQtAbtty6qC0TyesI4zlyNl9kY1VvAKwF1KDQ7FwxeLz/qOyLQ7tq1BQmJoFPA38mitTRxvGoKJ
T6LRHlYsro1AwilxgXIKv7w4aLuiCDwcc2i7GBK3XHxvGUuwWBRjjH6eyYi3uigm4eo/xMc+wb9/
DHKvHY2953upZ7SXV5VBtssuVJLoXdiIwMGoBohq3LJFTLCFLI8JMqTxMOtniLypFO87KBAuEOLV
ggBBarXabdzui4Mf2FvklJglvgwoNF65AvVNTjSERa0aNzJ3wDbnHezUj739vccd50YCcQDrxfLC
9lkd+AiRXn6aXBSBGkiHWp51OMMtH+jyhFlIo09nyk9PX/3EtWOMlXTCERnkQYaUsG6gyG78Srlm
YT5kiBwpD4WxmFkNKBZDhCt4XN3LndEb0P7CTkvEJcdRq6UzPGGqClo9StNBK+dYxB0Z1vMLqQHh
oIV3SNGAs95trirLRyKWSNolG8rio8qEDUgoiGWC5jZ9lg9stmXEoD4S2IGFVSEKwOBO2EhFS6CQ
TjsGFrGEvcLXDVhJxgrKymEr5OU3/CJHKFRB4v3CX8JjY2byDsjILPbaDIAtXK+lV+OhtG0Jhwic
76wbTWMamGigB9uE1hAXNMIDTcYs1pbadmrQumNH1xnpkfD3CyMLPA90VL9hUoBIHK/UtTtWAN7h
6ikLaNjuHcX/gT6JisjbHgTdootclBbmPMZSM3Ih8TuEhmXButpOnNBmBIip94EFGOhQpzS04fzN
2DI1RpsV0EZoq4Rzfbc+Cg85x08l2ecOR3Ez97joQ9sD406YNFPZ6aM/K2u6nAWSqNyO2Ca0y2Vk
jiSh7fXsU4/R1D7XUXLKgVwTM1hGj++0OOpUry7aUE9DX2Z0qGMgZbN5qcEMRbW+XheH6ETWNleF
5z1FjXlMlz3FEzSMeIXnqGdiCueJEa/sYwITAmoMiX7tNkSZtUPrd3HlJdlWppQXXEkjOR2FAIh2
Sr2+CRnhF4Nydl/KdsPxoogn3egA5wYJx9g3wV/N8v+Jgam0xLlyYordqtLTDZC56gqaPZ+RgAGF
unXbCkDecFifvjJn6o2RPtPqRUBHFd6GSXQ9AEuXuW3ntABvn2ygroRq9z1opr72L2pp29MKXT2i
+thPeKpj+3kQWBZJ8dLSQlKBSMRwpU7RMC+c64BEzwPnOZkDZdAhW6TgyblgERiYF9assNv6oQqO
qPOJH4OhKSXuLrK+/NAk04SeH4zW6qym9BjmTNGtcIYrqWWvdx7PshL202AgbbYxokHYin9/+urJ
859fWZp0I07FenW6E8a6vPtoKv5P8BTJP7AcwRPa8pOoGSoRpAF2wmacXomH0LnTESVNH45ToPQY
0aV4MkmLfs7kYOYAWlJryloEtJ7eMJzBHTeiNJeeoUedKylFIiBJotplHa7qbgXk6nJILXZ1N9qb
KRI0jK5pSMcJhOZtnm6P9N9LdhiaUK3wyNcvjNVk8jCvWTEc+53yDWyNJ8pF4bqSrvmeh3b1d8+A
r/k1tGU9hKkHk2QcpB+ZllFqur47jnXzXp5v0X8xfqb3m5+AnaXVK7PUu8LzzlSu9H7zizBYUbsb
efH8Xm+AlCOZWt+pHSae2C2dZse5K1VkdrHcwppmFr370GhH1fZMV6rJL025DtCLNjO3SC6ZdLAr
9fia1USY8rKz/zblnMJLa6ZBrrtdnYSaiTDX2mlYMRV6bTgR/j3l3ac3mK+9qw26YhqfZ00R22f5
m0ptq2Nudn82ayY0eKEAoQ8kG5Ki7P7JgjG3I4e8aTcY+CtL6b/ei9BftpclwDU+1eyh0mFQkf8a
hGSf9jtM/oeI3UIodtL78kOZ797l8XzwAMguEwwYRJEM9qV60W09Vf2Nq2pNECBxaeXs2pc/6w7B
7/K3344uMh9XEWSJzYdT2WYK7OhpZ5r+Ugs32HBKwmDez0iBIl2X66W1uvmpWcXiznXL/V0okuwP
rfpCBPpcSVJ0gCGrv1Nv3bckbWcXTHrSpHEI8iYr08v13RJad+/7NSmcaSb1ceFlV7e6dOEdNfwh
zOXE5/lpk4ZWBb/bzuHgoYU2BsyMoNcttzxw1mAs/CZxj1cAwK2amv0how7SDmyUnpvMdnl1fcri
4s3pe9rd12ab0Xdl2MtqvUyDUKE2A48VnHpwkGSAFQBQA/UcgCQMFTw6LHLnRt/38y3FneC4Lu1K
xwhJYzxstI54B972REogUSA/g4XPItR2dTfADDXNGKA0znl/kaVvbXr4klyV26UOuWO8nKZlA8oe
MY8n51yLr11OO8BQTLDuvJEb+XCezDui3AWpKrfta3U1+wpbSdPQ5TJZuJXxCEk2UDNEQHPNChCo
BDJqll/fpru7fHflYfliN9re3ATZlcvCx5cK2QF0rASjWs5cYoC9qVSwkhObdVk3s4ac6J3874dW
qUK21heB04fbKBUMr7KgFOmI5uotk768Rc3PIYlOoat43e3qaxy2KnqYzoWVeB7ATFVemSJpSdvp
dg+NrKKN8QtAa2nVo9x2zjN2KSlkGGboEu/yV8YcdoBBZ5TSsSiebN8xwoel1C42WCmJ7sKTZhqz
DjX45a0ZFE+K3AcgDRK2yKdS4JgsELet2QG966avKzg9zj0TbIy3N2+HIxts1r96GijWJg4TWS27
FVChCGk8ujvcLkqZ1Iovu/zWYnvo3dq0Irw/Yxis+5slCKua+FP5mAKTBm7hgAbGA4182H2nK5B1
FDPyezTbQ8Z2+6F9L1JiHH0OwQ7oFa9IqMZwNJm2YgaMb3C8Fz4mXCxAfMioTn7cASNCh39nVL5s
fPZCAfpm2oHJE7dsugtMWgBZl4lz05+PEOi2He3JrnoaqlmIkkPv6IsUeXoWvzXLqNk69JTm0Gow
LWVm9nhy/dT5xXHVYDB3aQbkskR6fOwy7apcsVjYXu8RohltZCF6XFAsm5Zl0K9q7XE8j6kx6jBJ
razSZLX3HvtTXQ4nPkKbomBJR+lEjymlNuKzIukTn+UHqvnU5T/jU3PAmk/tQWuf6GeC3pZd2GpH
H3kK21ZDkj186opR1SwXexr3LfPc8vO2tpXSqXsX5QfDY/hS1gXdULYU/ODChAQqB+tyk0n7snTV
W7qDXu/bftt2YR/pZw+bzdZyW6zs87AybbkEMPDrKIBff9v0UOeOCnA3vKqy6mvkwzrrOhB1NSu7
mt2Mj4UYXsfCrluqrw8/baFiefaN7lizYIPXXmvJbpaX7N3Ll6zisj91wbKyk0oNS+FTsjBwoWKS
N/1rXZ07LsEn+UaalcRhrHakZwzGx1MsuqNElEgWk6URMX1h/pgLbUf+bVvjKAavU1My3D69Wff4
OnIWfMTadw9achk+paMEJq+n3oS0VX5fddarq6+mYT7x0PKlAmKt5l7AUfg++IZ0CS6L9RCJKXW3
V7/9sFrI2XkAGxL4S0a1VDilNRsrLkO5S4T9M2qO42mkrYjdgnNmbqDwxocVo5hFXCnRuERMGs9e
guyyL7yuQb81+hMNeTv4wQlW+9OH64oQySa4dcvGcOW13ml31T3SizjH69uyCq4+D95Oa11pDwC5
ao1jQG80oRRZ4uZ+P2NtPpz2es/Ps2TE+VBP4omB45EVzdFic5dJ43NkT3JdxglsPU1kU58P0x31
Ii+vTw68GKwcCNOyu0Ya1rw9L3r6hJ1MJsozj4tT3uFYRRbR6xLVNQH+aLo4m/btG9MsmDc4apVA
nzafA6FJxu8dSzjaoOGA2LABzXkSiyFSTeGUZBAvWcE8QeLZOYLrvPjjARIu0rkEMqO/S6V1Njvb
LiYMamLBVtArI7EF9oplEGPGePOAmTLCA68nBTbuaPfuKBquKE5oCwpgWbJoWDYBqoyXkBxwl6cr
uTNSfsU8BLaPzfnx3prDziazgTX5KU3LlN80lYIcBfLuLowRxpa0wA8lg90+glHbASV9LMMi7MrA
XgtSLR7Qosg5m2ehCBS8oQYWBSqAtuCEcytpko/HyaiTZs59nnMCeNumJ1eJcAY03KdGZCG4yRhD
10nXOnJ0eszDzy56JY6C0a8lrzHJhqZ/lBbaRtQ8TbmME41LOxrNcvYs0H4E4LjF6H37jEY+HC6m
FwyvxtyRoSvQfjgXkHuilZiOaWBPAvPZ7BQ2Y/UVuHQ6zwmNjJuEDKMxSRRogMSjcw/03qRuxjPG
57UE3pkohM3uNuw9s5/Vy2tyWWkp93p7g3w2l2398KFF+Oxj68Vmar4q6nYY1uU4B9VtjDaKJSLB
ioMmD6dh4cOI8eY5IcEmiMTiZDEvZOMy+RengeLn6DwROKDQb+jIMro68AEwtxEtPX5Akx1Mmnpl
MTcCq4nAasC8D7FukLZWnuKdyP0GQJVXugdnmVDvOQX6lgBokILvyx/PMQXhO2RkmqYgeFR/kFt4
TSsTmzrQ8JPLv1oOoGDJw3mYoe7p1d1gkhGpPDUhxu48Pk1C0v8Bl8fGf5sVP2S/rlFRvoJWMUPo
uPniAdYLK3fa7UKigd/KetNEc8HNG29mmy/Q6+msevigBs+hhaAFzxEAsdbDc6BANWlNGcdQrwrr
MGQqy2AdfCIwxHgZPsJkUBv0cwkO8ejxs9YVUNUV3EQ12Zt2aOkZvhNWaQOSt9O8sAko7E41G8qc
6ABgz0jcfU7YhWQm+63x6pF/eunKajD7t8aaaU83i7lhJr8cW0TpeqibBvtgUvQV+lCL1FAXoSI1
sKL8Suj4G9XQ/9ryLQYTscP/tssOBZU9ZayDfO29la2EVb7S/BAEBGTf9Uo7sDKQuhe9QQw0eI7N
0/qb9lNEEU2zzRBjIF+6u9fFZFwBjaGbbxka41IcBqnNVwFgXBazrllp5p/1EI31YRHVta/Xypel
K8PFo1cGS2fZ8tFrS4unvIAqeBKd66vCOKT4glBB1EEM7Fa1I1o1aOW0099534a3mOl08fMlzoXn
p8053+/C50vMewM7KQMP/I9dsqNksBjTmoWo1kChj/2QqngAf1SgH/5HDIX632tcBdV+G2ETYAPC
y0q+9zUxNk7yZU2ZSw8y0450gdI/ZP3RPxxk162cq0FrzJiW5EBZbb4GeE2NlKtKUaM0lERMQANT
TJJk2qyjj9i617IakrnV+IzP4qnTtopAv6peDIfNMqZLduSRhto2jbHvjppXRu6ajYm39lS9wOgP
NT1hjxqVozK0gLiNh7W0GojEm7bF0dDlKJghDoLCNonfwgFVXQn8qkKqfIfe6hIHlBkAuhJvLeNU
CyhjYWJHaJcHaJZAcpGUS2u7UtXPzaquTFRd32pxOf6e4qs4kgy4dJ2UvBQ+g5+V0iW6bZxPVlXS
+00OgQPkONC8B+Wxi98YH8WlJUaqB6+wi4qcNlCPuq1xf7NlAR8eCSkUtHpZTjLccFfTHaR7iBP3
13bNVcwI3gq8vOzRjThPssS/ziu03AhEY5+aeB/Jv6ptuckukbJiKXJ9uDDSUaYxLcVBwHxLVkTz
/fC9hgbkwj411xyWC2a6y0+St7jk/ZKQgSvVIbFpY31VjxtGnkjQAK45KRGmrbclxEQNiU5UE07g
icEF4ZYoM9YaJ8+uzQ0flXou+xQbkoa8Vjx2aTHLnhXVa1QuvlnVvsvzJA/3OGttpQEsSmGo9b4q
QmPcfFCnoN8OJUtLHPbSBIKTNnSMsJN7IH6SaHO9snHncuFMg6ieWWDmK5FzfEoHvRFC4pK30oyP
8l+7EldXXXKlPlU5rdXHL5yLCUIoSw5l8wkZo+zeb7syNHLO3d3cbEeN76jtl4Z9uD7IZz7VAh92
/ivfrNuJ7c271IlneaRR+2V9+PCRqwPx15rVgYjtb7k42EiQ9NPdCPf06SS1PvnVZ525fw0EBz44
oo8l8ZufV7+sGL1XU6fwuKbF6my6cm8CiKmUweFQrwG2cCD4Q7Xd0pqo7addKPW/hovHBLJdFHpX
g87BknIdazz/gf5qdV3JXQ4KVx9Wg2BeY1Uajm4h4eaT0tUO9aQSrceqCKtdjXrYzy76FmPnIeqs
kYCzOjKWQsk6WG63YSb4KFi+WfmSlTHgyhnOZAM45owi1DRN/dpFzUqrIGm71WZXhWz79ePENBV+
tqaQGLDOurHIkMrroiBy+rc1JlZqxvDTMMMDzxIHNpjrhxHQYENdoFggq8YS6MnndU05cKrhd+L8
Q+4be8Yxp45mjl2TyO6sa8ty5ZpZ5zctB2+Mw5NhbpVmPnKCrqKJhyv1WjRs6hZXUBMqpCVK99oK
thEgnjfbnM8O3FzmilwOaRYMsmNmoP9OlXOvCkV2kOIKjWUIKTY9MspgQILpI2qXQGlxTxVJNcag
svqMIV5iFaPSGV/YpcU2PGUkr2JUblt4ejwOnri63o48zs+brBbc+eB8nRa76/OABmVHy/hsBeUo
W3LN8HST6UlyBhKv/nQxqEkS8KDM2piCl+tbaAUIVo1H1ObxBAqfToy5Y6VPlP2si6mCkekfFoVs
bwfJcd+ikd3wiImEeYN5U/VjBzGFALvBW6uE3wiuW4aj9g7QKq7j0hYA4vZaCPEeJkRRRfV5t9Qi
PeQyO3Tu6hK2Q64zAI9q4yHEQ393P1fRHnIJCdHCf2od+kOuDHXJutfyAsxyC6sWpvrzg0AChuac
bl22M2t8z/4GYASJGDFIJfE90UvBJXWxixavVyxc07pVqZcHU4HVhzLvdUICqfpHM4iHlDXjsLza
8tQU7c8yXdi5xJZeEcgeL0/HlfoumzewsUjr9OrPcG+Ny2J9sPKSBg7oEosWXZaC8OFB9IJUmd2N
B9GT+XyKDPRGO0iIwbu3ys9wGnKrzt+mpm4lsN4OSulGff+4Xu30WgXirMA314JtmqXnyaVwhyzD
corDLeZFZhoxYMG6LXYJgrPkU74MHIrnhqfqGljPGoxnve6/Dg7hMkToOmZjHTZ0dY/UpV3M81nC
h6KjxHee7XrvhOYzGjRSznQiEPazdHwyF7LkkaFOEhDKElwb37DsGeBb8ituYDAYiKN4AvbdI/6B
tcDgpAoA6ngGwNZiuuwRjB0AZukrnzytI9gkgUB5bMQedmbBjGp/2SzotJkbSsLyZykyZqkzwp8g
OQ31f/ql4Kz5rFwJV4H1Vo0N/NfVzrUSafkJZaWTD4lpa0IqH1O9qB4TCr78J4yceheePOvnJC0p
4Sl7WR9fm45UddBnbGOXsg+c8b0ZOGP9B2oaUzVShSeS9Pfkm1X+lhgH+KxKDKHWVidChZO7LA+q
vplyBtSyhRK+PY0cS3a44TAQ6ghSU9i7uH58fvVGxyypFYMTZFT1WUNn7nGZ3l+rmVWu32ttsGWD
/wnisxwi96z642z5C/2qhXErwOg2j7Me/vVbp+zNrMtDWxxLQ3rJr1Ljm70V2CUPgt1fdbDWgP1I
7/BpR72eAY3PVa/Lfl1SISt1EZZv7Hwu2b67tXOZhpHea1luMNZ/XV3DVxc60/CTgCTRaNfiEtb3
y9LCPjr6rF1Z5suuCz+LEgZCCD4f7Ex1i3jOgc9s3B9pBLTPXMhlayrYO7YpjBmqR1eGbEUfXa+W
pmTgA5ynWwqVE63vbCsf4WB75ntSXS/addsT+NgX+RS165IzlEgQKLzlf3UlIxyK1tXIALH/OUOi
k7dDlJ05GixGpKYftaN4ch5fFFJ9W7DgKMmQoHQE9Cc8rlSbwdQV4FbV9SpVN3ImUvpfryoH88LN
pPyD0L7Bszpgeol2NE6F6ZHeI0XhHLllsECaA5gOIBuSybxDFkinWBScOT0rWlLYVSuyIgPHFrGQ
EVDgO9LL5KLjVHITpJaCvHrX+ZAnyfGc+64VJJTU0zZmm5eax18VroZEF3LT328rRKU8V+ssrBJR
LtZcXpouY55em37f5LbkN8G1W4QGrwychL92+Z/B6ocsoSf40uT2bW31z7KobMFt6XZp4XPiQP12
4TZ2/UbcdXgmI1JIxOfTvnbM1kgNnKh0rVn4e1mF3i3kGYZnjLmkufLcMVPVo4oV+/XhaudmVPvv
RkfqOmeV7EjIJNVvKckiwrQ+P4HdICVnzs0qNl53VIxYnKESom5Fzc7R9ALhWKXna/m8LCCj9bDr
VQc9v/0aaBb/JYz9LYZ1CZRyCfbEMrascm6WwgRl96YzIP1elRCqrgbZMJ9e9Ad+9U8/DuX3JmzC
GQPXktsGopuRytYYfAmQeEeq4ledmKqmto6wNqcLZGKZwnXv34uASKck7sC5jYoRmY31lBiI2Z3F
Gqr4cJBYM5EcD25mq8PrWAQhp8C8jZpsXtr6Ppy+YSrugca4g+rgZDMaMVrYJc+0Hpg6etpkkp9L
4q2cHswbyjTI3YoGCN3LSTNm/Vym7rn37tOOV/VbJUgn+sYJr3T0ltNreYS/+/nRD/uvDpwfSnB2
7m/A6zH0zfe3B++jAZTh8Enetaa8spkkySpg8W8yyGId0Y6cUa6pRgsZVQvtJ722CCnqbMt9VfUQ
qsqqynONB8uOVHX/+aL/arKfBgWS3xf6+Opbn7MnVFZl0Jm6hq70GTSSuVlku9GdJbPCowukEJrB
MPHxFf6cn/ZJIYe51XxfQ/llYrLBgn5H7ZXovhiXrUfbFh1E39D/yT2BZofX/bNe+LD+tVk+hqEp
spAyOTvMJFVDU8EZZQaMnrXV7XoPPbSlE7wG+PdducA/xkhkMZrLXyUeIs3n+OJ1YshemV3NrAy5
SulovnrwVQsUa4ASg5YtJSEJQuE+vnt/+uZ92W162o7eQBM4fSMt9FH0pfnV7lf+2DdPsb08T3Kr
K8C499GbKt3bB/NCLvaEzgeJSdoNrlCJq4Tm6GU2fkT/CNe0xLHqkHXenc8LupfedDIxoVO91QRF
0pF2ysX80KnFfUNM4FXTPLgoSLN9xf9m48FJkpKN4d3087On/+jvv3j+6Il3OY/66H0k0DdAMn3X
uqg2tDuamzxkX74eHo+bqCrXOrx1lo+0wJwbqmIxRdTrjqUPQv0tyWkC8/PQUNF3fC4hUtBnJtM3
KWz5nOV122hbjXv2AUeeBnvka9ecqVFbUy8az/JzqTAHe0CUxHZFM7ePaKL+GZsaMDOQwlqxMpj2
nVN8mUY5AS0ufhSTxTyjJezS/CAuemYf4XF4KwkzbA08TWvCgX9JqsK2Hbc6NPmhAWp4hdykwpwk
rIpv9cvXGNtDUbECrR/hKNKk8fz+AO4+jqTDZEbKHDcZSCfq7PdAzO5sbspJL0adYQ6Lo61N84sx
GsRImjGv2Cwhu+ovm5uimrZg3rQtE762f5wvZvMTNfq4HiFrIossE70UspP0gi2gt+x4sjOyMjLd
QJqwP6FXtW9o/zY3u917i29EOL1P34vbNH2A9zxsdbVobjnBR95qt9ZrgXHwLkfh39m8n/z6RZPv
ErHfjnbaUUNJxXm6DVQm1qqROrwoBz4PjMDGisbb0n3n+sVb6Jdbpb+3zd+H9Q3+anq6TT0VlRAu
AHSEBx52p12kgJkMErP2LJGYGS/hErvygBkKMvdSO6WXuLv8JfAGzlb0eyT0ZiIgeM+yfPFqbkm9
HmNF6tsikX2Q8GRlUdNUDCNTiMWY3zjgKTGp2PAy+ZEYZ6CznNGgDG9aP0iTMrarQfPeqC5j666o
X84llIBnxZr7PD8lj+BfMIL3+jQH+L/DdW75BrdsBdeylxJzm9TOsm1qHaeetwC0SbMSt3QlOp+N
J3J1M5kpalvBiJqsSzaNtv9689A8wo5E/Q1uTEpdEjNF5Dh1qbxDQgnFBRxLK3JfC+pxMXIpqJpi
878VqU7rbLQY0hkkLXP98dqCm6YyDWp7azEAfQKvbEgZHKTSPAOpnBBvulKPXxUh4ZISILGvLXMT
4LcvRE1ML8GbRXklKksY78hqQe0SDtRhSGeS9oudbRXQ/fdeXGvrfv9uSUqjH//fTpdrjFrhFFhQ
1toJLQoe8pqVazu7zsq1LfX5sHLlSflLNRX5RdhQgjHYLRZnzRrZFXquXJvRt7vLOhJG3hpLdCBP
21G/KgeZVRcakxx/5z3uQyUH3O/kF3Z0PElLG8IVvjhb0LCaeXBJ8tyJQSJezNqtgcfAifyn39On
u6GZiR2m198oZsONSTrozorrewaJns37d+/y/9Kn/L+b21t3/7R1b2fz3tf37m59Tddt3b27tfWn
aPP6urD8swDYMYr+NMvz+arrLvv9D/oBRQXsHxa0D26ZP39dpEP3F9f4cX/OJ4WSW7BRmXAB9neu
Xknb47poh9Uw2iHJQ9sVSfrw4Pe1Mf5DPnX7HxwQn2//b329tbNd2f/37t7s/8/x+fKL1zHUvOYo
mc4Sdsy1Dm9tbHzBhC1CEqKOGD7VvEI9C3jcvUo+qHbctaWRTe2sNje2yEhwSHwW7W51d6LmmzTW
KmZK3AdNzZXhkwrBpBKShiiMS4U45r8wBcH8Um3CJsZfazUDIamBGm1iRVxWnr3uPyakDXJT+1JA
yJ7YXLvTlJ4VQplZDjURb8x2D1cN7HDMLBlxG5B0KSmyLTEaubOxiWraQntZiXVd/f1kt4E/Jn2T
cFu2hKQQjOH9p6SDAXRWqlvoc0TTnXz3D+zf5QCETFlzlA8XIMtBLgCNBcofBwYcq71znnZTU+4r
6Qg15Jez5WpaeL1Zooq7GW8txksD9F97Oxv/tXcXddXI+JzO0mzObTHtVYw66QsUzyvmFwiRpoMZ
3oZ9IwgDe+/ulQTkBrwGDU0alpEbTM4BiZo0Z2StAyMBe5M58TilwiycRqqTKrUvtLKTt5waLeUs
E31fqryNF2lx4jKLuCWFPPJcPzqh/yYb35OBfZy/7UYAX9kqs+CnzNhxFkff5XDeHhz82OEY6Mju
swLFG3XFct3LAV95FDFxT4vWYII6l2yqBIPOLfjTJEAAtf7FguvQOpimyZDTqED4JsuUcZlS5uwW
ezzhYEV0s9fbm9Hhz1+aKoOaXdAbxZgIOu2fmKE/SMcZgCHJLxhSc6CjiKGh4q/5bkanvd+8V8Tw
XVj/sB0FVQ3bXi2UdvRzlr6F77jU2jsZkEcsvNrR43Scwjlxga4mowOm0GxHL0mg41kHAG7ZPuo9
9q0OhkhCQa41fJs/qZLPCISRVG1XFio4uFRkehHxs3hEyzIdkSGRA3PekgqRx8LhSK30WfzkfS05
5vgtDH+ZnQG+rtebaaIyl/jzbuuaBvWnpoTETDHptwjNp+K2mIH+DWuBCQnRaa281UTpeN9e9lYW
tyTFumsrebehDI6EOszz35oTBI4juVsCormWNHUV+E7EEJdChbPMrHAWPK6UoYGKxMX8ljAimtrp
gCCNOGjnk9N9+VoK9zYfI7Ub2ihDXh7l0wtaWmBCiyf7v7aj/V/p2MPUJNniLArLhdviLRvRc7yC
xDTlHNvuRi9jKYTNrIFS/nGej5BfF0+43mKWR8PFDHyGth3zcqameqHHATuDydbHE5QNUI5T/TmO
zlK4VxPjD+ZVScedlLc7Xkz0JDQilN7nTUpnFROmSfiPHnFGAk2yTugklobolbe2kaTQXv6y3qU7
cqmusO8W1KvC8VLKrAvtaHQU1H47QvnJdsR0Yxvg5EbNIG6EZbKt6IpK40jrs4XGkW0dvwF9IQpw
Zur3UQYl9fagiB3HIDgKjeCypyKEy80UfCwf8slbkflcwJQba7CChA2b0DQmpQqx9HINqa1p1Iwz
BFYktMGIgILFDjf1C85tur1wjKwIGkhl2ejvyeDFD0/9cTDvRQuTtm8EHVT2j1QQLTxSUc5H1cOB
1Rur2vj95ZMI+sIGN3Pkld076pltLftU9qiuct5/rLWpjsD6gdn63BbPBDObGT3FLPJBchK/SWnm
Wl2pU9rsdltH3to3wC7/IKNVauIHOKi0k652aLhFj6yP8E0Sz/03DEsHHkkIZ+/HF88iRhIUyq8Z
j95gmACaJiViFp9H5h6h9eQER5xchv3wiJ12g8bJdsPGodsR/U2G9MZWd8t9e3jUgnojCxMOJfj7
AtmJyrNgJiVBUeqZqZ5qpvlWqeI2V4+HOmCGmNF6Tl4Y7VOEAp9PJleDJBTXMRd+YknMkEo3HSnK
6ZerNKdWTZnHYHfbklscgt7ZPjSUPW6d+VW5vBm0aCp/unoBNk8hVP7pbjKKlx2mLr6tT0e28uvb
WlvNHq4HiylsmGT0Qp+sHTt03D/uBUpVMxk8qu083v9+7+cfX/V/2X8JFinPf2kYGr037vWszGUE
KvXLtGOGqkcztrV9uEYzO5c2s3NYYW4cQGxz4q8/pr2eft/nhDQzGeb1i6b5RwkRMzweC1OFBT/S
0gDgIVgh3ujpY0IMi2iY+aJolsAtknBIb4akMifSJEObNqZju3zBzzOqZvQOHYg+lDmHuL3MZF/0
gWvUR9aWQGXPOeQvCl74qmOvp15i50zm6xSp1DxPBlBv+Tueib6mSL58/vzVgfGgG+Yfr5Xa4eFe
oy1/DIomt77+C8pDaMJKlVVBAxl8YS80RcSPM5MM7suAclnz1TXMuX75smLldSgtXzd/uP6WlwXp
32yXdrOcdlk7Tu5niTvwmDd9ulSmSrWgSHqgokt8pZMUS6XtLy9MIz97kRGXrFGB4KLGZmIhXtsE
TYoWATNzg37aV7iNo8DJEMDnLD1Eeab6D92FfabN1aw3FpzVqz3ZZB4uZSRv+6Usg1bzYTG1QbgA
Mcs/k47as5ad1uLDmgjXQmBfGnknxS5KG1fJhncjkT9N9/pACpEALWcsmBt2WX1D5eJqZli1F72e
hJBgRvlVL+sSrpBCFvS51/sb+FxNfVT/Yyr4+Vqc9cXo2cRJBsbOYo2UmQrKPGKVYpxKAeGWzxwH
Ur8wxu/SJXSWFEU8rk4eOnnJohoVWEn1Nnllspd6GZbOeNlcvuzFvLcJBwuvEn5DPQ+/uL22bW4f
rKeVJJv348mYNLj5yZlf0nr5zOz8u85M7Yv97memMEpj3whf9hUVTZ4Sm1lSciWtGpJlvQzP9Uu7
XLrcdtP0z7yIoDRVLJLFGftAaXMi+ZhIurLXe0crBKxA0QHf+CFUAk/i4kTKQIo94IN25LfuYkrP
SviB3mEtaGu95BhGTfq/SRl0LbmMigPbPnSocM5k8FkjAPa1P38M4rMMM9RJEdsY6gIrSgAYwk7u
e/ZBUUF+iyIS2k5M5iiUjh7GvAaRUNXSQgyYuR48WryeLOaSifETBSKM83nKsGtjxQDl4IjytciI
NhQ6UAdSSYZPHW2TtDPB9Al6nwYvRXrO2CPlYnjOjIudmkcep5M55yw+EOeCGTBSSeIBHKoKeBKH
Sxy05VCqcEPw82C3C4Ivaqo66JIq8JjIbKFWtzKsX2BcK8pjV96nL+9THegPtYuDp8d4Vvt00xDl
qRJwmvIAYGUMaJeeXXllrO9kqAd3VRfPR7RZ/9IiuOEd7FtPDkhcjR5NrfAlZcjtY12d0zgDBAmO
JYsEi2knYiWoOhM1szyKzwbsseDrOeDit3a02lY9Us+H/r1hZhoeUFaeWt015+MSy/saNvHyYd6+
fJi3r7C0LvFFXMur/M5gTjefJZ86/AfAP9cJAFmN/9j+eov+XcJ/3N/8+gb/8Tk+jIEwjJlyakkO
NgcS/vvnp4/aArxg1MHGjvrZ2U3tnOJRs3Gy02g5IIJBgcS25naRTGMEsz3EiC0Yxk3T0dPBkzuv
Hr3owFONoAo3Ruf7EaPMaFEecQQgnUucRuvokRoDtQynRJGS8S6xEzpYfNDCJB4mikaI59x4NwLd
jASANIorr5rOe/ZNOtGdO3+XVBhXoY+ZRC/yxZ07PRNzwVB5gARGt3Aon3ZTlh1xW5GJ53MXrE5W
yHBiCA1MBPxFs7YLVwl6QlOo0ZDMRgcEbDgvHQbDr5qnyAoDMHEAi/OTnON6plfASBQOHRFrRKoz
QYYcDQhebgOP7Ox471iCTmhjDFwxoRu8aLcyjjwtz56/wji6YXz0+JnAavDEIp8sGNsS/YQQKp7d
PGjpIzjBQETW2wvcV0g4BQAXu6A6ZjlzcI7L7JGqwEgf046tUYWCaxtc9oQXjcB4NB0ing3SOSNV
fn78YoOneRozNYJGZ7raGq95fpjgPZKUYTaxKtm4XcltJR/ZbDsDlOSVTC9jOscVBz0kDOeop/SG
/mw0ERHOYPghIZkWQzphHk6OhWeJ3xZHggD/SWhJznSk6HmcmJz4hbl8XxMynFExWRqSOBQZQ4iy
SbnCPM2kymSrGz09xnTOgtfUJTfO+YmsD2tjcRZimjocaqYeMZZgyUQq9ZZbVN9rSnxnnndALHfh
lhfALuEeYrzLnTvMWoYie2hSkWAuYd8OtJdewOwDcZUA4U1KEocjvZnwF9slCiQad0f5DkxxP5Ye
SIKmJjvDfMZrgy9XagJxjJpV9X1My0gqUo5yW9YW7yOib5xkC/DoiECwVMqScXaWxJkZbCO74F1O
zhRNpHchfUDgF6Pov1/sPfohOk8mKNDG5htei/oIrmP/7Z7smI0o7AlSRG7BPCgFGeSKLmJ+H6ZU
hVCmweNCQgikN/OZXQmKluOFOrIWAnM2FF7A0wqfVluLdipijEmhjQSag6FFuWm11pbsJmFWwFtO
El2/Pl4HgAjkHdPyiOfaGGjhMliZs1OWtDLqtJc7gxiAF6MFwwT14GJyLQ44ERba2iQHeQsDNMjE
3UDL8VAuluJeamunsoDtXDcgia1YNY2lpxaEd54MQGPdQH+mtH0vbB1JWeJucZ/EBb0giiTzCJoZ
gNQ/T2hkSRJBwHRILuLMwGR1hHfIRZkFQRbrAp/G4wBExpxuB8zDsTcazR7Uwsvsd5LTa2qqKO6M
D03PMWaQXf9NqmnonMA3fohHsWDaQAAFw0v+N74PW9jPRizEQgyYvbimcY9C4x0TgkCP2H9LLfBf
XNiY/gyv5lF559WSazuCj/BKGRGtNqMDolq65mDbbUAtSgBOzDwmbm4HNM72L3FStqs82Oa9w69q
aMPLFN3tCtlr+xaQcuBkoSN779njgyd7P9gySr3ITDLZpXU1dL4h65GrMRtNc5aMMVYIarCGZPfa
08dR8+X3j6K/bG3dbTnMsZfoyDOqmDWRFE7vFA3yK8XMMFynhM3Fbgu215MdIRbxhIWjgPQqZWbD
CXQtBIS6Og7oef/JjvpWkTkFRU8TKDQw6Ja1JkaY2CBdIiXjpeRfLxJCAofR+ruUL7YcnBBM2kvU
a+1GzxR7WlJCPHXDNLVa4bDIm9U4EdNrXXQx7f+w0/xjlla/dFU0e5boxP14GcjkQ2U8g0QTfzxr
RhLfG8bcK/WrHPiuAbSujoWjEY6H19y5LER+Tbw7smJqqtTKD1qltrI0L6cxuq5KqiG6RB1ZfCLA
seWVNA2dXNKSv2ACb6rux4qXM3hAFRdRf68LT8Bp4npXPqdAECIBimbwnJDAop/MZs33SQ11S5bL
oYx0ABpI6AsM5vK871H8ho5qqBJaotEAE9gZ6I+Q9C88BmWW7HR5b1OZiUTPS2rGHJ1mCpqNzS7/
v95mo8vqW7P1V9MPcx+T8Jt4Sjh1wV8Bw34gTqxq4Yj9+HSF2F5M+0CV6oLy7vOGWris3N9I0/Qh
H5fw6GhVc3YrkJ2KWqG2kqv/QH8CSORV6t7Sd1etOOudBWvVne1gIs3ZsKz4rN/oihK0ch341a5S
iRa3eivGLoLaKrPeKBmCex4j/5r1K9GuV9l1SU0xtxSz4M0Tqy16U436oFnqVRNdXgeoVKq7dqJM
1YjrKg1a80p8FXaze7ee00fbwYbtORWZv1+yGfVHnO2uSMyKSjSXHyRG3WIeUrdylAsvGH+sE1/e
0TU4JGwDwbrk5cysRWyXS1L8kMmZcEeXLKisP0i91axKUrTnSgV0OOHNKY2aNiZCczyLpycXkkMW
ejFMSzDL2tEsZQNVrxMOFvE1GLWVdS81XP3ErTgzLfmMhkLDRTpMKnSckWdWO+8l+xyxY8kYhVqH
Z3xVmPbg38Xhwt4YBMzo4obJQ4Cu6wq6Y2k2xBiUK+AtKiwJDjXmTnRl/hDa3nNmbDX0UJVz6qRw
oSspRuMqzNBttvxGNvI58+3N3ZpiEeFUWsYrWUMnDDm31Fclq0ZPeVP+s2LYtHn1MKd4ny10pcTy
2rbP94+EclGdihkWVigK2tN2kFOgADSbLIBpf3HwgxA5IclgfKIzbKdWUxVME75LS716NLG8NODq
A8dCCgjEFHYDvCfpnCuOqrsYTH9uvucnuumHkvUoqXnqDOS1ai0x6lHzHE4ibQduaIDctS0MQWeQ
xKyP8yLLp0JT2XJryVQ77msxIbcIFJUDiIaWFvLKFIWDL6vKjemzfC7pTPD2kHIwi42LrFceSqAR
aPrz2UgyYFePLQYvkbyMwmfKYg8VtpfweEaPgR9Vb9+ZaYpHii/C7tZ0n/EMhNXs6QR2MTpeABpk
IRfncQZHtRUWoP2XMYygIc+ivf29x9JzAXq82bL+N7ix4UTuWvH3PQ4k6QYmL46mE6AvAgpRIX+d
ptNEubxE/HHSp2nH+BvxBKbRYKLX5iJjm7vW8dtyDGiYAdOSSsbU1WFjZjFsh4yJC1J2rpGkgH8Y
AiM8AeT4k5JP7m9b+cmdjl1b9sncv0DBazljq1DxcsGCrfvRnWhrc/uuz/sYKllWOtrnLi1VUKoE
sqo+QIkiWJQD/6+yFLVk/5VH+cT5dI9uKr+EFj7PT3u9b5vMDydHuyABm5az0I0gSmL8dmNoqreo
aK6MYc1gMTKituoDPibbg4f0soL0Hz8h3hK86rysOfbGz0gm6f+QSvVFczFt82S0fhuCX5a1NY4G
+cFzNAQ+m8/naPAXnUHQ1/kZwswHbshPBuAvvIyAoKnr8CiEqQzWoxA853N5FIKxMB6FsIOSscO9
utyzIJZknYUvRir/bH0Krh+13ghdWEEf2/4jWuuYzRpbWmY2hwYzOHPZg1gx87Ug4XLLmg6//EyM
HJFZ1tQJreq6yuIpC6u0vmB4SVCVyrSsb0hXX06vta9mrlzP5PYsNHlhMwJLrWYk1/CbDqti2Vju
y+pcVap7+5Pc87z+CHUttbHNp1y7xQ7uJedBnY/Brc+sif94DgT652WVyy95L+NEuKrjQIe7XO2p
psviNqV/9Uy47ZGNj1xq/fMbBDVlL5f3S2x2zYJZbp6xUS97ic366pjSC9P/F2WyaPFi0j+8zCSv
TIgMUFuKkxklFG4DEDhm3BfWfv9H+HElpqvhZXMS17m3Q0O0HHDzDgc2NvNTOECvaJb6T2qVnaLB
4dF8P3sfzYDuhIZXy6YsFTf1XVDOwvQrhPymXG+EDVIBPwBe0AHrfjLqTJJsDFQAOz8046NLxnBS
JtOVqJMfb+pRQxEY9wfJTCqzjXIOnMfzORCpBmbBgSq/KQ5cK37IRcYTEIGILXIOkg90mhoEG69D
YRyHFJQWubGxgx15fJwOu9F/CVcmSXqHQnBA42ANBdjfsGKxrOtL6hYH0xmuaCk0PnUruFI3XJdx
ZUXWO2i4ENEaVZFbDAiezcrI77/PcmDyreoFAIgLsNrMdPiqeN8I26Zw+WBv+W3FPpgDIiG6+43z
nLmILJz4rS5QNBMtG9v2mylI4mcAqpnoZnWNrTtvxj3jKhqvXUcZ3oorlVJe4gBbXiq14v4su01c
R9Yuw8yVQliCs4G8fjVmK8r1bmd96xfW/Paa71bLLv+WBvgf1Xj0R/A3sh5/e8vdWxf/ru6PK5jg
v+tKCv9q/PrN59M+5fyPR7T1cjo5zibX94xL+H+37m1uefkfO8z/uXPvJv/jc3xeA55KCvfhLdA2
kOxtBOuhccsEEuiXze5Wd7NxK5EIAr7Z3tzeatxCxi1iRPTFHjV3knS2cd0oKYazdGquBfMjRAdI
vTibw3JuuvwTQ/5JKt+C9IeJRfw1bt16beqsDNOkOLxluglAJErtSuSJntN1Sxq/NUhus7Dli7y3
2ULt9oQTqaEAvW7M5p0zsjnTDkp7xCNUhs+SOf4nzTuLeTrBP8/i4Swv8C9IUPwvjsDGIT1Fs29L
j9nsbu/QZYp36XhPZNup3AfSWbnROT+fM/u4cX6Fjn0Emr3f0Ed2psnZMQpQYUbcl6f0JgCSycve
Eh6ajuGw0RbklNJLEIJKcFyZv8XDoHPfuAU0lf5B83uSvJU/7tIzTX2g6uvfL48z3g2vxD6D6vVb
W1cYLlTZPEs6PDoYMHl3/hdGEo/BwnnTCRfPbDhOzON2GmuuD5h/PClJMZf1gOb/1Rv4Ez9l+d8d
0+YeZzST1/eMy/jfN7cq+X93v968kf+f47MhuvYffRnffD7yU97/zIqxcb3PwBb/+t695fu/kv+7
c//ezp+ie9fbjfrPf/j+r5//jEkF+jDR4Rn9xGTwS/j/d+7d3yrN/9c7X9/kf3+WD7K/vl9wrp9B
yIS1CyuIraNOJ8s7tDyOGJfTc1nJ4n5l3Z5r8Aj5i4KE2tEiU+QTigA8euEn04Dng3FpkicXTyat
Nt22YGLeXGsRBik6X6EQDyerAurmgazQHAOkuCUp8cS5bWXnM0cjuKyPPpyNEy1bKFzBNquI2/Iy
62zakDcYRXzMMDdka0licNQsErn1yKRv8Sbr9YKECvhrsN3AYev5nVvrpdTVps99fIKahzxfOydN
X+qjKsAg6mBjjBw27ifDk9xAQ9jf5aEBXCxwJVq+sbX9NScibPU2G+rJs+XNnRczFoCBBbEL8gbf
etXQA3/disD2En+mxCwZOt5fgZgvPc581ounm2fVuV7vbv7l/uGD6uXV3pqPuL7Z517nfF1yl/os
N1vR+0qcqeoN9+7IVoTuzYdLySOwavrCLtpLbsJn0MU+7cfFME37iynt3yFAQEti++bzYeWvCINh
cJY7jeviX8s+y/AE6/Wn/pfqtyV0QqXisvkGaz8I+8uWNCHSm20pn6ttS5RxKK2YQePx/qPn/4wO
nr7aj0zNu/+TmUF5cMXp+vK1EdNMHWVnL+AqMPkfnHKeCIkUzu6+iRkpDy4dRUEVCv1ZZ6VGRvt9
5lKyZrUEt1TWkLmtHB29jiXk5Ya44OY6CwrlXpul62sS0QDssoj9MMeUr9QcU68bfvFuJw8NAsYb
4/oLzej1wtGtv9hPWR00DMfESQ46hQGgEbMLlMuYThKPAs71CbzrkjC5sRF92+l4iSRSlROrrMdl
LUgf2jhNLlThqQlwyRbxwJ7eALbCTSwqRjFJkmmzlB5+RvpcWjS3Njdb1WWjy/o6lo1pyq4Pl1Cw
9uIpXd+q9lQXT13Ct0gsP+G70qX6KQ9ysi5ddpyk1UBxgGTUSTPVYTtMipRmXICiUX8nciv7J6QW
0NBGDdbsO2AO7Egpgm7yNj4z6+q6F2YpCZyXqL9qXYWB8KeamgJKb+euEblHG3G2SNor17Fmunpz
eU3rGCcSWSB9RUaWtPIysKKyLpZDucJFah4RnEaCO2PiL0npwJyu2Ch1mub9ux4+LfOQaXVcD/cQ
ITc9CdXM5S8iZV2aHHqRUj9+kemYWb4uGpVgtX1zx4tpNTYwXzK+Lnr+y/7L6MWPe0+fsc3bkPpJ
y05WNic9XLl/evbZ/uxzRdrgtBUpbw9Xkq4+cwWb3WGm3hnvCVqW51othuxUYQUT49c0QzZwJ+Ql
8pjIllCHtMxznz/78Z8i3k1zXEoJwzpI5udJgmRDIOpAZDNzlZg4QteNXiBDEDazlkhGBqBLsrlR
Hv7YygNT6QKgh6/P89lotcZwowHcaABX0ADiaLxICqbRWrG8bs796zj3jSVae/7HswTMfS7X5a+N
+o6uPPTphEK91s9/9JeI3Oa5YH1NuoN4tEzvAoy0eJ88zSBrR5vtqGEryO0//55ryPeid72/IvnH
OXvqgNXvPggovEjmkpRa5KheKjj23yEtcn3855oCP/pZHf/Zub+5tcPxH/rHva2vt/+0uXWfvr6J
/3yOz9L4DyoE6CqwHLdeOUOpwmF+ILWU4xweGYb+YrBdTPzo/8zZ2ZotXgkaCU8v6GVHi7Ozi6iB
YoxRmg2Q696IoECa7DxEasqRotgTBtwUh3m4CrGNAuGwiSwtXDyTNAD0UBIOmI9DtSVlIbaEb4kS
JA9PDCEnNo/IC1HGPiF2c4WauC9Oh8U3Qg/2ycyEnzvwY/58NeEYENcVmxz3ZXWJg7m5hDqt7v29
Hw0rnO/DxGqlY4lxX73emIst0eHHtKFIanNP5qPNgiCxFUTfC/SZw7LeZ57Rl3J6+CenBndHrrqb
f+1pcqGXVl9FzkouM4ZsYjIy0xl4pVIuidLnFrWp66/KYl6iXBuLQf/8iOjSKi2omFWp0kJfVqu0
SIt6u3122wxPG3e1auIRNyFC97kJEfIHdVFxLHAmH0f6Ogj1WdplOdWGccbFky9rypq9mvZMZ8Q5
s4o03xTd4GzwCojUfW4il1f65dMjl0yKOuNqREfzfB5PjlxaIAiLhfMdRM3DthRXE4aYKbvasqiJ
Y104bKSMLjP9kMRI3gLvwu2TCG2Bs+sYJYliXIWF1cY0T7BeouHJIjsVbi06YhaTmC0Vo0WBWmG6
KKTgeVRAA02hUg0WyIDNj/kZKI9VLu9syv2SoiJ1mMQT1zCc4cz+RQIhl240QKA70zRw4cBNtGz6
eBHPQAsrlFE9j6id9LsRpymzrhX9ukgWsK3AeMildpB1N8V7H8Ho3+r1ftr7R/+754//2f/un6/2
D464eVKuSOGiEcdbWC/iNJ9MvFLu5yf5JLFp6kJYDh76nGaB88t8ujNOCJ3HqEYgBbAz5WVCoxFz
IHXocJ5CdUNC8JtkppuYDvDy8cEDbc4PXiQ9VH743+TmLLnKWcKr3JLi0sOam93u/Xv3du7LYEom
Wfo+aqbR/2M3zeIb0odo0mDO10gzc0hBRs0ZpL/JrVWvpL0xSex130Y8kUvklglJyGxHHXMb9THN
mvwi3UmSBQWP/E+N5OSbrio7V8nMeolo3u/Pu9HlrBNrScc9XgkF11LznCZikQHkV7jqJdJfkjNH
z3JSxS+OWsr/DIQaO/0TZoyL52V+bHbAsAQ8P0l4Hw8uuKxJBpcK2Kfpb042AV0hDEOITxyXRXEy
6hlubo5/GB8PP2OwGIswC2UYhCQzFrIFeMdmgN8RbjU9zrUWgxRwmeeTUcl1JMXeC46EtWHVnU3J
LGwHomiQQHBPkmMp+FAUCynGkIjM4RInhTDoWbK2OZdCKMshHqM+ziTmqAw02qZHrFkiz//WbFP+
QibmYetfJ6zEsc3H0W6pq2Jp1PQ3rC/mWpDMZfG64+/QdFpDLH6SDLzUy8kXVSXv1fXhqh5cLzSC
UelmPHb9EnOu/1mPnkZ7YFyWt+qvDEVIU4hWpUN1RtkNSOxjD1MIZU83FFWIR9HojCix8UCYF88T
UYaYmbWuKd86kaxIFD8i3QmBXK1YVL7tjwNTC6BpTfFCniYX4iqIdkMvklsuN3HoB1gbvHIQnZiB
XXRjlBZDHHViiRzPEhTOmM3/0BHrj4K7MXeHdUhG74LCDnwO4IvDttRqoP9ogXVa4jcx7z9WzPsS
1+6yQPfat10rxo3XJSTbtQe8JZ165dr9o0e8VyDdTHKSzup/FtLt1ZOXz3/+2xMTm7sq0m0Zro2Z
tmFY8XdWbmvc7ObcvsGPrcSP3RzBv80RHBDvcdQ7NzVmpdhIOkq65Y78Zx7WHwVHuzmiP+GIpsX5
HehUkmM61zQO4aDLiNaBlDdqmpgBP4GtVOMxapl2tIIzjsfjOXviEDbByR9N0OIDU5AXdWBTLuYq
ZjyHf3DymJZstjEffR27b0yogg9Aet4QjEkxV5llHIgAou0Q/oeC7RCINZWPnb+3KQx9rUjVF8XH
ARonbg3xFMPnSyaqaUhGWnhADVyd/oDX2SBvvCjtVwUjg5hfitQjmYnPgv1Lyi0l3VNI/5a6brF3
mAfwB/rWp0l+iYEw55dx0L/0onZ+Kv7yON9gMe7VhBJtgXVvkPgJTS7vy2E8jvxxXY2OhNLsMxYj
ulzCdfZKeMwXAsNy9WBRdpw2MN7ojfjoJ+lZCu943uLpVCc4qnm84eR47/gB/zwtZ3D3cmWZbB4P
UVwLbJ8Rk20ViBqdxdkFx/q4fRfvKzT+CvdWEfrpTyHfTMFkGc/uchdUn4eyb4fQBAkXszfU6aIv
HetLj/pMFAboEMc0rW4rFT9fPX+196NGFGl77ij3pf4P+2F2op/S7+jIScdjG1bI5ycRgqkvnv/4
Y9842ySqGjW3cEOLh6g27ho1t/kKJ0A+TccOQqT8Qjea9u9b077xe/2OlO7/eFX6xu/1r1Gqg2fR
DCR0eI0CJZKFuadH4kLScUpACwFX4Ptv5Y5SjPUyr9f2Zr3iabr0mprudg89JbTmvfiry5VRUXbm
nGiRFieiZ+ACYfFxGCNUF0ONAK4plkKBiLPiOJk1Sr2oxvNUtcsSqySWoQ6jKIlngAqI9cFQhHf0
kh8Ag3rHQ/hBkGh+EQ4MsEN2eGzyRgctw2v0KF4XWeOppGbk27ZtegsZOlHMRlz/DbFCbN4F8zTl
wLlrRTX1E67SUIv5YnjaMcPNWikGx2hhtB5IVRQbzmd/Yr1ftPxC8GMKGcFNiwL/iEnT42gV39W2
lgAZBdDz8DLaB9pOXA0P4rlQ/dMAOWSqbm34CE8DCfE7BAgKw/nsVSOyKPIL5mWCXou014RU30VB
jWa51hqAsTJKR9p+WngLkHMVaJgw4fEAq9hbmDQogzw/RUlFzrpFHTqGl+AlORe4TJg1z+1LmP4X
6Zx3BSolMOg1tj9xVT28E53gU2qW3mhu5oSHN8asjMdSvEShLG3F2Y2k1kJKwhygWr7e64mo+mTw
jLtgx30bbTVaihcU642jioupdVzrvctVcV0x7EU2EkQe1jfzKMgZcTTrS/qX0QR9pLu56Wlo7cg2
LZgHq+Muw+3caMg3GvKNhnyjId9oyP8qDbl2JX9yHJjOwb+lQnIRG+wroJ+GpoMmPh5MWPXUstvw
MZu2NZnQHMbqpz5Poos4O6U2u1cbuO3KwJV4REwHPQBtz1O/BN9/7HF4kBbKACDqNJRDei0442wZ
ZlXMoJRlTmVwylixtjbG2js7JZlHyjxA+TZR4Nm4jBvjPB8NLpKG8RaaPFKzhiMu6dXWvACoUhIT
oG6hu1wzuuuEkFkCRvpc5jIPT37BXaZQFS51mgeWRMOfeE9pgpIt2pHaDiZkYd2ibnjpV4yOAgH/
T9C+KHWCF4T2CMUrU9WO5qKq2yGPBVYS/K0Nt/VZs/9XpyLffP4Fn/r8fy7Sem0kAJfxP3/99f0y
//Pmve2b/P/P8Vkn/9+a9ygYvMGV2Xc6KFzseKF7Uax8y6toAnC/z0yVJWQOp2KLcnuNk51Gqy0c
0Kv4A6JZOjIGrNSN5KalJGCZXEA7FrJSfzS5gHauQiedOVKARPm8JHW0mWo5Q8454YKDw6QNW1pY
Dk4sCYHwa4/y4QIHOA7R8yQG5RZi4B09KTTmtpiZkoW1BNPYwOCTrpYz5Mk8P7nAqTtKj485vUbj
hNwUz+8QLiF4yfIRqLYxmB2tmRmPg+TX/yCeA66ru5ztABW6S4wHlZrmv2OqA7zdDd/BDd/Bv09a
zb8138ENscCVfvl0YoFr4dhGsk0fkva3hkP/AXzJn56PVDlef1PP86e575a4je3vJffxb+87vvfv
5Duu6F7/Sv/xKk3q83iDf0u/be26+d1l9ESYhP/otB42ia+a22PPp8vZq/9zD67f43G0Vp7NzRl0
cwb9xukv/64nz+8moWNnxbnj409Iuf45Y+BPbRW/ZR69tjgk4fdjt6ONAqr7kf2X8wnJCc2mUcEz
4k5LhK8pUDCMvLpF2fUZm6b4lLM0YF5YLB1NkoJTRAyzkJdCssFJI93o73DCaksM7voNk0TKvM5L
zu3sQojO4JFVRc6h7GxjZNizbX9Z1kmWS2vU8loJKNSo9NPrqDeokmvDIcQaMuqwWPo1F37Vz9Xq
v9J1W9vbqP95U//1t/+U5r+YDa9/DVxt/sH/vbN5/6b+72f51My/jbJdD/v7ZfHfu9v3d+6X5v/e
ztc38d/P8kHEzxiMduJ7zJSaMTFqm8/J+KJD50iKwkDzarXdZBqdJTGDoiTYCohRmjHSiA7vHIrC
eVogOXeUZvHsojPJc86ZffXjwQaHbkVxfsKmfPKWtKjCcLezNmG/4sjkBVfpzebJWPQj5tlj/XjD
6jhkYyZDRNQkrVCiwNMThGq3Bf6UclgX9YFduV+NlzJ6nz2Rok5w2eKcnjY9uWh10RQ39ziBoUsH
NJ2sPf6mE+2x8gy0WD7QKPL5CZ3oOWkzQDidGNLB6Szp0GiDVBgV9FjdufuNF7KOoubOdoeZaP+x
fe/e1l+i6WIwoRfC5X+Otu7Lb/N43FLa+xlGfQRu22y8SKlxmj9tikO8NDaj/MwwIl9wfvUgiU7S
0Qiqk5mwCzfcG8dpMhlpMF6bUoSSoI5oaSyKdDDBC9A4M9E+O2IMEyMnQWIK6B4ypy66ZpyycIBk
lbHGF0/nCwyLvybosgHN9RmmWoo6J6OedkiC7WOOcKfM60it7Gx2CmDNRTEl/RgBM0c+q08GaKpQ
7AKZUCe0cDoTzoWQ/lBnhnQ1CjlHR/IVScWjlnmLZ3kkwViy8LJxB+TCPD2CQWNKS4wnacYFtGz8
yRB4ejannZP6eFZ+DclNf/LT3iMpyIbvXxz80Oblo3+AYjKZHJffR1syGjEPBc8LdUJyFKjlRRaW
CqNNMGBMP+bTWz3+yuFNEJ/li+MJ3gM0dWpEwKo4xjZr8nQPeH+rcbCRmx6RpZEWulMNc6a0OZkA
REu/HO1Rr74nkyMZHTH15tuLKjmnjFOAq+ROlPpG7zgkaTZm+m/O0i+8x2k7soCNAs9Ciu7D7Iyz
FLbOG+ryPJ/Zyb5z5yeuutbmemvCj1yShYqrTKYnyRlN8YR2knSke+dO9OokCbbQVwXPNxP5FeZ1
dGFaDgLdbVxWzS2FwWKuTWFMlaQa93zFvK6dUTqTMQO1sclPKebAYEIgZx3mBTQ13fyZhlidIQxr
bCfbV/azthmZGM9GUijdYG3IksIX2P5uNaez6A716w4COQUJhI4BI4y8AeLdUiCCyCIJLOt2Ws22
dGAcf0SAocwFaZszqbt0RqZ1nEfCTaA157UpbAzdCTreZgy60T5+c0ayHAhD9JcEAzLNvbczmFhq
BF4CuZZ2N9fnE9JuSVGRiRzTJaDUHTqUhzbElbZk7eD9BpwiJ4OZZ8omezYlqZ8ClCvvhvgtyZGM
ptEUXom8fjfZlQyaXNRxzM8RSVtAonrXnNP6KKToXxEtpi0z0mrd0z7gcvYsrwTLjI4U2Vdzktqc
92Tkgjs0Y4A+utrSgb+aWVTA5odoC2TPPM97Qp8OvBGkvwry6QKmsy5xzP4d5Mff8RaOOwwLV9+F
NzvkY9Mgo6LoSHyyEC8v4otJHo+ONo70bLEaTw9Rx+ML5rCSNMKjlpnJ2EgeWwPRnOgYD3ug47F0
okJKI9Er6QoqG7NV+Bhmu4QMmE1kecQjbtiMYyZTwNyTDkLbWNScbJTQshth+TNNPIsxmhqhHraz
a0ZTgdW0SMBWksM/AxQcztZRcgwcGkq/UZt2XTcZ7aYChWRnMo15Awxo5x6neKonalsB3QLTQ5De
ZPe/iJxyJUkFJXNa2U9PX/301cgSpzDm6uR0dNzrPaH/Cjzr5CwG6OoJ/U87+ikeKqQLqoxWtHxe
vMzGijZjbJCAfuSbt6w59UfxJDmlZvbN8jlIhjPoAy94Ff2QXGi7/5vMctJY6NL/V/7VjvQfz7PH
pL98UGgYy4Vejwms6eKXSbGYUHP7Ykwx1wcupUVqSCH2/tb/cf+Zo4XYoh66n1/8/N0P+/8Mr9jZ
fiDlDGizih7FNQxU/jEicioLuhfuC1EQaSd1vSfQ4tt/9qrPsaLwOe7ZdJf2s/bJKojXenJ0gK1I
EzLF6WuzFc1p0rYRr7hQ2QcdS/IXKphFukIKnvKz/bc62H/5y/7L9d+KO/KEhOI567q+ckjSqUtq
YxGNQfhBBwdrGSTGkdJ6mpyDL5zek3aNZEdzUyZnU44sT2UszkjXeOAf6fTt8LQwuj8L0XY0XMxQ
esrmWmakemt/urfkFb/7+dEP+6/6B/uPDujt7t/FytjUN3l1wmOMHV3wihYakQR06nT3cTqG3IfD
kiZwgAdIpuYokYxfD/m5QVNK2xD+0beiBEaNjOZQet/oFPMLLpNhEa840A6e7HWQftw1uwTsYlK/
gjaLZKFilwJqO4VHszjHyTliQmNRBovC5GXTYTpJYkmJ+fK1dLH5aMKVyINN2DrkFVDMZwsy3g5Y
AX8KqZjOL9R7Oy1OexYe2UYMFMfokmupreOMx8KLhTb94MhtaupQkHcQ1c5D7KSOABIdimgdLGIU
lfGIAxvBoTfovNl631h6qetficH8Mtyi3zt6ShW7qAN4CX4RHxkNbkVRU7cqQzqLz5vBdNSNY01D
Hxgqiw3alw3RzPLz/iJL3/I24FawHaQR81u04W8YbUQVij4JJunKbbs0nPzqU6eDX+Sp7mH8i0oS
g7QDcjnC4SSzS2OJP76Vvx6GeAP6QX/3loI/vtS1lsUIsAEYa60GWCiQraSejecnrq7lsLJurHoM
bf19zZXB+1Z/vq3CZ573BzTw8EYEoNhjJAvs8h1uXXHA2FwcvjT0ObPAzNhp4I9OicoKQ/Ovu11z
ZcteaqgHHudnqDhrNBMVYUfeDB9FTQG2Yxgm8SBRwwCB44Llo0g7pz+2VFDJyLEGGjuaN5XrwN4j
GSKGlspqOzdj7DW6icTbG3oJ+CqKuOuvOw3eYvk56eRWGn+noUlvEboTTC/RZlZd4q3Z9q0/0KrV
YVy6at3oVH9zw/LHW844wKU+lV1/BZ/eTeNRxQoszhbj8YRT+Ni55XRwbsS661BThd1I1hRgfV9c
RwVrjQXTOdB+YHPNeKZa5RM3PGLFWvIsKO/kLMnP+mWJC+mte+FqdOfyqgfgEDCzcRuWklvWZZ32
sMRSgxmD8mNmrHK9O8noMpoor+PVycSzu3Xi09zv7u52l90Pd21w17JjU16Y/+vrH2JpfIvz0oeI
p8eyjKSKUfTFbuVdS8BrAVlzhNs3Wnq9V7NFxsZ5BRHtj2owDHZ8veGrqhrLtw4+QYPVseOXCyfI
61/t3pNbgjnxbnl+2lSdI3hym7v5oeV0EGywFzOySYY4AS48K0ayqtUQYlerbFPMalvyxgJnoJ4X
rKZnSTJiZXmYlB0lyr/YNG69OpdHSwwG5u0putWtah0bOuvy1F5Utn/tqrPmXGUn8ibVhalSGCGz
eTNVLZpWZ6hWt6OqolbfLcHQ8YDslvvW60m4QuZ0lo2bbOh78liHY9cZ8ZpKdFva9C4tL9c7ci+y
fipiXq3B3VrVM4A0Yj37quVtMyRdOhPb0e3SypKmtIX6AXFz5YO0lk3NksXr0Yl6wrX8KCygR7TS
FmfqnrJLsG7BsQYlB0Rh+bSgO7VtY+yEe/Zc7FzjwE6N68+SJTBrLittqNGFMwjeNPZv26bUndaN
niMQx44x0MyCXYFZCGx1ryiZFPA8AoF0EfoWg8a4GpeYvnOlSiAxl0kcUcJe7Cbzc/RPQBVlGvE8
t5y9r35bkpJMBUXaZnRUdSH6fg3bVNW/QWPeOLsktNDAuuCOHeczN+YnF+qD9SqlQe3y3dg0EdZZ
Gb9J1CW9IP05myfK/W1OHu53U2JLK9VNNeJ4IfwAH2x48rp767fonYrSZu8Ud4YgibuyGbpQ6NOk
D/XwLM6wwb3mvQZkhfZ1gfaxQENGBmnd2/dhIpac0brjwrM+vNB1IPz+ZT5Jej3ZcR6/gn/IY95+
4cKj5Y1nneT128NsC9tKk7eaDdSIK0ndSOn4hJYRZ9J4Pq5C42HWlWXbojV9pC8l6/ioZahKeFDZ
m+vt+y4iuL5D3LZkI0hFGd+HnhWLQUEicjGXl09npTOO2nabTrzpUzl9NTjAqxe+DwlgFCpvIH0M
rRqHyDjInTqZYuMxiTrXO6FzHTGaI7NvRTmeJDHEHRjVgl1S2ehNT3jTznFa2dIjsgzytUL+diVa
4TP0eMeqfB3qhHY3Pixtx3XONHMtK83wCjERkPsNomUIdz7kHkJDr9W2KuI5A1XBhLYYNLdabRtu
1+f+Odoqpyb6JIfeMVq2lIPNGRyv1Z/X3bt6sT/u3WX7GR/70uFPpYxJ0sDZX0tCtc+jnPzavO2o
FssPZNhGNReSB540uZp6pwM65E7Dr8u1+rQfX1Ara2r7Luheq+6Tlsyjqst8+ai1Shqzs2s9D7hY
tsLeBu22TtFQxZn3uvhpZjkLH1uTVA8I2uStipaBsqBJtgCrfDWkIH7pjzx2VxvIlU3r2a/+Mfpx
1vGq1ldYx+XYyGXWceX6q1vHtaf67840Lr/o9ZrGbgyuwy52rX1Wo9iTh7UW8YHuaBLJPT0P2S9l
jgdjFZt4dklB4TaWKildmkpMgQiPN6IrjertEg03FYvhkI4/WAwBksiD/QDeBfgE05+WVROlPdPq
Baem8Ga7gpZSUJADMIXAIwNS4eLmIr/yNJtLXoKRVUisQFyOQTgMHCmB9kQBbEgJE42eijs6tmhN
Ewbmip6NrjHRAx1OztBLtBCnetTY/rigpHb4e63ZeuiZ8utoGdenRSzRIOoM8XqlwPXD2wKXHeMr
zm+VG7SJgjriJp6F/648gGv3ltq2HbsLdN6buqgBg+J/jsr6u40pj3OuIH70/PSIrNW/KQirZHtU
tHDQsDzgprmhI3FMYUflyOcRRToEEnqeMGY6RLjE7BO1iNQgz5yqbbE7Fmjm7W66Ww7d0PaoHr1X
dnitPpWdy0uvE5eXGr11D/wsrqz6R7v3rZoVeL2qs6vsIapvF3P13SL1LM9OOOGicy2fbkFhmaZq
cFi0HB8JZSYJOrU2zcIILC5dfM4muH1lQ2uN+FqNsMNX3qxXdbCryD5zbeg59EyektxyXW5HZf2q
5E50q6O+i+U1UW4tuJC60q6Ir6VuopUDe4mbyN27xE1UifvZvbaOmyho/hI3UdUzdMn4i6tHBt3T
jsrIlUekgpGxQFbJGd+iI+C7iKSNto02JDMH4I2KCzJWwL+uuP8iBtBMHJ44TI+OZ/EZd4Rf5rG5
8cizWFagZ+z13uzgZ84FDyPUfBc9Xb/fuu8EpZXF5YlmpNY2qenBc7z2toeV3wSzsdSVJxPVNxL+
Nwmj92eYXJ4vVXiqr4ZVeAJz/QlDFk30XAA+TL8cdrUcSYaHdjhLpxAazMeMk7A/jKfxkCRA8/5d
Ey22F3Y50DvyFfrK/lh5dWCeBb2hOcIQV7FA1qrZHq6+AC1gddgrtu7XNFF/xckpAATwp3FhrX6a
HefN268dPODNFtrHokQSrHvHw7bwX2n3vWxuA0jY2VY/RGpxG9GTHx5/D/tyyoUWfGzCOh2h11je
ER2mz9IRjAjGc/mQ4Nearmzd/y3GZHlXzMR/UldUUtadJFUBUzr5WJjpGin58VmembHyTj1PlaqI
qLrWdeLrWjevX2n9g4WnlQyO2Agm6wuKBuWvWCoN8nziiSMMNs5ALubzjTO4UhhamxaH4vWfr36/
G8Wv08Po/0YD+p8Hnr0ijVFrVlXECcJtLoNsQHSDN0Nmnh1SvppahlB0FXHtgxONN6j824dqL5bp
PJf3wnOsXLULX74eHo+bYNegs/QsF8ZcsyoYEbqYgqrkjq7aL18L7452THyOfZsA0Odyhn0uZ8hB
BY2z9pmWAAYxH36tku5kdEVASwOdV+kiPCjroOHBp7m3jZI6RZoqMOn9rzc3+5vyf6T/av/NRarV
74Y4AKu0ctw/GEPfFeFdpnqZ8dXLfeUiVuah6jveLVliD2ouMn5pe3HX2A3LH172CYSv4LXNiSa2
YeMQX9VY+U101LQh+SsQF91qYMnvePiS0tXwfiNVjQ9cx07sNCbLkCc0/K55VBReD7skE7vsj/fe
33xZrYxVvptkXvVu/dJupbrNIbG5fhCb66cgZ5Wkz74G+piSiqykYFuQ8lyKSlaikUE2Wzki6Te0
JDgZNRGSPKWxN3FXDkTw4A7gD1yMTzjtJmxLMAemuAJu8+KNzVZNxJHdpF4bdfACiWl2P14sBLRR
8u26kuEjBIP/Oq+83DtgMbxocJvTMCfsYmho+oHxSPGM/Y8pEaxtSYrVYqoR4iZnEo5yD/Ag2VnA
kIjRbejFEcgJh8/2abXA4Qyvka18tJ7RbXMNVxjeZFxtvr27HQaCzO8fKtvW7LpLRId0VwWtoWJd
vQ+Ft9T1lDdeX0EJfeBuCvgssDe5vK/doeUd+bdFPBsVLrMtKib5dJrCmc3j0RNyduH8FKf71BZX
8xvSfPERTzK7DWNv83IafTf6LtWEM+TBsKhlzKwB4JgNiWWCjezqh6gjtIV9ygXp0AkaQEEZfMIe
G2iPFKLzCSdvP1777PVuGqy/L9c6byFkgzRN8elrDwP8GGakGw6dnl59uodf59KDuh+vd1RTt+hZ
wgiVz21MSledGQtIfstvsmQv9QdXOZWDF6o7lNfabsrEWJz26biT7Pk+AgB9JuHqq8oI9a2iB7Ig
W2chzlI6msrLTwoZrHM7X3mdeqPs9WUK1+oVqDESg2uz6EIr7/llJRWYYX9nXFBHEuJGrdo1WbMa
+Z3X1BmvIJnlzW+H+m9lnXyOkjw1/D+TdHBdzD/yWc3/s7m1VeH/ubtNP9/w/3yGj8//o/R1Ltbm
096w4gVXMxfWMgw4rxxHgl/GpBOPs7wALQq1Ml3MpjmSKJE/DjwvlOeCmQnoYG7GQj5AKuDarENK
mWO4NbhrzYG0o3wPG6OE/zc6Tt8mow7nBE/j0SiRl4CODeg9Kwic79q1NVSkEtKRkA/FLgeeX7PF
fA+FJXyIM1uhNYQPM146lygrN6UFyoyu88DnlwAVEQABk3xMY1bkQonA5DyLjP6No0LpEAzOESBf
U1yNjt+9bDTLU0C0hSBgeKHIgK446OGl4GT1B/ZPHgf3pz0W3Vda+tf/ApOiee1cIWV1/vu/enXf
fC771Mh/ntPrPAEuk//b98r8f3fv3b+R/5/lwxWQSBDpRt4XEeEih4+TwYIUIP5eA4ccyfQ3uuqj
X77mRpqNEicSTIVROmKtXIhWm1LqMUQycclIV1YL9MOtRksUZAeSaYePYhnqmFQAhhmAZqTAfxRQ
0BSpZRt7yX+WGjIqoOVpA9uJsnfh3JC63CzBm6hy/Y7+o/XcbcPqAHiV5z+CajZ6R6/71hBSfCg9
UM8nTujgN4ua8vLsNXMV2FlK89iQ1O/kxx0WySTnQVM2c2/1iM/q2kHiJkC1IwRnmlPKsRZzt0U2
1t7KVSXpocnbk3iBk+iBVRGM32uWUL8T294juWPf3GADxZx5rOCxVw8ZBQEOlxl/0+uZX8KT5OHN
SfJbfWrkv57613cCXFL/cWt7c6vM/7l5//6N/P8cH6iUQpLOVDxFcgYuR+HmKeWQQSFVsbMcdMI6
qtGwhXZGBFaTKchnya8LjpXBd0SmtyTgQfG3jA1yOSiltD6iYYVLi2IBH+ZowdmAM4Bi8BR09dHj
ZxFHp6nRt+xJHM7yojC1d7klp5wXrS77n8W+kRz5qGneCazoo+SoxSRvKacuSvxAXovbCl6NORiT
yaRgEnhUzIBf+avCyM0HAU2aATZrKUlGzRkXJXA0KSIEIuU54XhuudS59jIKdpkex1JXIHr16IVv
YliK1IODJxgerm+pNI0t5yrBXIAGzllze5EeFcL2hjwUum5ClpznLB1pJU2DdNYpdU9N5cW0vrHM
M/gN2Bwh+ymdTMBAQP/1VlxsFpkeNTi54YlxVib9f6y+AYNXe1Z5sAc21zdktiiTOI0VQiv4LOU1
urH38r+5NR68Lr2sdALcsYvZcTxkcHccHbFDmxG1R45fswZCzo2lcxvUUdj4CGT4s/gcs+IbhDxe
STxTb7McnyP0M9YFOlFUbTDHQkG3KIx7q/BeT1sXs7EVsZ9MyUyZcjFiQj5Xh3OY00vIDuj1vns1
S5Kf4mmlTuc7U3agHT0VXMIHjzcLPKeogo5BzcZ2vs5oiQ1AlWU1E+wPj25RKlynwnSlmll1YEG9
hUAOcx+mNtPYUGEdvNr78cf+q6c/7T//+VUvMh0lNaKuVMLWZks7/h1n9uRCh3jGdJ++MqXyit8B
SQgsikal2jzjeCroZXDog2ySOWPOYnAzgg8R9fjiEW1drtAKODRyjklofsXRoiFMec4wSiT74Sw5
y2mUxrP8HJRm8oI/7f2j/93P33+//3L/saMyQ8HCBwHQ7qWc0d9xV6FIiQoO9rC+Aat7CFb4BOhN
epGZ9G/xU/TqofycT0a0g/v0hn2a1CHtLqlg8q3O/0ObioRHLXm2QkOZ3WopwVPgGS/1djOMhVX6
rMxZ4VXVrjPyzkXMfJ87hp1eKZmBmwY9pR0l0n4UHTV1KbdpkSZnrSOXhMKrmL+Fo9a25CCYaVbS
ytvaLy1O3ASIBAvkDKteqrlj90wcODrlbvEZS8uEN1IsSSTsGaO95GJiHbtCZeG2Aqi0tOSAL22z
R2U98Hv0olc8R78kQzeB+HD2g+zobwUDE0xSaQIRCdLUe31zmDF0KiVj2jln8GyNFiAvxb/0/J/T
ULrUeq8lGSrEyM6mc58I45wr2Bfzlj1y5JRiASmZC+W2lInvPM1G4D/VPkqAknMLZwtL12dlEZ8x
5Za8qs4jm1OMM4PPwpgE8uyMOeyyvJNPu8Htmg/C2M4S6VuQril5q7LcNUnt4W4gCqrjzgAoHovF
jP6nIGlG8y0D47NyQrw4wfMgSuflluQ8xubGCHX46NvgbCy0KIea5UemeSjCl6T+49ziMkDN25MY
NXm5FEn4WrTqUF+JVxNUntpCoMHqQ1NLioUGLc8SlH+VR9cUMf0gFBH1Da2YoepMhX+5f4XvKbsv
lCWlcNgZk/xiRe7WPprZJd2ochPl8TRvXd2j1awkelJ3uihOmtqZylCGe/zPu9FW3UrlS8vylvpV
XsGIY9EWvqhMMSSza7duXvh9a5+j6LB+PmPoQVNPJhq7/NwruPfBdZzfuyz9X2Hjs+efD3TnMGKR
i8Peqi8Q7FB2jDFimjgKlJAjR0sdaoh1ml4op62a6eXtenjOpUNeiS4Dk4HwYvM9//4+khEjPZ3s
esAxHoaKk5esYM70x8lxTOYTv/SS850h+XzV0vNdV7Jr/hOBkjoXRT/N+tynPthf+qT4JmAvtV9X
QuKu1lbwMpWd5oHX6HKzeVGNKW602lKoi/55eOktW3TLwN0yWOOWbbpl6G4Z2lvqAQJy5hd9QN/y
Yx0OOf/7JGvSCQPisEignVbRop82JPb9WF59e5vUUE10aK3/oivvpZ315WbEHHwwB4XZqmeUoSL6
cottsS+34S8QbQv/yJJonJeBHJdOKL8Nd+uwBGzRbEunzpAUnyHh96KnmhUbM0CVCGR9mQLwseNY
P/ssKWjys8lFny0pqcgpdeL6stOXznmvtKX5qZcuhGqvyxP9RfMLvsgJshYGWm1PiFeLxgGHoVwT
XSQWg/J5IA43nxWfGv8vC5XPF//b+pr+fyX+t7N14//9HB/4ipjlXaEdrAFAb+EShFIvqSm+G3zr
FS3IoiO/Uph4fqFPTQ1Zop+y3epG+3CMioUCvAODMdrG/FLYBnudtIoUZLvQzoNKPUIVQ/qT8Rwm
FAf/SKGemErZJVuMIBHumaSIhumUrJg5qbuFNI03OF5M8IdkGhVWn2OeLHoXUlDmF64cCapVbQDr
Yere4JWb0it45GajjWnsOkcS0TfH9CHq2Y5hB7zhIjoOhy1xSNzsHLPfi4OKXayAnJCuziVBom+k
BpSxmnIpw4DqHlFzUXCBDRqrVCpUiI93f+8xSocMS+UbvKojFXeGl4avzl1Xk6RrvbPqT1ZSS/Wp
0Si9SSZgF7M4GjgCBPIjnuMNa+kP8lGKQ1/8+exYQUWlZJQypQiXBGJ2NND65OrUF/8yvUReWKZ7
rkWhcQSbjC7xA3xzhpgwRw/a3MiKyIEfNWgLdvmcV6ZA+ZxnU92uMFoBKre1Q9gVXOfNF/843Nfs
i56kHGMWp4Qifdh7oXMqSi+zsDFdYRCTCOMRgAilmZ1xbUesSoZqqydE6kGpf9aSXDO3CZe1mix3
Hj+Ji5ODZG6KYZzQ1o63N6f55GKL5HivJ3pITLoU/XsvAcbxh+TiaYaKQRom14D4Px6dxI9w8wu9
uR394xlWUPvW1WpteFe6Qna9IG9PvcEvJjEW1luQpMcjOMa2ZGY0+oEQ9Z8jSdeMBum4A8OWtwht
UNnBxl/7hHbT/stS2Y4H+iO2Wr+27odW5Hj+87NX5bu/8XztxzH4x2l6JAZxko5PONKiu51BDijp
GsM/LZ2HD1vmeGJodpj73KwYOOgC37dlAqQle5ZiLE1eC5nXaceuxw2zjlisDC4iRsnRopDyDXyI
MNJ/4+mLIhmaAXq5/+LHvX/2//702ePnfzflK9SfzQyklgrm3NQaIXE6zYt5xz8SoEPya5vOhYJP
icISEsOglIAo4OJPthLdDFE20H7lMo2d83xGQhFyXIR2tGHk0gYt50V2ql3ho0WG1mCNmT2bd9zA
UJub2keuLonUIDjgpE20dEivffv19r377ejeFllEW5vbd+m/9zbJNsFw0L/v73yDctC1BALtSIE4
L2KyQOLJ/q+0/n/1ATl8RLzC0pW99xjn965xqr9QCAstP/niETKH6M9t/V1+3HGcY+X2DPfW4pvm
gObxm1WMW4LyGZScO5soT/z8tGlbpt1JnSw59LeqV2nnSxduVy/klypdtlPTXrWxPq5aRfhVjShI
6u40HZ4ato+pkSv9Caq887z7w8Rf+HxJSgK9GwV3kuzxJYeYSrqebC/Uoer+HubTFBaY+4ZOqFHz
/e3Be5qJh7v6MO/3/LSfl1+4AmEKRonhTNqTLvytzZZ9rnPQNTfppT3JiGKP3vt4I2kZj36K36Zn
tIjjqUQLoDVaBjENleguRISE9SDLeEW9MjmR4pkSUfrOH7eP7q3p4XM68h0nh0L7Ow+NqjnTzIHO
Q/mlxeolKWokLAYTUhQSUy1C4pkk3g2tTsjvYeLNpHV2jP7MnAmBNies/1af/qoQjU4r+JFaAOYZ
qyW2UfCPGu1AxLaMzCStg5tByJWjRnMubZQWAtJm7cQ89IhkMTARWtpdHL2siHC1dtW0N0o3KZBC
bgr1lxbsh+kMyZ500nPZO07Y4nKjhZKbg9j5HDVBp6hhjsoIuak6D3qOCNjnMhdUCEfRRSBqf69G
1+Cfy5wm+I5d4kHg7JbuAPNtH8evjZTSFQ8Nuwi+VgVJv3c8S7X980KnsJVKbAN13lbOquG3IulR
eS3x5XDKLTKw4kLpP6SwReB2qwnLSrt1RAaSxBswGVTHqhTGrY5YGKCtDFklzBuEcDFMWOpItxK/
eRjf5MESBbLOGcZUE4Z+ZPuux7NouBRpBSzjtgSDRfmGrfu1fJZmj9WVHcHnjnTRoBU8bsYKVfS+
qEFFdKRC7shUATEmtJficG5M+aSt+pBHhM4pk5AOofLUQ/Uc0Sjfv/dM5JCBSySAH1bmx/ShLfec
ttD26ATLxJyINi++eViKN7sIlOnF7i5mstf7ae8f6zJzlvGmSwk67TOqzy2RPwRdkphY0JIl/PJV
AO8c+bMZCQnptv76oLIc7bFfzwCkTwgPJO/N7O0S3XPzAXObNLS6K6ucQLebQT/53q37raVLd1Vb
2lLt1cjk+d+k/qXa0WY5SCoHmpkmu+V1QsqZrnbR6h1hjEx+Dr9T66KGZToT67P8fX16t/mcFWNa
8fZtq7fjE8u2OKz++iH8qpRBekaaClID3/ffR6V176G+scIqS0z4fWsWl2d80lJ1A6ir1Y0vtVC3
ai6TcMtusw8KaWfp8orke5yo5GMWfCvZouYSeQWfi5YPtm14KwNIVh+ybnB76meEknKk6uKROu+6
tp3vHURMYlOBy+VB1Y8ikP3JqBw+ZgVKnT1qUa9n4rcjj8ze5NqHTLlGGTR3wyods7soZcgtfYl8
dti0rj/LQb6Xw3hdf2hRZeMNhvfAuuJ2jK9JQZ6JuuXSMYJ8xg0mWHP/pBG10T9pMPc150mT8Uze
0aMHTKt0wuB2FW7f+k6X66N9dqcKH1xCUm12BR5PioX34MMuDVNfdDFLe7NKpN3mNrwWSOl44L/i
F8bOwSQj493fabqlr+d1fbwP6XYWmFLW80pP86A9fw6dQjQnnFBTkYlLOygJPCUgyxIqfKV6SjJ/
ZPQMWXdAKs/78AlHlX/mr3dSaabQtZ5UbnH8y08qNq4Ze8Z+OOHlVvlViADk8fUSpgyE3W+DCcCT
kUSDxvFsEI+TDWVp0fYKReMiq1Zt1ORNOgyoZDzoIslKTjAwNXJDVKGL9LslFoK/ykwJyXkfC33J
fuGhc6umHb0/ex+d4TLbXpmerLLldmVb6pPKl/NTaJHT+mu+vz2ko7OyFdlNZG72t5FT44wc9TTd
axOjnga7G3kOO+N4tL14vXlY1qeZrWbCg0Dqa1kGv3a3bh223eu83j48FJUXB34gUgNV3rb+sDIU
1/L24AwPjXBdBsGXbnxKUGn7Oq7T3W7tCxxCYXuTDH0D26vd8a8OR998PvOnNv8PYu4aASCX5H9v
37t7r4z/+Hpn5wb/8Tk+nP+HrODOhAvCBzXsgQVxiI95POZQNZmQc5DodOiXjjF3ONKshQaZWQ8+
elvgjK22aqnCViRFBgRJzIVruejPFxayj5AdbBf2d+1sdgrkPI1sYQjB3aKr7LNGiKMQlrc3LiSf
nJu6IoilqwOZrSKyahpZft4wIBTHugHu0CmZV8vi3+/grPwpnraN17IUq/Yi0DaMoxHRH/b3X/Rt
eFADoiYk7JUuN7/tbJZTfzDiHGq1tQ6M+9Rm9hj3c8AY+9DzRFdbuXr+TvDcS922a9Rwx2dJHXev
Ldibxuo9QibHEY5rk5fBdjCnknAOA38NBoKQGiB1BjmWl8nsT7tJt4RzUjz3dJZDvWw9iI64LBo/
M+UsSWdL6+ZBDMflxauh7o8xV6xjQqhqsg5TAJbJf6uDVgKKBw5JgWIvL0EgJLzQfPv5ZNSs1BHg
wioZEnV2Pc2RvzEXd/NZ36LB3Z18jVGD72CHlxaBe6qfnyR1gfpe7fIatt4kzPKxmqyRBWRxhA2V
K8rc0b5H3+4Gm7BKLhyA4cv75CNw8P9qIb/iUzr/H8WzcU4q4tnkGp9xyfm/+fX9cv7/3e2dG/6X
z/J5DbAimcqHtzIc0rtRw18PjVtIv5AM28Zmd6u72biVjFLNuW1sb25vNW7BsZsxmKSxN8Vh3NnG
daNESOD12kdVYjGfUsziTi0pjC2sRYb6IsuSiUUcNW7dem15rkjHOLz1dvveva2/dEbxJEFBhneR
1+3tRpt0AIgCCf01CmY61KIMReOQtmgZwKavS29xcjo61r+2G7foSNj2fjuLh+43lPjpM31aqQOb
3fvVLoz4ubhHLvmmcUuZxsu3b5VvFnQQ32+Ze+RCHpc3nXBsAGFFLoFeUpr/0v7vwvsxzuif17jG
Ltv/m1sV/qftezf6/2f5bMyB85n/no+om89v+Cntf87P27jmZ/AZf+/e8v2/Wd7/O3d37v8punfN
/aj9/Ifv/9r553oUKEdxPU6gS/J/tu9vl/0/9zfv3uh/n+XDJJ6yAvpCxaYsSO+8uGoZttY2sEqF
3YcNeL6Pdz7hs60FEf4l9MjtEgF1bctiX5uAHBtljJeWVEkglBcTv64KUy6zz9yuaOuwvzKNOyj5
QLZzks+QqsJk7sDax9OJrZlwKSP2Fauo+CXyLEd1iYt6CJS4rZpyWc2VsHqILRgihZfgJ6mrEnIp
KbdfgoXLHiuPtvuuct2qcir9ZeVUSmMSVFKp1Ch3BViYAWh+wk6/Qt5Q05msd1LKiuLijy+H8vGl
UFY8U8r9lR/qYRFXPLV6r/m2Uv5N7pznfTvP5U0vTo1S90o17czaSJKij+pky1opvY7pDWzAZmoh
hAwSfm09K4MG12xp1ESwOK978+3ed4zh5T132GZSGRAviVNwAkW3MG4yr9UVDW5tMU4UrfFPko/N
KNq+B8DvIgODecn0i9Axx9Cl3coYV/BoQL2UkiMcSXwp0F6iw3ifvKdRy9LhF82GtBR9+S79oNSi
vehd8qFRzdT/Iow5VjEkTQ8604m+aZWyJhr8ZpoC0yQzflHUJOeYxBzZeArpRkJSNZezjVrF0bsP
jfA5rhcuZhm6K5t9Gzf3gqSG3KnliS1dmhWIBUOOGCC/9kDLXesMNO9Ov2PlHJjaG7T3bj94jkrv
0NPSEfas8qslBcfd2oUigqpAIOL1z7f1C0bE0XhB258rQ1fb+dhzslw1IizgsPJwNKu+dEiaIg9L
yzGE4y1aSFCTCoVipD6Oagn+QHy0xqElbsVRtc7QXTJyyzSMT1Yt6nUKicJAi1umU+DIGLNrfdd3
tAdUFGbO+LpuNXLi1WOX57cjfXKBCiCS0SuZj41Sk3bPfbFu4yhB78nAhgZ8FD3KioTVobzgT+OW
iqxwIc1jFDmj5ePQWFruhc4Ig/r66NUTZ0LZ9TtYPubKz6NDXrPy6HSbbPTRipFSFi2/fYlGZO5X
FUL6sFRXGDQAAxrPsER4MTf8qoqmPSZW242Co10Jvxhmit8Po/+7G22+3dwqSU7zHuGJuVxWBmxF
hk4AolPSjiE7B3SJE6m0aO2SN7Brh99DTpjlPmhq+qSgB4BL7gjowJb4GFrcNQDKUifEEgb4sOYW
owaL03Q6ZYGBvHDZxc+ev4oGdOScmoY8GCKYIgY8uVNbv8xBrw2AIStIN9TWBBE9SGyvVEAIz6y7
Gwn4peRvWiSJcAtIBFtlTLklxkxK6v5HSQ0ejppqZTdy4w8nN+QUXENo0GjXCgoF26zRwvw8b1QK
uGqRR21FUjeU18vwonJlrloSaQvjME1xDggW9yQ/B3ZbaFrSwt9YqpCrDja5cHvAsw/6NQZCXzoJ
O6Ei4fQnq9ZUmYOrXQg1DV+Z1yfZQQvHSobFkHCjBqiOF4ph8ivLUxzDh6KR21I0yLSlllaRf8KQ
cF9qR0R+sQOCvnW4oxzHvfKIcHN2HboBeWnFqmK2sASEea0eXbP0kDJTaI6ptq+5oYKTsr6xYLWM
1mUlrqQ9LhuWT37I7xovcvO5+dx8bj43n5vPzefmc/O5+dx8bj43n5vPzeeP9/n/AcM233kAgAIA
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
