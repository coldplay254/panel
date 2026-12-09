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
echo -e "${WHITE}   SSH + ECLIPSE Protocol  -  Installer${NC}"
echo -e "${RED}             Script by Coldplay${NC}"
echo -e "${CYAN}==============================================${NC}"
echo

# ---------- safe uninstall ----------
cat_uninstaller() {
    cat <<'UNINSTALL_EOF'
#!/bin/bash
set -u
[[ $EUID -eq 0 ]] || { echo 'Run as root.'; exit 1; }
echo 'Remove this installer and EVERY protocol it manages (SSH WS/TLS, ECLIPSE)?'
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
units=(ws-panel ws-proxy ws-tls ws-connlimit ws-limit torrent-block udpgw ws-eclipse-tls ws-eclipse-plain ws-eclipse-decoy)
systemctl disable --now ws-autoreboot.timer torrent-block-watch.timer >/dev/null 2>&1
rm -f /etc/systemd/system/ws-autoreboot.timer /etc/systemd/system/ws-autoreboot.service /etc/systemd/system/torrent-block-watch.timer /etc/systemd/system/torrent-block-watch.service
for unit in "${units[@]}"; do
    [[ -f /etc/systemd/system/$unit.service ]] || continue
    systemctl stop "$unit.service" || { echo "Could not stop $unit; uninstall incomplete."; exit 1; }
    systemctl disable "$unit.service" || exit 1
done
# Clear rules before removing their helper scripts.
for helper in ws-limit torrent-block; do
    if [[ -x /usr/local/bin/$helper ]]; then
        /usr/local/bin/$helper clear || { echo "Cleanup failed: $helper"; exit 1; }
    fi
done
# Close the firewall ports opened for the protocols (ufw only), reading them before the settings are removed.
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
    for r in $(python3 - << 'PYEOF' 2>/dev/null
def env(p):
    d = {}
    try:
        for l in open(p):
            if "=" in l:
                k, v = l.strip().split("=", 1); d[k] = v
    except OSError:
        pass
    return d
out = []
e = env("/etc/sshws/eclipse/params.env")
for k in ("ECLIPSE_TLS_PORT", "ECLIPSE_PLAIN_PORT"):
    v = e.get(k)
    if v:
        out.append(v + "/tcp")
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
rm -f /usr/local/bin/{ws-autoreboot,ws-proxy.py,ws-limit,ws-connlimit,torrent-block,ssh-manager-panel.py,wsmenu,eclipse-server,eclipse-info} || exit 1
rm -rf /usr/local/share/ssh-manager /usr/local/go-ws /etc/sshws /var/www/eclipse-decoy || exit 1
rm -f /usr/local/bin/ws-uninstall || exit 1
echo "VPN Manager (SSH + ECLIPSE) uninstalled. Private configuration backup: $backup"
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
    echo 'Usage: bash eclipse-ssh-install.sh [--uninstall]'; exit 1
fi

# ---------- packages ----------
echo -e "${YELLOW}[1/10] Installing packages...${NC}"
export DEBIAN_FRONTEND=noninteractive
apt-get update -y >/dev/null 2>&1
apt-get install -y openssh-server stunnel4 openssl curl unzip python3 iproute2 iptables procps >/dev/null 2>&1 || {
    echo -e "${RED}Package installation failed.${NC}"
    exit 1
}
mkdir -p /etc/sshws

# ---------- ports ----------
echo -e "${YELLOW}[2/10] Ports...${NC}"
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
echo -e "${YELLOW}[3/10] Preparing TLS certificate...${NC}"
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
echo -e "${YELLOW}[4/10] Configuring SSH...${NC}"
# make sure password login is on (also in drop-in files)
sed -i 's/^\s*PasswordAuthentication\s.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
sed -i 's/^\s*PasswordAuthentication\s.*/PasswordAuthentication yes/' /etc/ssh/sshd_config.d/*.conf 2>/dev/null
grep -q '^PasswordAuthentication' /etc/ssh/sshd_config || sed -i '1i PasswordAuthentication yes' /etc/ssh/sshd_config
# per-user connection limits need pam_limits
grep -q 'pam_limits.so' /etc/pam.d/sshd || echo 'session required pam_limits.so' >> /etc/pam.d/sshd
grep -q '^UsePAM' /etc/ssh/sshd_config || sed -i '1i UsePAM yes' /etc/ssh/sshd_config

touch /etc/sshws/users.db /etc/security/limits.d/sshws.conf

# ---------- speed tuning ----------
echo -e "${YELLOW}[5/10] Applying speed tuning (BBR, TCP buffers, SSH)...${NC}"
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
echo -e "${YELLOW}[6/10] Installing udpgw...${NC}"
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
echo -e "${YELLOW}[7/10] Installing the WebSocket proxy...${NC}"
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
echo -e "${YELLOW}[8/10] Installing per-user limits and torrent blocking...${NC}"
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
echo -e "${YELLOW}[9/10] Installing the VPN Manager web panel...${NC}"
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
            return t["up"], t["down"], self.online.get(name, 0)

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
                  ("torrent-block", "Torrent blocking", ["torrent-block"])]
        for _u, _l in (("ws-eclipse-tls", "ECLIPSE (TLS)"), ("ws-eclipse-plain", "ECLIPSE (plain, no TLS)")):
            if unit_exists(_u):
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


# ------------------------------------------------------------------ ECLIPSE and overview
ECLIPSE_DIR = os.path.join(SSHWS_DIR, "eclipse")
ECLIPSE_PARAMS = os.path.join(ECLIPSE_DIR, "params.env")
ECLIPSE_TARGET_RE = re.compile(r"^[A-Za-z0-9.\-]+:\d{1,5}$")
ECLIPSE_LOCK = threading.RLock()
# Two independent doors into the same ECLIPSE server identity (same PSK): a TLS-camouflaged one
# and a plain, no-TLS one (no SNI, no certificate at all — see eclipse-proto's ClientOptions::no_tls
# doc comment for exactly what that trades away and when it's appropriate). Each has its own
# systemd unit and its own public port, left unset ("off") until chosen here, same as WS/WSS.
ECLIPSE_MODES = {
    "tls": {"unit": "ws-eclipse-tls", "port_key": "ECLIPSE_TLS_PORT", "target_key": "ECLIPSE_TLS_TARGET", "label": "ECLIPSE (TLS)"},
    "plain": {"unit": "ws-eclipse-plain", "port_key": "ECLIPSE_PLAIN_PORT", "target_key": "ECLIPSE_PLAIN_TARGET", "label": "ECLIPSE (plain, no TLS)"},
}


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


# ---- ECLIPSE (TLS-camouflaged tunnel and plain/no-TLS tunnel; this project's own protocol)
def eclipse_installed():
    return os.path.exists("/usr/local/bin/eclipse-server") and unit_exists("ws-eclipse-tls") and unit_exists("ws-eclipse-plain")


def eclipse_load():
    env = env_file(ECLIPSE_PARAMS)
    return {
        "sni": env.get("ECLIPSE_SNI", ""),
        "tls": {"port": env.get("ECLIPSE_TLS_PORT", ""), "target": env.get("ECLIPSE_TLS_TARGET", "")},
        "plain": {"port": env.get("ECLIPSE_PLAIN_PORT", ""), "target": env.get("ECLIPSE_PLAIN_TARGET", "")},
    }


def eclipse_fingerprint():
    rc, out = run(["openssl", "x509", "-in", os.path.join(ECLIPSE_DIR, "fullchain.pem"), "-noout", "-fingerprint", "-sha256"], timeout=10)
    return out.split("=", 1)[1].strip().replace(":", "").lower() if rc == 0 and "=" in out else ""


def eclipse_validate(mode, body):
    if mode not in ECLIPSE_MODES:
        raise ApiError("mode must be 'tls' or 'plain'")
    target = str(body.get("target", "") or "").strip()
    if not ECLIPSE_TARGET_RE.match(target):
        raise ApiError("Enter the forwarding target as host:port, for example 127.0.0.1:22")
    try:
        port = int(body.get("port") or 0)
    except (TypeError, ValueError):
        raise ApiError("The port must be a number")
    if not 1 <= port <= 65535:
        raise ApiError("Port must be from 1 to 65535")
    other = "plain" if mode == "tls" else "tls"
    other_port = eclipse_load()[other]["port"]
    if other_port and str(port) == other_port:
        raise ApiError(f"Port {port} is already used by {ECLIPSE_MODES[other]['label']}. Each mode needs its own port.")
    return {"target": target, "port": str(port)}


def eclipse_apply(mode, st):
    with ECLIPSE_LOCK:
        if not eclipse_installed():
            raise ApiError("ECLIPSE is not installed. Re-run the installer (it needs Rust to build the server).")
        old_all = eclipse_load()
        sni = old_all.get("sni") or "eclipse.local"
        m = ECLIPSE_MODES[mode]
        fields = {
            "ECLIPSE_SNI": sni,
            "ECLIPSE_TLS_PORT": old_all["tls"]["port"], "ECLIPSE_TLS_TARGET": old_all["tls"]["target"],
            "ECLIPSE_PLAIN_PORT": old_all["plain"]["port"], "ECLIPSE_PLAIN_TARGET": old_all["plain"]["target"],
        }
        fields[m["port_key"]] = st["port"]
        fields[m["target_key"]] = st["target"]
        os.makedirs(ECLIPSE_DIR, mode=0o700, exist_ok=True)
        atomic_write(ECLIPSE_PARAMS, "".join(f"{k}={v}\n" for k, v in fields.items()), 0o600)
        run(["systemctl", "daemon-reload"], timeout=20)
        run(["systemctl", "enable", "--now", m["unit"]], timeout=20)
        run(["systemctl", "restart", m["unit"]], timeout=40)
        old_port = old_all[mode]["port"]
        if ufw_active() and old_port != st["port"]:
            if old_port:
                run(["ufw", "delete", "allow", old_port + "/tcp"], timeout=15)
            run(["ufw", "allow", st["port"] + "/tcp"], timeout=15)
        log(f"ECLIPSE {mode} applied: port " + st["port"] + " -> " + st["target"])


def eclipse_save_settings(mode, body):
    eclipse_apply(mode, eclipse_validate(mode, body))


def eclipse_regen_psk():
    with ECLIPSE_LOCK:
        if not eclipse_installed():
            raise ApiError("ECLIPSE is not installed")
        atomic_write(os.path.join(ECLIPSE_DIR, "psk"), secrets.token_urlsafe(18) + "\n", 0o600)
        for m in ECLIPSE_MODES.values():
            if unit_active(m["unit"]):
                run(["systemctl", "restart", m["unit"]], timeout=40)


def eclipse_overview():
    st = eclipse_load()
    inst = eclipse_installed()
    info = panel_info()
    self_signed = (st["sni"] or "eclipse.local") == "eclipse.local"

    def mode_view(mode):
        s = st[mode]
        return {"port": s["port"], "target": s["target"],
                "active": inst and bool(s["port"]) and unit_active(ECLIPSE_MODES[mode]["unit"])}

    return {"ok": True, "installed": inst, "tls": mode_view("tls"), "plain": mode_view("plain"),
            "sni": st["sni"] or info["domain"], "self_signed": self_signed,
            "psk": read_text(os.path.join(ECLIPSE_DIR, "psk")).strip() if inst else "",
            "fingerprint": eclipse_fingerprint() if inst and self_signed else "",
            "host": info["host"], "ip": info["ip"]}


# ---- overview: protocols, ports in use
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

    ve = eclipse_load()
    ve_inst = eclipse_installed()
    for mode in ("tls", "plain"):
        s = ve[mode]
        m = ECLIPSE_MODES[mode]
        configured = bool(s["port"])
        active = ve_inst and configured and unit_active(m["unit"])
        ports = [_pe(s["port"], "tcp", f"{m['label']} (forwards to {s['target']})")] if configured else []
        if not ve_inst:
            detail = "Not installed"
        elif mode == "tls":
            detail = (ve["sni"] + " · real certificate" if ve["sni"] and ve["sni"] != "eclipse.local"
                      else "self-signed certificate (pin via eclipse-info)")
        else:
            detail = "No TLS, no SNI, no certificate — only appropriate behind something that already terminates real TLS"
        add("eclipse_" + mode, m["label"], ve_inst, active, ports, "eclipse", configured=configured, detail=detail)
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
    return {"ok": True, "protocols": [{k: v for k, v in p.items() if k != "ports"} for p in protos], "ports": rows, "dns": [],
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

# ---- backup of everything (files are stored base64 inside the same JSON as the users)
BACKUP_ITEMS = [(os.path.join(SSHWS_DIR, "eclipse"), True)]
BACKUP_RESTART = ("ws-eclipse-tls", "ws-eclipse-plain")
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
            if rel == "/eclipse":
                return self.json_reply(eclipse_overview())
            if rel == "/protocols":
                prs = protocols_status()
                return self.json_reply({"ok": True, "protocols": [{k: v for k, v in p.items() if k != "ports"} for p in prs]})
            if rel == "/overview":
                return self.json_reply(settings_overview())
            if rel == "/backup":
                stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M")
                body = json.dumps(make_backup(), indent=2).encode()
                return self.reply(200, body, "application/json",
                                  [("Content-Disposition", f'attachment; filename="vpn-manager-backup-{stamp}.json"')])
            return self.fail("Not found", 404)

        if method == "POST":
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
            if rel == "/eclipse":
                body = self.read_json()
                eclipse_save_settings(str(body.get("mode", "")), body)
                return self.json_reply(eclipse_overview())
            if rel == "/eclipse/regen-psk":
                eclipse_regen_psk()
                return self.json_reply(eclipse_overview())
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
        os._exit(0)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    TRACKER.start()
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
  const ssh = kvList([['users', 'User accounts'], ['online', 'Online now'], ['conns', 'Active connections'], ['expired', 'Expired accounts'], ['paused', 'Paused users'], ['overq', 'Over data limit'],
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
  const icons = { ssh: 'p_ssh', eclipse_tls: 'server', eclipse_plain: 'server' };
  const tints = { ssh: '#60a5fa', eclipse_tls: '#ab47bc', eclipse_plain: '#8e24aa' };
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
/* ------------------------------------------------------------------ ECLIPSE */

async function pageEclipse(root) {
  const d = await api('/eclipse');
  if (!d.installed) {
    root.replaceChildren(h('div', { class: 'card' }, cardTitle('server', 'ECLIPSE'),
      h('p', { text: 'ECLIPSE is not installed. The installer builds it with Rust (this project\'s own protocol, native/eclipse). Build log: /tmp/eclipse-build.log. Re-run the installer to retry.' })));
    return;
  }

  const modeCard = (mode, title, hint) => {
    const dm = d[mode];
    const target = h('input', { class: 'input mono', placeholder: '127.0.0.1:22', spellcheck: 'false', autocapitalize: 'none' });
    target.value = dm.target || '';
    const port = h('input', { class: 'input', type: 'number', min: '1', max: '65535', inputmode: 'numeric', placeholder: 'Off' });
    port.value = dm.port || '';
    const save = h('button', { class: 'btn btn-primary', type: 'button' }, icon('server'), 'Apply');
    save.addEventListener('click', async () => {
      save.disabled = true;
      try {
        await api('/eclipse', { method: 'POST', body: { mode, target: target.value.trim(), port: port.value } });
        toast(title + ' applied', 'good');
        await pageEclipse(root);
      } catch (e) { toast(e.message, 'bad'); save.disabled = false; }
    });
    return h('div', { class: 'card section-gap' }, h('div', { class: 'port-head' }, cardTitle('server', title), stateBadge(dm.active ? 'active' : 'off')),
      h('p', { class: 'hint', text: hint }),
      dm.port ? copyRow('Server', `${d.host}:${dm.port}`) : h('p', { class: 'hint', text: 'Not configured yet — set a port below.' }),
      h('div', { class: 'field' }, h('label', { text: 'Public port' }), port),
      h('div', { class: 'field' }, h('label', { text: 'Forwards to (host:port)' }), target),
      save);
  };

  const regen = h('button', { class: 'btn btn-danger', type: 'button' }, icon('refresh'), 'New passphrase');
  regen.addEventListener('click', async () => {
    if (!(await confirmBox('New passphrase', 'Clients using the old passphrase (both TLS and plain mode) can no longer connect until they are updated.', 'Create', true))) return;
    try { await api('/eclipse/regen-psk', { method: 'POST' }); toast('New passphrase created', 'good'); await pageEclipse(root); } catch (e) { toast(e.message, 'bad'); }
  });

  root.replaceChildren(
    h('div', { class: 'card' }, cardTitle('server', 'ECLIPSE — shared identity'),
      h('p', { class: 'hint', text: 'SSH or Xray carried inside this project\'s own protocol, with a short authenticated step up front. Anyone without the passphrase is handed to an ordinary local web page instead of any sign a tunnel exists. The passphrase and camouflage domain below are shared by both modes; only the port and forwarding target differ.' }),
      copyRow('Camouflage domain (SNI, TLS mode only)', d.sni), copyRow('Passphrase', d.psk),
      d.self_signed ? copyRow('Certificate pin (self-signed, TLS mode only)', d.fingerprint) : h('p', { class: 'hint', text: 'Using the real certificate for ' + d.sni + ' — no pin needed in the app.' }),
      h('p', { class: 'hint', text: 'In the app choose ECLIPSE, enter the server, domain and passphrase above, then sign in with an SSH account (or point an Xray profile at it).' }), regen),
    modeCard('tls', 'ECLIPSE (TLS)', 'Real TLS connection with the certificate/SNI above. Looks like an ordinary HTTPS site to a passive observer.'),
    modeCard('plain', 'ECLIPSE (plain, no TLS)', 'No TLS, no SNI, no certificate at all — just the ECLIPSE handshake over plain TCP. Only appropriate when something upstream (e.g. a CDN) already terminates real TLS for the actual end client; never when this is the only hop.'));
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
      h('p', { class: 'muted', style: 'margin-top:0', text: 'Saves every user (password, expiry, limits, usage) and the ECLIPSE setup (passphrase, certificate, both modes\' ports and targets) in one file. Use it to move to a new server or as a safety copy.' }),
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
echo -e "${YELLOW}[10/10] Installing menu...${NC}"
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
    local svcs=(ws-proxy ws-tls ssh udpgw ws-connlimit ws-panel)
    for s in ws-eclipse-tls ws-eclipse-plain ws-eclipse-decoy; do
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
    echo -e " ${GREEN}13)${NC} Protocols: ports and DNS (NS) records"
    echo -e " ${GREEN}14)${NC} Backup / restore (all users and protocols)"
    echo -e " ${GREEN}15)${NC} Auto reboot every 48 hours on/off"
    echo -e " ${RED}16)${NC} Uninstall (SSH + ECLIPSE)"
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
        13) protocols_report ;;
        14) backup_menu ;;
        15) autoreboot_toggle ;;
        16) /usr/local/bin/ws-uninstall; exit $? ;;
        0) clear; exit 0 ;;
        *) echo -e " ${RED}Invalid option.${NC}"; sleep 1 ;;
    esac
done
MENU_EOF
chmod +x /usr/local/bin/wsmenu


# ---------- small-VPS friendly build: one job at a time, low priority, temporary swap if needed ----------
MEM_MB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
CPUS=$(nproc 2>/dev/null || echo 1)
if (( MEM_MB < 2000 || CPUS < 2 )); then BUILD_JOBS=1; else BUILD_JOBS=$(( CPUS > 4 ? 4 : CPUS )); fi
BUILD_SWAP=""
build_swap_on() {
    local swp free
    swp=$(awk '/SwapTotal/{print int($2/1024)}' /proc/meminfo)
    (( MEM_MB + swp >= 2500 )) && return 0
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

# ---------- ECLIPSE (this project's own protocol: a TLS-camouflaged mode and a plain, no-TLS mode) ----------
echo -e "${YELLOW}Installing ECLIPSE...${NC}"
ECLIPSE_OK=0
mkdir -p /etc/sshws/eclipse
chmod 700 /etc/sshws/eclipse
if [[ -s /etc/sshws/eclipse/params.env ]]; then
    . /etc/sshws/eclipse/params.env
fi
ECLIPSE_TLS_TARGET=${ECLIPSE_TLS_TARGET:-127.0.0.1:${SSH_PORT:-22}}
ECLIPSE_PLAIN_TARGET=${ECLIPSE_PLAIN_TARGET:-127.0.0.1:${SSH_PORT:-22}}
# Ports are chosen in the panel (ECLIPSE Manager) — nothing is automatic, same as WS/WSS.
cat > /etc/sshws/eclipse/params.env << ENV
ECLIPSE_TLS_PORT=${ECLIPSE_TLS_PORT:-}
ECLIPSE_TLS_TARGET=$ECLIPSE_TLS_TARGET
ECLIPSE_PLAIN_PORT=${ECLIPSE_PLAIN_PORT:-}
ECLIPSE_PLAIN_TARGET=$ECLIPSE_PLAIN_TARGET
ENV
if [[ ! -s /etc/sshws/eclipse/psk ]]; then
    openssl rand -base64 24 > /etc/sshws/eclipse/psk
    chmod 600 /etc/sshws/eclipse/psk
fi
# Prefer the real Let's Encrypt certificate already issued for $DOMAIN (so clients do normal certificate
# validation, no pin needed) for the TLS mode; fall back to a self-signed certificate. The plain mode
# needs no certificate at all.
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
# this instead of any sign a tunnel exists. Used as --fallback by both modes.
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
    apt-get install -y --no-install-recommends build-essential pkg-config cmake libclang-dev >/dev/null 2>&1
    build_swap_on
    eclipse_tmp=$(mktemp -d -p /var/tmp)
    base64 -d > "$eclipse_tmp/eclipse-src.tar.gz" << 'ECLIPSE_SRC_B64'
H4sIAAAAAAAAA+xbW09jSZLuZ34FYh63Tecl8rbSSivN077vW6tVioyMBDfGZmxT1cyv3y8NVQXG
h6JnDrtaaVwlbB+MnZEZ8V0i03/l7dXmcr+5Xf30YTeDWyQ63ON2fG+stz/Z4E10zrrgfjLWUgo/
nZuPG9L32/1uz9vz85+2m83+rdf96Pf/T2+/ftlsb3Z3LPrb2VZ3m9Vn3Z7/x/mFuzi71duq2x2e
/Xqhslre7XQhm61e/Hz+7fnddrPfPL+w0y3e4eK3s//rwP51e9ftr4f6X23k5uM+4836tzaRTc/q
3z/Wv/9X/f9v3P5y/t/Xy915X670HPd8Dyrg/VJ4tXo4/88rXeuW99rO68P5Y6qc/eX8v/bjpesN
7tZ7XTf8um+257e8vufVubblfrm+ujwDDuyWmzXwg87Ofv0VGHPDV/rbb2drvtWBMazcLp697MJc
hksAz25zv5XDK7Z6tdzttw//dr3f3+3+/Zdfrpb76/t6KZvbX7ZYucWK11e/yBji7nK5WSwxmD8u
zuRa5WZ3fzveolnnyPruMkl3LbpebU2tlqTGaatZGpfYUizVRiXyTD3aEtSHGF01F2dN70aQa1nq
AQzPzi9k+3C33wANb28364ufceUwU0tZ8HbLD7jy20TI64frzZcXQdtLc2lNmDlsJ7V4KzaXmkPM
vsXCQTo3so3wI8dk1bJgalpzpnTMUBdv1UtvxWAVTo8f+SH96iiAcGlnHn53xrterDUUm2bTDduS
1RSIhZSjS+J9D0XZsBijPvpG2Vqba0uGg58a/pfdYiWL7e4oAFsuzcwRGMpAvVQMGbLGC+WsUUK0
sXpNmozjZF1xzK2xyZo7UjBzUdOc1hHBibx7Gv/uYXdIur/rdrP8u76Rbt9f/7LOKM0ecK69qncs
HhEKuRxLFPU2UES62SpkXGkxl95CVqQbk4YsEHyOXA/udKHJIVC55Rs9PGr3a3l81Hef9I/9lg9P
7m6uUI3rvryanozKO410NBHOzZ67yVXvAnUbXbCcfbbM1ikhTYWa68aW0rPEYDJmDHXaiu0hBTW9
Ao7iRO7W5R7qan80fmtnH3+ILScfSMm50gMxUU+1O/KhmMgU8YLKPhoXuUZl4egKOyEfORYrJxdy
jP6zyhur8/SCo/DM7ISQXDCeu1Wsk5K1LZEwBWlIW1Nyyl2qDyN+pGYXx56BKvhZksmOTxNC3Wx3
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
z83n5nPzufncfFZ+/n/lC6CQAMADAA==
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
echo "Passphrase      : $(cat $D/psk 2>/dev/null)"
echo
if [[ -n $ECLIPSE_TLS_PORT ]]; then
    echo "ECLIPSE (TLS)   : ${ECLIPSE_SNI}:${ECLIPSE_TLS_PORT}  (or this server's IP:${ECLIPSE_TLS_PORT})"
    echo "Camouflage (SNI): ${ECLIPSE_SNI}"
    echo "Forwards to     : ${ECLIPSE_TLS_TARGET}"
    if [[ "$ECLIPSE_SNI" == "eclipse.local" ]]; then
        echo "Certificate pin : $(openssl x509 -in $D/fullchain.pem -outform der 2>/dev/null | openssl dgst -sha256 -hex | awk '{print $2}')"
        echo "(self-signed certificate: paste the pin above into the app's Certificate pin field)"
    else
        echo "Certificate pin : (not needed - using the real certificate for ${ECLIPSE_SNI})"
    fi
else
    echo "ECLIPSE (TLS)   : not configured (panel > ECLIPSE Manager)"
fi
echo
if [[ -n $ECLIPSE_PLAIN_PORT ]]; then
    echo "ECLIPSE (plain) : this server's IP:${ECLIPSE_PLAIN_PORT}  (no TLS, no SNI, no certificate)"
    echo "Forwards to     : ${ECLIPSE_PLAIN_TARGET}"
else
    echo "ECLIPSE (plain) : not configured (panel > ECLIPSE Manager)"
fi
VI_EOF
    chmod 755 /usr/local/bin/eclipse-info
    cat > /etc/systemd/system/ws-eclipse-tls.service << 'EOF'
[Unit]
Description=ECLIPSE server, TLS mode (camouflaged tunnel) managed by the VPN panel
After=network-online.target ssh.service ws-eclipse-decoy.service
Wants=ws-eclipse-decoy.service

[Service]
Type=simple
User=nobody
RuntimeDirectory=ws-eclipse-tls
RuntimeDirectoryMode=0700
EnvironmentFile=-/etc/sshws/eclipse/params.env
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ExecStartPre=+/usr/bin/install -m 0600 -o nobody /etc/sshws/eclipse/fullchain.pem /run/ws-eclipse-tls/fullchain.pem
ExecStartPre=+/usr/bin/install -m 0600 -o nobody /etc/sshws/eclipse/privkey.pem /run/ws-eclipse-tls/privkey.pem
ExecStartPre=+/usr/bin/install -m 0600 -o nobody /etc/sshws/eclipse/psk /run/ws-eclipse-tls/psk
ExecStart=/usr/local/bin/eclipse-server --listen 0.0.0.0:${ECLIPSE_TLS_PORT} --target ${ECLIPSE_TLS_TARGET} --fallback 127.0.0.1:8877 --psk-file /run/ws-eclipse-tls/psk --cert /run/ws-eclipse-tls/fullchain.pem --key /run/ws-eclipse-tls/privkey.pem
NoNewPrivileges=true
Restart=always
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    cat > /etc/systemd/system/ws-eclipse-plain.service << 'EOF'
[Unit]
Description=ECLIPSE server, plain/no-TLS mode managed by the VPN panel
After=network-online.target ssh.service ws-eclipse-decoy.service
Wants=ws-eclipse-decoy.service

[Service]
Type=simple
User=nobody
RuntimeDirectory=ws-eclipse-plain
RuntimeDirectoryMode=0700
EnvironmentFile=-/etc/sshws/eclipse/params.env
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ExecStartPre=+/usr/bin/install -m 0600 -o nobody /etc/sshws/eclipse/psk /run/ws-eclipse-plain/psk
ExecStart=/usr/local/bin/eclipse-server --listen 0.0.0.0:${ECLIPSE_PLAIN_PORT} --target ${ECLIPSE_PLAIN_TARGET} --fallback 127.0.0.1:8877 --psk-file /run/ws-eclipse-plain/psk --no-tls
NoNewPrivileges=true
Restart=always
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now ws-eclipse-decoy >/dev/null 2>&1
    # Neither mode is started here: each turns on only once it has a port (panel > ECLIPSE Manager),
    # exactly like WS/WSS. eclipse_apply() in the panel does the enable+restart for whichever mode
    # you configure.
    [[ -n $ECLIPSE_TLS_PORT ]] && { systemctl enable --now ws-eclipse-tls >/dev/null 2>&1; }
    [[ -n $ECLIPSE_PLAIN_PORT ]] && { systemctl enable --now ws-eclipse-plain >/dev/null 2>&1; }
    ECLIPSE_OK=1
    echo -e "  ECLIPSE built. Choose a port for TLS mode and/or plain mode in the panel (ECLIPSE Manager) to turn each on."
else
    echo -e "${RED}  The ECLIPSE server could not be built (see /tmp/eclipse-build.log). Everything else is installed; re-run the installer to retry.${NC}"
fi
build_swap_off
apt-get clean >/dev/null 2>&1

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
if [[ $ECLIPSE_OK == 1 ]]; then
    echo -e " ECLIPSE (TLS) : ${WHITE}$( [[ -n $ECLIPSE_TLS_PORT ]] && echo "ready, TCP ${ECLIPSE_TLS_PORT}" || echo "built, not configured yet" )${NC} (panel > ECLIPSE Manager, or eclipse-info)"
    echo -e " ECLIPSE (plain): ${WHITE}$( [[ -n $ECLIPSE_PLAIN_PORT ]] && echo "ready, TCP ${ECLIPSE_PLAIN_PORT}" || echo "built, not configured yet" )${NC} (panel > ECLIPSE Manager, or eclipse-info)"
else
    echo -e " ECLIPSE       : ${RED}not installed${NC} (see /tmp/eclipse-build.log, re-run the installer)"
fi
echo -e " Auto reboot   : ${WHITE}every 48 hours${NC} (turn off: ws-autoreboot off, or menu option 15)"
echo -e " Ports / NS    : ${WHITE}panel > Settings, or menu option 13${NC}"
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
