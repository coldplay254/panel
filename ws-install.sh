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
