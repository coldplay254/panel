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
H4sIAAAAAAAAA+w87XLbOJLz20+B8KpsakeiLMVOUkrsKU+Su+RuNvHGnp2Zclw0RUIWVhTJIUgr
WttV9xD3hPck190ASJCSkkw+fLu14dTEIgk0Gv0NdINe/7uvfu3C9XB/n/7C1f5Lvwf793cfDPb3
94cP4fnDh8Phd2z/66P23XelLIKcse/yNC3e1+5D7/9JL6//NMgvU69I5/HXGgMZ/GBvbyP/B/cH
Nf/vg5wMBtic7X4thOzrX5z/Z4s0n8ksCPn5Vs5lGl/xnB0wZ+hszfl8zHMJd2cOD2ORSd4L05w7
XVbdZ3lapPYDyXOA4Jxv/X9P7Nv1UZfXb3Lua7iDP2z/B8MH+9/s/51cK/yXefilZeCP8//+3t7g
G//v4lrL/3kgEi+XX2qM9/v/wd5w+KDF/72He7vf/P9dXP3+Pfb86U8vj0+eMyUBI1bwfC6SoOCS
FVPOwmCelpM4uOTs9KcTFqZJwsNCpEmXBSU0SAoRYuMthIUdBDTIK6jTIInkNJhxaJ5ELOdxsJSN
nhEr8mAyESErUgKQ8yAmaHEaBjH7NQ+W/b8O3wRLAD1OS4DiXvR6wLdLXlx0PHaULIupSC6hc1Aw
IZOdggXsKohFZNAgcCDpMCb73//+H7bIU2ifBVJCABR1YcgM8OqyNIeeOD67ElIUad6HEAfCILaY
puxvICwEaEJIIKpZmiuAQsJM86i3EDlMSMKMxOW0gDZ5Wl5OcWaA8iSI43EQzi4IikhkwQMYfDEV
4ZTJaVrGERtzjUGXjdMcZ6WosOBjzSEPexOEnyVwZUQ/GWsqMuv1YgHwE7br0X+jvb37zFCNDYYP
6fFg9Oubo9+OX7851VDsq0bYav9oF55nctabiJiz46PTF2t7hhwIMynjOJyiNcn4HB7O+JJlubiC
v/hkTcczwDAPEkl0nRZFdvN7KcJzfJ6kvSKW59XkL+ym2OqCyYUowinKrRIkybMgBwljf/n55dP+
i9PT49793tFPx69Y1ZNAuReaeD4FtKMRgesYDrF0QuAiPgnKuGAIqD/wBr0UCN07fXrcQ8VIE06c
YS8LlnAegZCzCKQhLNjPz45B1oopc0m+nj57pURVZjwUIPhAZSRM+k4A7ohrB2VKCQkKNHv1+hT6
yXIsC1GUMKEJAEKUEBU2TyO+IxFsbwJyXaDQyDLD6SmlE4U0JKtEEARtGlyJtMwBc9JHNglEXOYc
B1xw0NicufhIguKkkkd9CRxPFMWAqlOOKAQJIb7EMbXmRDxMYTogmjQN4AJnawkMOKeLhOBFaQiW
ZT5H/cS5LaZLr4kuIBWEIc/QXozLgpVJCTgBiwAJeIc08GzZUOJywVwiUS0paQK0RrSQziyIF2iO
cg4IwfoHLVwXyAWYgeRA40ll1QjxMAW1lKkaUmC/vwF/AQ0QvOkaiewwOYNpI1gChCYPLOCSuEKK
CgPFoCDEyMcIARXnon9BynLBAmAHWkqWpIXBMlJipmTikoOxDeJeVuYZMKktIyiYm3hwQobidYa2
XAIz1jKCvwvCAhBeoLzStKMUkEb88QeaWgQHVFCitgBkteDuIMeKkoQ7yKAVqD4qowuWDggEY0sY
eaQ4gv2AsnOuLHmZgQnlgTIRpH4wMoAIuZRdxr1LT+kRDBpDu2hpey2SQpy50RKFhuZAZPuBhF+R
cedJxVPsQChN00wbknnH29oqkbpFNBqBEMTKA8rR6EUgp38Ossf164l8rBrn4C5i6Wcz4RfLjEPj
66fAXFL4gj/jeZcdgzGE3//Fl3B7q4Cs0RToKXk86bK/wE2Dbev7XOdl4is/0GWN9ub2NMauW5ME
5Rw6gleQbof1Dpme0JOTAp0PtKe/h+x6C+1zDL5jDtqH7dmBaTwaJXzhdh5XTeD11Yj9lYdPTPcD
RRyeXI1GajAPVcMddDxNT7s/DiGgz656BA4SfI1gTwiwB1YIcFUImR7oWg7o9Zk492DQuY+RXeHP
A3IJrtPrOR2vSOExYmRGw6vfZ0fgbNOYgzXDSIe5SYrxQwkWDCQCLDsToBIRii8IxgQQThdoh1CR
U7SENiwYCYE4GExAC2yAIo3iRoJbGSe26sHmGGJYsFDt5SLA8RrmBSyDtKwcqBqh6zVokvB3hS+k
T1NSxPHA+buCfc+A7vMg89PcLfISYrMbecOkRySTPlozRTCLSgiRBgFQYtIEXvMCLwdBOjatq9e3
jMcgr832gM8BGzxuPDOcBNeTcBtA3QzFyAMXDTrlAvu7mmN1Axvu7ZbpsnVLcl9i7OTzPAcSzOXl
iG0DsqQB9zR6HOxVUsTJPbe1vTVi19Dj1tFD1e2qkR2CPvrUmAzjsY3R19uaTq1A7CPDro8Ishwa
Q8+PFFfbXtDgd6Jwh/BKkTFOg8jHUX0a0cUwx6JlkCyn6WI0esMlRE5P0CI0beCTHZA5WAccHtom
JgqKAMRsAuOhdSeonR9q+4ADyhGzoPqHXeajmTFWl8+RLmCtsam7jRYFoXqB9GUsQpCpFcvzeuZS
6x869uSAah+YVcOK1xP6yPm0Ec4UNBp3Ldo/VALgpTPQYB9Vyr25qdBSf0FswYppaGQf1bIFgo1r
HB/kl+b5b2dFOhPgNXDZf74VyGUSMpg83rrrput2zNRAikLQbx+DjjAXsE4C9zcvLHX10JT4SsAh
mAREW+/SsvALMbdVHHRaEE9sd4LexnZVtSxolTpQyl0BwQEd9c6xYJM9iezRymSRkyWs6GibBqfS
WVGFiVFlF3F8rb1rx1fvPnN8PcCm8SsrsRYD8/YzcagG2YQFGCKfDNFaLIyZ+kwsKmvXxqJGA1b0
2TQPJLfVbdtg957BeHO0bYgdIXQAJQppWa7ib1gLWlhcG7C34BE46pNNEBuT+qZGAH1jBqozmYh3
7th52xBT8M2uccnNZjlEMRXuruysmxJMuBrQeg8O+YqHDc1KUh8DEcU0sIdJAVovyfY4yhc4tqhX
XkN3UEJunjodC28MwdxGwGXh7euldIULBhQKle1te5gD5qBvcqyIoSUTOpRSuz561WsWZO34irmb
Fn1qD8da97XWfBSHVasTWipQ4BNCxIhxbMeQ6VbNB0I35Yz7yv3iOs5ILCxdY3ClsMbewcV2wqpJ
VKt5ryY5cacmT02HV6A+ash2TGU8pE97Di2FrJUSm1gyt14pP04xKeywlJK5eo5map2VUBKo8gH8
oMUXQg858MewqyMawK8d42xXxDU+3JqUaU/u20zSbncCYuS6Nbgu9tJqfKvVgRYttR6Q9y/yxqLH
cdgNczB6c9jBYSuirtd/bmP512pGaJN36648V15n9bnxBKtvapuzBloM4Rr8owzEyuxv6mUpu2at
t+y20wR42+J/sAhEvWq6rUmkTMcKdZBTKygA3xA//i7DiNCBNWM4A1EJxukVBPKVipJdIVtiNh7M
HpDTaa5g1MLd4sTK4v0LcON9NLdmuPIO10ufRFNa7SJJ1ztL2+LiWha3s9+SlL6l9fBb4slbp8su
waK+da4J3u1bBzSwqw3o7bfigTu7VvJ/X6Ec6EP1Pw8e7rXzfw8Gg2/5v7u4zjIw5aDI51tJMMdI
tV3Js6W3afHVrjfwdp0tHolCPxnuDgfOFq5LE4pznSOAN+W9IbbbOot4xpOIJ6Hg8nyrUTQEja+Z
9v+OV4uhqigCK6CWxT29LNY1SebhTPRoSxUfAwK0gCWIFrYDMDITHhRlzlURU1705hBzQtcpWm4s
W5oHYZ5K5xzG02tZPU/H3PfqtW17gF3vPsDQkWzPGorWua3BYVmMA4JtFDScWlNr/LfOzsaw9t7M
BEMoKzvvfBEr2SL8V6kG/YT6n/3dh9/qP+7iavP/K5T/fEr9z/Dhg2/8v4trHf8xWhvcWf3PcIjF
Pu36n2/+/24uTIkegQ+L0cGp7NZcJGKO5SdYudPLcYs8qkoeaA8MwsRFLgrwiLhrglUxjCdY5qKS
5SkLgzxfmtIbleVnkzyYo38V4AEjDmuBSCRBvuzFKThveE57H7hC57Kg/LKqM+CwloDYQlLaXZVO
wDIix7St5Kr0QNVSUMq2hGgjB44mkc6rExAE7Z50KKv3Cx+fpLCyK1iZXeYwF7Nn1FF7OYWIY40/
7gAVZZLw2GOv0gqSTh/3dU4npAITIRmVI0BkoDPxI7VLNOM8k5SRwcqpAsipUtpXXKWmKb/OxkvM
W6cJPcISIuZOidBIJ0zihoGkbGwwlhBOcdyggghCFUmJcY6ENMUkDLgYdxoVGiKBn4LqQjCPTznv
ldKBeoJAwHAGbNOhDVY2ZRlmyFOG3IIRZ1atxTNbeNKSNs9kmGamSAWLM5RIsThYYvYsnJYJrK2V
tOByccLzHkwrjWiOmcgAZKLmm0Q4UbXtNubLNIkoHasFpW/kg2AFWPaFyQSWIWOqQjWPPYcZg2Rz
iYtWBsTgyC6s0Kml5OIp8AcY2/uJJ5fF9MLUZXHqi4Kn6tdsyTN7ANMAa44IjBYnmrwRcnb8+uSU
jWF+unTiP09ev2JHxy9r+dYFBjoVg/9fH2Em5g1ViFU/n78r9N0vqIH2b3iF20cwbdDHPx/96r94
fvTs+Rv/x99On5+MYL7i7xhbPmJ/YoPd4d5jq+WPr5/91m431O2q5ltZOcbCthLk9Y0iv97AwBe4
NZpGI10u0K2eq8xZ+6kSbqlKBNxmqUHnsG4HJFuqRuUj/bjf77PTluIEuLcXcnGFGjiZWFqk5QRE
FoTmezMu+74ChSOoMqUZzwplZLDoiUf9MmlWKRpYaCfGXJcMghhXoACXHrC9hz9MCVqVOJHELlsr
AWXkABIUoE/ydF6BClSuK+rh+L2cFgIiiIEzEXMDVXuYcxgLKxBRaAVW2VTdIyFR2Ushp8E45h1V
fvMOdJAWbqCgovAqIufBwqLxbYvRSj4tTmN6swTWlYMHNaNADSTW8mzr7Cf2/2x2AypinsVrpG2S
aJjutiqMwYWTlaBVG2xP8N7e/MO2nkamud2F3qy9rTwRSeTeuLMu8zs3bObx331xmQDN/UCGQvhg
k7mLA3daHdUep99lV9Dvqtq87VT7W2ZaK7SFeWEljU3itaSlSZ7AbKzJtW5pvgSnudGnwDWf2fzR
tTzNBhVjVt7e2lkPPQXK+Wr+YAK7zSJdqTFiRIaXSZGaMqF187KZ5mWlnLpEdDuzpAF6AkC5HXsv
HztvwhAnZeHXEL6NiGArsI74Z+0oMA5qINpqVThkxzUjXd5c26RuZZJKU2zGxnGQzNRbgkX1f6YO
r+2lCBNtBt1dTBRRiKCq28j5ktNVhW4EDt4ialjah1vd0rhjZjxwxwP0izJPJLt4PXMxz9S5oCJR
CH2wROr5638nSGNlgcA/Gzuc52CDwUKRMe2BwYK72g+rnBpH30wFpQQkwa1jLBEc82LBeVLFgB2P
DFFVj4Ce1tcvn7wZ1T4R7PrPSSaSQ1cFpyBkyNU362oXtGHQFqVRo0F5GbCFJLmYDqABS7CtsR+l
JdhRP8zjiR6ko3bIf2jn3nKiHDN0e2zSOmYUBG6K4UB8RyO0+35ZTB6529XgVqULzgRFAXeR8J0n
s1gUrvM2x4Rx3U4TxidHd6C6eFij5drpYsdpFdlhtlPSXOvuaojEvd9lO2zH7kA+XhViFOuhrxbY
qVw4bV/9kW4gyGo4T0ifz7Ni6XbYzQ2Bsh/VlDecHoP3vuc6IFSYlbD8Ns6tTtPaDFHHHFV5ib53
iYKNmiOleH5MiqfZwXMfQ+Iyc7d1xy5zdMuearmS1r9Cp0CDjUZPKNw6dO00vs6ggHOxS31qeu3W
JGrhdNiK5jZTx9CErEeRQmCPCaZV6qCMaJN3xcN7Z7vlo8etUc83Y7PbUAwkj0dKRcZMFTdR/KV1
ad3goBMonlozdMVUsPBAiMCO+aQ9qjBqm0BVlVykzs3IAS8lVLX/Qnmq7wwPqwcIs76DgXWSSpVO
rbX02qnT+QPczl0ES6Y9etPkK+u+1qCDCf5ZqgJTOoKjCpZp4QxOgupQ1PkGXIJS5Xaf4lGBC4l1
VlMh9clm06VIxPjGL281W9JpuQzlKSpXU9NX+Zoq63oHJlbx8FMtrNV7o4H16+yCbSvbKFBgaNrU
FkI1ru8/UBxYG0hLOJ1GeSEZKdem1b+qtdRC9w9rLsHgaRujAlllnxqWgLbsqgDql5G1dVCbAgKm
Nve0PfhFWTyzvt+uF3ZVTay6n6YY4Nb3II154FdLi+0zV8X+tEg7V21UzL19Vj6CB++vNTXkxR2m
A1YVHFwrxG51TWu1UYnK+4IwukbEbm1lxq0ZXNZd4QmvJp4WB2AgWm7Q4m1mrSkaL5wRcza9u9rY
ycZGMbD5vukT6iEarcjhqcMQjTK7NU1pwKeVVR3RtqSKz/GNjY5ivqekBQJzFwHBEpYifCzis4UP
pPgeYbE2IlsB9T7pfY/Eaue1QWRb0koeAu7M6vqTpKra7r4GwVKyowB7RsnoRq2l10rVNjX4Z5Qq
QvwfQ7RqVD5Ovmrc3y9l1bEnzZ8nO8GhcmFmT6LADe00fwI/5iAY2zsBbrscbjrTsLKn1Zav2m/W
myi12FBIAUKjopB6gkADihfWzh6vkE57lryWiLpSi6rclDyqaKW5SUUxiJ8mEDnvjHZaO1gfHTro
LIUJHWo8mhs2szXlwIDZuiLhTotlGpDhWyOMIL7VHgaYdNbmxPnGvUHNUk3R9q5ge0fwk3YDN+8E
NhYPtHE8XvbU33Iy4VikStsyklEozS6MLtFBWMl50tVbDTBJAkVpCpUnofWBTNkkyFUeqQvCFcZl
pGqXeXVWMoWA3N7jEROz4cTaIbiufPw7z1O92UOjuGpHqNZ53BzqeFvN9cfKcuBz92/0SmRFzYB4
RsVoiy8MsiAUoDj7g2ErLqdN+gOmQrSBjspArLJWIXWi1zQ6GNNhGHRumhitrgmWrO+2tFTvCcFr
wG+zMmuBJ140Xqw9NIfXB5dNcxH1tGS3Sqlv15kMRI8UFud3tnveacwN36qjl4cr+aUWci3EjPVb
iZybw+sxcH9SHUEcO7ULWU9Ts9CHfp0VmLfqeFM4uXRBYIvO+dY8hYUzJZgVNDq0W2Z4bulPj03l
vsovXWDYiAewL0s6DI1fcGiE0BfmsDCt+y9eUHM10zpThbkaqoONA8pc1qmpQFZ7upS/Vkcr6RhC
Yurm6AC6AVVlbvG4wsmrl/rjHHEMjyj3DBjiOaGW9qYZ2gpKZVag1KlnTOqCF6yO0E/KhLrguW09
a0k51ThWyaLqpBiS8JweVXqO1NLuFE+FWnPw04lvcPdlIvwFmEFEeOUML2oW0WbVS+LVoL7bkIZt
07WZtnAw7+q0nvWDTPSvhn3EvP2uSAvci+5FgowwxEo4Lw8YBVEBfvkMk2t2vhsP4SPBgR9NhM4w
3AJq0efSpIgOgnE4GN53zMrHXGMnC5Z4YMBCxXIgzTJsvaytTs0Ywr1vxwOp0rE6mn6BxIOz95p0
pO0PcwoIwmBaQL2fKEo7W3TEjiY2MGXgjS8JgAxQ7Tp9wYGKwUdvk2vscevUdKixxSPaoEBKcNV3
KPAgNuAF7hPTqyD8eD5H16cLFDyw+0yFFd7KrO+1ZmqqoFCyPfrgilNHIh8UfrN7DjpeLVf8HE9b
+nR6S38FBv5ynwLP/A5k/z+ebxT9LI3j9jvNTi/NL1uvVmU5AuKNOZ+sSPP22flniDFOJCxzmeZG
mJHeT+mJoggJc/PIDdDE7Doa8mzXgLSTrkaszncEhmnOik74/Pd7WDjg6b1iRcrNzWgLuUXcza11
XhScNVEUwmByYC26frg/6mDd2+ZeLbgfPkmxrv6PPtF0V/V/g937+8P9lfq/Bw++1f/dxYUVSz8K
9ZkicP1BrD7QVSVjdYGU/gbV6dNjsLJUPefqWEalJlTlE1jdUR2m1J/tos9qYSLn5ORFl0UiiKlk
R0B44ZgPvehchvNYlcclVn5DAzZfBrO+Cma+B9ZRdWLWl8wkbqOrj35hogAPcsm6HKtZa6grEoPW
581MOl5930N/O+b/2nv3/iauLG20/+ZTVJTfIRItyTcgaRHoHwGn4U0CDCZ9OQyvXJLKdo1llaKS
MB7gfPaznnXZl6qSbQihO92umSaWVLVrX9Zee12f5cPeXkhgG/KfRAzcJ5X4NF1MnjE8BzEF0rJm
DrgGOWIkWNEhtijyCWQvCVnTADKORoMpYG9anD58sscD2sPO5NkZ6HBLPQHHR+nsEMFO0rE5Y5xM
NIlVIjJJFITAPWW5EHMeoEh8iwi1exJd5/VGhTqi0/kkPVbwtwWrXaw3KkabiwCMp3OP45K6yG2l
364FuHI06oN8UTrAn25lHW7YQtwQRJ6GGM2u0FeBKLxyIwzBy7mfFv4pcZseUAlBn5WoTh1kXnY0
qtHLvwpxYahffqn/dlQlmTCMK2XSZnXSFovjVL8q7SHuriyUxKt6qCKQHO0DBJqIgsDwMkxHGBhN
vI6PxQYiYh+lqYstBMGyFGILSXQf5UsEhIZdcjh0pIkXK9CKYEg94N3bu6cbjWEqFrQZeH9y0GLg
KKa5vqNbsndPXZJ4QgJ17alpMTvs4QxM6NT08Y1JG+SEr4CUlxFZQjGx5rABuRmxdnA/cjExnAkm
H8I6YaQl7jTncGCOikln5SkbSxjTj8M181LB9SpBcBxgRw1BWsw4gi7FhjzJGI+rBMAOu1bR3wlH
G+fC1gTLjciSA2xpH8mUUtMbFjnjYj75FRaums+MjXY8LX2XjVNonTE9gUjHBU5wWjKNoeXIX0Qw
kgiJATNRcRucxUT3vhFjj4VMI5UJtqHXiOp14/QMrSRpAVHYCtUomyWFA2Q+zcc5fHY0/XhnhBYG
zGdoFPTgvjJaTmYHxZ3QxE50vo1dLvLDfOamSYch+Ghxk4uMf9s35+4oMyYEaXeZOQ4sDF8OnrVA
XG8Vi4rd1A8xKe8DUC5I6oNBuixOGE3rPv/xXYHU/qfoBL25fvv9xTj4DhRIjz5cLVJBv3w8Q6Q5
B916uK/BIMD7kmzfJzRzdz5NdG/QyCxbUisvxvMfOWUYQeL0YY8nPb5TBvP2p9Uye9NNnhTL/OAs
vkOGplss+GVoY3r7YlreZ/S9Au+ZlmrwLwBaxjbD3Zw5YurB10IbhNIUR7flQE14nTHPTvaFA2lC
NI2KUQ72ucmNZD9Kl6Ye0k8dk0lw1mSz8eKMIQEhmiAIA4xgVLzJJgLTxyfYkpszFLmTYrIidmDo
ddjemrOQCQvpI/ePtgNP/p6y9NBaWfdC0X/3sNnevufQzm9fXPKBe+FLBLAPbUSYbsH+czhw3+PT
CyIy4LmxrPPQRLgKIpw87UBYqQXWDYR9C0RaV7lw5RP9jwilq2fE/dXy6JlYKgxDLv6KY1Mfq94t
SiCd/7tPXgwf7f7449Phj7tP6K7d53/dfR58c62xu8oZYPXlP75jm3jznQjCxo34719WdG7qduS8
DBo5kpmAiBcoiN04KqYba9fdit+xa/HHXRex6+PsH91/8nDv0f0fdocvHv+0+/RnWnhjEKSV2p9q
kCmzcdn+pmOR9z8+ffKX4bOnP/546We3N93De7t7e4+fPhk+fvjj5d/9p+D5xw+xAD7ef+v2Hd4m
T1ieAMGIYeWkYAjK1HA2fbRngRCGk1E+4xNwJEcLTr00QbLKFLHp06kTAfrm8QBC6Ot8nDmRsg3Z
fD4v1IjJkj9iQtkcL9YdPuG4A6csyMsZQwc3o/wiPJ9bTw9hztFcHliyRZRwSsZB6nKVWADocsCs
9NPEQeYFDL9B/aCFX5HYdbDU4FmGiBmt8ilkU96wJFHky65aXXU2OAQEXVis4Gmkd+4rHcYRJ/t8
nKrR9poYeYtpZvoLdYU0iAmyp/j8XBuH0k8eUOfNuzNZQP6VxCNJXgmyZDbQS+r3kmQizZcSAXOa
n+SwphzSFmJwFFpeZCiPViS7Sxiam8acBEGn5xkjPciFzxIXOStl4iYyPgCGslAjWh13CcFKPO+W
ZhPEueVluQIlBZCLfgUO8hlJdA6Fx3g+cXsDWkTMc4HtaqqQhIqRaASXp8lJy9MikE490q+cFbOM
5rQ2UY2LmLS3k5/y7zqcHpXRycaGz0VRCEOHlhvkv/WDtBve+8939549fbK3W82/iXNvqE9RnpVA
Q7vkOZigSlWfAijs8iSDgZS1tTT567MnojCqGsIbFvU/ujJNmBE6k+ZFzoZ/yQ+j7Yk8JQHBIh5L
3cN8HNE4bSiAHhzu/ePJA3GyIk89srHfCe/DmOv3sc3M7nvw9OkPj3eHT+7/tOvvJA2hFecgRZJD
kEPB0uJQgFTizCOs7N8Ex9bRmkOoJaW7pxVQJEeLJIoNkmN6KscwYwAqs7VEMp4iN0taYjY5BApz
OpksPEjtPmkA+XHap00HsMd9n3Wjpyxur/cSDihz83A0fy5bR8b8iFa1QISo9NxFmk4KYANASbR2
9oO3ACT0iPcFcWfiview0UOhpoFNUmISBUCDR2eSYFTQhpu5dhQ5CbIXQxOBwtA3lrZWS8mdCv1W
nEdVZktiksy68qXvFHaDRM6UYpvA4Z60BdR3ljx+RgS7ZB2GBhONoCMwX64l2l9jOTO4V8HkzvLm
Sa376mR+iTUZq9SzPvbCYbT9oCWBCk4102ps7jtWAJe6eJJ44SCfVV+Hiu8aOmErEbjYWKRjEBKS
Cc0uNCGVc4KkL1oX6kJXMWWVqfj1obVjZZAk25I5kRoRooQTOEhOkTgmlh/xl/BR6hriJeNcVvRV
8ZPzBa/Z63yBvcLeH3AyqBLZAI8sHTteFr4pB5dWeGOJ+sp0uuiBG8SwbuiGJI0yH7vn6bYNLFTv
JC8FD6ulBG4g5y2SIHKSDjCzTM0n6f9Qj0HTrpX2g2mxmhzQOUmj/p6O4imJtPePU2pIgyKySYfZ
mYcHQwcxQezFCkYkvZDds7259U2M306TPiLecyysd5mNj2b5L4DWxV7wbdhgOAkVacNsMJPnwYx9
yYCj7CQ4jz1xB67WpnxLA4Sq5E3yjyjNMBmSJrB96/bAImFeIgJiZ/tVkGB5f/I6pVGSXF/MxS48
YEWKpnvp6DtgRui8+fdwIgPv3NpSsx/xQkQ27IshSFOLO0jXxAYYEY0kW/1tnvet/k5XOBp2gidO
ZzccLYrTEoUQbGAAUHV44josVQBYfyWN9a/y87NFdnDBQNE/LhJg8H/qTjzIJYaBWPxrYNhij/jO
Vdiz8rN9DgMetY62Ww5+sZuMGBELAYb+21f7Hc9g7hM7QowIoogrEybpW7NCushpECwrho56jqKc
zmdDG4GmXlrYjB//U7+86Wmyv/vgEWn2B/khjAr7KueDC+w6RVvGmMggFVrenzd+0nHcOFW7Cu4f
YslDAOS94Pm6lsIYg0ExS21Dltck2cAzsDFPZ9mU/QMC0XiQsSHcNcQRScWsJwpHx1VD4BTfHlsg
XRmEZgJ1TTG7NxsdyNyIMbBz8FHn/BTM53LIS5mQs48KKc3mxbOQvYGwMvFrR7yD9FusA8sxjqTr
6+fpFyNDNAKyijHVODUw2cwYha0PGKqS925YiMBP+zxLjwPzeZ+PTOznaXaYL5E+nOnJzQe3r4Pg
APRdW06UT5bplGXUpYgEi9eqcQAXAuZuanAsFtpUfA435Ey64dqiJcr1vAqE2w8A/reGYKKho80J
G3zc2oGCU/4M5TD++myv64ta8HQsoa1gSvx2D62dvA9SUWww+8VMZrzTRzEQX78jPQgLNIRiDPfa
lyEIaKq5IoEMVSbZsY1YyKWxsBIIwcaRJmtMwuLMWUaa4xQZ7niZsxMlwVKK9wQQFmdw0WtBhyg1
XvVubvfZ3g9s7fNMYY0tChwiYA1qW56qC5JaNTcAd8BvRC+YUT/u795/2PNmQAA/sF4jA3bv6sHG
C3iA4+ysjMR4EkqIQXCGYjFS8oRaT7NPvOOnxy9+4to/puUesUcNeawxpK+fKNL7v1KsYKh/M3j+
FEfELB4sxpWrMdxNPK9+cCc0Atpf2GmZmFTZ67h2hacMNULUozArzDYmggiAABiu4eFDQ2+QoAh2
6TdXHaUlE00y75MO7OLbqoAbSAhJZYGWLv2ZBS7WRcUgsi9hIy4sDl4cDs6Fjlt2JJTVazeIJa3E
zuHrFrRc02JnVbcjcBVaYZEqFBqh4/ksJOFDMxPwDpgVp0nQZhSYxPV2Bg0WZteWYMDAecKy7Tyl
iUlGKphMiYa4IBVeaBnPoC3VzdUg4cUGpTPSA+CvEUQdWI5I1HrNoA6JGM6pazccA7zB1W9W0JD8
GMV+hT6JiM/bHgDrIkueVQhzmYLU3JEVdggNC8H62lyckGgMxOq1gAAjGfiYpjZevwVbFkzpdgza
mLZyON93Z2MKIh/5rcT7/AEpboIBF+3oBsHUUwY91eoCyR8V9V7OAkk07yas0ztymdiRJLDLgX0h
QKR17/WQqiJQNfh81pU38FI4dWrQ5C1qLiNQReRoQpBls8dagweEq+Z6a+xiFV7bPi+8IhC0GYd2
3VsCRsMRy7D8DcwndJoZe2UbIZAsUCNK9CO/IaqoK1p/jStnybayUmwwBU7kdBQAJ9opzfoCeERY
zMvr7TnrfQerMp32kz2cG8Qc09CE8mJR/E+KmFgHfCwnptgdlHv6CbK7PkAz4zMSYVyx6Nl1DJA3
HOgzFOZMSCZ5pjNIEN1WBhsmU3pALOTMbzsvBQT7ZAN1QVT4HUCzCLU3USu6gVTo60k1++7iUx3b
LwhhZpaUri0NJRWkhA3X6kyNi9KrCMR67njL1xJRIj3SJUtenDNmgZF66GRot63vKeNIer/yshio
SuL1ajaUH9qkWtL7o9k6PystP4A6WvZrmO8KSjoYnKaLWSV212JYXbY4vHnYin97/OLR059fOJh7
Y6diffCyE+a6uvtoKf47eovkjziM5ylt+WnSjoUIkgB7cTNersRL6NzpiZCmL8cpUHmNyFK8mCRF
P2VwNzuA1tQKcxoB0dNrDkfxx40IzZV36FHnS4IRC8iypJGsY6ru14KUfQ6wiz2+m9xfaCRv7B1V
l5xnCO3rvNxB0YYgWWVsrnapA9BMGOcXA4B5RPTJsFOhgUT9wXJTTFfStdBy1K3/HhhgGn6NbREN
N1QU3iCGOAiE5UjXMPZA5rHtR+dR9G3kgfU4HDq/NPgtTLGf5fU7Z3lwR2B/q90Z/BaW2XDM+G4S
RGwMBiMklcnih26LOLXIbfp8dlD4YlS2z+URlkVnydv3rW5Sb8+6Uk9vast9CK7pMjaPZAtKB/tS
cbFdT3WqEqb72wp2xbc2LIPcd72+CA0LYfe6ZThnKfTeeCHCZ6r7Ux+wr4O7LX5mnp7O2sLYT4rX
teplB9zs7mLRzmjyYhZDF3gf0t7cDptFc+5mDpnxfjLwaZbTv8FA6JPrZSWkHlc9P6xyXNROCHUz
s1XtLRb/fcKGI5SzGXz5vlrRwGdqvQ9CzH2uH6JMhXe4QQ2S63ruhhtXBZ/IBeaBA9h5Ix+bjsnv
ijffTs5mYeRMlAe4HM9lm2nozkA70w5JLd5g4zkxg+VwRiIWScNcEa/TL46NisVg78n9bcyS3A+d
5lIT+l5JQ/UhYU7Cp976b4kfL84Y1qZN8xBlxtaWlyv4ZUR374YNSbr5TCogw4+ijhPpwltq+H2c
rYvr6XGbplaPBr+d48lDC11MmM1g0C1PHjiNMBdhk3gmKPHgqaZhf8isA5YFG2XgF7Nbpa5fQ1y8
OUNfiv/athl9Vw1sOl9yUzdjLO/ApgWzH0woMwSOIGQKAjxCzjBVsPkwy12aRhBm1IrBwaOZOkrH
DEljPG1ER7wDrwcsJeIo4J8R4TMLdV29G0WFtW0OYFk/Ha5m+RsHALAmG+l6pUP+GK8m4rmQgQB6
KeBzvsWXHrUA4W4Moe/tlRvFeJkteyL+RclI192w+ppfh62kQANymxBubT5iGBVUhZGwyHYt1KsS
RtauDt8BGnhEA0Xa+eJusr25CTgzj7OALzUoC8GBlUC59dg0FrqdS40yObFZ2vUra/BTb+W/7zuV
GuhaQQZmIW6jUhK+jnNT5hNaqzcM6/MGVV3HxDoFkORlv6/DeNWpyWG6Fo7jBSGEKhTLEklL2k6/
/8p4FW2MvyIsMa/bnLvevMZGJw0Kh6K6xv78lSnMTX4qOhbF1h2aTviwlOrUFg0n/nvY2qwxZ3KD
5d4pSum0LMIQs1HGOvtcSliTjuK3NZuo7/rl60skJmcXSvRTsDevxzMbbdY/BxIoaBOHiVDL3VrY
qDBpvLo/3i4rufIaQXjxo+X2OHi07Vj4cMGBzv4zcxAWNfFREbcipQeG4wjoJwgLen/3rVIgyyg2
8/dptcccvR8GbwS+FDMF+hwFBNcxRUI0hinK2ko5JWCDPfqwQuFmSbUAj+oVBz1gXvT4d867kI3P
dir4Gq0dKEVpxyU0QelFqPI6dm79+QiG7trRntxVW0Q9z1RQEjxAlcYWn6RvjIzanVeB0BxrDdbS
zFaPFzcER1gd1BUGe0pzXNdBJeByZNpXvuKinQeDB/B3dJFnGqB9MW9ah5FwXmsP02VKjVGHiWvN
ak3Wex/gezVl6eISYBwNh/WgXfSaSvIqrnPSenGtP1Dtaspwx9VwwNrVeNC6N4a5vtdlF3a6yUee
wq7VGEYRV1O5sQZycafx0GELrj9vG1upnLo3UWAyPoYvxNXQDWWF3hCApcywdrCuV5m0L2up3gFa
DAbfDruuC7tIMLzXbnfW62JVm4fjaes5gAXYJ1GA/bftIK/Agz3eje+qUX0Df7gMXUesroGy6/nr
uFwQ6acg7CZSffnq1xEqyHNosmMDwUbDvhTJblZJ9ubFJKuR97+WYFnYyaVKqSBmuUB/AduSkf65
qZIhF1mUjDLNO2NHVzfRMwbzEwgW/UkmQiSzycqMWF8YIehM25G/XWvs52A6taLw7u3tptc3we/g
Em3fv2jNbbgqRwlU3kC8iYHJwr7qqtepr6FhPvHQ8oUM4lLNPYOh8F30DckSXPjsHlKPmh6vf/v+
fCbn1gF4V0ComTSCHVVoNtXIDUWnEXzXpH2YzhNtRfQWnDNLS3YwG1aKciVprQjnGjZplr0M+YNf
hLCbRJQmP9GUd6MfPGN1P73/VD4k2QTXrjkvrwzrrXZXzSODhLP4vq2K4Grz4O10qTvdASB3XeIY
0AfN2SIkbs+HOYnL8XwweHo6yyac8fYonVrAJWnR7E+2pyxR08N5yX0zTlEcaKqi2nwY0GqQBJmb
cuClwF2BI5fNNdKwZmYG/tVHbGQyP9AyLY95h4OKXEyhhyJQiIP9+epkPnQjplWwEex3KmG9LmMH
zkuO0DwQh7XFyyGmw7k8l1kqikg9SVfSfYJ0FHuDeLwLuN+Z+NMRUmrypbg6k7/l0DslrLLrvcYA
n5boCxoyUpegrziMOK4JYC9YKOY/IvqkhMoN7d4NjZcryyPaghKSLnlSzJsQT4lBSJa/z8SW7Cgp
sGMvge7jsrqqkZOWu8KS/JyWZc4jzaXkSonMyjNTwliTlgBFwShwr9BAzaDogEWbMswDouslli0d
EVEUnK+10hgVjFBdjxJMgLZghPOUNC0OD7NJL59583nBKf5dl4Behzoa0XQfG8uC+5OjEH0nfevI
whpwpQU20Ss0GJR+LWqORbZCDJO81DaS9nHOhbpoXrrJZFGwZYH2I0LKO5yf4d7RKsbj1fyMA+ix
dqToSvIGjAuIbdVaWwc0sUeR+uyib8GmdQiIQZA1oZnxizDDbEwzDUVAatlpkNbQpm6mC47g60gA
qIW/ut2GvWf7Wa28lq1MpDwY3B8Vi6Vs63v3XAzQLrZeakvzVdm0w0CXhwXAjFO0Ua5hCY4dtHk6
DWcRM8ab54gYm8QslkerZSkbl+HdONEXPyenmQQMCsCKzizHz0c2AEavItLjF7Q1QjqzEmHsxZbA
mwS4FYzskeoG6WptMd6J3G+EsDKlBwEvU+o9J7lfkxAbgCyE/CcwTIH5jjl2TZNMAjBH8C0M0/HE
tk407OTyV8eHMDh4eJ5miHt6dz9aZHgqj83F2F+mx1lc1mHEBdDxb7tmhxw2NSrCV9QqVggdty/u
gF5YuNNul+IN/FboTaEEJDPCrJldvkHvp7Pq3p2GiA8t9S0RH1Go1uUiPlCCnKSmGftQPzTww+By
1gV+8InAQcjrIigsR97ioysBEw8ePul8QNx1LbKins5PO7TyjtAIq0Hy2Zt5UboUIzan2oayEx0h
2gtid58zMENyz8PWmHrkzyAhXRXm8NFUsRToYVE3bPGrvkX6ir2KFvtgIAwa+tAYy6EmQo3lAEWF
te7xGfXu/9wJNQbz2OG/3apBQXlPNdZBvg5G5WqdVe+0HyKHgOy7QWUH1iZS92IwiZEEz755or/5
MIcX0ZptxzEG8qV/+rIxGR8QjaGbb100xoVxGCQ2f0gAxkU+6wZKsz+bQzQuHxZRp329V76s3BkT
j94Zkc468tF7K8RTJaBaPImu9YeGcUh5DQH7aAoxcFvVzWhdoZXTTn/nfRs/Ysvp/edrjAtPj9tL
ft67z9eo9xZ2Ug08CC9HspNstDokmgWrVkdhGPshdQ8R/FEL/QgvURSaf28wFdT7bcwmig2Ib6vY
3i8ZY+M536wtaxmEzHQTJVD6Q+iP/vBBvZ5yPiy0xua0wgeqYvMnCK9p4HJ1LmpCQ4XFREA/5TTL
5u0mgJCtWx0nIdmjZjM+Sede2ioj+ap+Mww267BM2ZBHEmrXGmPbHTWvmOsNGxOjDkS9SOmPJT3B
B5tUvTJEQNzGvUbgFHjirW0xNPTZC2bQUBDYpukbGKDqlMBDFdjsGzSqCwxQNgF0J0Yt89QYUMbM
xM3QXZ6gRQbORVwub+xKXT43qq4tVFPfGuNywj3Fd7EnGQHVTVzywvAZ/KygPcl1Mz45UUmftywD
H5Djw+qDUB5H/KZ8lBcWkakfvIIfK3zaQj2atsbtzY4L+AhgZiGgNfNy4uGGTk5PkOwhRtxfug13
MeZ7J7LyskU34UzKCsI+U2i1EbDGITXxLpG/6m35xa7A7oIUuQJg7OmoAtVW/CDANiYtov1u/E5d
A3LjkJprj6slUf3tR9kb3PJujcvAF2MR37RpX/XjhiNPxGkA05wUgdPWu+JiooZEJmpwJ/DC4IZ4
S1Qxic3Ic9dl/08qPZd9ig1JU97IHvtEzLJnRfSaVMur1qXv6jrJywNUYldLAkQpGMTBV2WsjNuF
ShTDbsxZOmKwlybgnHSuY7id/Avxk3ibm4WNGxczZ5pEtcwiqr7mOcdVOeiNCYlJ3nEzPsp/6Ytf
XWXJc+Wp2mmtNn5B1czgQllzKNsVY4K5vd/1hYbknLu5udlNWt9R288NX7rZyWdXvYSLW//aN5ft
xPbmTerEkyJRr/26Prz/SOqA/7WBOuCx/S2Jg5UESVC9m+CZIZ2kziZ//llnz18iggMXjugDSQ3n
9zWTFUfvNVSiPGhosb6avqCfBMTUCh2xq9cCW9gR/L7eboUmGvvpCKX515h4zJHtvdB31ekckZTv
WOvpD/Sp0/dFldkpXH9ZQwTzJajSUNgFZp1PSl8dNuBKRI91FtZIjXrYL86GLsYuiKhzSgLO6sQ0
hYp2sF5vw0rwUbB+s/It5/qAa2c4wxHgmDNBqG1N/dJHVVInIGm79WbPc9kOm+eJgUjCfE6BOWCZ
dWM1Q7Kv94LI6d9Vn1ilGUMgYgwIXiV2bDCaE0dAA+92hXKQLBqLo6dYNjXlg1MNwYszFLlvbBnH
mnogQTZNIv+zqS2HhmyrziOtOm/M4MlhbrVmPnKBPkQSjyn1k0jY1C2ukSdgV2uE7ksL2MZAAmu2
nc8+uLmKBro+pFlikD12A/07V1TFeiiyDymuAZXGIcXWIxMGI5jTMKJ2TSgtnqlHUh1iUll8xhSv
0YpRy45v7BOxjY85kldjVK678PT0MHrj+RWV5HVhZmW9pNJ7b+t0sbsh0mtUWLYan61BOYqH3TA9
/Wx+lJ0Apm04X40akgSCUGZtTIOXm1voRBGs6o9ozOOJBD5dGHviXJso21lXcw1Gpj9cFLJ7HDDW
QxeN7KdHVCSsG9Sbuh078ilEsRu8tSrxG9F96+KogwO0HtdxYQsI4g5aiOM9zEVRj+oLHmmM9JDb
3NT5uyuxHXKfBXjUG49DPPR3/3M92kNuISZahm9tiv6QO2NZsmlYgYNZHmHRwup734k4YKzO6dZl
PbPB9hxuAI4gESUGqSShJXptcEmT76LD9ArCtdadSL3emYpYfQjzQSfEkaof2pE/pCoZxwX01qem
aH/WycLeJLb2joj3BHk6vph7Vb2BjkVSZ1BhiHtrJovLByuvaWCPbnHRoutSEN7fSZ6RKHN3407y
aLmcI0e91Y0SYjD2TvUdXkLuNNnbVNWtOda7UbHkZBge1+cbvc4L4qyFb14qbNNIL+BL8Q5ZF8sp
BreUicwasWDBpi12QQRnxaZ8UXAo3hufqpeI9WyI8WyW/S8Th3BRROhl1Mam2NDze6Qm7XJZLDI+
FH3RA2/ZbrZOaD6jRSMVDDgCZr/ID4+WAoc9MXAlCUJZE9fGD6x7BxCZwpoqmAwOxNF4Arbdw/8B
WuDgpFoA1MECAVur+bpXcOwAYpa+CuHVehKbJCFQAd50EDuzYsy1P22WdNosDXSyeq2NjFlrjAgX
SE5D/c+w4py161xK+JCw3rqygX99dWTHkdafUI47hSExXU1I5WNqkDTHhKIiwiOOnHobnzyXz0la
U6RV9rK+vjEdqW6gn7GOXck+8Mr3ZmSMDV+oaUx1TxXeSNw/4G9O+FujHOA6LzGEWjs/ESpe3HV5
UM3NVDOg1hFKPHqaOebsMMNhItQQpKpwcHPz/PwSzI6R1DmTE2VUDVlCZ3R5Wd5f6plVvt+X2mDr
Jv9XsM+qizzQ6g9m6wf0i5Y+rgVGd3me9fBv3jpVa2ZTHtrqQBrSW36RKu5srcAuuRPt/rqBtSHY
j+SOEFg26Bmi8bmuedWuSyJkrfLF+o1dLCXb927jWuaxp/eTkBuU9V/Or9KshM6FFohBEmt0tLgG
1/+itLCP9j5rV9bZspvczyKEARCCzwe3Uv0yXbLjc3Y4nKgHdMho11VtKto7rinMGeqD16bsnD76
Xq1NycCFOE9PCrUTbeh1qzDCwfUstKT6XnSbtifiY58Vc1QnzE5QBENC4R1CrC8K4qNofRUUlG44
5ZDo7M0YhYX2R6sJien73SSdnqZnpdRXl1hwFN3IUBwE8hNeV6m+YZUjuFU1vUpdlYKhlv43qLvC
yHELKfAhwHCwrI4YXqKbHOaCBUnjyN8wjDIeGa2Q5gCkA/CGbLrskQbSK1clZ04vyo6U7tWau8jA
cWVKZAY08B3pZXLTQS65CVItQ4be9zbkaXaw5L5rjRCF/XSNuealqvVXpa8S0gffDPfbOaxS3quV
NM5jUd7XXCVNnzFPw6bfN7kt+U3i2l2EBlMGTsJf+vxnRP3gJfSGkJtcv66t/lGIypVUl25XCJ8T
B5q3C7dxN2zE34d3ckQKsfhiPtSOuSq4kRGV7jXCvz+rAcDFSMSwjDHaNNcWPOBiBKhTxnZ9mNq5
GZX++8m+ms5ZJNsXuEm1W0qyiGDpL4+gNwjY+KlRsVndURNkdYJal7oVNTtH0wsEhZXerwUSZxFc
bRC7XjfQ8+gvEc0SDsL0b1GsK0EpF8SeOMSW84ybFTdB1bzpFciwV5UIVV9lblzMz4ajsL5r6IcK
exM34ZWBT5LbBqCbifLWFHgJ4Hj7KuLXjZgqpnb2QZvzFTKxrDThu3fCIPI5sTugcqMmyMz5eioY
xWzOYglVbDhIrJlKjgc3s9VjOhZGyCkwb5I2q5eughOnb1hNRQAd91D/nXRGY6OlI3mG9cDS0dum
0+JUEm/l9GBkUQZK7tckQMhenpsxLug6cc+Pe0g7XsVv5SC95BvPvPLJG06v5Rn+7ucHP+y+2PN2
KImz858RXo+pb7+7PnqXjCAMx28K7rUC2rZIklXA7N8yyFKd0Z6cUb6pVgcZVSvtJw1bmBR1tuO/
qlsIVWRV4bnBguVmqr7/Qtb/YbyfJgWcP2T6+OrbELMnFlZl0hm6hu4METSypRHZ3eTGmlXh2UWk
EJrBNPHxFf9cHA9JIIe61X7XAPllPtmIoN9SexW4L47L1qNtiw6ib+h/8kwk2WG4f9Qb7zUPm/lj
7JoiDWkmZ4ctUt01FZ1RNmH0rq1+P3jpK1ccI2iAf78rN4THGLEsjuYKqSSISAsxvphODA6W0dWM
MuQuhaP56s5XHUCsIZQYsGw5MUlADg/x3bvj1++qZtPjbvIaksDxa2lhiLI+7a/ufhXOffsY2yuw
JHf6Ehj3Lnldh3t7bwPyvid0PkpM0m5wDVLcJTBHz2eHD+iPmKbFj9UUWRc8+bSkZ2mk06m5TvVR
c4rkE+2U9/mhU6vbBkwQ1EvdOytJsn3Bf7Py4DlJRccIHvr5yeO/D3efPX3wKLidZ33yLpHQN4Rk
hqZ1EW1od7Q3ecq+fDk+OGyjbmDn1bWTYqIlBP1Ulas5vF43HHwQKqxJThOwoccGVt8LsYRIQF9Y
pm9WugJJ6yvz0bY6HLgX7AcS7H4oXXOmRmPVxORwUZxKDUHoAyIkdmuSuXtFGxXuWNWAmoEU1pqW
wcDwnOLLQMsZgHPxo6gs9g4tlsIv4rJ27hUByrfCNEPXwNu06h/wl6Tub9ejr0OSH1ugRlCqT2oI
SsKq2Fa/fIm5fSUiViT1wx1FkjTePxzB3MeedKjMSJnjJiPuRJ39HhGzO5ubctKLUmfIYWmytWm/
mNIgStKCccUWGelVf9rcFNG0A/Wm67Dytf2DYrVYHqnSxxUnWRJZzWYil4J3klywhegtN59sjKzN
TD/iJmxPGNT1G9q/7c1+/9bqG2FO7/J3YjbN72Ccrzp9LYtcTfCRUd1ttFpgHoLbUdp5sRxmv3zR
5qeE7XeTnW7SUthxXm4LlUm1LqhOLwq+LyMlsHVO413pvjf9YhT65Vbl87Z9ftXc4C/W023qqYiE
MAGgIzzx0DsdkSLMZJQZ7TkgMZsvwRL74AkzCDI/qJ3KIG6uHwRG4HXFsEcCbyYMgvcs85egqppU
9DEtUkeLRPZRxos1S9pWE45UIWZjYeMIT0lJxIaVKfTEeAWd+Yw6ZXjThk6anGO7WrTurToZO3NF
MzlXogQCLdaeC+yUPIN/wgzeGtIa4H+vLvPIN3hkK7qXrZRY26xxlV1TlzHqBQSgTRolbikleptN
wHJ1M9kSdR1jRNXdNZtG23+5+cpe4Wai+QE/J5UuiZoifJy6VN0hMYfiEp0VitzVkolcbl5K5ubY
/G+EqxOdTVZjOoOkZa4w31hS1WrXoHq7lgvQNzBlg8vgIJXmOZDKM/G2L+b5VRkDLikAEtvaZn4B
wvYFqInhJXizKK5EjYQxRhYLGkk4EofBnYnbr3a2lUEP3wV+ra3bw5sVLo1+/H87fa4i65hTpEE5
bSfWKHjKGyjXdfYylOtaGvJh5QvQ8peqKvJAWFGCMtgvVyftBt4VW658m8m3d9d1JPa8tdbIQIG0
o3ZVdjKrLHRIfPxt8Lr3tRzwsJNfuNkJOC1tCF8a42RF02rr4JPkuROjTKyYjVsDr4ER+Q+/n6u/
oXmLPYbn3ygX441pPuovyk/3DmJMm7dv3uT/0lX97+b21s0/bN3a2by9devWre2v/7C5dfPm5td/
SDY/XRfWXyuEQibJHxZFsTzvvot+/51eALCAdsRs+M41+/jLKh/7T1wjyH9cTkuFvmCVEz8OBm99
vZNugITRjatpdGMIiK4vsvT+zu9p2/zbXE37HwgRn2//72xtb+/U9v/Nq/3/Wa4vv3iZQghsT7L5
ImOzXefVtY2NLxjORSBE1EwjdWB9oZ8V7PFBJSBUu+670thWe6vLja1mxDjEe4t2t/o7Sft1nmoV
NIX1gxzny/hJhWiUgC0Vj6kUs/0XVlAsLPUmWGP8tdY6EAgbCNnmScrLciU2+R8zkhW5Ka1r685z
rv1ppYcFbmZRQIjEiFkr4qqDPfaoZRNuA5wuJzG3ozVo0dnUfJ6uUN+sgsmu3gDS6oAuk7/OuC1X
glLgxxoLzkrdwxBBmp7kp39g6y+7J2TJ2pNivAKUDjIFaC5Q/jpS71goXvKyW026r6Qj1FBYzpir
cWF4i0zFeptvLcZME/R/7u9s/J/7N1GXjVTT+SKfLbktBsUitSJNVii+Vy7P4EDNRwuMhi0ncBIH
Yw9KCnIDQYMGogYy8pPJGSJJm9aMdHlEUEAbZcQ8TrgwwmnluqhSGUMrQwXk1OoooploA1Il7nCV
l0c+74hb0oBIXusHR/RvtvE9qd8HxZt+gtAsV6UW6JUzNqulyXcFTLt7ez/22EM6cfusRPFHpViu
mzniO/cThvXpEA1mqJPJikw06dxCuEwSJqC2AdHvekQH8zwbc5IV4OCETDlqU8qkGfl8+eW6Os/t
XZhi7T4rGg08s6jaMfQooWsIykf5ZJIp/EVqVO5Xmfa/bMEHj5L28+8fJH/65uafOr66XFSSClXl
9itVovZh5aetujS+w825ermZH7WI9QLyz6syX02nHH+wn56Wvem4tyj3Q47k9wBuGE7HQ9wwpmkt
koMMYTJZbCbZl/WyKp+MG8i+7nGG7cfN7T/A1BbPpDrZQqv9QYllcFOr+2flyxbV2q1w+wjD4egJ
eWXXJ7F1JJJjvuLCzmKVKZNHz37YJQWSKyCCl6A7zByEMwtmIdZAqXQ2scGYZVf743m71IGH3W8y
yVFCccBNcQ13nR3E2HJZa+zdzLhfKWEnOW2w9mut46B2ZjV8CH9naMtZMeuhX57RUaM014dZ6UnW
ClQzCZr7S6pSz5ZmfqBP92eTRUFbfrwoyrIHrppPBeJBlkbJoDzj+oUoTPraekpCbpk8+InraMjM
fMVNSkXE/fEYYKA8jdwU8CXp/UvawVITdZTRJoA9B+7YQ7gRxfLx5OEPcBRMGZerxOymS1kEbkfy
0hRIiof34HFUNZzLS0ihi3ymthZm+raDJJrmi+AEoxbAAA6IK/gpxByjFHtGHDlbSPizL4/O9KcF
2mfhRhrAppKOSi5ag3ZO0im87FCaifRAdr18hpmmyUR17/r21aAhelfpOhvEm3ARYi3pUdK8cb1n
xEeUzt2ealXXpK3U0qk00mW8TmGcgM5DmBoTjbixedfNp8XZiRYrT1XmkYm7qOh80taC8wlHX/k7
eb0ePtkT4uIDe58rsy+8VY1FCPRMBBaVHtJKzXrXCgoWr+bB4kayCT2aIawCpUn6166xgwv+NASz
DAb3F6TN8ZdWdlaTyQYT7KcFqW+P7Czdyw9nvIX/ijPSNDRUtbXKKw3fLUh9a2p+d3z0UzHJ4h+D
krdv42q53SSqgdsN6mJ1k59n+Rv4ESuvEm+PnFYPeO26ifz3O2xftPIwP8zBY88wtmyyxxDL3eQ5
ifR4/x4Ce92gpAlu1E3F3hiJit3kb+lsWdqQu9cA0AGH2E9qGRoLH4fX13YqvCIqSQdhVCcpaIcI
6GReIFGpI4WHD2Z2Ggz5FC6GdhS0wyAQRDu6ieb7BoOFolvwCRI81rcG9ae2xFFosBdtgmk+zsXW
vQBBQ0TgEwGd1oKObRLQIyNrIHBwSwUSCEsrIVspYruCNMZ4k4HTzxQLeBvkaYmiKbRSti/seiTW
W6l/u5iZ4MOHk6+Qa/GFabm8JjC6x5mAQyJudcKRHiGi6ZcvpR58+yHwQGCk4DjJB8WcRJpngM9M
p7u/dJPdX0gbwtJks9VJ8mKKxceUPCNRz1X82kieYggSCCPqzXY/eZ7yMZwy1KxUFV4WEyRlp1Mu
4zsrkvFqARBc144Njs5PPmJLk6bgQexv8xsUQlYOAP05TU5wUhHrnrpS8clPxFSkaurBaqoKkknW
NJ7XOfEfZnt6aBbUSKmpiqSgSUM05K1tZLZ11w82uHVHblUK4w1YejBjWXXBqk72o5Ki+6hq3E34
LNxAIQcUmuNGWFR3hcLL45yRjcXbxYk6dCS8BuYt6jrP1FmgsHvqIkBtVHZcG88PNceY3KyOcJW/
siwDGkNdbG6sxXozNmxGy5hVCo/T4FpSstm0zxN448UfzmFkJfMibuqvUOfo8dLDeMPTrEfb37LR
sx8eh/Ng4yLCpO2bwDQh+0cKU5cBEjWDGKjOwFqv03jD/rLUAYlgg5vZD6q57g9sW8s+lT2qVM77
j5V5FZtZZLatz23xSrAUY+qrEfkoO0pf57Rynb6Uv273+539gPYtGjjUb4hKzekMsU876ZWGeIvu
O8fSaxJLZYTJ40OaWONJEH4cLDvjttMZm83SERh5m5usiS2jjBa+I8OTAFa0guDDHIKv2xRuOuPy
t/sSZHD/x2dPEo51KxUBOp28xpogrYdkyEV6mtgzAjzNKfg4eQyfd5/dSqPW0XbLRUqRDtCCMXdj
q7/lv32134GKLbsALg94pCJGjerpGD5xpUrPrAK40ZTgbHs70IJO1xlUUltP1kI8czILiHAgPgwt
m5DYIZZOZlIkVpUue1JYOiy57OezuiIDYKyyRsqztk/LIcf4j7JeHFgsfkJJDEZ4/TUrlI7mAlXS
gvwr4hmNlCSxqiyndKdtOdm4XgI9ERGaGi6d1xe2LRYZaW3+RsTIraiqzzvrtUhgkYqN0t3n69W0
Dvlsoqv0iJZdZPSKfB6J5ur7ykJlkYfDGpAsz2oOM185uLwoXpXll0dKPBW5P7zPMkudQNRQmDo6
OFwJUA6J29l+ZRCCnoWFVUID5uCiu8PNOYhyBeSOCrm55vxdHP4WiqCGg7JOmlM3eoj0iKYRPFh5
WxDNJIcafh+JZKvP1LIa9ec1qLDm0h4fIPlHMDlciyOTmaNJbshGpacrZb2BMBx9UX9IU3Do2fPS
oc6DtD0PB92ulloNsA5gPmDmSfttpmUvDzSM5RzCBZP678a2A1q9E2/MU421eZ2XvKcU6ijenK1a
oxfVq/H4DErNQON5eV1rBzs9YE+2ZzZ5prOvhP7KY1v6DVGpG8/JUdrOw93v7//844vhX3efAyU1
8M8bAnmwgwYDJx7yclG/rB3begOayq3tV5doZufCZnZe1ZDJlVwd+I/svsFAvx8y4IIRpA2/bNsf
lYjvD98Rl94FdGNFKgbxELH1TNjgehF09lTsnl2u3UGHDA6oJbJfRIuhZWNCBqmVy2zOJlo9SJer
eYcP4LKYpsvQgpHP3ENK9AwcSUfmYrHP1mALHj3J0lmZtHA775RWV9i2yL7g3RXW3TrHchsd48TU
Qx5W465WcQg8VYP4I33+21jXj3Tye11HyVIXy5dlBnlVz7jAu+TswE4hcGZY1mArlQ1ind7ewbZR
8AGzzZonia1oDRZNKYuwVnLwtUFdZwKcocvaAAIq95Md2hC8scb2D5p3W7ayQoyRFGZPVvvhLOaD
wdH8OBsM7v/443Dv52fPnj5/sfuQ/nrsAn8sMP783SvjsD8UaJB61VbzEnWdN1FAS5a8JPAVS5Cr
ZCHB/ccqjO4/NT7LwmAzEH+d5zgZjmKdTu3Vi6QtjIAj1ViaidS0Jt1MqsQIX7FKRw69bkX7D3ui
wnY0HYY/DJIP2ACXE5HWSiyBREKNQCCJ2gqODu1cnKAi9sRiVbYrmSuCJkSUAsQYP61Dm1ZfyuIZ
v88GlLxFB5L3VUBhbm9m0ApDTKO+soaA4GL4sBaoZhna/QYDDQHz5zDfp2lI7dNsBHslf8fH0FDx
j54/ffpiz8LjDNY3aKVxerjXaCucg7ItVHLpAYK0VTyOa33IUeOKfQgvjU2s36rkYMLtcXY2iK2u
7o7mhMbQTHrvYjnXFkDO1vBht8/bVYSkxlH7nyVEkGewHVY24aomLn+RXqiJIKGpr/PKKuxVycz2
zSCxbcJ2LPjMGuzdfB40NkGLovW6bW3QTzeE69CJPe9EpptDcqyu1PCev3HIFW4UoIZlwPrdgZhl
L4cZjfEazI5eabUYl3MXLxslt/LPM1p4Z3hXlh2cy02+gcbz16hAT8+7iXCTth8+knpIFqyCC9gD
d9lo1gcrqKk79V7QGcTRnjBeB4yjERsF2kbU58HgLyi9kk7r2kXLijsE54ILjFAxW4QitW6zHbB2
YPI0Bt0KJX1PPkvI1sPSfBBrSYhEmDI9rC8eOnkBUU1KUFKze6S22Gs9RGtXvCoYXDSwYDTxZGEo
8TfU8/iL65f2iLgX69kjuHDDdHpYLIi9nAQNd9avzM6/68o0DuxffmVK03+HxnzZZVe2eUkcCETF
o3felKzrZXxKX9jlyu2um9a/4EjHMIQtTtJlGuY024kUpi/SnYPBW6IQAPgme/zg+1ifPUrLI1YZ
5Ncov0Z+66/m9K6MXxgc1pIYrbccwLqb/29WzY8W2CFN2dp+5RO4GXQgBHhEXq77+WOSM6sZgboo
4pGAuMAqN3IBIdoPA1NHWUvSFkEkNity3QWpvhDiwwjYeD2FoK71x0lbdj+Ar5mqXCgNV7LLNHPg
sFjmrJ6bWYbtfa6ynaqV2lAs84+k9CufPdomyWiShCfp9qLhlkiOCJtZHpFwfnjkXnmQT5cMMnRH
tCKbNucDUVu1OLvSqC2fVgoXkFqNC025S9o+sElREPCaxGtxtWn9AvNaEyH7Mp6hjKc+0e8bSYSX
x7zaQ3pojHrSGYqQ8ASAPka0V08+mD4u73NZQz+ck1UnoQ9p+dyhCxOHf3bofGmovWIyNbXCt1Qz
ZR9auFc6Q+YQVFaXwJUmakZV40GbFNj0ZMQaLN/PRpSwtf3zTXD76g7SzxvOvnGSlyxIdfqXXJUL
DIqfbEOvn+ztiyd7+wPI7AJD6288oMA0N5T0uXJ4mNJeOQRSHYNiEt8d8qIfN+RbM4danIh9M7ZQ
ij9w4B1R6pnjxCp2hrFJ3mInJU8wSrbmQi1dKxCvlCchr67RjXGxWKw4hFXjt5RmEd21RKBttuhV
sgy1TnLvcJoT6fW4IDGTez6br5YSmBVUS+XwPTg64U5cFJXEbeqkunFMv5XsvzcPd7vJ5pv7D/Hv
d/z37vevDJRpSI815dR94dGH6Y73rc5lF9IWLbDescOOc2JBl+lQLFdD2dpDb5WsrinHy80mvWXR
4zrfLjjQJQ1Xbb4S7cAhgvlMgq0DpwwWPJ7+IFsU6DGLAvnKxCCc+yY+/liV5ARaTwK5Jj07i3V0
7PmwARfrQdTL+K5qvwuckClXQCcWF/T5KJ1IJKdgqcUnIfvH2W2ez8bT1SSbxCQRVLZs8GfaFVd/
av6m4Yx4Fd/B7ONciguk6CZ6075++Ensm5HkfmvoEufcq99n9uTv/2rK/0Ly36dMADs//2v765u3
tqv5X7e3rvK/PsslAeBaT0dEZEFoZL/2f/38+EFXEq8462hjRwOqhNe5gKSk3TraoaMpCMuX+MQ0
MTgM58D0GWPOK8lNk4Tbw5t7Lx4868G9hug5yehAegWyTPtIwlBezwF5pUqRkxyaIITRMl+uNEiO
uHuYtIRUDM1GSpfceD8BGLUGuki4rgw1Xw7cSHrJjRt/E6AcHyjGdYbOitWNGwMLrsNUBQlJnEvC
0UW0m2azfW4rsXyepYT6qwJYynRiCi1RAujmi64/qyR7SgEW0ZCsRg/lGXA8+hys4BizzKp6iNDp
UcEBnNYr5EiVPjvKIiJ6iDnHhGBwG3hlbycYYyV1ShvjxDV/2KYcuBXPIy/Lk6cvMI9+Gh88fNJz
QVdlMV2Jg/QnxMri3e29jr6C4UeEZb05w3Ma3YUEN0dQPSNnjsJEHSeIYxyMZe24CvYJ0dwGF0Vm
opE0PgVLITEqX3Km2s8Pn23wMs9TBk7VyLi+tvZCvbgaTplkOacHparR43EtfVWo81G2nSVKMyXT
YKxzmKwwE44RLHMaYbgabYT+zmBrAlwhEUM+5So9HPQ8y8K2OAoP6X8WqIhO0PsYtjALnduheRv4
h4h1l4YkBnCSIctHGpgXOW07RA50+snjAyznIhqmktxhwW9k5VsbS2dxTmOPY4qpRxw0vmYhVQfx
RPW9ihmQTlF24syTF2T6eA9xvtuNGyzR0ppzk5oJ6uE83UQH4COsqKR1eFRE+yw5pHcm1c0ciSIT
lbujaKgat50x94CQS032oKuANvh2BS4VX4xR1fcpkdHBCgs3KSz5kccjrO8wm62QYSUMwRVaEzwq
BHHYZBvvcklgnqkzTqTE2U+S/3p2/8EPyWlGUnQ2Y1sRhjWWnLZwdI92bCMKtipzZg60P0jKMekH
MtuM/s0Fl8CUV0gRI/0BEdPtYuEoQVPcmFBd3pkgupZBsKljPp2usCrLGOWSccaBlsBv1spVmkAl
u0lwVzHKabasxR5ykQmgEnIqljaGohEzmLQWx8xpZdZpL/dGKeJCTK6FvStIF5V7ccAJs9DWpgWg
nTkSf1qcbqBlUzVRH7xjhr1cCNitdQuc2LFVayw/dkm4p9kIRe5a6M+ctq/oOZ7EPXEfpcg1o4eW
FpDJKwCuf5rRzBInAoPpaQ4cK3uCSu4jfC1VSQh8TmpmmHPEFR/2GKX3/mSyuNOYjeS+E8Q/q7is
aUp8aAa2eMv1+S8STWNVEN+EXmXNDtIG3kYhDjTI/8L3cQu7swkzsTgDyN3c0HgAsPuW4YIhR+y+
oRb409+A0Usf47t5Vt6+GM8RlAwHY9fD/8Z3yoxoLWqdEJXSFaHRbQNLf1Ktksu6daMib+6T+EW6
9Sp5Nu74q4aigtUCft1aKShJiQJiMx3Z95883Ht0/wdXZH2Q2CKTGtxUYfsbUgIRUOMkzUV2iLmC
H5UlJLfXHj/UjOGtrZsdn5cawKDximpyknAKL3eKBPmVJkewpaKSm4/dFm2vRzsCOxwwC18gJrQM
jaeQteCD7us8oOfDRzvqzgGuEgQ9BVDRWARP1gqMYuEIdMu0oNOfA6+y2SARuFKfjMMilU/OYsak
vaRBFf3kieaeV4SQQNywps4XOMKs0nNi9K3XSnQp7f+40/zjLK9/CSF1frRIEYZgMMj+x4vimd7X
5jMCmgnns2Em8b3V0/qgflVjbRpSHM8Pv0EjHILT8OS6qJxPhMotFCPz5lDSPYpPu5gj2r9GmheD
nFutyKgmYsRPdNf7qW1fx9v6/guHfShZDFopFkDQE2ToWDQmU6bf2ZywYwYNl67Y62Xjo55Y3HoH
SMAmkrXGlXIlNJxPDYncKl35BXXhVY8eU19zlEoOIGI1fQRMzN7hOoj0qwePeikpFplE3kYeVbMN
8qkHWyG0RToJfJCm2Q1ltsJNEbmnlOescUVFr6mHLze34H2/MA/5PlanBUDJ4v1tR++JgXzZ2v0u
a4CwnhUifgTZKRxrGzg1k/Q1CSUQmlCzPYC2Zr9KOE/Sv/jAF3p0hBmMplYNMVPJgJoxIcEWot3a
7PP/DTZbfRZU250/Wz/sOS5Gas7qeAGjT1Gl0YhxOiHKFzhhOUKSwYdIlNStEzwXTLVg+vvPgKsL
4+kuwBMXLBQxoJBGTuLg2/etblJ7YbgAxNzDjS/3zvJwjFOVgKQCgslDg8EoRxV3fiI89SrVDSwD
JJ8dFNRH2+5YSDsF5TkV/X2Xo0atP/WaQ225D3UmuiqW33V97qfjcTZftusV+9j34ynGEYEU8qwg
LgazZIU+eY7Ce6p8VG+0r4O7o7qiwstPitfVSDeN7bX0Gis46UlxFo08c3JxsNTdBB2lf10v1tZD
r6TqNC6UVc9lXvoWc/0e7wVS7Nts8OX7EAIVV5AeE3gMajU0wyHxXdjNfmwDL3l3ow078MoAf79m
M+qPkGJ8sexzKnJffGSaYMn1mDzlaE2QaP5BJyG/o3twVLgGIrpkcmb0drZACDjomEHq8UQfXrzh
KA+o2c6s+75kao+hvbx4rGkNwjQPF+n86EzQsmJ7jbUEBbSbLHJWxfU+waIWq4oJ6HyWq4oeQuuk
Lr0irOwi5QhIWsulLFESGBC8nZatq9ixpeR14B1fldYeTnccLmx3gp+Lbm5Zaj2kehH+cQtIsyVq
r9wBu1jpwMCRuOlkl5Y/1VHX8m4Ak187p45K7xOUoty+0jY95soQzyZh7VD3cL+haG68lA75X2jo
iLOoXQmAiv6mp7yqnu2aCtdl6uHaikO2RWhpgKBt9/7wSKgWF68pnHGl9qg9bQdp8hrd63IssOzP
9n4QQHvkzR8e6Qq7pdXse2siNN6p/ZIWlkkDRk1gzeaIL5tDQ4KdKEcN82yuhnFUPPHrvTzSTT8W
fDcBIVOzJ9NqKPi1LQMY7cDgjlRqbQtT0BtlKWseTGSW0NzxtDRUZjnUouqeCDTkEfFvWmI9KNce
T75QlZ/TJ8XS5zeRcLBIzRg4qE4lgrw07VkYwrlzi8nLBGqgDEGsCgUR0npGyUME56td88SaErgh
S6ZSBIvDBQr3sU0XgeHJwQpxly6S7RRpMAGzEGwqTgqHnLxI7u/efyg9l/i511vO0giDPczlfcf+
vseBJN3A4qWK9hSVUpIiWPN8ninul7A/hrezdsyyijcwnDDjBbRXM7YuNJq4O74SBFbAWlLOCPeM
IkpwhQVshxlDtOZsRvRxGv34BJDjb8GWWP9ZyrhDvnGno1Y/CXgVKVx3VUWsZ9VUC7du3U5uJFub
2zfD+jexkOW4o3vv2pKtlYrI59VJrZRKE+Eg/FTloq7oae1VYQFRekY3VYfE5VCOe3o8GHzbZvwy
OdolzLrtarf4GURp4N9uDq2KtbLm2hw2TBZHiTRWv8VlWcE8pfHP7z/hggQk+KHrcsm5N4sqqaT/
QyLVF+3VvMuL0fltCp0xr20wqcgPgUklsk59PpNKSHSWntRkbYjTyrihMNOKvwjSraKmPoVFIc4T
cxaF6D2fy6IQzYVZFOIOSnIj9+piy4Jokk0aviip/LOzKQS5u03WCCWsqI/d8BWdy6jN6kVbpzbH
CjNqh7GttKbmy9fnaNYMOiJKjoJZmKoTa9UVZsLMKmdmldcD5BoYVaVc9eUV6frg9F43NLvzcip3
oKHJgG0G1mrNyFzkkY7rbPk8YIxojSdIdaws8iDwb8Cpt1bHtqtaw9pN7gXnQZONwdPnrI1/AgMC
/amTe7EloXlcZkT4UMOBTne16n1Dl8VsSn8NzLH4wCNMXqT98wjUuXDZOqFrdHZNMVyvnrFSL3uJ
1fr6nNKA6f9FmCw7TEz6IUj7DMolywR1OUy3MCEUZgOBHUVfWPr9H6kTJt5rdaTbSdxk5I4V0apr
MTgcWNksEDr7oWpp+KZO1SgaHR7td4t3yQIRrZDwGqvKHaTTMgtwe76wfsU5FDnXXWaFVMI8EEjR
k8j03jSbHSL+gY0fmk5nCBBRnLtCFQeetQE1FEO0TgoOEUiXS0ThWkAJu+TCpthFr5FSPgYgA+Cl
6CKnwK1EpydAFgFrsHiTgzhI3sWobOxgRx4c5ON+8n+kZhBxeh9v4WOfIxqKgtUZ08LZA4Sua57p
2CoQLWdM0XOm47mnYPCfYadOxjWKbDbQcEH2wGse6tORIs1B0ItFNWD+b4sCqU5O9EKoi3clO/wz
2Kp430jVIUEtx94K20rDsBWwhOTmN95y5n3PMOJ3+ogXmiYSr9ENm3GoXebHrdPYZdfNzDMQ7cJQ
g1BlrJl83EN9JZSGOe1ncyRFLkgpIAn6PANY3Hyj9ct6UjWb+I6oWtf89qovSDg4K8jNhZujQ6xq
ftWnvfatXzj1O2je69+fRQH/vSqP4Qz+Rtrjb6+5B3Tx72r++AAV/F+6ouw/O1L/t7mq+R8PUOKA
+OnJ9NO944L6X9s3d76u1/+5dZX/8TmulwhPJTH01TUgxRBHakX00Lpm5nX6ZbO/1d9sXcvEro5v
tje3t1rXkOQPzwl9cZ+aO8p627hvkpXjRT63e1H5BRsK6M2czeGCeHz+iRX/IUFoNQPIvlmRWteu
vbQQm3Gela+uuSgfpG3cBUoU/DH0nr4nafzWIm7GLIhvCkaz1er6YhWkh7QWy94JaWJ5D4V/0wn9
3JplS/wnL3qrZT7FnycpKkjgL/AV/BcHQ+sVveXLpOWQz1pc2VhT6Nm9eHE5DvURMGi5wERIaRRX
koXeEBZl8aVSpGDXV2WTTJc8DvItpHyGRvHH1UjgjfoyiBK35P2NCP0OOc4QO2kxBxZTDbTAFjxX
LdQiIb1AMLYhrrrSJH20bQh75xXYUMcImvsqLLGh0db8QCfAt9a0D2o+qgCC/q4t+RGFMhpGb+HK
huh09q9p4FeFbjb72zs0Ug3r6QUkxCpilahkXgLKAMksmbo4MZxJhwm0596Hd9xu6ft78+yEg9aw
3/yXx0SnCBMUUr4mMGU9gzjTFuRk1lswPE6gts9iVdGd3bqGODL9QLv3KHsjH27SO602fH0ubld3
EcaGIUkoXe3+ra0PmDsiH9pkPZ4dTJiMnf/CtOI1YAuvezFrWIwPM3vdTuuSux8qLy8KUbjsdjT/
z2bPv/lVPf8ZiGXj074Dh/zXt26trf+Jv+Pzf+f2ra0/JLc+bTear//w8795/WeMWjGE4sIZ3L8u
Gfh8+Q+LXZX/vr65uXMl/32OC9k/368418vhO4AG3Ilfi2PZ7/VmRY/IY5+jFQY+K1WMUizbcUUk
QRrS0AnIBpkrLofEpCCZAnAyHK0jeVIkeNAZP5+uuAIHx4dploNzYUDYWXGyIgKAgtATNMdhI9yS
IpjADls1ybGN1sBY8XIWTiX918HVq4hhZbQss8qljQSTUaYHHPyDbB1JDOVwdKkAZek7vMkGgyig
HlostlsFKLlzuZSqxvSpj09QCuJxL52TpIP6qArAsMU6zws70wBYUpjDnK0AgY/Ue0jOjSFubW1/
zeHZW4PNlto3VJ8PjZSpuF1daK/EI+Dbdqdy+8XuvjVWHvHkcEDt8Jw44srr7Lqcl9He1WSQurn5
p9uv7tRvr/fWLjEIsiWyySS15im15Gx2knc163vdRhg8MTvHoWkXmNEIorn1hQ1XFzyEa9THPh2m
5TjPh6RUZYsxQiPWeDzten/ur3AOYHLWm9KavALrrnVe1sv1p/mX+rcVn22nauuzb0D7kTNUtqQ5
jq62pVwfti1Rr61CMaPWw90HT/+R7D1+sZs839179vTJ3u5/z2xS7nzgcn350tg0I0C51Yty1S0q
nlOOM0Epw9k9NEu6Qi/TURSVm9OfdVUaeHTY5xDtKH6kRkP2WNVn9ClIKIiY9y6fyxDUhA75duX+
hvQchLu4OOY4x5Dv1BzDoBvwUZWcWhgiAVtcQDDHzTfa7A3i2W2+OUxZHLUMY+CoQDr9CA7jxRns
NvNpFiAN+j6hCo4kk21sJN/2ekF4vUCfgcoGjGFP8tDGcXamAk+D2V+2SBACF0xgJ97EImKU0yyb
tyvpwSckz+Vle2tzs1MnGyXrT0E21pSjDx9mfWniqdzfqfdUiacp4Vc4VpjwW+tS85JHmSoXkh2n
rrQArpZNevlMZdgeg+IoXlur+UlknA2PSCxAVYIWS/Y9AFT2pAxYP3uTnhhdfWrCrCQBx+BoUb2n
+KeGCk+Gn+juEb43QEXd4MlabRLf8Doy1/TAYKk/EZnjwCIFZajhZBWhveqNrpHN+viXmIbtFdFh
JcE6jAslJlks+Tn7qEkQvX0zCOqZBeE8TVAAt+BWtJ7EUuj6gUh5xzZb5qXkJ34H2zrQ8Iv59KxV
8/C5kXvoOifQAX+Vg5KSp3/dfZ48+/H+4yesErekjuq6g5e1zSAYNzxch6yeDhn0MDqM5RBwZy8D
L3pgA9bK4/SmE94yRLWnWjWS1FgBjRLd2JohFbkXw9YEQFVrkCU69t6nT378h3B/a45LqnIFrWx5
CkhEJGkpsqavyMoOnH4C/wKSKDSXg9OmfGbClWzx+5YtXAU0fH1aLCbnCxRXAsKVgPABAkKaHK6y
klGWziGvK7HgM4gFpsc2igdAszgrVj5/4M+t5o6eKxPQAcYg0J9dMqjAgC0LiZ+0EHKxh1nvorhT
sV0FgsOsm2x2k5YrNL379PsuIPgHydvBn5FQ4U1FTcGqb99LoG2ZLSXRryxQF0xig38TbNxm/88n
cvzodb7/Z+f29mbV/3N7c3vryv/zOa61/h+Uo1AqcBinQd1yKfxiP5DcyX6OACJAf7HYHgb+C3/m
nFXNoa05jQSnFfCik9XJyVnSQtX1JJ+NkAHcAv8tLGcJnpqqpygNSzOiKVff2HuBcJokDhYsXUhw
NHooITgGX89I4oJC6wC/MgXIHR8ZICM2j+x4kbZ+he+mAQjqbYwh1bV6bc+Ox+U3Ag/1q5HpPrfj
xz6+mLIPiEvZTQ+GQl1iYG6vgc5qGn/wo6GChTZMUCsdLBwZMhgccn0vOr4YNhKpPv7NfDi5IDhs
BRHoIoHlVVWws3cMpUQn/uSEyf7ElwcM7z3OzvTW+lDktOPKdsixJC0yXwBtJ+cqPMOwpOenLwRk
g6iWY+NQaH5FcmFhIBRpqxUGoi/rhYGkRX3cvbtr08M1dzsN/ogrF6G/rlyEfAEnDscC5zexp68H
V5+D3ZVTbZySfJdNpxc15fRaTQalM+KUsRbar8t+dDYEdWqarivP5Qf98us9lwyKueDSV/vLYplO
932yFABrBfMbQL3jrtb0FfhdtqXNkjaOdUH2yD0GIAD+3iDehdtH/W8gGR2g/hWKhTBhAQYwmYJe
kvHRanYsiEN0xKwQdgrsI5WiEPuL0jTyXQkJNJ9xcOuCo2v5HajIFsS5MlSpqNBs+pOiX2Jqaxlm
NGMiEUMopBstAKguNDlWMFBpD3DrKNwCWFAB0hkEQN0k3004eZNlreSXVbaCdgQcOI3WnUN+Wib7
0Oq3BoOf7v99+N3Th/8YfvePF7t7+9w8CVckcNGMYxTOTDgvpij/YRbC06MClYG0fwJYDRzyglaB
s25CEChOk1umQKPnN9BXglaDRhNGhunR4TyH6IY0ydeZD1juV48Pnmg7P5hIBkD+/9/s6iz5kLOE
qdyBotLL2pv9/u1bt3Zuy2RKfk3+Lmnnyf/jNs3qG5KHaNGgkDdwMzukwKOWHMa7ya3V76S9Mc3c
fd8mvJBr+Jb5HGS1k549Rn3MZ20eSH+azaJSNuHVwDn5oQ/lnefxzGaOaOP7493k4lz8S3HH+0wJ
JRfuC4sesUaGIL/SV6+Q/hKf2X9SkCh+tt9R/F+OmYdVP2McrXRZxUdmEwpzwNOjjPfx6IzLWsxg
FAH6MH3mcHSAuEExBPvEcVmWR5OBYTOzg8OsNPyO0epQmFnMw8AkOdGCNcAbLi/2hkT263GuWPxS
wGNZTCcV4w+/AS2x/kL6zcmc1MJuxIpGGRj3NDsQwP+yXAkYfyY8h0tclIIr5iCslgyFX+VDPEdD
nEmM3BdJtO0AbrACnv6tbVP+QhbmXuefx6zEcs3H0d1KV0XTaOivqiC1FiSfU8zq+ByrTpdgi7+K
B15op+Sb6pz3w+XhuhzczDSiWenPeO6GFTzR8LocaIf2wIyO15rvjFlIW+AnpUNNStlVkNjHHqZg
yoFsKKIQz6LJjCixcEfw6E4zEYYYr7KpqVA7kaw4FL8h2YnL1knFmupjv58wtSg0rS1WyOPsTEwF
yd3YiuTJ5crRfAe0wZQD/8ICmIsbk7wc46gTTeRgkaFwwmL5u3ZJf1S4GyMaOINk8jYC9udzAF+8
6gpWP/3Tz2fLgmjxfefKqf37cmpfYNpd58m+9GOfNMaN6RKc7ZN7tCXh0n39H+jSPifSzXKXdNH/
syLdXjx6/vTnvzwy192HRrqti2tjeGLoXfydY+vqVrs61q/ix86NH7s6oX+bEzpCK2OneGElSKVC
Qz7J+tWO/Gee5R8VjnZ1gv92JzjR7neAa8gO6NhTL4aPbIavD0CnSds8DvwG1nHN3tSxdrT+L07P
gyXb8eB0gWCQTNHiHSvniiqiOZcCFSMAO49wMFlLLleZT8ae21bm6JBi96NsDLydlGuUchSJxEu7
KfwPDbaDG9fq5nprcVtQzzqJSjcaH4fQODGKiJ0ZFmNScK0hmWnBVrRodvoAm7XF7QQ+3q9Kjiti
dCKSnmQlPkvsX1ZtKesf43DoqOEXe4ex1X6gb0Po2eeYCDvezLz/PPD5hYn8672Eo9XhoMER6cpz
B5PEb2hzcVh2ArLfkGsV9MQR596xmtDt4uxzd8LevpIgLl9NFEWrMwYNyl+LhX+an+SwrRcdXk41
oaNCwmtOrQ9OJ6D6EDkDD5WrdcyW6RgFi4CgmDBUUwmf00k6O2NPIbfvvYWlem9hHCtjK/8x+JuV
25X57K83YA15KoduCs3FuFq8pk6XQ+nYUHo0ZJgpBB6xR9SJvlIv8sXTF/d/VH8kbc8dxRPU/7AV
Zyf5Kf+OTqT88NA5JYrlUQJX7LOnP/44NFOd+GST9hYe6PAUNXptk/Y23+EZyK8TwSMHKw/oShD/
1xbEr6xm/0Iy+X+8pH1lNfuXlLmjd9ECZXS2TSIZk3l9IGbiRhKBKlEcErmB77+VJyoO3ItsZtub
zXKpdeklNd3vvwpk1IZx8VcXy6oiCy05DyMvj0QMwQ0CEeQDmIBbCFh2LuOUQ75IZ+VBtmhVelF3
FqrkN8ucDFmNo5gkWbpAHIIoJxzn8JYG+R4xVm95Ct9LmFtY9wAT7MNGAgBvE1GrsTt6Ul82bCeQ
WG3mu65tGoVMnchtEy65BUck9vaKQaAKBNFrESu1Mp4nwJbL1fi4Z9PNQismx4Q0ogeSJEXFC6Gl
WC0QJaCU4DSNR8FDqxJ/pCQIsiuMn+o6RYF0BoiBGIz2gbYTFyAD9y5VPLUoEVmqaxth+KjFm4Qd
QnwLxwq6uyakcBRnUoaYxF4kzWYkGa9KanRWKLw7dJlJPtH28zIgQE6EoGnCgqcjUHFAmDQpo6I4
RhU7ztlF6S+OXcEgOZO4isa1LNwgrP9lvuRdAXB6jqhN3U+M14kx0QE/p2ZpREtbE57eFKtyeCj1
IjROpqtBfBOBt8+J1yNil+8PeiKaAOlDh31Ar75JtlodDUYU5Y5dlloPOuXqdPzsekldKYZt0MZB
5GVDW0cJyxEztQ4yvI0W6CON1e1AgOsmrmkJqHAi8LqgoCsB+kqAvhKgrwToKwH6X1SAbiT0X+1k
pmPyL7kgaKQWd4uwU8MAIbpIR1OWTLUQMizU1rYmMtpZrVbu0yw5S2fH1Gb/wyZuuzZxFZAS62AQ
vDsIpDPJLTgIAEJISOXgI+o0ZEcaFkx5rjCuym2Q2WZeovCyWnlpYY2FezZpMoaVvUCxPlFy1wzO
rcOimIzOspbZGi2H1Ug84SJLXc1JgKQlHgXqFrrLVXz7nkcZCRhzusjgHgsGEvOZQ5K40OQeKRqt
cOEDmQoyuAhPqlqYw8MZVf300q+YHQ1C/O+ofZH5JFYRwiXksplKfrQWddEPOTRQomCtbXkWwIL/
PzsN+j/2as7/59KVnwwE4CL856+/vl3Ff968tXmV//85rsvk/zsNHGVUN7he9U4P5Vw9LvQgSRVv
+TyYADwfQk/NMtJYc1EXub3W0U6r0xUM6PPwA5JFPjEdU6rpcdNSKK0KLqAdi1GpPxpcQDtXg5Oe
eVAArSyvqaPtXIu8cc4Jl2EbZ12ou4JycORACARfe1KMVzhEcZCdZikwteDF7im3Vq/ZamFVLBoB
prGB9xsLgvBinh6d4eSb5AcHnF6jnj5uqlaP/KuSJ7OnlQTTwyj59T8I54Crja5HO0Dd4griQa3S
878w1AFGd4V3cIV38O+TVvNvjXdwBSzwQb/8emCBT4KxjWSbITjtbx3v/Dsw9/76fKTa8fqbGod/
nYVtjWXX/V6x8P725t1b/07m3Zrs9c808Z4nSX0eg+1vaTttpJt/uZSdBIvwH523wyrxhybvuPPp
Ynjq/9yD61/xOLpUIs3VGXR1Bv3G+S3/rifPv0xKxs45504YIkLC9c9SS7exit86i15XDJKw+7HZ
0Xni1PzI9svllPiE5sMo45lwp8XL1pZoLcy8mkXZ9JlaU3zKORiwwDWVT6ZZyUkehiwUJIFscNpH
P/kbjLDaEsdf/YZpHlVk5jXn9uxMgM5gkVVBzgfCucZIsWfd/qK8kVkhrVHLl0ohoUaln0FHg0mV
bBl24zXAScfFsj9x4Ve9Prz+6/b21zev6r9+jquy/uVi/Olp4CPq/27e3rla/89xNay/87J9GvT3
i/y/N7dv71T9v7d2vt6+8v9+jgseP1MY3cIPGCl1xsCoXT4n07MenSM5Kv8s69V2s3lykqUcmCTO
VoT55DOO9qHDu4CgcJqXSK+d5LN0cdabFgVnvb74cW+DXbciOD9iVT57Q1JUadjtLE24r9gzecZV
emfL7FDkI8bZY/l4w8k4pGNmY3jUJDFQvMDzI7hqtyUEKWe3LuoD+3K/6i/lAHu2RIo4wWWLC3rb
/Ois00dT3NzDDIouHdB0sg74m15yn4VnRGwVI/Uinx7RiV6QNIMooyMDHZwvsh7NNkCFUUGPxZ2b
3wQu6yRp72z3GIn279u3bm39KZmvRlMaEG7/Y7J1W35bpocdhb1fYNYnwLadHa5yapzWT5tiFy/N
zaQ4MUTkM86QHmXJUT6ZQHSyBTvz071xkGfTiTrjtSmNEpLIHyKNVZmPphgAzTMD7bMhxpAYOY0R
S0DPkDp11rd5msUTJFTGEl86X64wLSFN0G0jWusTLLUUdc4mA+2QONsP2cOdM64jtbKz2SsRDi6C
KcnHcJh58Fl9MwKXSo1dIBXqiAinN+V0BekPdWZMd6OQc7IvXxFX3O/YKJ4UiThjScObHfYALszL
I3FgDGmJ+STJuISUjY8cpU7v5sRxEh9PqsOQ7PJHP91/IBXX8P2zvR+6TD76ARCT2fSgOh5tySRi
ngpeF+qEpBFQy6tZXAuMNsGIw+6xngH1hJTDmyA9KVYHU4wDMHWqRECrOMA2a/Nyj3h/q3KwUViP
SNPIS92phpwpbU6niHOlX/bvU6++J5Ujm+wz9Oabszo4p8xTFNvInaj0jcY4Jm52yPDfnGdfBq/T
doSATYBnJkXPYXUOZzl0ndfU5WWxcIt948ZPXFatywXVBB+5wgs1tjGbH2UntMRT2knSkf6NG8mL
oyzaQl+VvN4M5FfacJQwHYqA7jaum+ZJYbRaalOYUwWpxjNfMa5rb5IvZM4AbWwpJOUScZBgyLMe
4wJa0bZwpcFWF3DDmu7k+sp21i5HB6aLiRRKt1gb0qTwBba/p+Z8kdygft2AI6ckhtCzYIRJMEG8
W0p4EJklAWXdLattSx+ME84I4hgLiXYtGNRdOiPLelgkgi6gNee1KWwM3Qk63zYH/WQXv3klWQ6E
MfpLjAG54sHoLC6VGoGVQO6l3c0F+AS0W7JIZCEP6RZA6o59lIc2xKW0hHYwvhFnsclkFjNFkz2Z
E9fPERgrY4P/lvjIjJbRCq8kQb/bbEoGTC4KNRan8KStwFGDe06JPkqp6lcmq3nHZlq1e9oHXM6e
+ZXEE6Mj5eyrJXFtTk0yvuAPzRRBH31taS+kZmYV0PnB2iLesyyKgcCnI94I3F8Z+XwF1VlJHKt/
AxnuNwLC8Ydh6eu78GYHf2xbZFSS7ItNFuzlWXo2LdLJ/sa+ni1O4hnA63hwxiBVkum337GVTI3z
uCKHdqJjPtyBjtfSiQoujVysrC+R0VitMowjdiRkwWzCyxOecUMzThkOAWtPMghtYxFzZpOMyG4C
8meYeGZjtDQCPexW12ZTg5uJSIA3UsA+gyg4nK2T7ABxaKjtRm06um5ztJsyFOKd2TzlDTCinXuQ
460Bq+1EgAkM8EByk9v/wnKqpSI1MJgzv356/OKnryYO+oRjro6OJweDwSP6V8Kzjk5SBF09ov90
k5/SsYZ0QZTRkpVPy+ezQ40249ggCfqRb96w5DScpNPsmJrZNfLZy8YLyAPPmIp+yM603f/NFgVJ
LHTr/yt/dRP94+nsIckv7zU0jPnCYMAA1nTz86xcTam5XVGmGK0DtxKRGqzD/b8Mf9x94oEdtqiH
/udnP3/3w+4/4jt2tu9IOQParCJHcQ0D5X8cETkXgh7E+0IERNpJ/eANRHy7T14M2VcUv8e/m57S
fja+WRnxpd6c7GEr0oLMcfq6hEI7TbrO45WWyvsgY0kOQS1mke6Qiqb87nBUe7vP/7r7/PKj4o48
IqZ4yrJuKBwSd+qT2Fgmh4DsoIODpQxi48g6Pc5OgRdO46RdIwnM3JSlVcqRFYiM5QnJGnfCI52+
HR+XJvszE+0m49UCpadcOuSMRG/tT/+aDPG7nx/8sPtiuLf7YI9Gd/smKGNTR/LiiOcYO7pkihYg
kAxw6pJXA74PgyUt4AgvkGTKSSZJuUHk5wYtKW1D2EffiBCYtGa0htL7Vq9cnnGZDBfxigNt79H9
HjKE+7ZLAB8m9Stos0iiKHYpQm3nsGiWpzg5JwxoLMJgWVrqNB2m0yyVtJQvX0oX2w+mXIk82oSd
V0wB5XKxIuVtjwXwx+CK+fJMrbfz8njgwiO78IHiGF1zL7V1MOO5CHyh7dA5cp2aeiWRd2DV3kLs
uY4EJPooosvEIiZJNR5x5Dw4NILe6613rbW3+v5VEMwvilsMe0dvqccu6gReEL+IS2aDW9GoqWu1
KV2kp+1oOZrmsaGh9xwqiw06lA3RnhWnw9Usf8PbgFvBdpBG7LdkI9ww2ogKFENiTNKV6440PP8a
UqejX+St/mX8i3ISi7RD5HKCw0lWl+YSH76VT/fieAP6QX8PSCGcX+pax8UIsAKYaq0GaCjgrSSe
HS6PfGXKcY1unHgMaf1dw53ReOs/X1fmsyyGI5p4WCOioNgDJAvc5Sc8XbHD2G6OBw15zgjM5k4d
f3RK1CgMzb/s9+3OjrvV0AEeFicoKWuSibKw/WCF95O2BLZjGqbpKFPFAI7jkvmjcDsvP3aUUcnM
sQSaeqA25euIvUcyRAoplcV2bsb0NXqI2NtrGgRsFWXaD+lOnbcgP8+dPKXxd+qaDIjQn2B6izZz
3i0BzXav/Y6oVqdxLdX62an/5qfl90fOOMClPpWjv5JP77ZZVEGB5cnq8HDKaXRs3PIyODfizHWo
qcJmJKcKsLwvpqOSpcaSERdoP7C6ZpapTvXEjY9Y0ZYCDSo4OSv8s5kscSONehBToz+Xz3sBDgFb
jevQlDxZV2XaVxUgGawYhB9bsdr9/iSj22ihgo7XFxPv7jexT3veP93vr3se5troqXXHpgyY/w3l
D9E0vsV5GYaI5wdCRlLFKPnibm2slcBrCbJmD3eotAwGLxarGSvntYjocFajaXDzG0xfXdRYv3Vw
RQ3W544HFy9Q0L/GvSePRGsSPPL0uK0yR/TmLnfzfcfLINhgzxakk4xxApwFWoxkNqsixKZW2aZY
1a7kjUXGQD0vWEyfZdmEheVxVjWUKIJi28x6TSaPjigMDK1T9utb1Rk2dNXlrYOkqv86qnPqXG0n
8iZVwlQuDJfZsp2rFE3UGYvV3aQuqDV3S2LoeELuVvs2GIi7QtZ0MTtss6If8GOdjrteiddUouvS
ZnBrlVxvyLPI+qmxedUG7zaKnlFII+g5FC2v25T06UzsJtcrlCVNaQvNE+LXKgzSWrc0a4g3AAQN
mGv1VSCgB0RpqxM1TzkSbCI4lqDkgCgd5BVkp65rjI1wT56KnmsG7NxMfw6wgHFvWWhDjS6cQbCm
sX3bNaXmtH7yFI44NowBKBYIB4wE4Kp7Jdm0hOUREUhnsW0xaoyrcYnqu1S4AmJzM/EjituLzWRh
nvwR0JyskcByyxn0arclLsloTSRtJvt1E2Jo13BN1e0bNOetkwtcCy3QBXfsoFj4OT86UxtsUCkN
YldoxqaFcMbK9HWmJukVyc+zZabg3nbycL/b4ls6V9xUJY4J4QfYYOOT1z/bvEVv1IQ296SYMySS
uC+boQ+BPs+GEA9P0hk2eNB80IBQ6FAJdAgCjVERpPVg38eJWHJG646Lz/r4Rt+B+PvnxTQbDGTH
BRgH4SGPdfsrFx6tbjxnJG/eHrYtXCtt3mrOUSOmJDUj5YdHREacSRPYuEr1hzlTlmuLaHpfByV0
vN8xuBCeVLbmBvu+Dw9uaBB3LTkPUlmN70PPytWoJBa5Wsrg80XljKO2/aYTa/pcTl91DjD1wvYh
DoxS+Q24jyGfsYuMndy55ynOH5Opcb0XG9fho9m3fSvC8TRLwe4AehbtktpGbwfMm3aOl8rWHpHV
IF/H5K/XvBUhiE5wrMrXsUzoduO9yna8zJlm97LQDKsQY/X438BaxjDng+/BNfRSdasyXXKgKsDK
VqP2Vqfr3O363j8mW9XUxBCHMDhGq5pytDmj47X+82X3rt4cznt/3X7G5QYd/1TJmCQJnO21xFSH
PMvZL+3rHg2x+kIO26jnQvLEkyTXUO90RIfccfx1tVaf9uMLauWS0r53ujeK+yQl86wqma+ftU5F
YvZ6bWABF81WANYg3TYJGio4814XO82iYObjapLqAUGbvFOTMlAWNJutgAtfdymIXfojj93zFeTa
pg301/AY/Tjt+LzWz9GOq76Ri7Tj2v0frh03nur/cqpxdaCfVjX2c/Ap9GLf2mdVigN+2KgR7+mO
JpY80POQ7VJ2PJhWbP7sioDCbawVUvq0lFgCYR6vRVaaNOsl6m4qV+MxHX/QGKJIoiDsB+FdCJ9g
hNKqaKLQY1p/4NgKb3Zr0VIaFOQDmOLAIwtS4eLmwr+KfLaUvATjVUisgF+Og3A4cKQStCcCYEuK
kKj3VMzRqYvWNDcwV/Rs9U1Fj2Q4OUMvkEK86NGg++OGitgR7rV2516gyl9Gyvh0UsQaCaJJEW8W
Cnw/gi1w0TF+zvmtfIM2UVRH3PxZ+PfcA7hxb6lu23O7QNe9rUSNMCj+c1KV351P+bDgCuL7T4/3
SVv9iwZhVXSPmhQOGJY73DQ3tC+GKeyoAvk8IkjHgYSBJYzRBuEusX2iGpEq5DMvarvYHRdoFuxu
eloO3Vj3qB+9H2zwOv9U9iYvvU9MXqr0Nr3ws5iyml/tx1tXKzC8urGraiFqbhdr9d0qDzTPXrzg
InOtX26JwrKmGuKwiBwfCGwlMTrVNo0wIo1Lic/rBNc/WNG6hH+tgdnhq2DV6zLYh/A+uze2HAYq
T4Vv+S53k6p8VTEneupo7mKVJqqtRTdSV7o19rXWTHTuxF5gJvLPrjET1fx+bq9dxkwUNX+Bmahu
Gbpg/sXUI5MeSEfVyJUHJIKRskBayQk/ojMQmoikja7zNmQLH8CblGekrAAiXeP+yxSBZmLwxGG6
f7BIT7gjPJiH9uB+oLGcEz3j7g9WBz9zLnjsoean6O36/dZtzygdL64uNEdqbZOYHr0naG97XPtN
YjbWmvJkoYbG4X8TN/pwgcXl9VKBpz40UOER1PVHHLJo3nMJ8GEc47irVU8yLLTjRT4H02DIZJyE
w3E6T8fEAdq3b5q32N3YZ0fvJBToa/vj3Lsj9SzqDa0RprgeC+S0mu3x+TegBVCHu2PrdkMTzXcc
HSOAAPY0Lo01zGcHRfv6Sx8e8HoL7YMokQTrx/iqK/hX2v0gm9sCEna21Q6Ru7iN5NEPD7+Hfjnn
WghhbMJlOkLDWN8RnabP0hHMCOZz/ZTg14aubN3+LeZkfVds4X9VV5RTNp0kdQZTOfmYmSmNVOz4
zM9sroJTLxClaiyqqXVd+KbWbfi11t+78LSKwpEaY3K2oGRU/Yq50qgopgE7wmTjDOR6O994hSuH
orXp4lCC/vPd7+4m6cv8VfJ/kxH9506gr0hj1JoTFXGCcJvrQjbAuoGbISvPBqlQTK2GUPQ14joM
TjRrUPW39/VerJN5Lu5FYFj50C58+XJ8cNgGugadpSeFIOYaVXBE6GoOqJIbSrVfvhTcHe2Y2ByH
LgFgyAUJh1yQkJ0K6mcdMiwBFGI+/DoV2clkRYSWRjKvwkUEoayjVhA+zb1tVcQpklQRkz78enNz
uCn/I/lX+283qVR/N44DcEIr+/2jOQxNEcFtKpeZrV6eq9aZspeq7fhuRRO703CT2aXdzX3TG9a/
vGoTiIcQtM2JJq5hM4if11h1JDpr2pB8ithFv+5YCjseD1K6Gj9vXNVs4Dp3oqcxWIa8oRV2LYCi
CHrYJ57YZ3t8MH77sl68qvo08bz60/ql20pNm0N8c8PINzfMAc4qSZ9DdfQxJBVpSdG2IOG54pWs
eSOjbLaqRzJsaI1zMmnDJXlMc29+V3ZE8OSOYA9cHR5x2k3clsQcWIEDPBb4G9udBo8jm0mDNprC
C8Sn2f94thDBRsm3l+UMH8EYwuG8CHLvEIsReIO7nIY5ZRNDS9MPzCLFK/Y/VuRX25IUq9VcPcRt
ziScFEHAg2RnIYZElG6DF4cjJ54+16fzGQ5neE1ccaLLKd0u1/AcxZuUq803N7djR5D9/r62bW3X
XcA6pLvKaA2K9fx9KLilvqe88YYalDBE3E0JmwX2JhfodTu0uiP/skoXk9JntiXltJjPcxizeT4G
As4umJ9idJ+7+mdhQ5ovPuFFZrNhGmxeTqPvJ9/lmnCGPBhmtRwzawE4tiFBJtjIvoaHGkI72Kdc
Mw6doAmUKINfscdG2iMN0fkVJ+8wvfTZGzw0uvy+vNR5CyYbpWmKTV97GMWPYUX68dTp6TWkZ3g4
Fx7Uw/RyRzV1i94liFDF0vmklOpsLsD5Hb7Jmr00HH3IqRwNqOlQvtR2UyTG8nhIx51kzw/hABgy
CNdQRUaIbzU5kBnZZQhxkdPRVCU/KWRwmcf5zk8pN8peXydwnU+B6iOxuDYXXej4PQ9WUoE57O+E
i9pIQtyk00iTDdTIY76kzPgBnFlGfj2Wf2t08jnK4jTg/0zz0adC/pHrfPyfza2tGv7Pze3Nq/ov
n+UK8X8Uvs772kLYGxa8YGrm4laGgPPCYySEZUx66eGsKAGLQq3MV4t5gSRK5I8jnhfCc8nIBHQw
t1MBHyAR8NKoQwqZY9ga3LX2SNpRvIeNScb/TQ7yN9mkxznB83QyyWQQkLERes8CAue79l0NFamE
tC/gQ6nPgedhdhjvoXSAD+nMFVGNw4c5XroQLys3pUXCTNa5E+JLAIoIAQHT4pDmrCwEEoHBeVYz
+htHhcIhWJwjgnytwBkdv/dnk0WRI0RbAALGZxoZ0BcDPawUnKx+x33kefAf3bHov9LqvOEXWBTN
a+cKKefnv/+zqfvquuhq4P+8pp/yBLiI/2/fquL/3bx1+4r/f5aLKyARI9KNvCsswnsOH2ajFQlA
/L06DtmTGW50lUe/fMmNtFsVTCSoCpN8wlK5AK22pdxiHMnEZRt9WS3AD3daHRGQfZBMN34V81CP
pIJgmBFgRkr8owEFbeFarrHn/LHSkImADqcNaCeK3oVzQ0pnMwdvoxD1W/pHS667htUA8KIofgTU
bPKWhvvGACneV16o5xMndPDIkrYMnq1mvkg6c2meG+L6veKgxyyZ+DxgyhZ+VA/4rG6cJG4CUDsC
cKY5pexrsaddZGPjo1zZkV6avTlKVziJ7jgRwexei4z6nbn2HsgTu/aAcxRz5rEGj724x1EQwHBZ
8DeDgf0SnyT3rk6S3+pq4P966n+6E+CC+o9b25tbVfzPzdu3r/j/57ggUgpIOkPxlNkJsBwFm6eS
QwaBVNnO+qATllFNwhbYGWFYbYYgX2S/rNhXBtsRqd6SgAfB3yE2yO2AlNL6iIYKl5flCjbMyYqz
ARcIisFb0NUHD58k7J2mRt+wJXG8KMrS6t9yS144Lzt9tj+LfiM58knbxgRU9Em232GQt5xTF8V/
IMPitqKhMQZjNp2WDAKPihmwK39VGt+8E8GkWWCzlpLkqDkzUSKOJoeHQLg8JxwvHZY61z9GwS7r
cSp1BZIXD56FKoaDSN3be4Tp4fqWCtPY8aYSrAVg4Lw2dz/Ro0LQ3pCHQvdNSZMLjKUTraRpkc66
pP6tuQxMawzLOgPfgNUR0p/y6RQIBPRvQHGpEZkeNTi5YYnxWib9P6hvxMGrAyc8uAOb6xsyWpQl
ToNCiIJPcqbRjfvP/4tb48nr02ClE8COXS0O0jEHd6fJPhu0OaJ23+NrNoSQc2P50jl1NGx8AjD8
RXqKVQkVQp6vLF2otVmOzwn6mSqBTjWqNlpjgaBblWbeKoPhaeuiNnYStpMpmClDLiYMyOfrcI4L
GoTsgMHguxeLLPspndfqdL61sgPd5LHEJbwPcLOAc4pK5JjU2aFbrxMisRGgspxkgv0RwC1Klelc
kK5UMqtPLKC34Mhh7MPcZRobFNbei/s//jh88fin3ac/vxgk1lESI5pKJWxtdrTj33FmTyFwiCcM
9xkKU8qveAxIQmBWNKnU5jlM5xK9DAx9gE0yZsxJCmxG4CGiHl86oa3LFVoRDo2cY2KaX7G3aAxV
njOMMsl+OMlOCpqlw0VxCkgzGeBP9/8+/O7n77/ffb770EOZoWDhnSjQ7rmc0d9xVyFIiQgO9LCh
BasHEaywCdBIBokt+rf4KXlxT34uphPawUMa4ZAWdUy7SyqYfKvrf8+lIuFVa96toaGMbrUW4Cmy
jFd6uxn7wmp9VuSs+K561znyznvMQps7pp2GlC2ATYOe0o4Sbj9J9ttKyl0i0uyks++TUJiK+VsY
al1LPgQzn1Wk8q72S4sTtxFEAgI5AdVLRXXsnqkPjs65W3zGEpnwRkoliYQtY7SXvE+s5yhUCLcT
hUpLSz7wpWt7VOiBxzFIXvAa/TUb+wXExdkPsqO/lRiYaJEqCwhPkKbe68ihxtCplB3SzjmBZWuy
Angp/tLzf0lT6VPrg5ZkquAjO5kvQyCMU64iXy477siRU4oZpGQuVNtSJL7TfDYB/qn2URyUnFu4
WDm4PseL+IypthRUdZ64nGKcGXwWpsSQFyeMYTcresW8Hz2u+SAc21kBfYvSNSVvVchdk9Tu3Y1Y
QX3eOQCK52K1oP+UxM1ovWViQlROsBfPeO4k+bLakpzH2NyYoR4ffRucjYUW5VBz+Mi0DmU8SOo/
zi0uA9S+Pk1Rk5dLkcTDIqpDfSWmJog8jYVAI+pDU2uKhUYtLzKUf5VXNxQxfS8QEc0NnbNC9ZWK
P/m/4nHK7ot5ScUddsIgv6DIu42vZnRJP6vcRHU+bdT1PVrPSqI39eer8qitnalNZbzH/3g32Wqi
VL61ym+pX1UKhh+LtvBZbYnBmX27TevC4218j0aHDYsFhx609WSiuStOg4J7733HedxV7v8CG58t
/3yge4MRs1wc9k58AWOHsGPKiDWxHwkh+x6WOpYQmyS9mE87MTPI2w3iOddOec27jJgMuBfb7/j3
d4nMGMnppNcjHONeLDgFyQp2pj/MDlJSn3jQa853Dsnnu9ae70rJvvlfGSipa1EO89mQ+zQE+suQ
BN8M6KXu65pL3NfaigZT22lB8BrdbpsX1ZjSVqcrhbroz1cXPrJFj4z8I6NLPLJNj4z9I2P3SHOA
gJz55RChb8WBToec/0PiNfmUA+JAJJBO69Giv25K3PiYX317ncRQTXToXH6g5z5LO+vLzYQx+KAO
CrLVwIShMvlyi3WxL7dhLxBpC3/MsuSwqAZyXLigPBru1qtKYItmW3pxhrj4Agm/ZwOVrFiZQVSJ
hKyvEwA+dh6bV585BS3+bHo2ZE1KKnJKnbih7PS1az6obGl+64WEUO91daG/aH/BN3lG1sFEq+4J
9uqicYBhKPckZ5mLQfk8IQ5X1zlXg/2Xmcrn8/9tfU3/X/P/7Wxd2X8/xwVbEaO8a2gHSwCQW7gE
odRLaovtBt8GRQtmyX5YKUwsv5Cn5gaWGKZsd/rJLgyjoqEg3oGDMbqmfmnYBludtIoUeLvAzgNK
PUEVQ/rI8RzmioN9pFRLTK3skitGkAn2TFYm43xOWsySxN1SmsYIDlZTfJBMo9LJc4yTRWMhAWV5
5suRoFrVBmI9rO4NhtyWXsEit5hszFPfOeKIoTqmL1HLdgo94DUX0fFx2OKHxMPeMPu9GKjYxIqQ
E5LVuSRI8o3UgDKtqZAyDKjukbRXJRfYoLnKpUKF2Hh37z9E6ZBxpXxDUHWkZs4I0vDVuOtrkvSd
dVbtyQpqqTY1mqXX2RToYi6OBoYACfkRy/GG0/RHxSTHoS/2fDasoKJSNskZUoRLAjE6GmB9CjXq
i32ZBlGUDumea1GoH8Elo4v/AN+cwCfM3oMuN3KO5yD0GnQldvmUKVNC+bxlU82uUFoRVO5qh7Ap
uMmaL/ZxmK/ZFj3N2ccsRgmN9GHrha6pCL2MwsZwhZFPIvZHIEQon7kV13ZEq+RQbbWESD0otc86
kGvGNuGyVtP1xuNHaXm0ly2tGMYRbe10e3NeTM+2djZvDQYih6QkS9Hf9zPEOP6QnT2eoWKQusnV
If73B0fpAzz8TB/uJn9/AgrqXvuwWhvBnb6Q3SDK21Nr8LNpCsJ6A5D0dALD2JasjHo/4KL+YyLp
mskoP+xBseUtQhtUdrDZax/Rbtp9XinbcUd/xFYbNtb90IocT39+8qL69DeBrf0gBf44LY/4II7y
wyP2tOhu5yAHlHRNYZ+WzsOGLWs8NZgdxj43ioGBLrJ9OyRAItmTHHNpeS2kXuc9R48bRkfMVkZn
CUfJEVFI+QY+RDjSf+PxszIb2wQ933324/1/DP/2+MnDp3+z8hVqz2YEUgcFc2q1Roidzoty2QuP
BMiQPGzrXMz4FCgsIzYMSAmwAi7+5CrRLeBlA+xXIcvYOy0WxBTBx4VpJxvGlzaInFezY+0KHy0y
tRZrzOjZvONGBm1utY98XRKpQbDHSZto6RUN+/rL7Vu3u8mtLdKItja3b9K/tzZJN8F00N+3d75B
OehGAIFuooE4z1LSQNLp7i9E/7+EATl8RLwA6cree4jz+64Z1Z9pCAuRn3zxAJlD9HFbf5cfdzzm
WLU9w95afdMe0Tp+cx7ilkT5jCrGnU2UJ3563HYt0+6kTlYM+lv1u7TzlRu36zfyoCq37TS0V29s
iLvOA/yqexQkdXeej48N7WNufGU4RZV3XvdwmviLEC9JQaDvJtGTxHtCziGqktKT64UaVP3ncTHP
oYH5b+iEmrTfXR+9o5W4d1dfFvxeHA+L6oBrIUzRLHE4k/akD3tru+Pe6w107U0adMAZUewxGE8w
kw7x6Kf0TX5CRJzOxVsAqdEhiKmrRHchPCQsBznEK+qV5USKZUpY6dtw3j66t9bDp3Tke0wODe3v
3TNRc6GZA7178kuHxUsS1IhZjKYkKGRWLUL8mcTeDVYnxvcwfzNJnT2TnxkzIZLmBPXfydNflSLR
aQU/EguAPOOkxC4K/lGjPbDYjvFMkjq4Gbhc2Wu05NJGeSlB2iyd2Ev3iRcjJkJLu4uhlwURrtau
kvZG5SENpJCHYvmlA/1hvkCyJ530XPaOE7a43Gip4OYAdj5FTdA5apijMkJhVecBz5Eg9rmKBRWH
oygRiNg/aJA1+Ocqpgm+Y5N45Di7pjvAvh3i+HWeUrrjnqGL4GsVkPR7j7PU2L/AdQpdqYI20GRt
5awaHhVxj9qwxJbDKbfIwEpLhf+QwhaR2a3BLSvtNgEZSBJvhGRQn6uKG7c+Y7GDtjZlNTdv5MLF
NIHUkW4ldvPYv8mTJQJkkzGMoSYMfmT7ZoCzaFiKRAHrsC2BYFF9YOt2I56l7bGmsiO4bkgXLVoh
wGasQUXvihhUJvvK5PatCoip0EGKw6mp8llX5aEACJ1TJsEdYuFpgOo5IlG+exeoyDECl3CA0K3M
rxlCWh54aaEbwAlWgTnhbV59c6/ib/YeKOvF3btYycHgp/t/vywyZzXedC1Ap3tH/b0V8IeoS+IT
i1pygF+hCBCcI3+0mRCXbufPd2rk6I79ZgQgfUN8IAUjc4+Ld8+vB9RtktCa7qxjAl1vR/3kZ7du
d9aS7nltaUuNdyOT53+z5kF1k82qk1QONFsmt+V1QaqZro5o9YnYRyY/x9+pdtGAMj0T7bP6fXN6
t10n5SFRvBtt/XFcqWyLV/Vf38dfVTJIT0hSQWrgu+G7pEL3QdQ3KKxGYoLv20BcgfJJpOonUKnV
zy+10EQ1F3G4dY+5F8Wws3R7jfM9zJTzMQq+42xJew2/gs1Fywe7NgLKQCRrGLJucXtqZ4SQsq/i
4r4a7/qune99iJj4piKTy526HUVC9qeTqvuYBSg19qhGfTkVv5sEYPaWax8j5ZowaE9DKz1kc1HO
Ibf0JfLZodP6/qwP8r04jNf3h4hqdrjB4T3QrrgdszVpkGemZrn8EE4+M4NJrHl40ojYGJ40WPuG
86TN8UzB0aMHTKdywuBxZW7fhkaXTwf77E8VPrgEpNp2BV5PgkXw4ld9mqahyGIO9uY8lnad2wha
IKHjTjjEL0zPwSIj4z3cabqlP81ww3gfku1cYEpVzqu8LQjt+WNsFKI14YSaGk9c20FJ4KkEsqyB
wleop2wWzoyeIZedkNr73v+Koyo88y93Ummm0Cc9qTxx/NNPKlauOfaM7XCCy638qxQGyPMbJExZ
CHvYBgOAZxPxBh2mi1F6mG0oSou2V2o0LrJqVUfNXufjCEomCF0kXskJBlYjN44q9J5+T2Jx8FcV
KSE7HYLQ1+wXnjpPNd3k3cm75AS3ufaq8GS1LXdXtqW+qXo7v4WInOiv/e76mI7O2lZkM5E9HG4j
L8YZHw0k3U/GRgMJ9m4SGOzM8Oh68XLzVVWeZrSaKU8Cia9VHvzSP7r1quuH83L71SsReXHgRyw1
EuVd6/dqU/FJRg/M8FgJVzKIvvTzUwmVdsPxne73GwfwCgLb62wcKthB7Y5/tjv66vrMV2P+H9jc
JwwAuSD/e/vWzVvV+I+vd3au4j8+x8X5f8gK7k25IHxUwx6xID7iY5kesquaVMglQHR69EvP1B32
NGuhQUbWg43eFThjra1eqrCTSJEBiSTmwrVc9OcLF7IPlx10F7Z37Wz2SuQ8TVxhCIm7RVfZZg0X
Rykob6+9Sz47tboi8KWrAZm1ItJqWrPitGVBKB51A9ihc1Kv1vm/38JY+VM675rVsuKrDjzQzo2j
HtEfdnefDZ17UB2i5hIOSpfbbzub1dQfzDi7Wl2tAzOfusweMz9HiLH3Akt0vZUPz9+J3nuh2fYS
NdxxranjHrQFfdO03n1kcuzjuLa8DNaDOZWEcxj4ayAQxNAAuVfIQV6W2Z/3s34lzknjueeLAuJl
506yz2XR+J05Z0l6XVo3D3w4Pi9eFfVwjrliHQNC1ZN1GAKwCv5bn7RKoHhkkJRQ7PUlCASEF5Lv
sJhO2rU6AlxYZYZEnbuB5Mjf2M39YjF00eD+Sb7HxOAb2OEVIvBvDfOTpC7QMKhd3oDWm8VZPk6S
NV5AGkfcULWizA3te/Lt3WgT1sGFo2D46j75iDj4fzaTP+eqnP8P0sVhQSLiyfQTvuOC83/z69vV
/P+b2ztX+C+f5XqJYEVSlV9dm+GQvpu0QnpoXUP6hWTYtjb7W/3N1rVskmvObWt7c3urdQ2G3RkH
k7Tuz3EY97Zx3yQTEHi990EdWCyEFHNxpw4UxhXWIkV9NZtlUxdx1Lp27aXDuSIZ49W1N9u3bm39
qTdJpxkKMrxNgm5vt7okA4AViOuvVTLSoRZlKFuvaItWA9h0uDSKo+PJgX7abl2jI2E7+O0kHfvf
UOJnyPBplQ5s9m/XuzDh9+IZueWb1jVFGq8+vlV9WKKD+HmH3CM38ry87sVzgxBW5BLoLZX1r+x/
zs/Z+MQ0xnv81q21+x9/x/t/5+bO7T8ktz5xPxqv//D937j+jEcPOPpPowReEP+/fXu7qv/d3rx5
xf8/y8UgfkIBQ4FiUhSUt4FfpRq20rWwKg27jRsIdJ+3IeCrw4KPPwk8arcCQNvYssjXZpBnoYzj
JSVVChGKq2lYV4EhV9lm5ijaGew+GMYZkFwA2yBlGaHqDOaMWNt0PnWY6Rci4n5gFYWwRJbDqK1g
0Y4RJeqqJlxUcyGuHuAKBkjhFehJTVUCLgTljSu+exxd/13tvvPKKQzXlVOozElUSaFWo9gXYGAE
kOURK/2ljFDTGZx1QsoK4uaPL4fw8aUQznmnlPuqvjSIRTrnrfVn7dta+Sd5clkM3TpXN70oNZXu
VWpaGW1kWTlEdaJ1rVSGY72BDNjOXQgRBwm+dJrVqMU1G1oNFmzO69x8c/87juHjPUdaM0AlALwi
RoEpAlpLU5ODVs9pcGuL48TQGv8k+ZgcRTcMAnD7iMBmXCL9IlbMOXThbm2Oa/Eo8HpXgqM9SHTF
0VZJh3+XvaNZm+XjL9otaSn58m3+XqEFB8nb7H2rnqn7RexzqPuQ24HrvJd806lETbd4ZBoC3yYx
flU2BOdbYL5sPA3pREJCPZeri1qlydv3rfg9vhfeZxGbK9pD5zcLnCQG7tIJ2JaSZs3FyiEHHCB7
6YmWpy4z0bw7w45VY+AbH9De+/0QGCqCQ0+h491ZFVZLiY67SwPFR1VBAMQZnm+XB4xPk8MVbX+u
DFtv52PPySpqfAzgfu7haFRfOSQN5H0tHHs83yKFRDVpUChC6mOolBBOxEdLHFriUhTVy0zdBTO3
TsL41aJFs0whVlhIcetkChwZh2xauxsa2qJUdFszvq9ft5wG9Zjl/d1E31yiAoBk9EnmU6vSpNtz
X1y2cZSgDnhgSw2+Gj3GgoSToQLjb+uasqyYkJYpihwR+fhoDC33QGeERX18NPWkM4Hs+RcgH7vz
88iQn1h49LLNbPLRgpFClqx/fI1EZM+rCCF9WCsrjFoIAzhcgESYmFthVTVrj4GV7ibR0a6APxxm
ht9fJf/3brL5ZnOrwjltHPGJuZ5XRmgllk4M1ilph+CdI7rFs1QiWkfyFnbp43eQE+Jyn9uaPiXe
Q8Ql9sTp6CD+xy7uEgGKUifAJQyHYY0djhoqj/P5nBkG8kJlFz95+iIZ0ZFzbA0FYUjIFB/x4s5d
/SIfemkOzFlJsqG2JhGRo8z1ShmE4Ez6p5GAW0n+JCLJJLdYPFjKY6otccyUpO5+FNfg6WioVnTF
N353fENOwUswDZrtRkahzvZLtLA8LVq1Ao5a5E1bkdBtxfUxXESuzNMIIuvcuNYUx4CDuKfFKWI3
BaYhL8ONpQK5ymDTM78HAv1g2KAgDKWT0BNqHE5/cmJNHTm03oVY0giFeX2Tm7R4rmRaDIQXNQB1
vlAMj4csb/EZ/hqN2JWiIdaWalpl8SumhPvSOCPyi5sQ9K3HHWU/zgfPCDfn6NBPyHPHVjVmAyQg
yEvN3vW1h5QtoR1T3VByQwUXRX1ixuoQbatCXEV6XDctv/ol/9L+4qvr6rq6rq6r6+q6uq6uq+vq
urqurqvr6rq6rq6r6+q6uq6uq+vqurqurqvr6rq6rq6r6+q6uq6uq+vqurqurqvr6rq6/vnX/w9x
W+bjAKgCAA==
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
