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
