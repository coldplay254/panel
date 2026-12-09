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
# A plain `python3 -m http.server` announces itself as "SimpleHTTP/0.6 Python/3.12.3" on every
# response — a dead giveaway that this is a throwaway test server, not a real site, which is
# exactly the opposite of what a decoy is for. This tiny wrapper serves the same directory the
# same way but overrides the Server header to something that doesn't scream "python one-liner."
cat > /usr/local/bin/eclipse-decoy-server.py << 'PY_DECOY_EOF'
#!/usr/bin/env python3
import os
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer


class DecoyHandler(SimpleHTTPRequestHandler):
    def version_string(self):
        return "Ghost"

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        super().end_headers()


if __name__ == "__main__":
    os.chdir("/var/www/eclipse-decoy")
    ThreadingHTTPServer(("127.0.0.1", 8877), DecoyHandler).serve_forever()
PY_DECOY_EOF
chmod +x /usr/local/bin/eclipse-decoy-server.py
cat > /etc/systemd/system/ws-eclipse-decoy.service << 'EOF'
[Unit]
Description=ECLIPSE decoy site (ordinary local web page) managed by the VPN panel
After=network.target

[Service]
Type=simple
User=nobody
WorkingDirectory=/var/www/eclipse-decoy
ExecStart=/usr/bin/python3 /usr/local/bin/eclipse-decoy-server.py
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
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
3f5uf7e//43fvwEb43MGAOgDAA==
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
