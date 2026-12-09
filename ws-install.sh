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
14dMhABub1QkwuwrvnpZj8hBP3ucHrxMJiRUWK5Az6KuuehzbIgeIGpKSCqsQCXSPlBKYqWawYxi
qplMw6EVF/W+d8j8V4tFcwdhUpaE/KrRNd8N+RJs6uwLlRKReiJBqiDrAjvTRlVlTYlrG4uc7MnF
eidXP67pS6KYnycy244Sy64k1F2X1sFtBiHAkoUWnAyCsJx8lJZKq6JavS9cPElMY5mm0nHREOXn
R7CsDxjBI5T2q0+8WgILdz8I/evff/QMVAvY0OyM6VS0IfIUqi3WYJ3VcMrMfQBSlOp89r2A96l4
z851IgknZ2ADmvgkulo90sN2I4tbli002xjK0UV3eP63+83Tb3YP63N/kGVvTNH97R2vNi9mB0U8
fwnkxEZ6jL1ZrVCvqWYHdZeyT0h4541PYBJTKsqXcwhQcqgBVEnzmK5Wp+r4kBFHMsjNj7bI6q61
GRuAP1hGJzET2CJZY3wE9kqlQiFB8pQ60sAGC3bJClHekkyMXuR46H72vAy+QqG4UhjirJmGwVHu
XjtDwVTqilwFMAGfvG0d0sZhJaRa7U18Jz2Zlx0ftLjdfZbFfrNZPZbk75v61DYZz1bL+ih6dtcr
DGkyAVHIi2V/ZSXmNhKkKUJaoyQpcAFQBR9bTLHHDN2SHSCooFahY3PjGgjL1nHJEECZojFTC/gM
ho4U2ew52E3C2gEvMtg9VWmWOMJ8whGqBkGBxQT+8BqjAfb2EBL75ihFCyXg0lQI14z/zhyNv8wu
yKCoYWATVTgD2B3fuGFkLfhWNTqTcIV8stEiJ00VXwuIsjUfu5Jmm08r68f0OVDC8u76Kfnk7r4r
7++3eN1YCpveSMDT8X+AZItBfFCqyDRJagMwAxYKDh3eD9e7GHYpN+cAeFhl6Bo4D4dp0sa2TnDk
8wl4EbXHAo6rW163T6PheX4Iyv54Ju42qwfrh5c/npG5U8KaoQbIO1tcswLmhJk3XUGOLg3jhTQp
NoaBUL0S8rgT/kHVigM6nebMQz/mMB9P8Zw/ZvNRjnyL8l0W9OkPj+zn7CyZku9IfO6RiFJzoiVD
AnojBOlgg0HNs0MWRQgKX41rNdvePaQEj4J6Z5tnud7c798Z+MGzHmXCZchzg4PpUEjGjVZCIs6Z
wUcRHpNriU7lgAgZ3rOXBBeXnPoUBYmRO3A6TYDDG0ZtVMSnpnuV/SvymZuCU889GwMKLhkGBSsF
U+0y3JpLlgKKvSXAds5Y4to9vHQpLoKd4GNsozyF3N/r/RX5APFmlhHQtCFD0GitcMwOPzXkHqEh
grexZOiL0gw8WrVGjcZmDWKCyQZ0uXzabz6JhKklmozPz98tECBuNaze2lBzJpBoA+LY3DKkabEd
aiHEGjVDPBWkK6gsj06Cabh+Gpt/EN6LsjyusLnXDwYU5syZEAC0EHpGhjGzCK74JhnPDFcFBaWh
glqNkqABtaMGIZQMv8uCvmSbCHgc1/YP+MP72zdm4h6y0YVgy6LxSm9eTAZhMvzMk1FSr7kmIWBr
09Qgo1IlxzU5DhyAuXgqxSdFhaJcCaq+VS7Ida6untbEk0z8pD9ex/nc2vYl7xePKfE4kYhEPj3N
w6OQvq/7lb4TtSc+6TjLZm94E1DMqU1AMAF9o0C4hwJYN2D5qh7G35DLUk0LPdeYYKioIddgibWe
bhe/7XDdcLi2TM8FQse49fUeTZk7qwCAmsDZqB/bi2kSXWcXOnSNN9pz0EoIPHc2FXpveF4/Gsrs
bHNZJ2C+La9096phamZHCAB8AQjaDm9RagopKrR4BKJHGzhGhseQ3nonRw44YeCV4JtAZwAKQMvp
Fs7zPtvPJ8XIt7yeWr9Dr/yjDWJx0F4BhiNkMcWD2NRRgBIj7t535mCzWE/Bas3d1QDK0+ZhTzRJ
tlNbNS9OHBxX38Su3LEMH5N0fdMeoeUahfC173O3H4nxFXaBNPkyT6LwDu/5CMfXS/j07WZ7PuYx
lsPFP57D77sg5uXZifeF9rRvON7/5VGMEdihSzCqe7leT0axFXDON4B86jw8Plzc6e3YAH5x6Wa5
GPSze8cU7Dc3y833R4tnH7DfsizXV4fHX7SOdx0b6Qdwj0CfH8/SU2fkH56mpxMqfyLYZ+E8G/3T
4wWKbifbZT1U5dTYsRSfkRDr1wp5bkI2ptmE2iNjNIw+VcwJIGqoqOshZbjhzsUCd2y13JPmaq1j
ChRry26qy481Xh/nJrTj3NgBC98AA7mTQB0XhGARioc360o2uJxxAYAy5JR2BwRpVHsTi7+hlN4U
j0g4fOLmy25sf45CsJduesk6IxSUzdG+TJjd0jROYDdRVmdSa1BKDNlMoXFkM5x7GruDQUtqbLmG
CgkN0vNiJcPlTcHlcxV0bGnmpmuXGwYNh1kihF2Br3QWaVcYQqS31ovrVgzYILSSqeexU6OChRbo
ZWvbZAgvW6OvJNfcvN19qKaCsXNWiPfCWStsSergawZjlaBIPQ/9AUaLEPQwzJGwfs2FCtabimP9
+VXZzz10uHlVKTBZvjtC3rSxkczdhkDCDcQKy+8aO2JcbaMrwMYYGE6u2YmdGvrXPfWX45+/t07Q
Pz6ZWJON4lNHhqQ0WrKQdgUq0Hk79nYgDDmmnKAGEVhOJqkFjtmpbYF+f7AOp0SDv/Rz95yKa7EU
DW6cYNBY1BvjayEVgYpFungOaiABkTKhJcrQhYGbsa0V6mFKtn4NYs+7m48PQhrZ1NQ3O/ZouniU
sIMuZYqtw14Ma4cKiChpSSJFEooFjt8TR4j1yWJ+CuJ+v1x9fBDwRIYLijTBGnFowBqvcOlUG4Rp
8vCeSmpl9AYJMIu1gHPoopaAr/X0kYUXyfTz2dHCHJTkcj30xe8qGOTyq7VacZ3mmZfG/wjiaHac
yCFSEYB1b8m55BoUgeXG3WEeWrECigWSJetbEYvHMFlUCqfe4yi+kxPzvS1xfvEUwKfDh74V9oFd
N7cf32/r3XEVA85MXTgqfGKigNwoABiXIiNCSCTDsQ53QhWW2iXESjBtuP6jFsXvu2/nr74rDd4t
vz64XVSM6lFs/8nZmL8tHnoKo9/bUAcZEFtSiNa5BpjtVQIIJHsUeGwBDO5hsce+ni2w4Ha06/o/
Mhnbhfbl1A7Ke6fomnfXdbv58qq/l+bfovZBmVEWMOq9Ayky+dF/YIUihYip0AW2YOqE/WjBUMoy
zj15puJsneKiYcuOl3du9Z9A/i4Qg+QDVciWkCEsh/KvIq1SZO5GQTwchpgJUAKAciBkcN5xmtqc
PXjmo3l382/Z1ABlVcH24JPoMXInqaE2Ac3VIS1rQMo6bZF9diFWiDKAEzROr7X1dDI3n1z+VFaN
374KbO5eXhRgrk9iAKmJA6DVp4YxJ6iE6qGa4WkCFwiFWCGJOzxA8qU0I9CdNZxukj41syZDO4zj
lu+OD5bR7PUiAiotpofmoiCJAB3koitQmzJOzEEDNc2BjUfVCMI0uUEyF5s8IUNP7z0+s8yHnsa3
8n8j4LEVd2wS5j99g4QzGr04gxhVuNYKE5CNPcTnsxwafFg8V8a2YvQNPFvHqZyhqP6ZA2jfz4Uc
R+nnNuLwa4alYpWUKzdiBxne2SgQTnKi4qnV2skW8nboc3ghCCnUZmIvE+3nbzR3/khtz1hiKuLd
ibPKHtwxuy5qqM7mbCBT8ghMeyCEHmEuRkSOBFe7Inkpji8GaGyxUbAmZGr+tC56xosv5O/7WW/F
f3/4tNuPL2B8+BF7Z+CnOuQhd/gq34JXnyGNAch5LLJNoQXQnA14qHBd4JTsg4GNh9juU+fKDgv8
SuSV2TEWJZeBLjz22IKPIZvqLcTd2IJy0RpK3kD3BgsEyhRAlGWQt/ZiYZh5cvTr+z8WW/5yIg8/
gClAwjEWKmq8aTDomgcDkqfqgKoJngaGPqLsiArZ5oeQTbGIw9Lk6a85jK2DT3y3fKU/7NzwCOcL
5tJENQ869yEA9iwWoXU4MQvoL3Ucr2BIcRRXLX4UWUIFsWiJp7lgJ5s7vbrnbXujUjZXr9XV3KgY
GrRGhs11jYmQcA3e3gvIGhkF1q6pj26L1JLgKxA6G85sgrC1BndTy7O9Xxxc4itYn7vLYgLgq2Sf
OPbujR1H38T2jGroOQckHpQ/HZ5GUmdpdMD62ImDObB9Yvy3eivX2yOhkWenXgoxNrhz29kmAf44
A3EEouq55RxDdQCpmtXB1Q2fVxnARJ1Cy3jmp1rbt8vNEba62ffEnAFocoHJMpACyAwvLWYy46AH
I0tEDI0dMAuGARoVJw1YDG0UR4eFTtPLCbf5Jxrc6/sFr3fLxV63x7YzzL8tkUpIqAoyiSiPfrCF
hIhcCXMxzqINSWFrVe7cs8k+ZqAFZsgyYT70NC78uXBvxxeCPr+iornV8GBHXyQ2h/wbZ8yCLW64
q64jHuct/Hd1FR6bWumsSOGeBfMAa0M01Ykd44d6Wu5PnFCau59v0uiFQd7Gggw1deh0U51D1mqC
2DO9cwndCOinwLK4YNr4luD4BhDs8GmN+/WbgpMr9P2E/lE1zi/iy/hOhVId35xAlUHHsULtAFYg
b6EXTBRY/NjGUQsI+lC894d2Z8Pq1TBlkzd3/Lf/oe3KluO6keX7fMXEvM5wAoUdX6PAUvAwLJG8
Wmz572/m6SbZyzkt0Tp8s1otR2OryixkJb7p3dD27TIZ7a+z6mBRQDk5KGBaTuCYLMrWwEKOLwPZ
16RuW7Tg9uwhSVjB2TXapAbkemufPdXPv98//Pbh4+MVl9o/LBaHyUbmxAZS9ri0kWROAPBYY1BA
IQRNKa1Rgl1qDhaxI4TaxXYsmWyExWews1RkX4fz4Vi33dh+V9+8UnHvHSlwWBDiqJGqVtuUzppb
BvOy0bBvMg2Ew85bP0sZSeYpy6IOZxOMs68fsxPO8VqA0/H4/QOiJLu4DzXpT/ivQ/vdaxgF1r1R
sX3S8zTBfpi4N+sczvQAtoWgEgDfa8kg0pbs0oaaeg4xiY+9zuh04FjWAtDPq7dgkT7WCyXHNs+X
Xrwf7YPLGv67h9sp1vQ8ggF6cb6CdE8750gKQBzBaRqwQg+e/QgAOrFFiWV61hh8RijeujY6aYF9
9/uWGZuPfjZkBEVmrw4oxoEnpxGsYyOzsvGwYTRpsjrio+TWI2BABi7e1OVu6Ofz/k13EkobxSQQ
KURLX3Iu1aTcAlXy7BZJEzAZRNiz5NFHrxmbNc/gsAnbRll8Xbt4liX4wbeHew6vfrxjlevGznz8
Uz/PT5dxeX8W6mt0xbdCQqbJAaLaXFQxFyEXk5PaHsFvdMxokIBancF2gJqURH0Jm6v59MdyonK8
BmF7DwFpsbK9WnGYFnQC4BIBsSuS/uwg11pHo2C8tFDMSDiBQ3HumixCi7K6oFRygYreqNBd9RWe
R8z91SMaU6tJS6OOznucqIEN2mRkkwoQHFX9SCAACiCiIEI4maCnMhFNM/uD1u/zHj99/EDbjp8Z
qF0xr9hdUInlTIok2IAW2MsTgws4m35kj9g44kx10OpBpIOLA1ZUBcttRWoCZ1xfTRy7/jj07n4c
iszbIz2oA69aI3fve83BGWPYASncvkF6Uo9PCo0UJE3nEYOMHxj56MY51Q7QYJra3OdWI/rRJeA/
/zjtuT/pO7/o71m6tZbPTto6+OcTAnKik1xavF+u9r6zTfh+HpWU+pt+Bzd7+Fq/v4jr/rqbj58P
l+Vf9dPTi/Du28MPat//9+2+/363SA2v2PreZLWyUM/6WqbquDZOsSiyANEHQiH7UIemrK2CGCUP
sFK9S35GhJqpW/TgoMe8tmvYG1d6E0St0wIqA26Go67YKzOUPhryVqq870XUCxYbaFiwgtiKkdlc
GmXIOq7cahjfED0sYz3RWh7+/G08vUryn7PdmQD1C8C7fr3UllKZbuWGGPNPbXdf7z/dgHWnP+h6
CXZn0JqC6SD1YapfXAqqhGFaC7wWQ1rldirFKbUzPUrNBaApDh8t8tMWkH1ZgtWLlOci4ubpfOqH
yfr8PGvby7Au+n3+v68vzP3DX8/B5e8sDffGZV+B7E0wQBwiUN6YkiMz4WQwBZ+IwRfTa+seZKIC
AbQ6RonTFhuxjMnZkqeRzcbRswPxwrvOPQfOtvbpBL2hinVo2LhMuH7vfItYwJlBsKs+ucrOLXIy
cNTsAzAVgFObmde92Urpzsmo2udog6hj45LzvPlkY4AHrcjpANN/98+0xBMI4I0yn1hc7C6WVoXd
4L1IyhRJTJcHuEcqiI85K75lPSUSSbrfCPBXeuFDH8HOiM8EXgqpYfPgTClhbUCwvAAJ2ZCyQ5Sx
3kzXHSXRCPm2S9QwARoQYNalba+lgkWhs8CBjc6BrYW7Hvs72L/kGZGRUwL/0KgVSczHiPja3dRs
OzJ1mSaDiapPBnhfQ0jA+iWIB9LfSG1r6Gctwv58//fpLL53HRBwWAwIWzWzOmsDTYx4k60pmUJr
N9CzTP1stzSLEa2grl4apsOmkdf7fU+o2pt3wVr1LO6+E7Sz8yuVANYWwU8NTjA/C3M6tRVcoc5e
ANlqqYkd7vhuiT30LLFYu34MTlf9ttfB1kDfobU/upYlRTYBS6lksSXlEHmpmLHhkbkm/lJYOfSL
JZe3hp2ApYDt9VhuBKsFElwNYG84ra2EnG0VFTBUwJ1StfISnv3PYovroOfRWMqKEdfo0QAuF+ps
xrB2vbpUbzyML8zkEmLsnVqiqTXyDovedzmJs86IpbUkxd4z19R7ysUUJ1U92xWF3BWsYUyLifjV
wS5dXRdLur+XWAILj1S6Y9VCYd+6H4gsAVtzEV2AtWZKgxL7fwsiMjYwJRfdd0xNXe9wZIX5Cp9e
d2MdsOQ///VX/fJQb8zEWdH7ClnunpaHbdMiyoQg1MC5EeegM1B1s7hcUok+4IBmsQBXfVQDRFmr
uikA/nbdb+KEpG+O8oRkX0KP3ZkljUCRcZUBF8cZaReYuSQbcjVILaKl+OWSm8mmAEh7n6ppbswc
JujxVijigl/JenfXplQfMxJCt7b4kUVzZl9xFMCn3CL7h7EuLTODRkC/YH1hcxztXx1V0TcNKV+v
XVaSyAnA+vbwlT9Xxwr2D0S620v9ytYuJJ27J9dekUPGmCEA7QcfCXsRmHtDXHYiA1lH1ZhGsRwx
Me012ug+18q70s11PuvEv9Ii7T0I+jZWZhXs2Ey7qoEYTKvVMkwEZynaWgzF4xjOPrFlbUBesvSw
LG2jC/uLfvrjVqcnf9v998ta4e4XZRo0RcqHA/ayINj4MVTYQAgQFNrg9lZiZayKQYoRuonUUdsc
GYd1/eL0rCR4aPg827rnWri3UtdjdeGi8u/+6/eOxBmsdGie4ijAaA0BK3mHrdrTUhejmJ+XrAXE
1oQuYAlDQwI0LAE8Yh0QvxoFLzPx+NsKwb+dt44fHpqe//VWG4qLXuXzALA/QR406sXRn4oE5Urh
DgP/R5BsmY1g3nQ782wAM6G6FjvNPMCzEgANuOZ6KXplWn4w2pdvXpynuPuAxdjpwkysCphI31BB
RJgT8YFexMEpr4w8WBTb9lKtI4xJjRYQbXQUv67pk15LXz+/xMcNconK3f6NUQrOmIBXc044Bdm6
2Wuo0ksyzcjwqQPBdrYgmx5pSDoEKcHgaOXg5tjwDDs7KLePxGkuvDEpawmDZS+7N1HpE/hNAuV5
rZTaMzC5aRT6DxpqtT68t5geX3jfSeBjQDtdMsAMajflkSf3Hu8uCuqxzVQmoLZiySZ+uIBUCRAZ
wFmvHfSxSIvIfREpLptpm09TUvLMjes5j/3Lxxr+yxXM1QXOn/X+67LZD35oG8t5ouS9vMTZvcbn
EdmnS0CnYsosFmO3QOlYZAVl6YplzN1I612CsSOxXVpZqfdapt+izUcAcLUXd89iFdzJDsPqo8+A
WWq6xKRTogNemaWPIsCv3tDkVW10vUlXH+dycbjVhntwo74+SbsLKsD9am4+GgCRlMAOTE/J+Uw0
AsBtVCMzyIi+9kmlV/e1UeCe/Uwb9+9n8p3nP744P21tudd/9P7DFjOk5elHoTsRK8ijFDDlWGhL
KRHHEgPHWmVCZpPBGXEUi1J0UIZdxx5vGeeqRfN7jJQOb6nTYdAhvFByMA1owRjB9dJo1otpaMEL
CTEN+MT6ga9bHEBwrPUbrl9zYF5Maa6qWXtf7dUUALOzlBTBI0jeAzduSsVXb7DvEWmy9fTJT5Xm
ktzn3Q2Ti202r3dG/djx7Eftfhg81n+s9xHs3lIN/FddB5+2LgmxEfhiAVTSDPiXbQQPTIr8Mk1J
ARS7zAVH0KPdpblh03LS63RjmB8v2mgX17K9x5dnxU4u7E7UaQ2ilvah+BhnWLTFGHHMkfqx1wdC
c2gV6KhHY2vAbthqJvpy/9sDVV6Pj7/fPf/Ki6Pqd9+vmmNG/nA1sOWS9/3WKPI+lq7W1JaXGqwV
nGYTYwuZLXCZzcwO8alSKbjWnXnJDreW63o3+v3LUkgtBStkHWLMLLV5T2lQqjScicZ7U0cPiLip
dHATmjbGkQY2MHB+AR7YWq5nkewV+9ibzjvLnwyWEUArFAdpFAMeH5BMwpyGBhwtNXFCwx/eX4cp
Uhxbz2dqYROrHG+cL+9i9pZxI7qBWPc0bQLY9AAiBqMBZMaBN1iDhqBQHN+XKGXE6RqwVwBOKThQ
Osb6Fvtbrk1HSn0eH+L+bsuug+4iJnR2r2Q/VCXHYF0AJ8Y2pD9NB1O2HVAM+NLwTRHBd8Eh3WLw
t/7r/3q4Dm27a1NyQhYCB/B2CAhgoZlutNUF0eFCKwh5+OGAndMhd5mCpa3skAQww8DKehl0O3P/
pMzucuzHZL+3sBUkqDdGN9D8Zor3zrhI7QdG6wFYpQGbzuE8SEI3g+9N1J4E+UBrWkelvzz0Fx51
8XTE/k8yIc6UxdlksQkNzupEWmuKzJbA+lOtBezR2xKrnwZBacbF9qV19mm09UuKF6e0rXvziyrZ
oUL61pP9ojm6wrZx7wPS6JIRnCstJGTCHFpAxgRX1maDqU5z1dz5MstcTGJ60U5b1taLdVsPV738
/rv7T08fX90S3zTco9xq5+zJezxEqwgo21kKZfyWNin1zg4bRX2PStI8NbF+3DHKFhAaaApT1pH8
xXBfdGI/Gu7y9fdfYj7WsTxz1JmgioqZWTQCxgLEVeHbayETtSNuN2An0yj+sfRyDmar9eYX3XVv
zMG7rPvUQBcby2vq0aypwH602OVhZ/PfRD7vIC0s6zbBZIQ4i84mHjQm2PWs/WsM7uv/PmsdHz4+
9nq5CWT/bCAV5Lxjcw9MgXHOIV37TFdMwBfT3NKZGiaFJnlGVtY0N6u0uM7epB8YQ20NkfXgyzJg
2B2RDfbfl0BrhjFmBQbOEoH9UxVgfuTAQRkqQL6AogK2jWpm9875mYZsgP4X++dnOfjST7tIgJ87
U66arA4DvrvdcvX6lUviur+xNKK1iaDuy9pnhPcaPP3rTDSIfdNksHUljpvOGmd6Sz0NJ0GziNkC
2s/a16sniPauUAOZgHjzShpce47YQe4mNiMbkaZ67yNRDMA1i/aWT7cB0s1YhUVho1utYgdR9YXB
yP43si1YDIANqYHiUWBkNuXUFmoC83RdnItJXBzdiAw3KCTBagy+aANIsl46eVVFvzCGT0eF+Gkv
67Y93xopv9LrLj7GS1x7+83n2T8+D+vvYF6WU3IVcL6k6YOEbLuamI2wz5RK3eI6LbmBdZMflp1e
2DgIdXYaYOL3qMudmUBf3P/uz6XB6LuNKXfbxwhAr5NPiIHDzJFK8HVgctSa5ucYCPhTo7hSlxdg
hFz1xtXlWQPC5mA/ffww8PuuAj1zmPv3lyftd3IwrN43myU3bUBIc52asljtyDTECCG63E2NZvjs
2TBLr+dhk8kxTm/m8haH/4mK+60RL91iF2sbgFneb7w5e3bqNb4HHBrYm9MeYzNseRH1uUcrbrIL
JpmeFpd9XnGmimwOrLue4l5M0w4rfbqUL58gqnw5WvAjCjws9uK3pub4/cutkN5vaqgAZyHWeFD7
FGN3bRS+PGv5EAEyQWjigOt6Zo9gQ5YwkhVTYzmNG231PxzrsaXhyoBtb3FSdJok0pARQLTajmgX
Z0hmGjrwlNCa8IIa8Y8FPpNir+wC5eu0fEpnHbatpoZni/f69evn+/btOc88f/yDY3H9j6/sfXZ/
aZiVjFkB+1hn58O8OXkTg9SOiAgQYAB/Ous71LtkNmVP1yrILB/cHOsL/6u05nS2rmZg7+jPd9x7
nSygxtkQGQLNfy39SgbfnVG2qQhInQP289PjWNBUyPcRZksb/ranBYwfjPLkNYBLkL+/XKElOvqD
mAPwkaAGl0tE/BumGe/pBZ4V0bCnMiQapIVUGrK8k46/kvWIf2YLtCzy6cXSofvrhKS94TwcTYIv
7v33v7xpiAaaE1gbA59L0lKaCvBrWuXVY0HgKNE3cCLfbRrKRn5jPB/jHsvzhau//7lD9b0NJrUu
JSdHg8WQgeqdBVAT27BHJeOH8vWfSullNyMl3xDm/fA+m9oQ7rd6k85rkVf3w3vfENK6lQ1HQJxA
XVW6sx48k4Z7QPvYTy00E6WAqeRi2mi9gQSY4eisD8SyPYpTq4QrVffedKvLoNkBlcISnAGGzg2/
rrscEFexgZwLfFtvloRs5KNNcSrtkjzOmW64Qr753Z5XndSlJ83uoEp7i4MPuGVeCGB/uRbzAIsI
tbtiJCm4RAoGy0Y7e4AK+i4CSefq0+YzAuem4JeD2Lv4Yahsms6NksLstICc1IROm1nzrmCeDcyg
iUH8FF5UAfdUUgSbCyjA1u3tmcLpvS04TMF8N7FxuAK6XzJ19RFUBqguIH1R2JuDFGr1cilYgYpM
HtpwPfJy8G+8ore4yF23Rv+bn999eahPX/73+BUgSf+41z/3F65N4ncgleyB4gzOXXK914F1aWnw
CRTjcxgIdk6R7KYDqh+R9ixavd8yHz1zWb1as91FMRU4Wrogjwy++pd5xwSkXbEiSnCNyG1GBgNH
nAMyB+9yQOqgIzxuQ9ab0k60IadqyKPx38vwDhDt+mPm71sKy5X/x/tPFO+DpRqWKbCTG7uyQUY7
u9dsC8v7mN4jzIC10WBGh9fW3MhacYp1w9DjFZhejwnA7Onp8fONW7gb/+b958P2SrGUzUZ9wCnO
TtS5in3BbALc4p2dSqEx5qgjZGGTdY2p4jjUsGE//Pwi/X9+voLzK3vn+OX3nyzExUk/9ZKTDUZi
j6phLq9bgcZ0w8nLrXUAIuMEtJ8vSiVlQUzc1oXVT97Vvki6L+n87o/N07MHKdZk+p2OYkFkJRu+
TR668Zoq8ldPSY3tWbPX0owZwyNn8FHE9TLWyesMP+c/ffpE23XpTnZ/O5bPJ7hcWzMAuoLgmcHO
apl8K5Bv5kSPcRcbjfLxIg/mmiaYW1EQ2S3V6Nkzc4s/0Y1a7eaAj/9wZ75usZiFPrwSa6Z7UaFO
GYCqFkPdLF3ImyAeUp8/4pjKVe58P1e2pBg/32ZxZvz33ohm/j9717rctpGl81tP0VGqHFJDUbzf
PE5VYmvGKSexN3KyF5eXagANESsS4AKEZG3iqn2IfcJ9kv3O6QbQuFCSs5Jrp2ZViSUSjdPd5/qd
090AREpvRmJRjemciJwMFDCNnPfp8B2wl3S90WAALI3o79OW2An0vOf15MhX+zZpWYX4ajrw8HvK
BzNE8LE/hLBcRQUV6c3cmVS0P2Tozx3lwwkpt+/QgvoQYGU6g+H2kZl7cwlAeutTbHcyvlC7e4ir
PlVef3hgKKP6w+lgMEdiRk/Y8ns+8ExPDvueT4d5J/3RuDedevSsvBGvIQLs0KTnA3qLut8MZe73
pMkqQ2pifeii0dyZDkY+0tM50DU9lXjec/u9AR2BmfW8Ea1EjeiFaeO5Gs37dHKCHttDb+lTcyDw
5nUpM4ullLG7moyWF2G6Xl9t7NWj/Bq95K50IZjMJnRH45c1MnyhRuMDvtT97vm6RsdcMpRul05t
Xo8uJeBoJNgDBEEEvx7iPGC/QydUeyMX0cJx575HO3HoJfd9JBG0gXc2d+lNHNBMb19JoVEWjz6Z
Ho1UTh16irnip3aMh76Eug37Y4Q24JU57UVwp1TmGc49fzoZTOldI15v7I32PtShpj+PPpEZgMdY
emMJ7zCAz1b0APb5mArOg54aY55q5A5GQ38y9+Axh/MR/KHirRQOAZV7TuTzqBhirhoPPFovm/ec
oSvldOKO6QEcE3cIhO5N+8pHigoIQmfm5shTJt50OBxJhaxksu/cc91OH30m9BB50p/e2B2rqQsQ
5ThU1vFncySgvu/S8657w94AKcecnvGppKJHldHLPACo75qJ5VsefSqwZXphdk9Kx3fooePeHIDJ
Gc/mYw9Agd4HPpj3oHiIPJikM5i7cj5yxw5BZ5jUvafyeXRsMPLGzmDouaP+dNQfTBB0yCwmdBJv
7kMQM/Je+O2M+xPHQx7cB+ofELQAEOztO9jV5MMffS6QAR0xnI3cCVxzbzQdTb3+YNqTAzkGRKAn
eCuv77rKG0yG9CZfeiYGXN54Pp4DtO97H4ZZaqzC74euE87coTMf9ufwrkgVZ7QIBPWaQHnwGSh7
OBrQpho6CCx9ZzKgZxxMHagcPXAa5tIY9s27MPaGz9LrwR/7HAs9P3QyG9Irm2AbvSkijA9Z0QPP
5tOBM+/3aNV0NFFjB9OGBnq9SW8oxwMf4ZNfaNtUj0rjK1V9yXnje9L5rOG9zj7rZ7lUy/kPjWlV
HwF3OB4BFPSHdOQFORTAnOsBNADS0fZOB+owkJ6PLJOSSzraM5XT4YxePtsM329/tmH+yODqs1km
D77vxZEzOZtIpfoj35257sQd9GaSHtGMHHLo0fHK/mws6TmTc9kf0JFuX8rBtD/x/dGguYSUDf/4
rtOH1YaPPl0EMseVMOCJqxCpfdcZjQnB90Y9yiCnI2SSyB0JWdGbA3rAHO5gPJtOeu547M//yO7V
O5e6MzUvO675g+vxbOy6vj+TI2TU0pH0SDdo54heFoAQMh2Ppx6fc6YdTwj1wymYNZ6P4Izxabzn
6R9m8HeeM620q76V7MGLfe64NxmPXXoJhBrSHtX+lLdsT3v0VnE1Vv05EjEXuGXmubMpvWhP9ubz
4dilgvuex9vdW85f/L39KHcdbBO9HffkkfroUYYzHvNv/FR/89+03ErZHgz4i14fv0dfiPEjjaf0
A7WUsRBfUAnwtnZ3Xf8b/SnJP4ndx9CB+8t/NB0MJyT/6WD8//L/HD81+a+A7JKVvFTdOHmgPkjA
k9Foj/xHyBUmFfunwvEXovdA/d/683cu/5OTL8Xp8x++f3N2KnLRL4QUiKCBdNaqI2K1Xcub41gl
CO4y3AmZ7lYq3AWu3BESSHZqKzaKruyiAyIYB54SQZjQLxmKCM3j6yBRIoq9IJTxzfE6imirvnj7
w9nJP/zy/XPxfB2A5Eu1XkdCfdipkEAGE2vh7uKrY1fG8Q3dGoQ7dRHrIQSJ0G/KPaHjiAmt4gra
bhv4gSvo2ehBwrS2K4lRDETkCzp+JcwWUPHf//lf+otN5KVrjDNc3wg3IqwjqHu9hwe9bVc37S6R
YnIvFJ0mEBeRXCcL/uZYfCu2MkkAlUT29l5xvYqEFwGNhNFOrKK1xzS3sTJrqOJS3WD8aDCaCT7f
wLSEaA0Hx/RZ/BPnX2KbOmtMiJr/SfQn+tpOXrRBUEIuMXHdg5TAnzQAccjPkPLjaCP0Uc2OSCIa
AWYI4ThKrAIP0i4EdlOw+8QPFMYroQRybUi5LCpxHaW4AtVIk8BZ0wTA52sAPhFH6cUK3/CgEoBH
FgHuiZExdDM+hWUGaS1L0JUrt/Q4DK+kE2jmQNYbEnWsSGjKW5gBETfBBUFbrIIdJBaByrB3nCg3
QseUsQknpdMdHR4JtTc9Xyq1RZ+GULKC4hyvITzPjAeDAToVLUhHnOuv4BfP29ksfoqEfoSFWEfh
Be+iZPHI7VZJKE8QMj83KkkAq/kjKLNmkXCEH8Wb6jQwQ8jl5Y/fPhfUjr9/c/aqw+pjPgjMU639
6nwMpVDRfdB1YgXLBYOAfsNqQDkNLQPGTGEEDpq7LE9Le2zNYSOQmyilJwait2Cnvk5YKQQszicz
a7G4HbZvoQKy+ZMoG5EHW0yMpa6VT57C0FyvVbyAwYnzbzGqv8hgrbzzDg3qw41uEoUhxJ25A+IT
K1hGggdRGRvm6K748BqUnRIZmVjdGTpagSEBFhE7KdxH0rkI4aw8cYUh76I4F/bR0Y/pLpXrDkng
2IlSYmzZF7JjgbvartQGIl7DkvRAukdH4u1KlUwIHCR5Y6pXKsmmYxSTmclD1tZGbiMpVMFJd4YU
8RQ6H12HfA9oRqE69oJY80yuF6Q3LPtkF21Zt+BGtxKGKnc75Hs5Q1jS5FaRzm1JC6wBgO6KDLFD
GgIf7LELNgZFhsE+mcy/0OYgFkcY1xEIqwQO4Zjfe846VzCIrQWG4muXdK3gxDKxZmapWaKddMER
SQ5VXMNIiXUYnB6MFutFRJzBBSSC5LwNKTIMYwmG3xkPuuKUrokigHBA4GQVjgEgyZ7digw8ZKFd
IyrotrBuxLMO3FngrjDMKCGxkiAv0OQqgGtT8Y5iEmgaQldyHXhad2h+kCtmrpkZaYkKOh4cuMEO
HlXPbYMQDT8SQozoL+N3Pu4WaTQoUYiE3lzjg34dudXmOoh5bOgnEem2nXEa1hdSR2mYSN/4K+Yw
DyQJv97Ba18FUZpkfqEImhIuUHUNpTNbm9lVQEXYtZV8zy6KFlAjQVGd8nWZOfJtisuZipP0jxxo
8ZGlOEUw1JLR/ZGxk38kj21uPz/jQZB7eSNv1pH0zk/OTWzJEc8CLQL/Zkl1TT+A/a/O25kkZeZ5
Ml3JIzrxIw/o1C0iKnlpOBWYPAyeuAPy2nINzspVyPRtfLlgjssLiTiMWA7rBYaA7IFBYMYa5oRZ
cQNi8DM3BtGwvy+km3Ez0MgGSoIwD6biKwQwRbGVdlyErjoOwmPQzPW6tV2nSeZQ4DvVVrIBOLBc
P6BeLVfbBqBgrwntCHmGhJty+9cuB7OkPxy1u1aK1CmFTrChSvHj929//BrMS+Hh192DA1wSq0vP
Xyxe4t+n+vNGuovFby/xqyN+lO5H/XVegF4sXic/hxf6W3ok2GJxhn/HE/2Nrr8vuXINMqeZ+pwp
NyY88Ia16JW6MXRNuQtN/0X/1RHmj9fhC+AXNON27BcWCz7Aj8Y/qyRdg9ypTqdO6WtqCiWlAAaB
vv32r8sfTn9aYP6EiJ4Bvz21Lr/55btXp/9cbjEcPAUzT8Q/wlg1jgL7Zeb/yJCANVmhF2W70AAR
ltS1eoDynf70dvny9IcfXpf7KfrGXWacjT0bR3yvnsUZmSIEsqXoy9TsaNLRgZfcfGJ8H2EsamLc
iRe5jOhY2UOx4dDLfduzOjv9+dfTn+8/Kx7ISzjFa8a6NjiEd+oCNibiIqB4rEJGGS69X/Y4uVTX
cFZrOhLvKvILjKxPGEBmkbIEGflpUk/tkK7LnBn2ZyfaEW4ax5gh0yKjCAG9zXi6B3qK3/3y/NXp
2+XZ6fMzzG4yIs3omZm8XTGPyaIT1mhBbhJjB1jQLwMlvx+lbLkOddBSXQhHV3O9HNwxsa2EGcJX
qw8aBIpDKgLr0R8eJ7sbSIWSm+0qpjSKAtrZy2+PYWvtbmYlnmCcdiI8GAslGtBXWiby0s0W6Z9I
rilyAnQyHCYwmOCf4FKtOYyvlbyE++kefPVOD7H1nKJKxQjb71kDkl2cInk7YwD+PXnFYHcjfjuA
9xHb5HIh3qWzp7Ci952DjwcH/GCS5rag5YfMi2Uxv1bx50I8Aan3bXH8jTgjV63vo5/C67zgJ/Y9
za+sIQwoLeEU8pHPhHZLi0Worlvtop2+3k23dPS05RxmFRnM4Piq//vh3qbF+NrlXvWzA9GjaY94
BpTxH6rVro8OvVCRvGc4VTTAhS6t8CyZLQmcpGo90ZQtMpobTOUjfwlGV1kay+tWSRxNfGwgBFIg
QQa61AbRCqPrZRoGH9gMmAqZgyaSXRMntsEYIgZQLOGY9FCe5KpR+K8lBl26onstOuMrxpO8N93S
lktBwUlLF7ykD3/Wn77RjMp4jQvmuqUKNn8xtHZXfdgCurcOOQGULkHxhDMU8q2AZxe7VaYToFTT
mxweE1r/vaFlab71y0+M89lFSweMp2pEq90uJuKn6zVmQXcUetVF1hBljcuTJjyXKVjGO92CokRN
w4j8u243a9nOm5Ikya+8iDZASMcZMjEu7NyS8LloeYHvK/KrwDuOMokB7X5O2D9qb1fgx7ZxVJpz
jEABaHQW7WR+HV05QH+UrEgN25lMlq/hJri3K0xC8JG1rq13uhGrX+GdCk3j73TvthIWEcw0MWRu
a2LpbOfgb0hrDRv3am3Bnfq1gi1/e+pMAZw7KvQv4ejdyiqqpIHJJr24WEMDaWBcIsswOBPJy3Ug
pctIeSrAeF+XjhJGjdQRo3JO17LKVLsaccshVmdLVgZlRc6K/2xWS2qIWS/K2ljE5ds6oCCQSeMJ
ZUqFWlcx7XsromQSI/CTSazWvohkaAZBWQOvC5P67ja5z+z+4u5ud9/9VK4t3bUvbOoJ8782/tCZ
xp8pXn5jzTbwtRp1YWuttvjyWW2uVmP6AVZM41AgU2nZScti8TZOQ07OrWF+rHG1xIacvxb76lBj
v+nQT4lgnXc8ubKArPE12p6+pSQT65bXly2DOUo9d3iYH9sFBiEDexMjJ3EpAtxYWcxCY3mjsFRq
1WZKUu0IzqRLxUATLximh0p5DJZdVS2UwHBDeMRWVtZrKnm0dcIQk8Em3bqp5oUNI3Xd60JU899c
6/J0rmaJbKRGMY0XpiWzXSswKBraWYbVHVEHas3DItUwDHlWHdtioZcrtEzj8KLFib7ljw07nhVJ
/GJBjcnSiILVtKquR/rerkzqbt5kg88aoafVTuuzDS2fZCzpIiZ2xJOKZmlShkIzQwpZdQokvlc0
e5S3Uyiv5VyrXZECPYempRtTnspVsEnhGEHpAEFrbQlHG8JOnZwYF+F+eq3z3KyAHWSlP+lS/k7L
alQXYNCWRBtFMYiqaVzfzkmZclpXvKaFOC6Mwbyoeo/GKuQ7dYFJrROqPNIjKm7KtcUSsa0CuNCp
ry7VYlhpGOp1RL3sxWWyYrGBRpWonIhVuRXXCKKmbgsv2YV3UECb4rxeQrTrGjmpen0DPD/c3LG0
cEh6wQPzo7jg+erG1GDlbkerldlyhl3GhiDyYqW8UqYknQI/hzuluqXIw+Nu6bWlW+GmSeJYEV5R
DbYceYt7m030qAba8jt1OeOZ4HCpjaFLgD5QS4KHGxmSgVvkLQJaQ5dGQZekoK1S2NPULbvvlC7r
GG0srhzryw2LAZS//zlaq8VCW1xxJQsnudx+JVUJqoaXF8mbzSMzi5xKi00tX6jRpSRTRgouVlCj
mC8WNa7ErIflpaycFnT63ExK6/F5G8jT59oNMZWruZbdd2kF1y6I55TyFaSksn7HI6Mn5sBF0gOS
zBpROcaBdmF0upq+1dHXLA6w9lLtQy9gJMbfkPchqJcvkfEid1D4lHw9Rpni+nG5uE5rNOeZ3Wpw
vFaS3F20VWHJSmqG3rKcNyynQGV7Q6R1g1akzMk/qa1WFG1LYVV/XcaEuTV+UzHH+8S0rC2DZqoK
+RLOtbhGrsWlcj75PVoaemdyq4ReXyGpYriEdFv9didfbjf9/kn031fwJ0dlThrZ2PdlyiXjLIXX
+uX72q5pbPO9u8+e6SefdPmSxTaWta9L0nCqS+ay+vfWk2yGnVqHvG3jt1pfzHggOfW0dslBkLss
f13g8uIvjONLULkn2i8W3RvhPlAyc9Wo+X6utSuIuchrrQq4zmypirLgNaYmoGGAM9u6rtPEETuf
FtWbd0W9G0berqEM/HGhwjSA8daXFHRd+g+G3dsT5JrRWvmrHUb/WHZ8G/VbsuPq2shd2XGt/adn
x41R/f9calyd6MOmxgUPHiIvLqh91qTY8oeNGfGZsWi45IWJh1yXysJDlhVn69kVgMI09oKULkRJ
ItDO40pjJa85LzHLTUnqugh/lDGUdhJZ235oexdtn9jBj+6q0ER9ACjgxesTXo4yW946td1SZlNQ
sYGpvPEo26QCQGQczjYCICLHVPgqH2OjdTnehMMbRyqb9jQA5EfEU7ZhuMVrr/luzWwZGP+t14fd
LEUvYTgdQ+9AIQX0aMj9qUEFdti21mp/Y6Xy90EZD4ci9iCIpkS8GRQU47BM4K4wfkv8Nn4DRpSX
mAsPof+9NQA32pbJbY9zKzBybxmlpm1Q/KdXxe/5mvJFhNwQZvH68hzZ6l/NJqxK7lFD4VsZxE+Z
NBM614UpsqgIMVYbUGUjoVUJo02HvFyS2YnJiExCHhZQO9+7k280s6wbd+ugW8496qH3kwtet0fl
ouRl2umSl0l6mzr8LKWs5q6L+dbTCppevdhVrRA10yVZfZcGVuZ5XBa4xlz7xa13YWWkGvZhQR2f
U1GHHZ3JNjPFKGVcRvmKnODJJyda91hfa3B29JUl9ToG+xTfl7UtVw6tlKfit4ohd0QVX1XKiYV2
NA+xqhNVaqWGGEqn5r72loluZewdZaLi3j1lotq6X25r9ykTlcjfUSaqV4bu4L8u9WimW+iounPl
OSAYkgV6GC7fYjhgl4g0jU6+2qDiYgOvSG6QrOzifN9/ImmjmS54UjA992O54YHwZF5kN55bGcst
u2fy9pZ06DI6szfQ5G4TvZvv+5PCUea+uCpo3qk1AEwv9WPRG7i1a3rPxt5SnhbUMvPwj7KMvoxJ
uCwvA3jqUyMtXFG6/pK3LGar53qDz08s+9JQqyvJVKF142BLTuNX5S4WFAmXrtxKFx6gNRllq8V5
wy4v9Ho2oK/Zx62tS+lZaTSQEbG4vhcoz2oG7u0NiAJpR94C+lEn0dxidUkbCKietgGqDJZB6Eet
J++K7QFXfaJPSnkIUyzm+B6frOG3cwvPNyQMB6YOEeT7NsTLVy/+Qvkl3G9lb8J9BoJp7B+IYdNn
GQhxhPi5nyV0tWEo/clj8GT/UDLB/6+GYjxlUySpO5hK5GNnZnSkUsdnf5bxyop6FpSquagm6kbw
TdSz6deof8y3p1USDpk5prwWJJzqV+yVnChaW+6ImE0xEBZGBpYnXAElWr18H4o1fm79+zMh3wXv
xb8KB7+eWvmKJgZqOVSkCMI0923ZINeNNi0teS5I2TC1uoWia3Zc25sTs2pQ9drH+ij2YZ67R2EV
Vj51CF+9c/2L1o62Qr4/2ETIePBnphW8IzTdKuR2R0Zrv3pHDd5nA9M1x2V+AADBJoV1IcZvE15U
MOusy43cubTKqYNfu4KdMqxIW0tLmFdjJ3srq3NobZ/m0R5W4BSQKu1JX057vWVP/w/8a8afNTKo
/ll5H0AOWnndv8RDuxRhNTO4LKvV6/u6aUhHaVrtSqemdvyskok9bWiU1aXzxt0sb9jfebUmUJ6C
RZsPmuSEs4L4bcSqMzFcM4T0p5K76NYXluyBlyeph1q+P/OqWQ3c8E7naZs02ZlS3aE9NFpKi3dw
O1+2rBF24RO7XI+35p99aXFoz93wefW7zZe5KTUZh16bW5bW5pZBsswOfS7NQt8SaeYSWVLJLACe
K6uStdXI0mm26oqkTWjP4qRo0ZLkJXifrbvyQgQz16F6YHqx4mM3ZVp6z4GpMvJt1npjq92w4shl
UotG0/YCvabZ/eNuIT9AWXx7X8/wBxyDPZ231tk72othrQZ3+BjmmksMh+b4QVaRYon9G5ht09JH
rNKtWSFu8UlCL7I2POjTWbSHRCfdprxLZyXbZfblY7rd4fAJL3I0n5J052cNb0m8kVz1PowG5YWg
7PrHmtlmVvc/7b1re9vWsQa6P/tXIMxzbNIlqZvtpHTkPoqt1N6xJW1LadrH9SFBEpJQkQBDkJK1
bZ/ffuadmXUDQElOHLfdFfduLILAwrrMmjXXd65hHdJdZbS0m5L53NooV+zDPiao73rKG6+vQQl9
xN0UsFlgb9L2mUzsDi3vyD8v4/m4cJltUTHJZ7MUxmyejx4yHmNOeTRGd5MfM7n0G9J88TEvMpsN
Y2/zchp9N/o+1YQz5MEwq+WYWROAYzYkyAQbGaQUGEJb2KcXHGNAnaAJlCiD37DHhtojDdH5DSdv
P77x2es9NLz5vrzReQsmG6Rpik1fexjEj2FFuuHU6enVp2d4ONce1P34Zkc1dYvexXwYC2t8Ukp1
Zi7A+S3CyYq91B9+yqkcDKjuUL7RdruY5yTn0XnWp+NOsuf7cAD04SsiSVBERohvFTmQGdlNCHGe
0tFUJj9+8Y0e5zs/p9woe32VwHU1BaqPxMS12ehCy+95sJIKzGF/07SwCXHjVi1N1lAjj/mGMuMn
cGYZ+d1Q/q3QyccvAEdWwf+ZpMPPh/wjn6vxf9Y3Nir4Pw/Wt9Zv8X++xMfH/4HvmpM1ja/Nh71h
wQumZjrKHALOkcNIgIfbBJ124pMsLwCLQq3MlvNZjiRK5I8jnhfCc8HIBHQwN2MBHyAR8MaoQwqZ
Y7A1uGvNobSjeA9r44T/jY7Td6hmh5zgWTweJzIIyNgIvWcBgfNdu9HAZl7O80U+EPCh2OXA8zBb
jPdQWMCHOFPeUw4f5njpXLys3JTUF7ayzmMfXwJQRAgImOQnNGdFLpAIDM6zzOhvHBUKh2DiHBHk
myWLi3x+hsSznWw8z1OEaCv64aVGBnTFQA8rBSerP7ZfeR7cV3ssukvzJJ+Pk7l/AYuiee0wdFyT
//7Ppu7bz3WfCv/nFf28J8B1/H/zYRn/ESDYt/z/S3ywicGIdCPvCotwnsNnyXBJAhBfV8chezL9
ja7y6NdvuJFmo4SJBFVhTKwJUjlbNEXzKkcytcHGRBqF2EmMbdxqtERAdkEy7fBVzEMdkgqCYYaA
GSnwHw0oaArXso295q+lhowIaHHagHai6F04N1ilFBd/cxq/i97Tfz6K68I2rAaAozx/iVIm0Xsa
7jsDSPGx9EI9nzihg0cWNWXwbDWj7ThfzhbmtOK5Ia7fyY87zJKJzwOmbO5G9ZTP6tpJ4iYAtSMA
Z5pTyr4W87SNbKx9dJQvYUWjg/I05sKUj62IYOxe84T6ndj2nsoTu+YB6yjmzGMNHjt6wlEQwHCZ
85Vez/wSniRPbk+S3+tT4f965n/OE+Bq/r+xRSdACf/1wTdbt/ifX+QDkfIQEbFThuIpkimwHAWb
p5RDBoFU2c7qoBOWUY2ELbAzwrCaz4+ODugdvyzZVwbbEanekoAHwd8iNsjtgJTithwqXFoUS9gw
x0vOBpwjKAZvQVefPtuL2DtNjb5jS+JonheSa5BkIjk74bxoddn+LPqN5MhHTTMm4sz5OBm0GOQt
5dRF8R/IsLitYGiMwZhMJkV0mS+jJKYTLs+Aj6h883EAk2YCm2PBpOOoOWOiRBxNCg+BcHlOOF7w
VSwQbljOZvRG7XEccVXu6Ojpga9iWIjUw8PnmJ6/zuNLA9PYcqYSrAVg4Jw2txPpUSFob8hDofsm
pMl5xtJxImAYJtJZl9S9NZWBSbyyrjPwDVgdIf0pnUyAQED/9SguNkSmRw1OblhinJZJ/w/qG3Lw
as8KD/bAhl84YbQokzgNCiEKnqZMo2s7r/+HW+PJ69JgpRPAjl3Oj+MRB3fH0YAN2hxRO3D4mjUh
5NxYurBOHQ0bHyckRszjC6yKrxDyfCXxXK3NcnyO0c9YCXSiUbXBGgsE3bIw5q3CG562LmpjK2I7
mYKZMuRixIB8goy2GPd6o5wGITug1/v+aJ4kr+LZY/c7wg9ImXu2FFjddvRC4hI+erhZwDmlUfKk
Zid2vaZEYkNAZVnJBPvDg1uMj3FbKkhXKplVJxbQW3DkMPZhajONQQZr/OQrkCARFT2/iEE4ybtR
ksgakchYLDojYFPdHyZZepLdZy8btwRDJTB2ewbGEan452ylXs4gtq1hLVgG9BhFNKMpk3Fmmr5A
71RwwbVo8NPBy/2dZ/2Dndc7L1/uvnxx+GqwNni2//Ne5TLY3ICVfwaQbUec2knaO5wO3BhHAUSI
AmBWO0lOUloQInY4DCHdsrcPrM9QAJFJx2w/rVTNLTW31osWExybPot04RhtRiTYASxJR0JrZEEx
TH6Akc2IIhkOlRuTPrY5BVV8NPDMzc3KtzUYFDt8MgWrSKfTZJxyv8FmgUnKDRnwZ2u2+Ee6WBhw
ktgkRciWs2Z8ng52wNCGla5oDDljnVpmNpznxOg9NlVM8ouWzQwnFYAIBiFGp/FcLSECobhmZ/OC
WLijTKRpgDu2xVDE+5yFWdmAbvPBqzOl40FmnoGCX+38tf969+n+3t7u06P+ztHR7quDo8OBLInm
pZoFE5MY4CAKyXGHgmQQ2ebxHDMNimYAPmXPYMttB9bJDJr9YVnuES8t8HkykbFKLgBzYOmjdyLR
NHpJcS1ZD965Y9rUWGxYk4oZZtJg0h0eEWH3j1682t3/6agXGY5B8rz5Uz0IRTIqmo/WW8pBvmca
zwWXdMq4u75Wo4IDMxNkA7FMMI5Qih2kJ2IJbWkhgZxWCKivDN40jQGSCmBSumkYj+kMHSbwBowl
+Z+21D12245gU+NUv0TSkKbJNCeqPJnnF8AWlAFiCb//6Ycfdl/vPnOYgg/W//jocRDx+lrE5e+5
q9BoRBcGjF/fZI14oeQwztFIepHhvt/hp+joifxMW4z2cp9G2CfuOqJjbp9VxO+UET+xOYF41Yp3
a4w2w8ytRFoLXFSl3q6HTulKnxXCLryr2nUOgXWua9/5hWmnISWyJak1omIRu8bRoGk5S0o7qzVw
2WBMlHwV7Ny25GKh06ykHre1X9jLkGIQzQUCmWKTYzfGEY6xictSSLlbzIGJTPhEiyWbi03UtA2d
c7pjKVQItxXkLEhLLgKtbVim0AOPoxcd8Rr9JRm5BcSH05DkaP1OgtGCRSotIFyyyul05LAnxN4Z
QlIzUITxlwriC5pKh3HhtSRTpWzNR6QB7gV4TcvKfsKPWFKRFKJyWwqJKdXqPG6MSAFO8p0vLW6m
z3rTotxSIoFMwNYc2+R+CG/M7ZmvTxlMMss7+awbPK6JWRxkXUJfDPKmJYFcyF2zRZ9sB6ygOu8c
ichzsZzTPySAgKnLxPjwuGAvjvE8hiRUakkEY2xuzFCHZdA1TotEiyJdWqByWociHCT1HwLkYT5N
ms27k7hYtKN+q2UyJMywiOrmzZZQE3SPZl0WekB9aKrmHnyClufER88TeXUpN55nWrBa6hu6YoWq
KxV+c3+F45TdF/KSkl96ymjboMjt2leLMGRnlZsoz6cZdXWPVtMD6U3d2bI4bWpnKlMZ7vE/bEcb
dZTKt5b5LfWrTMFwKNMWvqwsMTiza7duXXi8te/RMM1+PucYoKaeTDR3JG+5yIePruM87jL3P8LG
Z8mKD3RnuWWWi8Pe6hFg7BBSjVXANDEIhJCBw4cPVbU6lSvk01bf8xLovcDqlVNeCfNAcBT8/M0P
/PuHSGaMhP5ZwXFRT0LBycsaMmf6s+Q4Xk5YUFl1vnNuDN+18nxXSnbN/8aIZV2Lop9mfe5THzBM
fRKCE8AI28uV2BTsMDokiTiDwVR2mhdFSrebzbvejhpxgyTS82T01Rv68+21j2zQI0P3yPAGj2zS
IyP3yMg+Uh+pI2d+0UcMan6s0yHnf594TTrhyFQQCaTTatj2b5sSOz7mV9/dJTFUM45aNx/olc/S
zvp6PWIwTNhlBGKuZ4ShIvp6gzW0rzehT4q0hT9Imz3JyxFV1y4oj4a79bYUYaZpz06cIS4+R+b9
ZU8lK1ZGEd4luSOrBIBfO4/1q8+cghaflLY+mzR4tVWX68tOX7nmvdKW5rdeSwjVXpcX+qvmV3yT
Y2QtTLQagcBerT4NMFG5J7pMbDDYl4k1uv38630q/h/mZF/S/7/xDf1/2f+/9Wjj1v/zJT6wFXOV
Bw3tYsED4tI4XsRaL60ptltc9YqWZNHArxUonh+IcTMDlupDNrS60S4cI6IYId6Jg7HaRuvTsC22
OmsVORwpUnYCpRSoNXa5cDyXccXDLFOoAahSds0WI0kEeyopolE6I+VpQVJ2IU1jBMfLCb6IObSw
YiTj5NFYSC5aXLpyRKhWt4ZYL1P3CkNuSq9gFJyP11BE13SOGLGvBepL1LMVQ/045yJaLg9D4hDw
sHPM/CB2MXaxIOSMVAQuCRR9KzXgjLKWSxkWVPeJmsuCC+zQXKVSoUZ8PLs7z1A6aFQq3+JVHapY
UTwYDnXuuJpEXeudUX+SgtqqKY9mCUbIuHBxdLA/SMifmK7XrIFhmI9TyBriz2N7DiqqiTVZS4Ix
OiIMmLk69cS/RIOAcVz9clyLRv2IFoxC/Ie4MkVMCHsP29zIFZ5D3xnQltyFC6ZMsXo7z4a6XaAr
I6nE1g5iV1CdN0/8Y3BfsS9qkrJ1XWwhGunHRhNdU5G1GYWR4UoDn2Toj4QpOM3sims7osxyqoYa
YKQenPpnLMg9YxtxWbvJaufR87g4PUwWphjOKW3teHN9lk8uN7bWH/Z6Iv7EJMLR3zsJYpx/TC5f
ZKgYpmEyGhDz16en8VM8fKAPt6O/7oGC2nc+rdaOd6crZNkL8nbVCH0wiUFY71AkIR7DHrchK6Pm
dYSo/CGSdO1omJ50oE/zFqENKjvYmImf027afV0q2/NYf8RW69fW/dGKPPs/7R2Vn/7W87Udx6g/
QMsj/q3T9OSUPa262znIiXgfbjO+AZjOZY0nBmaLax8YioFdMDC5WyRQItlpirk0eW2k1acdS49r
ho6YrQwvI46SJaKQ8i18iHCmz9qLgyIZmQl6vXvwcudv/Z9f7D3b/9mUr1EzOiMQWyioC1NriNjp
LC8WHf9IgOjKwzadCxmfAgUmxIYBKQNWwMXfbCXKObzs8HDksoydi3xOTBF8XJh2tGb40hqR8zI7
067w0SJTa3INGD2fd9zQlDYwtc9cXSKpQXLISdto6S0N++6bzYeP2tHDDVLENtY3H9B/H66TSoTp
oL8fbX374O3jegCRdqSBeAcxKT7xZPcXov9f/IA8PiKOQLqy957h/N42tvwDDWEj8pMLT9mXuB1t
6u/y45bDHCy3Z7D3lt82h7SO316FuCdRfsOSTWk92n4CcCzbMu1O6mTJj7BRvUs7X7pxs3ojD6p0
21ZNe9XG+rjrKsC/qiNDUvdn6ejMoP3MDF/pE1XojvaniS/4eGkKAr8dBU8S7/E5h2hoSk+2F2rH
dd9H+SyF4ueu0Ak1bn64O/xAK/FkW1/m/Z6f9fPygCshjMEscTij9qQLM2+zZd/r7ILNdRq0xxlR
7NUbjzeTFvHsVfwunRIRxzNxUkBqtAiC6qHRXQjHDMtBFvGOemVyosUgJqz0vT9vv7q3pof7dOQ7
TB5N7ek8MaLmXDOHOk/klxaLlySoFYhSgHvcVIuReAZi7wZWK8T3MfEmcO0b+ZkxUwJpTqp+WHn6
XiESnVbwJLEAyFNWSoQLu0ONdsBiW4ZnktTBzSDkgp1VCy5tlhbikWbpxLx0QLwYMVFSjLkQ+zIL
Ii2OTM0UOTF8SAOp5KFQfmlBf5jNkexNJz2XveSETS43XGhxAwC7X6AmMHF2Ll5CzFhS4yLA83A4
QBkLLgxHUyIQsb9XI2vwz2VMI1xjS3zgr7ujO8Bc7eP4tQ5auuOJQRfCZRWQ9LrDWavtn+exha5U
QhupM/JyVh2PirhHZVhiQuKUe2RgxoXC/0hhm8DaV+MNlnbrgEwkiT9AMqnOVcl7XJ2x0C9cmbKK
dznwHGOaQOpItxRzfehW5ckSAbLOBsdQMwZ+aPOBh7NqsFSJAlZh2wLBpvzAxqNaPFuzx+rKDuFz
X7pogiQ8bNYKVPyuiEFFNFAmNzBVgIwK7aU4XRhVPmmrPOQVQuAQEXCHUHjqoXqWSJQfPngqcojA
JxzA92bza/qQlntOWmh7cKJlYF44uZffPim5uZ3jy/Riexsr2eu92vnrTZF5y/HmKwF67Tuq7y2B
vwRdEldc0JIF/PNFAO8c+YOZCfEkt/70uEKO9tivRwDTN4QHkjcy+7g4Fd16QN0mCa3uziom2N1m
0E9+duNRayXpXtWWtlR7NzL5/jepH1Q7Wi/7ZuVAM8tkt7wuSDnT3RKtPhG65uTn8JpqFzUo85lo
n+Xr9fAO5jMtToji7Wirj+MTy7Z4W/31Y3iplEE+JUkFqcEf+h+iEt17WR+gsAqJCb53DXF5yieR
qptApVY3v9RCHdVcx+FWPWZfFMJO0+0VzvcsUc7HoZKWs0XNFfwKNhctH27b8CgDEYB+yoqJ21U7
I4SUgYqLAzXedW07P7jINHGJBSaXx1U7iqTsTMZlrzULUGrsUY36Zip+O/KKWRisjRAp2wiD5mlo
pSdsLko55J4uAs8COq3rz+og/+vD+F1/iKiykzWOKoJ2xe0YW5MGeSdqlktP4Fs0ZjDJNvFPGhEb
/ZMGa19znjQ5jMo7evSAaZVOGDyuzO073+jy+WDf3anCB5eA1JtdgdeTYOG9+G2XpqkvspiFvbqK
pd3lNrwWSOh47A/xK6PnYJGBeOHvNN3Sn2e4fpgRyXY2HqYs55Xe5kUU/SE0CtGacEJdhSeu7KAk
8JXiZ1aUwlCotyTzZ0bPkJtOSOV9H3/DUeWf+Tc7qTRT8LOeVI44/uknFSvXHPLGdjjB5Vf+VQgD
5Pn1EiZN1LffBhcASMbiDTqJ58P4JFlTlCZtr9AgYGTVq46anKejAErKi5gkXskJRqZGdhjM6AIM
HImFMWdlpJTkog9CX7FfeOoc1bSjD9MP0RS32fbK8ISVLbct21LfVL6d30JETvTX/HB3REdnZSuy
mcg87G8jJ8YZPupJup+NjXoS7HbkGeyM4dH24s3627I8zWhVE54EEl/LPPiNe3TjbdsN583m27ci
8uLAD1hqIMrb1p9UpuKzjB41A0IlXMkguOjmpxShbYfjOt3t1g7gLQS282TkK9he7Z5/tjv69vOF
PzX5vzPJUfp877gG/2Hz4YOH5fiPh4+2buM/vsSH83+BCtCBzG8QXuigHEGfyOdexMciPmFXNamQ
C4BodeiXjlF32NOshUYZWRM2elvgkLW2aqnSViRFRiSAmQtXc9Gvr2ymAFx20F3Y3rW13imQdjW2
hWEk3BddLWVR5efOJZ9cmLpC8KWrAZm1ItJqGll+0TBBKA51B9jBM1KvVvm/38NY+SqetY3VsuSr
9jzQ1o2jHtEfd3cP+tY9qA5R4xKW6/3D3af2t631csYRZpxdrbbWiTGf2oQiY34OEKOfeJboaiuf
njYUvPdas22pJIaz1mKYrmHze7TmT0bZNGC03gESSAY4rk06COvBnMHCqROSaheflKBBUqeQg7wM
skfaTbqlOCcNI5/Nc4iXrcfRgMsi8jtTzpJ2urRuHpvAyLgYqqj7c8wVKxkQrpojxBCgZfDv6qSV
4tMDg6REgK8uQSIg3JB8+/lk3KzUEeHCShnyg7Y9yZGvmJu7+bxvg9Ddk3yPEYPvY4eXiMC91U+L
ksRataHqGEux9+hCqGoYSdbwAtI4wobKFaXua9+j77aDTVgFFw9i8Mv75FeE3/+zmfwVn+D8fxrP
T3ISEKeTz/qOa87/9W8ebVTw/x7d4j99kc8bBCuSqvz2ToZDejtq+BTRuIOsD0nsbax3N7rrjTvJ
ONVU38bm+uZG4w4MuxkHkzR2ZjiMO5u4b5xIEQi992kVWNCHFLRxpxYUyhbWI0V9mWXJxEYcNe7c
eWNx7kjGeHvn3ebDhxt/7IzjSYKCLO8jr9ubjTbJAGAF4vprFIx0qkVZisZb2qLlADYdLo3i9Gx8
rN82G3foSNj0fpvGI/cbSnz1GT6x1IH17qNqF8b8Xjwjt3zbuKOVBsqPb5Qfluggft4id8mNPC/n
nXBuEMKKFAa9pbT+wf7npKC1z05jvMcfPly5//F3uP+3Nh89+q/o4WfvSc3nP3z/16w/41AAd+Fz
KYHXxP9vPtos638PH31zy/+/yIdBPIUG+gLFpihI7z2/SjlspW3CqjTsNmzA033e+4DPthZE+E3g
kdslAOralkW+NgZ5Fso4XlIytBChuJz4dVUYcpltZpamrcHuk2HcAckHvA9SlhGqzmDuiLWNZxNb
M+FaROxPrKLil8izGNUlLOoRokRt1ZTraq6E1UNswRApvAQ9qa5KyLWg3H4JFi57rDja7lrlvqvK
qfRXlVMpzUlQSaVSo9wVYGHgkcUpK/2FjFDTGax1QsqK4uZfXw7l15dCueKdUu6v/FIvFumKt1af
NVcr5d/kyUXet+tc3vSi1JS6V6ppZ2gjSYo+qpOtaqU0HNMbyIDN1IYQcZDgG6tZDRtcs6VRY8Hm
dNL1dzvfcwwf7znSmoFlAbwXMQpMENBaGDXZa/WKBjc2OE4MrfFPkgbKUXR9LwC3iwhsxiXTC6Fi
zqEL25U5rsSjwOtdCo52IPElR1spC/9D8oFmLUtHXzUb0lL09fv0o0KL9qL3ycdGNUH4q9DnUPUh
Nz3XeSf6tlWKmm7wyDQEvkli/LKoCc43gfmy8TSkEwkJ1VyuNmoVR+8/NsL3uF44n0Vormj2rd/M
c5IYTJmWx7aUNCsuVg454ADZG0+0PHWTiebd6XesHANf+4D23u0Hz1DhHXpaOsKeVX61pOC4u3Gh
iKAqEIB4/fPt5gUj4uhkSdufK0NX2/m152S5akRYwOHKw9FQfemQNEUeVpZjCOdbpJCgJhUKxUh9
HJUS/In41RKHlrgVRfUmU3fNzK2SMH6zaFEvU4gVFlLcKpkCR8YJm9a2fUNbkAFv1ozv61Ytp149
dnl/O9I3F6gAIhl9kvnUKDVp99xXN20cJeg9HthQg69Gj7EgYWUoz/jbuKMsKySkRYwiZ0Q+LhpD
y73QGWGiPn419SiG378C+Zg7v4wM+ZmFRyfbZONfLRgpUsrqx1dIROZ5FSGkDytlhWEDYQAnc5AI
E3PDr6po2mM8p+0oONoVZ4jDzPD72+j/3Y7W361vlDinGUd4Yq7mlQFIikknBuuUtEPwziHd4lgq
Ea0leRN26eJ3kBNic5+bmj4l3kPEJXbE6WhLfIxs3CUCFKVOiE0Y9sMaWxw1VJylsxkzDOSFyi7e
2z+KhnTknJmGvDAkZIoPeXFntn6ZC700DsysINlQW5OIyGFie6UMQkAv3dNIwC0lfxKRJJJbLB4s
5THlljhmSlJ3fxXX4OmoqVZ2yzf+7fiGnII3YBo027WMQp3tN2hhcZE3KgVctcijtiKh2wonZOAY
GZ62FkTaunFNUxwDDuKe5BeI3RSYhrTwN5YK5CqDTS7dHvD0g36NgtCXTkJPqHA4/cmKNVXA0moX
QknDF+b1TXbSwrmSaTEg3KgBqvMFFFZBj+W3uAx/jUZsS9Eg05ZqWkX+G6aE+1I7I/KLnRD0rcMd
ZT/OJ88IN2fp0E3Ia8tWNWYDJCCAT/Xe9ZWHlFlCc0y1fckNFZwUbIoZq0W0LgtxJelx1bT85pd8
UX9xUPPq87t++PPp/p/Nra1vbv0/X+ITrj8CAD//O26+/lsPHz1Yh/9vY+vB7fp/iU91/U8Xi9nG
F4z/3HzwzSNX//HhJtd/efjwm1v/35f4SNkPV1gDdeJJpJ3CxnbKAZ45gwVCvVrb6G4wmmsyX7uY
w/7NIgkDMCcZoFYE1ypXoCoN5RBkaBvokWYSe6nVADqTPGe817A+jKmJYbChDMqXAkNxcZDCYEJx
5hpHgAJcec4ALYVExXMjaLp52AIqQvRzMjyUMinL2cmcxgLoU+S/+Tlr0n8OSOXQk260l9uWVPRf
U63EVnDknBK/3iWLp2dJMivYMckJeDSdAm52ruBUnIWoiekBfJdgE4l+2kYNgBRGynhIwvhIgNEy
wYmipZtjIgsSx1IgkqEWTQjulWb0p2Doo7Q1wzTE0UmSQc3paIfdAAuU5UZZAIlzK7gSjiDqYLUY
8MeBkz3ziUe16mKUzxKN6YGMLiQlSOE9AdjRmGHOPzxO5h3WLniMs3RGTWYyXujFJrdymFzmXD7A
KgwWO0yihgEEzmGfMy5QYZC7utEuw5hNSYWKT5KIs0RpuQAb6qhk8FQSJDsv2aExMBBegjoPwkNn
Qsozaj6iSxWRTMmJB29LXhzsHx4pvBm38t+H+3vRzsELR98aarygzZD3evjf+53iMhu9ZvAs++fu
u4V++xk70P+bfvpoo4wBWq4JIN//7Wj30AOYiu4z+tBjv9LB/rO/le/b1Pvs7WEQsuhrLnR4mixO
83EPxaSwcPb6jMiwelWIu+hxymZTf9W7Wk/cfTRllz2T19m2gbZHpY0TF0ZLIeo4PvZ2kVEsiZ4A
6qXvjf5gm8IbRJs8S2YLxXtiZ87aMgtrzjolNROZXUPfbVPUlw4tu3i/tKLTcTyZcI2ngpcrhNzj
FcCEss0qn9qmAO5AVDYGbEvWARo87d94QisDXH8xCc0laH2Wg2hTmw+Hx8dpgc2+TItTVNNtAViH
6BV5bTBc5QhddhHJ8/jCm+OPpYVWbD630oifWwIReOORWyhk+eZZL7p7T8Lr8PxvXm4XrF6mtuNM
2zQYIIhepLfTWzkoV1FZBGC3FEqsnQndfCU4Jb4mAErNM+Dof4jOuskv/fQkoznvx8UoTfuoy9LE
i1vVLEh6rt+Ozum5c8ZfWcA6WoozrplbDcD3p7h2am8aoc/thM5UaS685q9PbXUPuzBXh/nrENgT
puvjwrzdErVRfHKJitCYhhfZIv9OaOFJ3bj8RROkC550eO0Lfgq6Njdo4G1Kse6reohBef0LiG9l
R3AXcUf8U/sWxYsCrxbgAl+u6QXGLvCktmVJy5lhGcNJnJ3Jr1rrKMksWkH5lOKeKBtsriMrgUWE
hTOQSSExhptUDCpIRznKec64DIcex5E5gVsOVWCwf9YEXk9rAOEkJtEnIca1u/+DX8YLVSmUDws0
QjNmZtqJYe/3a6AJshXOZiC1CYwVbaiplHBKFhewjRgZsCXQTjEOuIj9rvG4rz9+97rnzkTi6z9l
szR70pwrniMnF7zmNaTOneYXtrKoMgblKE98NDbOnSVeyJQrhi96oUC6j/Ml8dH+aD451pe0ujHK
Ev2pXD1BE0DNvKnL3hlV2bWwLSlFRL4muXVx/G3zrn35n0IrMEgBNmf81i1mk3TRbPx9/vfMN87r
xPT5oNuWRxjDJgA7azRKBmY6ZhYFj9U9Lq/Imlvt6F50z3+Az3hA3uCp2tb9Xemb+henn/gYEbK8
zi9j8eEDN1Vf2cKs9JBO76+aDSIqos6pd25jbA7x3F8Q7L9tOXKVbxVNnkF/JRQ/o6/xLtv6ZB8i
8XLWvKsPAs1et6jc2fAw9/hkOMehwC/r9RQUsOkdIV2F5EDowJ/cVR+xzk5RqU9PStLc6tkxc8Lc
A+4mDo+qzg6jZgnLk5goBESFb327ujfrwcaIua4sNhUzM0kBYvlL91LdywGfux2ZnSF30Lc6bBlu
Su6g7cfbOZQc8BGicucX6Ml9M2toL6BN941eLF8+tlorOb0e6jYi4CJGxUA+iUOWL9y9lqETC/5J
cVY9BGNWnLn0aTzWmiZQQU39QJJHUynnuRbAwhgKxzJ7BfK4R38Q+ZfFXi2cwmpwIt5SiNhSizE7
kbcw2OvgMFl0nkJxTwZaRuvnnR/WoCN5xQZpbTILx8zxRKoyz0lLpIkgnl8kUk9PCgReZILUKgUX
0XrBupp1j8o0sLov8Mk0mnQkRWCT0WkuoX5TKaqKWVIoQcZH7Azn+UUBsJm6Y0VWbcW5cscRsDlc
2nfqjpcmS2z1Um4FnubzHTqlze2duHLQ2pPakacc1dar8QVOKCG4X3tAeU+vPJ/6Lm3GP2rKXWC5
2tzjGKzc7L4zPqpG/X2wUyz/BueLt7cbLZ9lM49v+nP1n3rYOID3f83TBvgbqixZ7iw3Wz6/+w68
aSEsdQANZJuVjgEnsQtKDEOyBszRDl1abUM1H8UwC51oTU5iD8MlS++Dg5jNToPni8UMmDj4+1X8
rrNzkuDPw2S0nOOvbrfbilxRBvEaDx4zKxYEa+bkPpIrYmXY9seoN8QqTeFpmDuWSC7DQSR9Nl0V
FmtqkXo9BY8llec8KSwILzHyvrDsPqajaFqV8u6bMit8a0seVpikrmBZRa+gHR+nE1y5TjlvULc6
0q1Gq/J4P9DTQ81ZpNYUgRfnytDuPb7XUibxJ9o26bRcpY696hljbzJltHibp3N5vg8Uo+a97Xs+
cg0+za9YnXUyLUnDpPGB6aiiy++q03erv/gl2AJ0aAYvaLaMeccef2zIt2rVzz3PoFg6/8Tkr+ff
z4qHq1a/u87cw/Y+9/00h9rrvifYRn2fOsQiwKYbDbMXTZzx3lYcs8EZ6nAOwZDjBXGc99Kxj9F7
9OejdV/gTHrOPXqPjn30zyjOPjgDMWBbBP30iAO4hjBCsEnnrAR4aH9o9KLGqt/OVz7k90b4Uvh7
KCm6VwR3sRgsgX0BYdTcyi98aoWFHjsrRGvHL353ZPG7Qi3EXQDYCMOWAX4MeCoA6bgXtXpapamr
mHJrNcWqxLaCZEvUyoyYvhmb26+iKusEe0+EJbQjDXfN2cFfxMJWS1V3+YZ/R6rijv9rkJbrys3o
y/X9aioDnL8vlX13L34ikpmxVC7g5srn371ACeLt6O69GMbYJ3XEVHu8lenLiYPl8qNc9BKSMhGN
CNdugIBghBi8sr4nJKM0W3p4ZiHOmtKjCOHBk8FR1btXsmvfWCJW36WRiF0/QjPuWf3RVnuslZZM
GzLrFkjHvG7uhKFFqoogKz0GuqQ3F0Q+3Uew2j8QmBTYnTS87Mi/ptI0G2uLiDXEaGD20gAOaESW
tdUAaeRLdl4aZFrUlZLAYp6eNhHXaLIcm3hL1FpKMxB4q+tbftNjY4aOypplIaDiXFZbTMD8lqbY
id2eh8m41b0TKt0VLfe3WnUNwHh5m0m5zRoQ5IcbmyV1k113BiB+Q5UNIqtZKacvU1VddQzVLujh
kMXods2Aab5e2qVqKaaftXhj/WZWgue1CH5YWVD5WmvANB13lLIbpTbrWAa6xxsW4wP0YjA2/Kq1
site51LnSh3z7VKBQhi+Xt8BrwXnWDWHDXeE1M+pMf/Rc61Km7+qIK7xOg8gNg4i6u1yyraoPBoE
IvTAgFCxNXDwnG9Xjcq2ZBGiJlxKyAv7iAvr6WEzF8v5bGIjRqO4HrCp2aZsPAdqGR3uvfBLIBuU
05NkUd69+Qy8ggMcbFOi7yHUg07BiOOLUW1tmfEj9wo76oIjLSYTcSF//UaDFlyhVLvPMVt6nCK7
wxsD0kJM3/tFlvYviA0uCy9lEZ9S/kttkW5/9sOE1rvm0VLaKqIxSimmjbV4lq6db66h5+XfFjlK
pl52xikzYZKVMK4uLRRySRptyQvxomCQNYIJp/UIO/QG4haro+2oUaTj7Xg42tjcarRKSLvDhmYj
eF3xDhBmMWVrjQ28NxN3lSFP8nbCmH9ZuZrEYLbq2azghihQV0+K7M7SPOJBIxuUUdjZNoEAf6Sj
ENmmGScD9/6evccTHxtuHlxvUSiYNpAQbpESG0JTCLmQAn4gfhTljiQVzmbCiFhRrhH8VfOr0khN
dCQouzvJaVs1quWBVxK/8akho9CoK4JE0QcURX9xyvXJuIIwC5719bM/L+3/eXcl6c/yyaT8my5n
N5+flH6q0vKYJm+YJMcVag6ApD+ZjBmfYDkvGOWIiRnz/ZSvyIwwMT8OHqI5McZ0Mz13XUN6SNs3
2lyG2Cxatcgy5yzQr131IMlUrr6NHUulyV19t0ZLNIyxqi2egdK8Xv889qB72l89R7h+gkE1/nee
fFH8141Hm4+2vinFfz94tPXwNv73S3wQsfh9aiubxajXgJwVE4yhAZIRM7/o6OkB8VPBylSpRXxy
EvlI/LXnBJK/zuPLtb9svo4vuRYGHLmHh89hAY8nHLIH5M3GcqaFIMQ32HistX89/6Y2bL2I0hc0
T6fEEPy0pQ5CAx6nOHNSIVZzQuPChWOGscYakRyzCOVHq0g4Dp8dUkg4G7uw1yMJbAX6mvoESPm9
iOfjg3y+gFMA+ZMqQ9HuQn4PiVB0XM3zdAwpKwC65WhUKP2Hk/zi2d4hD+gQe5Nnp6fDLfSsG53G
2QkXa+VWZii4SF9ZTlT/7knCuLkTlgAx59HG5jfddfq/jd53iFB9Im5VpyG6qsTT+ExRU+asYLGG
qPWObQRwOJ2HHJfYJsUUv3FTLv5bPBTqnWuX1uG+WYj73P+6GG0p00u669Nne8WaH4IrEMMm/Fvi
toViTdB3KapbB5kWLY1qdpIuY7wWTA8LyAF2qX8+LZOMH8YpJX690r5awJjGrQ9xd2WhJF5dFW3q
O0iO9gECzUQVgPwidFSo213GxwICEbGL0tbFFoJgqangPLP5MF0gIDyoNqyyBuwG+RK00vUQm20d
Qy76PWeUJNouHLTsBYrQXD8u1TnkJyRQ3zyFmjMdnHYRnY8uvlmqAOJSCqc+kSVUENMcNiA3I3YN
7kcqxoRLMA8J64Y5lrjTjNMBJD8yKy7YLILJkHDtVKaIVI0wCFY8dLEt7IxZpSWaJnMOREBdZw6t
QH/HJp8SLQmqNJElB9jbyjWod2Mi52zMN7/ChKunmWGjLUdL3yejGPplSE9c1bIuM91Vqhaiqtar
dikTUri6AD1QL2sKWLcUHaewjDGsJm6yEpsI/xjUwMINlNHOE6+sz1jn27DLugI/YiYalOHc+LeB
iU4YJoYJQa5dJJYDC8OXg+cGkNwkKT/DpCiGnOg/JJP3evEin6YjhNbzH9/n+aQd7WvKe/X2nfnI
uwYKpEefMaYw2NgLrplpob/nxHUn1JHZWcqptPTnIVP3Hs3c488T3e81kqFU4vuj0ewl0TkyOdoR
fTnkSQ/vlMG8n86KUTt6tVwk79rRXr5Ijy/D+2SAutG8X/pmZO+PJsUOg6nkeNukUAM/198WJ7lk
6sZyUJfO01wpi2Nc0xMiwPOEOXc0ED4kZjx6UZb36YUDbnINjm9Mo/0VP7WMZIITR2u50UaEgIJQ
LIZmyIEuVeTmHFtIkJFChU/z8XLiijqzf1wylxJhJN07xEVpU/ASHCpj962TVa8T/XuILff+Iwd4
f3d0wwee+C9hKeAIbdQgIBpwRolYvgKi8VpkRtYFPgGeUVZoZ7k4PTBoP7Is4aUAYEJLTb98sbt3
1H+++/LlvhT7O9x9/Zfd196VOyvgHpk/wMrLf3zPNvCbA0P6ePxIaqRR+wphOwz9aofadLvkZ2yb
LIS2jdt32TbPd/aeHT7f+XG3f/Ti1e7+T7Twhk2QFmr+NNU+k1HRRHVGefbl/t6f+wf7L1/e+NnN
dfvw4e7h4Yv9vf6LZy9v/u4/4nkpvj4rXH3l5YzhOHDq/8GGrbC5ImI02Ohn2tw4m7B/2oxW4gV2
00Y+QfydnKcSaI4zlQMO6ak50Jii4TynQ8nIeSjruwAsSMQgxi1J34OF6PzShPegdbXvLOfH8UiE
jJhfgDydJUrDAeqIgQI4YCU1VesGwQIP2oYZoHAw3chiMslVZ5x5BzB/ej0APWDDkzDKQ1uZQiUk
BY+UAnni8VjkTjUxh26asY1p5M5UzeMDc8IrNfhdewLtHaAScJh1hnTcUZck7cxiQUT7R893X+sD
yMg7T6zyoP1hQWQEERbphrIGkgUAlpa7JYYILzAxSO0EeFmElSXxcAoLnUZseoIDn/h4NSM8wPeo
xaMLqM/0fYwabijh3VFBc8ZuFwb5MAIJtacA/WHTJCnCuyAq2inQwGIJ25yROJNy+lJaeHZCLghm
SjZOI+blHN19BkEOOYqxrADzeXjmk8eaZdCWPl12JH1huejQMQDp1ig3JDezNCiVAxLpnZvz+VgT
XTmK6h3C5pBJFR2lU+NE4w0j/jLaNEyGJhI3XqiNkilAJERGQXcKkVK0ST2UBFGRYyVdDNO2puG+
qNAwyU/QbdlcCTacIYqzLL+gPhuxVkqigAl0lXf8dPByf+dZ//Xu//y0e3h0Y+6xYbjHISiT5PbY
YreP84tMCUx1ACntzcJfTHuHhoSfoMAmKRH7Sc/fW4BrWgtqsNFSnEKDpbMeCgVrDHiZ5MoMKqxz
EBFzJM3OJqZAO5BKm9SDzfUHsulOmeBpw3DhdGEdUJJ1W18mJnuGNQRDOsDWysYcTEu7L4UIBN4W
I0/6pCv2AFsJ3ZWigWoOgcgyUtPuCVNxFl0kE0ZaXIgNXLdjvPBcCjILkNNhlzYL+Gz/571ftYRb
3gHy4hlOYJf2ufFIVndvOR2CbR3750IhSZKI7Z4wybH4hgruHPnIXFSyvWfQ9SGX+ptdeOqOOXCK
RT7jIkKwxQauZZxL+lqPn9DLBESTsUJJMOQ57WBOZcMR42+JUWOKnKSSnQDh6YWg4rAfNIp9B7Uv
p5rTikMshc/BiZDZKbE6l5wbTZQpYtVdQXmwD0k1HBNLLiS5lAkQC84qI6ZHN7HKFLHHSnXkp1z4
SNwiRCGpUoqckbSbkpMYB1A3Opxhx/u6oARsij5ILU+Zx6JiTH4c8N55Ms3PTZGmcDVkf8pkJjH4
NM2oLJyEmLr5ikejJamksbj/jYUEq4Z8NWUzBzuvd16+3H354vDVQI9ogXLqmtq6xHplrtlYQ9pl
eoLZoL6lc3uMuoNV9EpNkFCKEo+8MMLHlm9PY9mTgtWlDQo5+6q2z3RNYoXjvrRinWMfjY6L6vGD
ephAOLXcl59jBgChm7qmmo/VPJBen4+4wBVtklaJKXuz5bbmgxLfbUt+iYSbcXTLakbcE+JziyaL
yqn0ljNpIgnNG4j1mFGnstFldMJLm2gOvZCdyclAzgcTKR0xl6NJUtRvqkLjlWOf7GUqZbunizBj
RjcBPIKjmGtxKZoYHxVmmods+CxCI+aaKQRE5EfvWbI3kSuIKZnwYeJEXM+Wh/mQVQaCgN2dLDem
MjsQNnAuJZMZYnRkD5nTH1TiTbKZQLObZO+6nS6SrlmttuZDLqTZ8XLk7WmdK5blYAlesOqqpyHj
1pVPhato6DkxKOaRshNjI4jSW8U6z0gHUv/U+sTMsXoiSF90CHMmehLzEYtR2DghETfVDO+v3L3C
FoFhySxiiIxLl+o0KNLxQLN/2mYySK0vMR1eExinWfDi3NRj+noakHg67piXoU6XIE8X8XHS9bAP
Xu8+3d/b23161N85Otp9dcBV2bZQ5uWhGjUOOeQi0w2ghk9LGwihH2tNHCIy6/7QctpEacj8xz1C
P00TZ992qV/Q4QctFNcbim1N5psPDdKOxG99zFhoJmhGIjBsxD/dNfiJphi5AhlKoeOC2GruS4pW
WviVzgsYKFjyTeAs5/wtWpthvuiMk4VMIDd8miznYIGjQiBFQXGPg2prYHCkcKBlG9EjToQFQ5xB
OAeZqnT31+ev144T2rYdEsSJSICCwdPUNPZbzVPgym0ql0OQP42JC7CY31LJKzOJCYicEpH8NKbN
RayHcWym9KQsmgYdqF3qKckU08Ta/xEkoK4dEa0DRJPkHWLkaB/odHZ2NU160CNaiEXyP/nfdLY2
nFtDsEI0ZNDTbKqHAa+x2qKYSm0544gtL2wHnoNsefMb87nxiC3mku6Sm6A8UBm6QVsYhepsFAQg
/5azhZcDfq9gT0U54VCOtbEk3hh6cuIxA/hpj7DPsssLxk/xFKzRGZHuWEzqZqpZHLIF6JXrx5Ow
NV1HFlIA2oP7cWoU0wRAB4uLJD4ze/X71/s/H7LVCPFltEmDzIHH0eZbxO2xxclFQjTcnvDCFxqv
8v8lGSNee9hdj5o/M4JiEe0dRRvr3fXHEV149OBx9A5l6HZmtE1+ToY/pou1h1vfdLceRc0fnx+9
etkWH9ifaUvkLaWotY2tDfawrdMhfUxsUR/RV2s4TLOhhPSS9IZlfMLxE0nW+emwnWSPf9le7/4R
kTNvlfs81URIxg0EXbEIbk76SXrMe5rnTbNEZW7pxF/OWRYXljqbLFUuNP4Jl7R5VbImp2gKUucL
4FWfxwLoJMmraUanM2kVRf/+YG1wntKr+nIN37PJMKU/KlmdzOoq2Zzm+KtmdHLBFaQr+dFxiVXE
qLNgYzBiwOSnE8YimBCzUcMkVVUsNZIMak+FRT5PzLknCAmwLnSjwV+S0cBoetN41qOjV+UkMUtN
cSSqI9BjhVo9vK1LlswU+yqZqy2cg6BYCDMZVqUELDXTWKlI5XnfbQ03pegjxSnJnxMOauL62dLU
f8eImdmZj75js/+KoPQnSmmvElTIAAAJZ+YSuQWpbJzX5fw8/0AYMWNJS4ziBfWHpSbOgDIGHDkX
BVpnwW44+rqcjXH0+4IX9JCxMaUlAOt0wcJyu0kvo/c26X+96K4do83ZW5Ft5qKBUd1cxrFdMg2v
SmBz6Y/22fpYXQk9rctoNBD31GsEkZ01NfzISxAJssbSzOunl7nOJCxQ9Smnry2RO6sR6JlEoN/n
UGMOOC+FxnJEkFFnWtH2E6vbdDeQ5YZ3h2FbCDnGffJKh7xiOlqDAqMB7N8v08lYoyJklXoDK9Uo
dQvVSNqkC1J3kruq0pg0cS1hxj3IEbk/LOsKyw37mcV2ylEH5rVATDO8UTQnkxsecgQbrmAeZM1h
nE8RVGCqGme5YzPs8vLpVclIQ7JKtCrAMkyaukCOLFZGxpWzDiSB4EwSCFzS29nH7ffnH4NMR3WR
9nq89/tPnvjN/CNPs2bjcdSwmQfPTe4rcxwWucpW9LWB7hjjBhlwvDRi0UPBQPRc5UdIaX3uZ7tU
+ZDanZipgpEKy3fsVRp1YDNsy5gOWZEqlkPFfOeM1jo9z+AisAxynsKsr8JlE6FBs1leOA4kJhPE
/UsYKTNc7sAFxxGJi5uolAtnAR1MiAnoxIVCCWLDSCSDjXE6ji1UIp97bcbrkX560qgcVugHq6+e
HQpnTzSk3YXQGJGqo2FqKmGb2WBJDl2YLzOxLJo1CzO2B3w4aXS4mkY9vY26Ms9YrxNNZGUedxee
pJnRgcdz7BTBPRTp2wPpgw43pX7jLFC4RpEAJiRIY8+dEK+ZIAoH6kR+oQZ7bthOY1o8dnqW8eAe
pws1H+E8V72fx5erO0hFaO4S8ngjsVA7q49KJGlRLEFJ0ym0YVYC3AqIEUnGqioV43Ln1pIMcTtn
zVAjsQyIN+dWmWN8cZF70r07y8VJDQ/L08pE1S5i1NyMXqXft9jzkcAtBMYzz3PxJBuDrMJv+pov
W85f7x4e7O8d7pbh/0Lov7JSNMyxZy12J2JdC/XqqTmdvR1TVi5ZUI6jvxzsSbyaRkHxhoXdoS3T
hBmhk39GTAnRLAJPSduTFUQpwj0h7S7FfMD9ZYZysHP0vH/4t72nks2FOqdBMP9j/z6MuXofB+ea
+57u7//4Yre/t/Nq191Jcm0jhEAMQhY8CDcOVulP2PgdAh9iZX8W1dbSmtX9nu0ddogecmTVM9ke
PT1YO3p5aMxJzBignZmWiK2mI35UFMtkfAKFLR6PoVy1I5bYB0NSpM5iOgamvQcPtgYO9E/d+7i9
2kvYa0w+CYOJ6WEsY36OMmwAqJGeWwFVz8i4sO0MvLcM7hWcDtLWgh1sF2CT/CIfx5cMCpPA2MP4
hjltOFejHUcxYrxZBCfeCApD30wFDvVKuAQZxrMhkY6YJLOudOE6hd0gNtNCQiPZcCsaDvHMFwdE
sAv2WKZZOAI4IonV2Ja4uhyfGdwrb3KztH5Sq0lBMr/WuuSZlfx0H4y267Uk1pdYgR5HC1+aWuji
Ce4bLEfs09RwQfZQmYa0yAf7cGSBiZAgUjnP8iiFy6tJ60Jd4EDe4aVhKm59GNDnhM4bYt3MiTSG
MfLx7uBEuXB4PpKYwUepbYiXjKF00VdVclNRY8/TOfYKp5mAkyGGKenhkYVlx4vcNZUjUJ+tg07N
0KQcnS564D4xrPu6IeFyGNnn6bY1LFRnmhYiejeUwFlVpoYbMJqTdICZZWqexv+gHoOmbSvNp5N8
OT6mcxJV32KYjtvRzllMDWn2JcrTsTdfiXzMHcQEcbqMNyLpheyezfWNbyOD+CvbMI84ckBY74KU
5yyleRfcZNeGGYyIaoXG68rzYMY2UpSd6+48dsTt5XTVwb2aYjIl2Fb+MSVWNu6jivbDRz2TcvsG
qZZbm289fNed8XlMoxwTvc0kLL3HEVzs+DH07TEjsf2JYQAnMv1s29KoY+KF0GcGoh8osnELaLHY
AEOUB93obvK8b3S3VADGTnDEab30FkjKDGwxKQz2kB2WqpccOHc0Kf4iPx/Mk+NrBor+7bykw9LU
Ozf231SSJYnFn8OKgD3iOldiz8rPBgyjM2ycbnpVLlFJkyQJIBm4q28HLcdgdogdsbpFP5UmTGwj
pP9wFxmFTeyCXkYgwzVMZlnfjECRX01+rhv/vlteWCZ3nz5/mmfH6QliGgcq54ML7NoIPxljJINk
yStJ3HnjJh3HjY3xs342bsyZlyE7QgDkveD4enHK4sYIDIpZalMDVCx/lVNhbRajLj0MnGIhYru2
hwjMTrA864jCob5pME/EeXQ4nEFtWMt5PYHappjdmxBhkLkhRs/hwUedtd8xn0s5gkb1XdMW68zH
olilaigzRVSwdsQ7+iNeB5ZjLElX18/RL0aGtEdEmmCqcWpgspkxClvvcYUt3rv2VALOu532WRKf
edH74jfCfnYRIXpy88GdWzeERnSkju9aUT5axJMzDfCIjU1TIzDYRj1H6AJbpmKxWNyXM+m+bUur
cLkDhTmsOSK9YH4b9GqssyLd2YYQGbYsnLARlW2vlzDZ/uXgsC0iMovWmA6UBuQpcdvdD7ZWu6a4
pzgUQWa81Y1e8BxgYWL2fEFTpuNzQbKWL8Zwr+0s+jSlTh6eqtPcYtTyULUGlmkoFHJpLKwESkCL
kiZrTMLiTK4OaY4TAGzjZTZANfKWUuIBOKQN5jQROkNkbtW7ud2Dwx/Z2e6Ywoog2EHJBS8O7Ylm
QFGrJguBO+A2ohPMqB87uzvPOi7+eGZrQvGA7bs6Um96zHWmAzGenc4dBkjNh0qeUOtH8GJFr14c
vYJSbrVcDgRiT7M9aEsTRXr/vYXAMED9y5B4pGUMjMWDxbggVNAODhZ+2l/YaVp1iT1jK1d4wpUO
iHq0ygOzjbEAkiPTFrTlmffuk6AIduk2V7VIRCKaZNpNpDaYnylh8f6BPBXLAi0s+jILXKyLtn3b
o0M0W7C3rs3xQ0VLMDOcdgPQilKSPi43xA4vWmxWznqCc7dBkz7NlyTlnXC0Ec3h4tIn4RNjJuAd
gDp6XptBBjSiUIlRVkPbbVtSgsLUSctnMU1MNFTBZEI01KXj+1Jjy4RSFqdGN1eDhBMblM5ID0Dk
qhT0gOVogXJe4pTkuBXq2n3LAO9Tx5bQ/vwxiv1KXNQQdv2wUurGZYkwpfipPbL8DqFhIVgoV0Ky
jIdqGIgJAwUBBjIwYh7D9ZuzZcEo3ZZBG6atHM713dqYPIgFfivxPndASn5Cj8TGfNL2UFto90Ey
O2a2FP0Bu92eBSaMkHV6Sy5jG1icj5Oub1+Q6HqSHD3bAlrv02mVZiJQ1aScPHUdeJbMv1PM+Cee
FE6d6tUlqxzQktNTPyaX/oPlggBBLoZv9lhp8IBwFbJrz6tveG3zquxOT9CGvXGx6i0eo2FoFFj+
esa8f5EY9so2QviXZ7QAoh+5DVEu+kDbGUF/TQ5g4G0FdszbCJ4XOR2lfgxqi9fqCxwA4rnrnN6e
st53vCziSdcLqPVMKEfz/B8xwDdMIYm2nJhid1Du6SbI3PUJmhmfkfAOhaJn2zJA3nCgT1+YM0Iy
yTOtXoQ0+sLbMInSg0Ts2W3npABvn6wRQRrhF6H8gfYmakXbkwqN0L8qaSg81bH9bGMq4LDsZw1v
XBpjNoehl0ds2DCHV+GCOXpHeeFUBGI9j53la4Ek1Q7pkgUvziWzwEA9tDK03dZPlHFEnd/4MSnY
JVjjZdaXH5qkWtL7g9m6Gv4uPYY6WnRlRj0/Ivz4iNruXcTzrAQSYsAybBgCglmwFX9+cfR8/6cj
JgB7BkKUZOuDk50w1+XdR0vx9+AtPOeKWTtfkGJwTmJNMxQiSALshM04uRIvcaGc+nKcAqXXaBAq
FpOk6H2uLWUOICYjpw3YI8NoBERP55wN644bEZpL79CjjpM0RZIm7ppEtWQdUnW3gobiPM5eud+d
uUKGXFf39y4vt7vQ8lCxRibHjxpcSRjYvNKPMigVmoB5RPRJv1O+gUQT0eSmkK6ka77lqF393TPA
1Pwa2iJqbigpvB5YiYe4wQ50P+lR5rHpRmcqvHiA08567A+dX+r95kNUZ2n1ziz17vDsb5U7vd/8
UsCWGW9HXsJorzdE7IAsvu+2CDHM7KZPs+P8q2Z5n8sjGoX5/mOjHVXbM12p4qg15T7k9ra5NIjA
EkoHuzEHSjWrmGplwrR/h8Wjr1gGue9udRFqFsLca5fhiqXQe8OF8J8p7099wFz27jbpu7P4ImsK
Y0eYTCmuA2iQ1OzufN4E4nDIYugj8ed9t8OyYM7tzCGQzk0GvmUp/dcbCH2zvSxFKOBTBaIrHReV
E0LdzGxVe4/F/xix4agXvU96X3/04XJ4X9lvHz0sGxd3gdBl4R12UL3orp67/sZVwSdwgTmEYnbe
yNe6Y/L7/N1348vMT9kNAAcXo5lsM80Z7mlnmj6phRtsNOsi/CgjEYuk4SYJ2kmrm58ZKhaDvSP3
9yFLsj9wUE8VxlrfK3iXLiPdSvhcW9xcJX48v+SqGk2ahwCCs7K8CEPhWscf+jVooGnGsRHsR1HH
iXThPTX8MYQFxWf/rElTq0eD287h5En4EU2YmUEf7zo4jTAXfpN4RgOWQqqp2R/KrEawS9uFbJcp
67cQFm9M34/iLpstRtfK2dRXS23qYgxlHY4/X5Lm88sSW05SBTiYei6mVZeoZbQBP4FDjA1eApch
KsS1SWM8ZURDvPvueuwk4CbgnQHRM/u0Xd0OUtGbZg5gVb/oL7P0nUUZXgF5drfUIS/Yt4T2Z8MF
vKovHo9zLZYCjgNira0XN8pnKfALS1ehrjffOJxlBPsj5NczfK7lo0Wy6Igc2Wi9rTRcCeLy+mln
sauYgdi1Cp6sgcf838r0N33UagN6rGUPaEUUCKJZSW4vJc43y3NvIZsdZrOWyPhqO9pcX0cZJ4ck
jYuahQg4hBI0wOqiEgayhlgMB+eyqGATEoSsTNmd9/LvR83Fm+ccs2KkXTaHSoCvA5BiMKqKcK00
rRNtOaeHgaDCtcw/Y7G/0dF1u28Nz6NN9hfgKqRV23XbmenYeKXYNlB4V9ix7xnFu87fhTQYtpn7
Jhg+dNkRdmmi6iQOADY705g13UkahipcnD7phaoNE9b9Z5xjBV3HsQg2dW+71egKlATDIUoUlbfP
74YzG2z8P3mSLEgNh5Is/nYF90KYPV7dHW0WntSs2a/XP1Zsjlp2lfYvOE0r5qgchjIY8LmgJSFa
A86Zmc/zC679C6Oy+OdtBp5JQtTk7LmxdEYs1sGKExdnYmhgDJI4MmUemdPp8eRmlQsWigA3Z/AY
+ZtvZtmZu4co7b728bF/OtgsLLdJXEkg1V9NkKsX/d2Dk3O72+0OfN+KOTtdWzzKlqInRccT5FUE
EeNedIFWcGUDisZ6mXbZZM3Odz9VIXCVpQvJTFAoCcVm6gBve+zF2WNOjWsT08fRuKXgeFl8jpCX
Px3Upjl1qiHod/+BuPO7PusMwrorp7HnUxvCR5rYFGfNvft63eFiGB8npouoBhl/1rBo1qkjGL7m
W2jx8N4mvCSX7HmTJocIwysOcxYsfZbubUHt9bbamkr63OIdHQ/vQInAGyLpl2YgSyZ6dsF73Kzm
uEb3o82SmjR/t2JxqPHSrYx0qtusFua7+kKvBTDCPkhrvdut6VlVnnY9U9WNelQtBHND7bR0sKiG
6n2rVkYMHmMltSSpV28L9VTv29WP/SMuq7V0ZcVY6UaPXroLIvlyk7pGkklwM+VW9h43K0/T8ovO
GmiuZVGzHYh0GEedwvoxxAav0JTAxrtCVAq+NI3fmWOq2Xpbhp0Vcb5GSK/uF34oNIn4bWWGmzOj
92Hml8dVi4j/pCIGrwKeNx97jna58mvStHhSvd5TOHbbQO71yoLZuVqFPH9dq8/iRUyN0gDedLtZ
bdP1I/IKg9XhIJuPlB/RXABX8YteWYIINh+aosW7LmKa/Co0nOAzn9dC8eNTkkQlclPZosd4EUgp
pcTLlgweaV1nrlwvB27fbF3boGcssX/55xM+iOqe5xK5P1i8G2CqC4Hy0DNJYvlNrD2JDZPk2PrL
NTlBU139VpN3gJBADQhO5LGOLw5QZAyhnME5tKiwHBE2dvyYsVNokpH74UC6x9RVOl5WMn8sGdEH
lP+Qu18wdoYeELXGM5pSsZ/h3LqQaapZBPee7kmyQC0UETSaZdKqm3xhDWFdCFsBkkU3bxi1VQ2k
i3UlEvbP6Hztty1h7gJO60mzWTVIW7m0/viWnPz6g/eZPnrI97z3Jeq2gcLoRQFWm27UkNOyQdoJ
rSve5ou1pYfHbN5xTzkwR/l+TEoKP3SFlGAgD0n47vX+O0+zQ8ApltiKLxrUwSrUCAf/Scd+QCzG
Ro5rNffWLLg+4S909Tl/rfWBsaurbT5GsriBNGE2gJEnPkmKaMuYA6WrzX2sly9WihcCq8wHfOX8
F3OvGRJy9PpaJnUVX2IWQjwsXy6gWLRqDMHmQ0wH3e2y9GKQTyGnTOJ3iESvfwofRHtGLBZohNtI
kOlEn8s1cpDDJCTgXo8QiU2UgkB0zraveoGgOggaIMf3i4O1SJBUzUfPscVPEKVmnHdXNjicI550
1XGJT/UM1jnyPSqRTusVcyNvKvPn69/Ec2qhV8DkSXWTDnOsBIMYjjkqmMFxofJq4AWDlnJIkYbv
1bQtdpqoadiexrt6UkR0nsaKGJQlnTzryAJD/24Jdhv9cG+x+gXAViOiVPefXZmUFXSbn1ddo+p8
MBFjCpniiQSEjN3UVjwMJRsL9TpLR2fsPjJtwM9QpTjjH/AJhIu4iCSnzRlziF0YTkzKfOxBJlTa
NqsOf69Sh27neJjPF1yVLixj8gyCFmaRRTC1DXWAUJjlFx1+ytqK5gltJqkwnoJuinw5B2TCjA7k
2cJJXH77QHOiwQoIESC2XfwCy/LIgBPIg8euXWJRhRCAAXMxgfOcpOdW9eKUpNzVLAvyNN4HgdoX
iPACX0CB1XF+2cfzYgYtErZ767+KcKIE3DTgQ1XAIWbybRYYIduatsV0N2jxA9Oc7aO7LxhWkwsA
iFFSw08lK1SFekRsIipynAsGm0bPGwJ05rDCw+L0otFSFy6Oeyx+Hps5JTxR38ThoQqSaC2FxKTj
Sfq/YmLsqO+jE9P/d2Ck79pZM2ErIJcwgZU2pMbzMhyLtpxI9YKmSXbReR6nY939BnVGYoXFLpcu
eMtLYgYnziC0XsOpTMuKteanGZhCUrqAYvPUKnKLCso32jFCmo7uK7VIte3EtyQTvv8h8qrn7WdJ
VRkj1UW3NU7cHmmKoHfRUMcm7Dg/VnAkeMfGnn7DYHEGF2faVpgsg4/HSJwK+D6bxKPEIkwGRj8w
m6ILyJQU0dFsJxlw9olgqZwQ3RDVpoLi79n41JF3jZmvuVhhbmwr+A5XA4sLZ25sGTxcwTuQU91E
u83iS80vBxJZNo5ps3BNXHb0BegcvjjF6zZ/1/NAR8QO+DoZJdgYrkifOkshl/tTYh2rtY72X+uF
9aMhK9mZKzPaQmvxTWsRXz8KGGe8IQfWsntCjL26aBk1gVTVDh9mZP6uBmXEfHwQkXkyOr9OqhzK
Ibz6DA3ECT5EjTqvxQY5hHLOeHcOqJllOcXduv7wNCM0SF/b0fpya9P7vSpEOyG7aoxbbjxq+4AU
K41zPg/ysfGb9dC57ZWN4CMV6zOchRlrg1fIk74VvuJXr4bp2GCIT5E9WVtVLRUlSAVNploRrvIM
bwd+0Ic5ueuMrKuftTA9DADiwXdhBa7yt/ufOt978HutHz68w/nktYCZDMaVYm1Hv8FhX+qNll6v
n5YwnmHUNvEKXpxCOQjLeurvVmsa1836Cj9/v+UqpKknf3R1Y6vMTHXt18QLfawJIapqzXz5ysgi
PdwtPk8K9DqoSgIx+n4FsPWfOOhoBbdxnanjl6quVzcs2F796L2oh20b9eBfeLBaSf90b2P5YypA
m9PkJuZnjOXB+joI4woDAqusgj3ezJKLEJIznqpxoGXgXsu4195qaWB+zQsuFMfNyjYsyTPytlQl
80DDHR4LRFLOYFeL9KrWXQqZ6EN0+DHIj4HKN3SlZZkA+CPJh060j0unlte6FpES4GKVrDBmBTmR
UBXkKU0A2CE49SmmDUCuHFJhk5hqWscUluBURWwTsAfOQCm51g1cMZJfaUrH/LpV7bNIns8RFcGm
gn8w8ki6MDBZKK8RgUpa6qtmiYQ1SGQmFi4Jt6Zx1c7uFRIaQkOlyRovRwl7pcWaBAohWvFg7wR1
lB0FcOKsalyzLjWUgIVjUotpBc+R4q2Crkn4nTCiaSSVmAJQwbTGVqFvOJonkhkS4GN4JCEmRyg4
HrCdgce1Suo1syN4SwzWb/AbXaYmGwRIjUK0ORdaN9C/dW3+Wh5g+JmyAc/5sJoTg04Ew1e3ZSXy
qtYQY0xsq5iNykGhS8f/GInwD9vRRv0dANjSm56swPu9QhDzPS9cFxZWjUbV1SeYnDGjPDc+zdoY
CJjFJElmzRJm/5R0+hSFF9aj+3YwRITLRw9aK0+Bq72BFqlv4HlxEMwkW3zNMA0x8ZtEMHXyGKxz
RPiIq04wNE0NpWGiqJtcaI7+PUl4PzSB/TqWcB7ZrnLQyWYHjF0yf8watLJl/+cJG6A4SVtguMFN
gfWlePCcqWrtJAqyJfa8sp2wlJmazqnnCz45wuIdBeOnubIlCqIDxUctBIy3Yswg7XDfX+SRFHIR
CH82XbFh/CJVJDSN9zpO33GPf1mmCpcpswz1COND+Ve01DmeJ3JOSIgQzFBZcpwuunc0N7PkoeOV
9ta3Vwl7kx1Z77v7rumVl1KlvfWk7VtZ7MReYWeBXbHNqL/IiLKobQ6wj03rmtiok89WDLGwGjw+
me8SATo73Wy50AcEJzazGH0dvwydIPWXICQZAALhbp5TZ9AuQdHJa2Ro94rQyw8jO9M5N2+qiHBv
APiH2tE0tVVgdWsuEvhyjhTg1GiISB2ISE54ChErB4HRZYDmxaQ2ED18IIhOceCvYVwnk/XImJlO
VmkO5fDzixJB14R7QBwQbevXgbfLCktaaX4EFJCJ2XCB/wdmxRwjlBISFrea0YVmbKhUz5A6iSQY
t3vn6zfUdn7RRNTr7JI4ZJ73Af/Yt2XoW2+95I+SX++faifip7EJfTtYsDuNJcujOf9ev8bfYjTr
9TgQlWvHPY8nx+ZprIw85nzgTz6rmcodvVcZYUoGmE9zMq4Ia3FHFttysBOuN+V4nGqFTafWnrOq
ks5qi85NrTmfz5JTlR4+1YLza603n8Vyc5XV5mqLzQ2sNSvsL1fZXqp2F5RzbzuUyCvMLm/erraT
1BtUQmGslN5RveNq+4fC2q6wfqysClWyf6wOC7vCZsTfTIKI2kb4jAqpn/ZyXTYaPh77qJm8K6wz
V+kKV+oJV+sIv14/qNcNamSi67WD6t7+nbQCoxOuDFdzP/w6I1Ql1+fu3eDCg9Whbavo/Ea65apz
w8mZ21JC24aHFs27jprDsDx7Sz3Se/1EuveqdDwiDpOyS1PJAHg3XLCop/IwJ1JpFWWB25AAKexm
L+bStwex/SpGSCtXJmS/OywvHMLJIsfAgSyYUiqCxSz2KFRm9guDp6pu+G8gSX2GfpjKjerYvxfq
SaojeQa4TCQ8NNcNVgFyg4kW439XeKg4WjMVDHG3clXPTlP1U61nzQg27UiDslv2JZ7u05UZb0og
cIlvMwQ/T6u2JH/b9lItVtRV/aOrYZ+2F826btSJBMacbF61grWUQqbB9DxBMZi8rhxkiCi5G3Zb
j6j6gKtyqPdqGww+LM1xiQxOTnY1s51QV2/ywOeasGV86i0jXh8PQF8fgisoukQX0e/q49fHQiuj
8tYUwgRXRK1s9quYlDFlSDEQgfomfeoknpkCq6oswXpoDIHG1sfxIvG4hn99/FzgMEL+d4yJQC0A
OsBFrnnPPakL/l3ZQKB6Bm+kG91pbQly1w0sCvqgQVExutDN9CB5lvjlUPQDW+aEC8C7WAO5L+Oi
5z0tfq6hBOylJiXKVYQXlYY09z6jo3EutjSsFd894KTnUt1PzRSIz4pMMUYLFmoBYiS2JWoOZsvp
rG9HTKtgRjBolfB6LRQ/lwaFWURKaV2aJDGEJVmt3oZDmTrEvg8FpmQPZ968QaCscuBqMX3GQxw/
6UIwjEpFn60RHRlpYq2nISMJ0kT2M74bV/MxLzDhPjiQJL7mvnbvvgJhFsUp7RLBmpYCCBOprFsw
OI44UZyxR8JSGBHKvgSF3225hjIkqi0PPZFqoHSiq4URs8el0C51A4s1R1wsXoCah8Aa1ryWEliI
Hju1fqJ4SESRcyGGpYLPYYQanCUoYWgLdiJHSZP85CQZd3DWGFwMSZIwFQqCIshcFbSQoCK/+CDD
i7pOutZRXqHHgbiu6tJ5zAFvYxtrauJ0x2mhbUTNs5SrRNO8tK0fTuWAFku29h2NfDRazi4ZGRtr
V0zysKa20Ha1UJ+D1WWjsAwB9lJZE5oZtwiZCj2CMTZNZR6MP6ZJ3YzFVttSw556R+xuw94z+1mN
H0EywA6C52RbP3Hmzl1svdhzYdXsMNDlSZ7DTCEBePUswbKDpg1QlNIehWyeU2JsAkZanC45APNC
PJ4mIRhOSS0JPE7FVWc9XNgHPo3mTHpSeFChj7U6ocLtCaIeEVcLhUAwRtkgbSZm3Yncb7ijmNK9
hB5oNCwI3BHsPESW+vzHyxSXwl5ejWAvhgx8C8O0PLFpi5jd1YPGnMl+1gxPM4t7WmgyWORQTJIQ
Kx9OAA9LPK6xD7g8/35dozXCF1YIHXeiLNELC3ba7SKov/U8Lk5fxTOBPFdYgLdtvkHvfyLluCpQ
bnKMK5RbgMF4Myi3xaSotVXdCNHNVIJbhejGJwKjC6+CRuOA6bSwwMclJLSnz/ZanwCoXIFMCyaE
IcVoh5be4aMiqAuAK7jb2gGMb2A2lDnRgb08J3b3JRHX1M1enxf1mn/8MwL4SjnqeFRQMDj7SFQN
s/hl0CC6xLYUA2q2ow8qplktSJtaKxWkDRTl8EjbAHnrniWkSrd8T68JE8S/ir7jequ8pwxiJpd9
7AYFtazcaX7w8dN03/VKO7AykboXvUlUkdjLSyb6m/VTQByYZpsheJhcdE/fFGztE2DWdPOtglm7
FmCNxOZPQVa7DoyqhtLMn/XYazfHO6vSvkmw54ulO0Pi0TsD0llFPnpviXjKBFQBitO19qbqRins
kinHUGBRnZfFblU7oytCcc3vvG/DR8xyOmCsFco8KeELft7hYtWEZeBzXWgGT4Ah2XEyXJ4QzYJV
KxCPD+omrk2gulUw3fyPX0Gx/KlR8VfHJAegX+FtpfzyG4LnOc6XNWUtPSw8NomCQOkPoT/6w6H1
Osr5NMw8M6clPlAWmz8Dbl4Nl6tyUVtFM2Qx19upi2RUNDceVm3SxjA4jWdO2ipWWAY9K+IkWYEC
wGY8klDbpjG23FHz6nuq2ZgYtSfqBUp/KOkRM6RVGJddSVx0hE0IA+T0wMxKDFNFBzYWOFHbSkOn
kIB3938QnHuvKp2t0uE1TwxbQyc5H6XgiBFYcX3fPmPsDKwVwcpLRtvLoxkqFS1n5dZVHLfl8LpS
XAokgZzEZVZ4EntQlApLPme948KaCCqdNz3qSDkZjuXjwnii39ERkyySwCQmaV2sM0Nd7mghPx5s
uXWv0kJKbM0mG9lxs6rDag1mAO4EKYnHE49ieUZ1VgjlUvvccmx8pmJ2CAwyNlVLaqgUtjq2V1Uw
4w6Um2ZzoOTjLDPUTDnJJHApE7RiV4rScJI1WLBDLHEBJi43jVozospz/oXpsKnxpWW9vTyMKrFI
hMp5UqF17JeOes3lRWJakpwhCQBjOf+P6xw2w9XIRw5aCqYWqZ8Kt8u9yrSQgI5u8Wl97Omr90xF
x1a3sod1LH2MBbY0E4DjtrWhwnBHO99O5UxgtkDC8e7h4Yv9vf6LZy8t+B3CuA177MoUr4xzuHt3
VefqfAPM2gQc5z5xsRtASmCG6E71T0xWIMOy8GA54jYzxHkCSYWkmrQ257uqj5tTrNazWBtdWAbY
9M9Qvouh3ICMXicVXYuFiZ/l2KUfjbHZqkb6vCkX4NA1HT6+h8tpDztjbCiujaGpCtrz5Bcrytm4
kpqj8NF6ywIoSvDBXZ2JVr3sRjIb/T+vIj3RMlG5v7Rr7oIEFITt+nlZbNrzwD1HFZ6qOCiI/P0Q
yV/VttxilxA2QIrIKPklaLOrISYNYaONcvBDNu6DSzY/jD6oh1ZdztRcc9Raeftp8g63fFiBnoQ5
BZPajgS8yVhbquLlKTRCcQ9ihxaTdJQ0tfW2AItSQ6ID1QR88MLghnBLlOFHDBvetmX8ykETsk+x
IWnKa8UhoM7InhVVa9wsSbdVbbu8TvJyEFIXRpp8bINoQJS/dJHh610qQuOb+TT77Yj+P+AsnPFi
mkCKi01gAh90L8RPkuNUr1zcv14Yo0lUTwzg8WuRoMoYDsqEJG7ScjMW3X/pCkaU6o5X6k8V6VxD
wZlwJZ16hRBuPibuyMdOXSBE9q6ppy1yLWfiNL6ntl8Lm2i0rk7Oqg/t4PWvXLlpJzbXH1An9vJI
U+FW9eHjr6QOxFnVUAcisX5P4hA8UI0KwTN9OkmtD+7qs848f0NEMhzRxzig79YGM5gPw+FyMcVx
X44K5kLHN44DNJllmGZuzI9c4bgbA9rGUTkrYNYsXQg4TYlMantuaaf+15CeTFBZKTfuAfXKpzLX
18b+j/St1WU8R4xLYNqqL1uVWljLGfxhOqw3osOvrgv7MZ81LcLraePiqzrJBZZGZVBTTGY0iTlO
z4DhsKCNQa1q3YTe1ISTFYrkuRCRvikQEqbAVAQE1BbxeSmSvap9DtHW0nYc38PuqTSTekgzdfhK
uJKI435yw0TM5quyD7UEkFUqxaVLM2DjzCPLgPNMVKWkZNyoKE1h43PNrWuxYltItojVi2ofFCmm
r0vR56F5J4Es/Q3zafDxqehqfiisrc3wGW0+nJkdVs5DosDq4VnLB1XMnF867F0PTNmaoyAlRsYm
VbJDrbYQYsOzELL6mOBbrgwwqkiPXNESApYRwZumqV+68/iibUVzbbfa7KqgHnz69fOEbNXMLwkm
G5C1pbVlhlRL528XubOt0RelZmy8LTzYvEpsAeCC4JFiAiHhUGorakhBXk1tRgKHhRk3ReC5yBX3
jY0VoQGAbUdQ++vaWmaaZmVWnUdaDhNwUEZ1m+NXLtCn6IAhpX4W3Y661cP5IvXSV6h7N1btzDnl
+U2NZOhg6mnVdveObgJOL2jyrvwn/Zfzl6m5Kqi8Q5OX0k8r0eRNj4waoiq14Kr7YOorUNTxTKi0
BrghPMUr7K80H18Jagjb8BjEXaMg79qyA/FJ8MbSfixNkbzOL87VqImCs5Nkodt10FIoInD8laD5
NfBT2Ne4Znq6yew0meKY7c+Ww5paEx6KvTamuPX1LYQg2WrrrS0FE6gaujDmiSu9b+zRW84U+p3+
sLjv9vEQ+t1NjyjnWDco1lWPaeC9DqIEeWuVIgWD+1bB6HtyWjWC8NoWgN/vtRBGFhpneBVs1Huk
NqZQbrNT5+4uRRFaKHgOJaw2HgYT6u/u52pcoQ9O6u6rizOUO0Mtpm5YXiiTPMKihbrZW48DDliy
fcrWZQtHjZfT3wAcqyjqs8NNFZ/nyjDGOi95i+kVhGtat8rc6rAdkzrldUIh9ORLM/C8l3WyEAV+
dZER7c8KJeyuM8auvCPgPV79FX2OhKqyYg3tnpQbp7eIjmOMZTfHnlnRgKvdQI8jtzpeENN9/3R/
/8cXu/29nVe7H7fff3wcHZAos732mJPo4E2gu9kgpuDdGHur/A6niLXqLL1qZKmEcElpGfr+Zvnt
23bU94/rq82tfl5AOYtDDsRy1MO1CQJKeh5fCnfIqnwBg/J+6TViQsjrttg1OQIl7+XVSQjy3vBU
vUFGQU02Qb3sf5OIt+vSDW6iOd08+UCraMgCAX6cMQJpMxjvlsYId6Mj4DJacdnEHzp/16rmgTFO
czvjhFh2PomKgDDLzkhQ8G1oqqKgICjt6UH0w4s9qc2TayjxqndcpFxGFrgezpeKMLeiGz1LJumQ
AUtIYN/bP4J7F4GXg4oPZrCqeYyxJ+pIOfBU9HsTfupFZjLUg3CkVc1eE6YuDk4EUCdxkSIAkN81
TKJpOu4IviVpNqt1eAMjqkgyAQ5mgUo5UTHjgFgFcyC1i05R6FkOkmFV6561pO35NrVArBAduj5h
aMWFDyjkA3xWNUFtv5jkF5zNJWSG0FqprE4tzk8YzReVYyUoPNUoa4DdsXpmgUFXNY924YnX+Hqr
v03j+VkRuMs9kD0NDzD0xUECq17gxw54aKg2BlkAbl0Yb8qRwVlMiiIRvwlduArsR2JCF/ms0Igg
NjAt5wINACZStE2ZZa6uDDfL8THrrPfUMLV6da2XuBs1X4R9TU8yWrpCK4GZTawYJs7yFK3u+kmS
LdMs8SP529GgGiUDvBRb45tdxsYzfnXv4YdTi1W3PnH5t4Ug17VoWhKpVf/p4/5kXtQZrq/k2p+S
jlU1DOC/4ksMpIfV0qSVJPxA6baWLWKRshfVZwq9pt+eczz9+1BKvHlplxpXr/Pi6etri7NU3bgZ
28NKFYqdoWw9cNn5L9SCLtX4JbyRJDWPVKyidgUI6FWFRqi1q8vBhIu7qhJMfTPl+i+rCCUcPc0c
S2HwSGAi1DegZivv5vr5+eW6SJBwcoIaMn3WppmzyvL+Uq0l4/p94022agFKcSWfknFZDp70rHC8
t1YMCjY0jKuSMtfmuVZhvX77lP1eddV3lsfSkN7yC8e39Nm6iJ3y2OTX/GwRpc0SRWPIqlJiMD6P
00k8JA7b1FglhF11xLcgPJftruWTkearJfDHgjUdp9MCQjaCX4qWc1KIm4NeSmfTACAAcEz2X+8e
HuzvHe72v//b0e6h5FXHrM4j2U5TbmL146x5Thvul++wgXTDIRcm1IqlSZsFajw51tkD0SieI3tU
4KwQWccv4Hi3+NKhhZMgxvV6YIHW8cXRsxc//LD7enfvSAfmJeyI/9p3UZnuCDbSJeNtXZBW2430
YC2nvNnXSOMc4oYI38JvFfZ7xher87oMBK/JAC+q/GVL+9naQm0oPSzPKJiT5Ja3zTQqilbFy2TG
awpncrcN/LiXdlR1/dakHZFeij1h9oW3ExiYK+X6JKGtJvpD9HJ/789CRRo3tvowAZdAIdDtWv6R
hjGnn4XFwZj7y9VOTmWuDNxMhzIdx5b/rdgfK+PV9I03jJlb2ZVVXva6wDhR0qdaUmHbrlS3YAkW
smh/rLFZfS7YWba2BbzaNoU5+99knq/KEK/ro+uVsZ0xyP5XpRYg7jlSqEhRfa9mkRdrbXvme9pc
L9p1xwE2zQHkcjqWpg70vrr9vHw+kriHQPCOCuJHCmaXvBsh3nMwXI5PkgUAwhgGUOC9JCuVth1K
VYiDDK8roaoZXYVbVdccPUd8HgCYBfM+c6AwwP1c+aAtgTLkKtZtAc9XiIt3BtGfjh8kXBdSy2CY
TBYdOgc6xbLgIOY5HQEMIyiue07Xt2xFZsDUKRua/ODjVLKk5ayQoXedj5HjaXNt7bIIK6X5XEtw
0+75kdc4p/39dsXRLO/tRUtM0VUsykXBlUnTFdOlYTOYF9qS3yTD1saOMmVA+vqly38G1A9eQm/w
ucndu9rqH4So1IH2RLtdInxOYa7fLtzGtt+Iuw/v5FhZEinyWV87ZtGvAicb3WsJf7nwjy71j5rw
DFrmQeVQGDD1KI1YKNYAD1iPMYNsF+4lK9BcdaYZQ9I1cRN3PEwAjZ3QhN5S6EQYI8FX0oUvCODw
lZJCCNGGt5j48qLrZ4XUhEvU2XQF0cYnwLK4eMPjSWLzE8ak4VbFlyXJG6RinQeEp6KkLDwe83Nb
1tjxT7t0ZbkMWAJgUoduz3g4DON5iXpe7OKHlU9EIrErdKOBWmFY4xtEqQFLTQxCgVR+XjB4tQhS
F4Zh2dLKJA0uGbDLlBoRSAjNaZcyIshV4HjCOIueHx0dmNgDb3Gqvnoe+w1Cqv1BGFO8zH4pMvpm
IIJX+zlLEQNlT6ezJfu9KqVFyqGH/43y2WV/mI6NrxBoei4kxe9N2ISzNXwWQBWGIlVuEiP2CIfb
QC0IVX+masHA5FwuYGZuDgy67ocPchakM9qsgA8btFy1bF30NQtXzp4tVoDFnQM0h4lYdrmZjQ7T
sZx5nKrzLmoy4AI/CXMnYwYYLQXo5h3wsGm6sDVwLMmz5oWlo7cBhlO4ozA3zjhidPRuRbmEWucO
LrCDlZqkG3efWJBq93pYdKJv3TmVjlFyWWf4+5+e/rh75EAGy8CCXeR0Y+qbH+4OP0RD6Nnhm7x7
k3cz0GnDLJKYLZmh2ipFOqMdEUdcU40WZ+9oP2nYch5RZ1vuUtVZqNqw6uU1ziw7U9X95zPZTzvm
aVIc5J5wG1z6LvIiXEK9RCYdP7+hO0t1jpXItqP7K1aFZxfh6mgG08SSSvhzfoYSqrDmND/UlXnQ
8KyAoN9Te4xjGPbHSDEbJHN8S/+TZwIhHsP9g974pH7YzB/DKJXFnNRGPjvMIlWjVAJxxEwYvWuj
2/Ve+hamufNkFCgX/Pu23OBLLFLMsRVQiZcWYTBoredUgUwEk9ZQhtb6lFiQe4/vSbUsegQltVJi
ksc0p32uoHV2/qHsQT1rR+cQ+s7OpYU+bBTNe9v3/LlvnmF7eU7lVleyMz5E536RUa1DawbkwlDQ
+QANQ7sBYH6+a0QSONF/dvKU/ghpWkJa6tI7vCf3C3qWRjqZmCgqfdTER6Rj7ZQL/0Gnlo8MVGGx
GBul6/CS5KfpEf/NeqLjJCV10nvop70Xf+3vHuw/fe7dzrM+/hBJ/gXygnwvu0ixtDua6zxlX78Z
HZ80gSTdentnmqPuHbIN3VQVyxkCYO5rMASY+LNEgDS41EEbZjJaiY6fwUm62NxkMyaFywNshEfO
Is/Fq9WgbXXSsy8YeMrKwFekGB7AKHIK4qgNnszzCyJnqa6h+kC7ooTZVzS5cB6DywO/pahRKBnM
nXGlONKarsQIO1Ht1LyjJfCK/CLkfSb2FWGVPuONwts047BtIRKt3Ukk9JGJ2TTJlGmhFS8FJUkC
Lb9+g7l9KyJWoOAhMoWUJrxfpGsOquN6eH1tMuBO1NkfYEPcWl+Xk1709/gkhlhPM76xbn4x+qFX
guQU4PHNP66vi2jagibbDlJ2kVCbw0Gn+j3YmUgiyywTuRS8k+SCDaQQ2PlkX0dlZqoAkL/0qqos
7d/merf7cPmtlvJLP4hXJn2Mcb5t1UH4cvoGj2q71kCFefBuB8LmfNFPfvmqyU8J229HW+2oIYYE
WW4TNUunFWDGzfTCgbsI9P3GFY23pfvOs4RR6MWN0vdN8/1tfYO/mJ5uUk9FJIS1Bx1x1Q8MkSLi
dJgY2mtU08+49sunTpg85g9qqzSIB6sHgRE4s4DfIy4ipAyC96x6zaVyAurXkMo2N3RsRqvhBVis
LGoSxV0gcJVUIWZjfuOIVI1JxIZBMSjKYG0xzGf8SvSmiq0miBOVN2jdG1UytpapenIuBQx6Bgvz
nOcC4Rn8I2bwYZ/WAP97e5NHvsUjG8G9bJCWMnt1q2ybuon91iMAbdJQ4oZSojPPeSxXN5NZorZl
jIixWbFptP0362/NK+xM1D/g5qTUJVFThI9Tl8o7JORQOJUaJYrcZQgGDR8S8xCqlqbvhKtrraJC
W2YMgyk1uoiHxDSEP5wuFrMNDTIh7t72a1ypaUgqM9FBKs1zTLVj4s0gViXAElckZCk66hbAb1+A
uRnTkDeLghlWSNhWQKol4UAcBncmbr/c2nS1Vh1z23jUf1Di0ujH/7fV3Yxepd9b5hRoUFbbCTUK
nvIayrWdvQnl2pb6fFiphRR6jNiTxJSEgbCiBGWwWyynzRreFRopXZvRd9urOhI69hsrZCBP2lET
OoevqCyEBLL33us+VoDH/E5+ZWfH47S0IRi5gglsuqRpNevgkNm4E8MkBIAItgZe87FW+DQmPANm
cNlfLY6aK4pio0K5Dfnv9ayl5MfkstAN6eECFgsTbtOUQYilkTXkJyyo+zEhobS0A6knv4jhMLXY
oLM41VgtYvHwGvDITcB7HCK19A3kIkc/k6znN++JfRaAFfcvEsZdZHMrGkelbsxPuA89lDA/dKWK
GNbY2Pymu07/t9Fbb5ign2qRBxa6x+O5D/IlmNG4WlsXgtU8Cc4CcajRLuH4WO2TlF3WIhir0MNs
09HH+oIZpQGWrYToYLkpp2J7HYZwYzvcXS8PRbMibEqEHVBdTgQ+V+Q7SLdvnrEQkDFN1Vly2VPV
dGvzLar3oBKt4ZpvaVilJNZPS5D4za/7FdkUvJVXZ1SU0ynwqU2pkH0c2Pb5ZIGxztlI3JFSavOa
vAt8bpp7wZTz6fkXwURclYMh9Kuc1OnNNR4mZseWi0iASpg8rFXpwdfLucG2ZT/kBGzcwo370SZ+
PbM2gjrzrDNOBB4c7HCWJGeqAbJl7SK37YtDa6o+KS7s7AWReDUnWcW0+q+6ra0abNk7twNfvD1R
NDSnny4q9kiXphScCiyMDBusfDVI0miIytJ4W4l8YJOzOvo+Ke3fkz71edV9zGst1Xrvt9fq9KKb
AhPZY9guAZf+jI+TBRzSC8WkkvWQqqnmTPbicnoaH8uVv/OksPZ966osrbDnqVTDR3yqbkNbNU3C
zRXuXt3c04T2C4qZlpyZtvmSUzPMBIfO7SgY8M06lrLr0mafX09hYsQHicV9QSEUhyakagTXFX0e
4L8csX0SifhCyWE6XU5QaIPzGjiEjhcJE9ZkwMCVYbYtD1nbOsRBNH778JbTapvwfqCzS10bL/jL
CTpXD8ILBSQNLp17m8Yf1TV5+3q9dgX8GKAbxkd5mz1g+PdtW+FB4PR9Bs69GU/AtdKIvWBYT/j+
r9/7o3J5h7TbRb5WzEdrk3TYnRef8x2ky68/evCA/6VP+d/1zY0H/7XxcGv90ebmxubDzf9a33iw
ufXNf0Xrn7MTqz5LJBJH0X/N83xx1X3X/f5v+gHQOHQ6tlw8vmO+/rJMR+7bHLnI7utiUihEOXtp
8GOv9x4o5SK/tj3E8rbmtCs2dzuE6jZfjybFx8e/P7Hffiqf6v4HjveX3P9bG5ubW5X9/83t/v8i
n6+/0iqr42RGKiU83a23d9bWvmLYfYF6V88mC5uKXAIb5xIhLIt5nBWMnM8V6BU+NnWJUW1ubJkR
45DYVrS70d2KmqgtO6fpBxK9Kyc7zZfHk/gkic7jyZIDT5NC62YUEunylbHSAH2e2kSnVRDmy+Mc
B7WWGoBd2oKPFsVSwlheJot7BTe1m43mlzNnAvvLwWHb5npKjuI8h90VI2ZHAiKyDjssNidjbgOc
Lh0liMWHF4Y7a+XkZbYsULJARWRr+TIBNNEO/KEFyU3cVj40xRa4TAzGPwNG7uTSpZpxDzxRuYsn
+ekfOWCCI3pkyZrjfMS1coGzQXNRwMHle0TYjrzgZe/patyTjnCeJFj384QIhD2jPLx5opZwM9/D
eX5RcCzrf+9srf33zgOkHp4k89mcVHxui4uXxJf0wJJWv1MsLhFemg7nGA2rmgih9cY+S0a8sKQM
cwNeg0anBRm5yWR8lagZAxtrxhmRJI6ylY/hSgzhNFJdVCKuVEjRBvsxOTVaikwsBvQxTKvZyTIt
Th1qD7ekyD281k9P6b/J2g/pPDnO33U5udKqSCgElkmV9Oj7HNEQh4cvOxxUOLb7jFaANDKhWAxu
MOQ7BxGXX2gRDSZFImMPJ51b8JdJgqjVnSYukQ5KD6bJiCGKAPUlZIq8RqnxZMnn66/NfmDEZR6h
NNvcRfSCuU9Ob0mCsSnXh3sv2PUgdA3b8mk6HicKUx4bKnerTPtftuDT51Hz9Q9Poz9+++CPLZu0
MZAp1nITyLUcJKNT/dqHKXLASTJTxDkI3+HmUkn9xOjsqMUSTlQ70WSQ2XIyYUVmEF8UncmoMy8G
PkdyewA39CejPm4Y0bTm0XGCJIIk9CwOZL00HMAkinN5b2w/bm7wFFObH8zz85SUzoF4exgmnEss
jZPjGMB7M72BmZIXn4BIKWE4HFsur2w7CKiWxLnPqHO0y8WRWUTPD37cjYolw0aDl6A7sRR/R1uS
xo01UCollU4HY4IhtD+OtyOqR1zl43EKo1GPmxoSgzSzA2g8xsRmUDnD/cQ4tExpgzUZtSjlXuOd
ak0X/s4lyGCYQr98q9aI5voEpiVDike61GK214gxKX6ZLYzHjr7tZON5TlueU8k74KrpRKB5ZWmU
DIpLzurNYjaFSU9JyC2ip6/AZpoyM/e4SS5ARmQ6stnw3BRSvun9C9rBI1dqndXx43l8Ag1bnIV7
z35EbM2E66cUmu7Ni8DtCKqTFvzg4T194SDOZSEWoFaxvwhTZqbv0p6EXNwJRi2AARwTV3BTiDlO
C1beLRABlPoOwwwy/TGmuSyi3Ugoxk0rBb4klDSNJwhMhXWMSA9k10kzzDRNJlL3qttXUyokd0w7
64VoMzr+Qti4jVJHSLGzYMUG9bCp1NIqNdLmumrCOFHiCEk8TDQS+cm7bjbJLyX9XSu8UQ9l4pac
t+/KkzHjWpvFWTKRUljN42SBrWfC7c2dvF7P9g6FuPjAHkSAeZ87RzSLEOiZCCwqPUhZuIiNspAq
bCuTPD9bzrzFDWQTejQpJCHgsnvnDjvhEIIGQ1ivtzMnbY4vCnsDNg97Gnpj7Kc5qW/PzVl6mJ5w
nn/yF5yRRkN7SofjX3TH1lybk/pW1/zu6PRVPk7CH2dnKUOV0J/vnzoZ7hm0xYN5ek5//5hc8ld5
0R6xjXb0U5a+Q+hd6VViuJPT6imvXTuSf7/H9kUrz9KTFDz2EmNLxods625Hr0mkx/sPYQm0g5Im
uFE7FYcjwHy1o5/jbFGYIbfvAFgZZs1X6kwdCR/nZE6DIJFdGknayzyYxqAdIqDpLAfMT6vL6vRx
Zk6DPp/Ced8cBU0/bhq5YHai+b5eb66oxHyCeI91TYP6U9Ol3JLERZtgko5SCQ+Zg6AhIvCJgE5z
jEGeNTVV1sYleALHHbEaH9Od3WgA34cea/q+NtjnWOqCeQ5To1jA2ShPS+A5ThCjCxQCTiEBD5fg
Osk8M4IPH05tRXUwt3Fo4B0pd3iWSBEv+HCkPrpfee7rN0g8PE+az4DjDCMFZ5E9zWck0hygzFk8
2f2lHe3+QtoQlibJltPoaILFx5QckKinK4LX7WMIEjsu6s1mN3od8zEcc0lAoB0imXkMSMN4Ms0L
Lh7ho5jw+HVwsE7jiC2MNIWgu+4mv0HzjuUA0J/jaIqTili3xt0xVRJTQWRKkRwvJ6Z6hUrWNJ7z
lPgPsz09NHNqpFBXNylo0hANeWMTuFDt1YP1bt2SW5XCeAMWDvBWVl1qikaDWUpbYtynV24+fDQg
pkbEwmfh2ilNT2ZSkllUj23OzlnKFSglQIy6AGN0fI7ahOydUC+UlkfSqBpaW27K8nxfcwzJbU47
syPJOQF/ZVkGNPbXeXzJjTVYb8aGTWgZk6DNP5DomTWYZD3sljNQLNdsQOZFwbyIm/oL1Dl6vHDl
VhGcqUfbz8nw4McX/jyYcRFh0vaNYJqQ/cMoYXiLrRjKPkTVGVjrtRqv31+WOiARrEnSNrGWvm7+
Qc9sa9mnskeVynn/sTKvYjOLzGbrc1u8EizFGPXVEPkwOY3PU1q5FnEOTjTsdlsDj/ZNrqSv3xCV
mjhNiH3aSac0hFt0YGOxzkkslRFGLxggRnkShB/rd+X6unTGJhmwBsao81EntgwTWnjFFZCcL7SC
fJ0Ugq/dFHY648ks67OFbZRPioH443ZeHuxFnB4iEdgkzIzPsSYA2iAZch5fROYZKRDKAJY4eUwd
xYH6o043Q9cCjLlrG90Nz7swaEHFll3ApXjocsCoWwxPBEGi3DNBp3U0JfVQnR3I5DHa9WQtxDEn
YwERDsSHoSk0Q+yQo2okq9FAEUG67ExINpz4RRu9+SyvSA+18Fgj5Vkb0HLIMf5S1otz8ZqKZYDz
FsnHNlkTzXmqpPGBlsQzGilJYmVZTulO27Ky8b0iKDcplWwSqU1U2EBJ2LZYZKS1+ZmIkVtRVZ93
1rlIYIGKnRbX6dW0Dmk21lV6TssuMnpJPg9Ecw0XS3xlUfC/wcFleZYzmPmK3s1F8bIsbxNYS3K/
fx/xvjlci1YgCqwA4pILDo6eyX15o8EvpvSLY2H2lpA52IRIf3OGiaxyR4ncbHPuLg5E80VQgyK8
SppT96ZfoQdNI2qp9DbPMS2HGn4fimSrz1RwhvTnFdX7TBTo6BhuUUEnsy0OjcwcTHINPhQ93Q2n
DpUggwvVhxSggJ69CiziqtKDV9WrNZ+GWg2wDmA+AhzzPvkoxqVjjfy+gnDBpP5e27ZHq4/DjXmh
4ennacF7SoHCw83ZqDR6DZqFh4Cs1Aws6zd37xWMmW31gEPZnsn4QGdfCf2tq0nkNoQ3r6ZijGnn
2e4POz+9POr/Zfc1Sl95Ia2mUqy3g3o9Kx7yclG/TDtm6/VoKjc2396gma1rm9l6W6kgq+RqobNl
9/V6er3PcKWGIM3wi6b5o5Qk+ek74sa7gG4sScUgHiK2jhE2uK43nT0lu2eba6zTIYMDapEI2KTk
HDMhg9S4RCBMtHqQLpazFh/ART6JF74FI83sQ0r0XPCHjsz5fMDWYJNvNWWQugZu553SaAvbFtkX
vLvEuhtXWG6DY5yYus/DKtxV2SrzVM17DfT570JdP9DJn7QtJe+iGM8Tq6RxqbzyGed5l6wd2CoE
1gzLGmypAnWo05t3pKaihrHNGk8SW9FqLJpSvnql5NC15Gk746F039QG4FG5m2zfhuCMNWb/oHm7
ZUsrxJGbfshluR/WYt7rnc4Q473z8mX/8KeDg/3XR7vP6K8XNlbe5JJevXtlHOYPrQZDvWqqeYm6
zpvIoyWT7y8RcwuQqyTuw/3HKozuPzU+y8JgMxB/5VqZTN2ejqT26nnUFEbAyR0szQRqWp1u1pJA
KeYrImtB99faD0vaf9gTJbbD06JfetEnbICbiUgrJRZPIqFGIJAEbXlHh3YuOL66Yk/Ml0WzlOwt
WNxEKQhzdtPaN9PqSo4f8PvMgKL36AACmGvay0yEdh/TqK+sYBLatBesBQ0osPv1epUikHyfZu43
L5Ih7JV8jY+hvqKHv97fPzo0GSWmHJvXSu30cK/Rlj8HRVOo5MYDBGmreBzWZJejxhZlF14amli/
U8nBCLccOR5YXe0d9Rggvpn0yfVyrlkAOVv9h+0+b5bxxWtH7X6WrBqewaZfgZ6rz1vID3qh5k77
pr7W2zsS6hyVyczsm15ktgnbseAzq7F383lQ2wQtirhubMVL9NMO4S50Ysc7AQ5h66CUV6r/xN0I
0MYE2lsKioEMWL3bE7PMy2FGY7QeY0cvtZqPiplNMQvwYPjnjBbeGt6VZXvncp1voPb8NVSgp+d2
JNyk6YaPPHiSBcvQa+aBbTaadcEKKupOtRd0BnEYJ4zXHuOoRSuFthH0udf7M5Jc4klVu2iYItze
uWADI6YGDtGzbrMdsHJg8jR63fIlfUc+C8jW/cL4IFaSEIkwRXxSXTx08hqiGhegpHr3SGWxV3qI
Vq54WTC4bmDeaEoJHTSG8Ar1PLxw98YeEftiPXukqkI/npzkc2IvU6/h1uqV2fq/ujK1A/uXX5nC
6L99w3zZZVc0eUksRF7Jo3fVlKzqZXhKX9vl0u22m6Z/3pGOYQhbRNy+DwNkTiQ/xZLu7PXeE4Wg
/FV0yA9+DPXZ07g4ZZVBfg1S0uW37nJG70r4hd5hLVhCegsDyaf/m5QhhQQE2CadOcwjxunyy6MA
ysb+/GvwTMogGroo4pGAuMAqN+AzINr3PVNHUUntEEEkNCtyvVypmuujZ0qpvmpuRlXrr+bs4IOy
cUxVNpQmeYfoNE2MOckXKavnxizD9j6BN2P/ht9QKPOzhV3gSkybJKMJboUgVImGWyCf2G8GGbHL
k1P7yuN0smAI1seiFZlpsz4QtVWLsysO2nJILHABqdU416SLqOkCmxQ4DK+JnBZXmdavMK8VEbIr
4+nLeFYmR5VIhJfHeLX79NAIaTAJikfzBIA+hrRXp59MHzf3uaygH0kkq5DQp7R85dCFicM/27e+
NNTMNjI1tcK3lMFlnplwrzhDsj1UVot5EEdqRlXjQZMU2Hg6ZA2W72cjit/a4GoT3EDdQfp9zdo3
pmnBglSre8NVucag+Nk29OrJ3rx+sjc/gcyuMbT+zgPyTHN9QZwo+icx7ZUT4MZzDh7x3T4v+lkN
RBFzqPlU7JuhhVL8gT3niFLPHCe/sjNMcFQ1dlKgNQJ8Ii6wrYZItq6D8iTk1Ta6Nsrn8yWHsGr8
ltIsorsWCLRN5p0SMEeWLBAX1zmZpER6nTkg1ZncuTCQBGY57AQJ34OjE+7EeV7COqJOqhvH6LcC
mPHu2W47Wn+38wz//Z7/3v3hrUnMlyLENQgPrnYX3fGx0brpQppF86x37LDjjDvQZdwXy1Vftnbf
WSXLa8rxctm4s8g7iWb8SXCgxdkp23wl2oFDBNNMgq09pwwWPJx+D2AFgIvzHBA/xCCs+yY8/liV
ZMwZRwKp4gRZi3Vw7LmwARvrcYaqTPmxrZvsnJDIccR1v8+n8VgiOQVpOjwJ2T/ObvM0G02W42Qc
koTBQa3s+EA65O1/zZWaM+JteAezjyspzpOi6+hN+/rpJ7FrRvCwTEM3OOfefsmcx9uP+1Tzv5D6
93kTwK7J/3qwvvnQ5n89Wv8G+V8PHjy8zf/6Eh8JANdq1CIiC349+7X/56cXT9uSeMVZR2tbGlAl
vM4GJEXNxukWHU1eWL7EJ8aRQZCzDkyXMWa9ktw0SbgdvLlz9PSgA/caouckowPpFcgy7SIJQ3k9
B+QVKkWOU2iCEEaLdLHUIDmuueeSlpCKodlI8YIb70YoD6WBLhKuu1RkgZ4dSSe6f/9nBeKwgWKM
p36ZL+/f75ngOkyVl5DEuSQcXUT7KcsG3FZk8nkWEuqvCmAh04kpNIkSqBE29woPSvaUYpKjIVmN
Doqb4nh0OVjeMWYyq6ohQhenOQdwml4hR6pw2VEmIqKDmHNMCAa3hld2trwxllKntDFOXHOHbcyB
W+E88rKg1iHA/ew0Pn2217FBV0U+WYqD9BViZfHu5mFLX8GIfcK03l3iOY3uQoKbJaiOIWeOwgRu
AcQxDsYy7QhAKoiSaG4NNCdEI2l8ii9IYlS64Ey1n54drPEyz2IuK6GRcV1t7Ui9uBpOGSUppwfF
qtHjcS0cn6vzUbadSZRmSqbBmM5hsvxMOAZ9T2mE/mo0EfqbwdYEhG8ihnTCNa456DlL/LY4Co/R
ZTRQEZ2g92mNJc+57Zu3ARmOWHdpSGIAxwmyfKQBKeGIyIEWVwy6hFzsD1NJjoFHVPnWxuIszGns
cEwx9YiDxlcspOogjqh+UDED0imKtl468oJMH+4hzne7f58lWpTwRJOaCeoQ8O1Ee3h9rKjE1YoC
iPZZcEgvBzRGsSVRZKJyd7SAgMZtJ8w9IORSkx3oKqANvl2x/sUXY6jqh5jISOtN5AGgj7A+LVao
DMGgxiuAD4I4zGQb3mWTwBxTZ2h1ibMfR/9zsPP0R6mCmWRsK8KwRpLT5o/u+ZbZiFKOgDkzB9of
R8WI9AOZba6NxMBcYMpLpIiR/oCI6WY+t5Tgo8rYvDMpglB4waaW+bTakaLHSMYoRmXYmVSd1Lrv
mkAlu0lKFWCUE62RESRmIPIdQN6ciqWN0TuWGUxa8zPmtDLrtJc7wxhxIUauhb3LSxeVexlvhZmF
tjZBIVOJxJ/kF2to2aiaswQRe2rYS4WA7Vo3wIktWzWNpWc2CfciGRIhJg30Z0bbV/QcR+KOuE9j
5JrRQwsTkMkrAK5/kdDMEicCg+loDhwre1pl1Eb4mlQlIfAZqZl+zhHjvB1yYYud8Xj+uDYbyV4T
kOxnmmSuaUp8aHq2eJPr8z8knIaqIK74XmXNDtIG3gchDjTI/8H1sIXdbMxMLMwAsjfXNO7VpHjP
FTYgR+y+oxb4289AQqOv4d08K+89fL+2q5gR3ikzonXtdEJW4ieKoq5aJWTZRdsEBYTfxC9i8Dh2
aCMeSKVLM+7wEocAvBiLc1Y0RtqFu3tHrmx6u1JIXVKiUOSEjuydvWeHz3d+3DUV0HqRWWRSg82f
ApsjCOjfkhKIgBorac6TE8wV/KgsIdm99uKZZgxvbDxoubxUDzmYV/SOhbTiXEkjd4oEeU+TI9hS
UcrNx24LttfzrTshwJqPR+VbhkYTyFrwQXd1HtDz/vMtdecAihSC3mMtMkUEhszmI9M5Exph07U4
MQabc2u9oyDOA5Qp5Uq0SiMDZmkmfp9bPkuSWSfmVEIa+DFSfly9LT6K4CowMFcck7S1zjW5zIHC
Yd6cyLa4gN0jns0kKJ/bFwRXwaRjmSB2JRk7nI3vsUaeSV4ENtkYozLPT8yh5GhHyhblqDpHfZR8
sEuZIpNKwP1sLBiaisbdcBDDJjd1JNzOGOZI+PVm4uDF3p/5ZJN8ioxTOLWEY0Yv5XtVrIEEo/On
LhMn09J7jPGIzwxiuGluFxzcs//j7u5Bf+fli7/s9l/sHdE22Xl5Lf1vrOsG+B74VIUnPTm5PrLV
Ybwq55INUhSn45bLIEI3ge93QSL1iYlV8w+cQaezAE4AkQ+yqotIk3yJ9NIs5TRgnm8UvBP1xlKS
KClci8ZSgOTd8TEliuFIwOLjLKyNbLU++sILANo1QLVaVxtYYml8kuWQg2RWfzo4PHq9u/Oq/3R/
b2/36dGNuQrPKnyrWNw+L2nf8gJjh2Mvq54Zpb1YKrMidvv6W71t68KDvddyCM95PGmyjW4VnbTc
wzZkODX0YHMwGdtVlgWKhdaRGpOM11E0icGbXu9tb30QAhW8ODh/0LF5hLHsM7r4iC+u7e0cPXpA
MsMQeepqFkc57ssMqSuM3zx49KB3fPzHYa+39kfO22MJDCCuqOqXsugmngNNbzM5HW47yz42lmGA
PpKmoS30om63S2RI/IZEmTkUZNv4MYmpk8uGK8+uKVgMssxylugZLMT9EKSn2HFL5mIqST7efAFs
1/AZTk3hqExc7eOuPt9l3DqJygzNugg5I1CY6AIJDDJXTbxtsyHr0+iynNts2WJEp6R2go+Nzbgb
Ld8gv3/WNK/ncHn/uzPtrkqiuC6BouFNCVOXxqny9AiEouRStCuJFG6KwRRq8ifKZKb0VUjuhFYw
cAzKh4cMEydKSRM0A9XZXWfQ5PWbTvCfqvFYGmWp8YJO9FTwMhMySLcI0LLAI/ciqcLjEmbZ7OE2
LysPys5x4HWjPcWHKRkKPJOAaepqo4CP/HBFHp3ptQqGmIOw0/xjllYvwpA0O53HCBU01b3cj9fF
HFfnMwCD8+ezZiZxXc6rT+xXOR62Bobg6hBZNMJhsjVProqc/UzF5oRiZN4cqKlF2mvmM2TkVUjz
+tp9qUr2fj5BKPPrGeqmtnkXb+u6CxalUzINlfVDKhgji9ZkTBjRQaVvTqo1bgd7nHU6yei0I6dx
5xiHD5GsaVwpV9K35AQZShKNKSCrYTZl9dAIG5CE/MpHmuIJRcO8w3YQKdJPn3di4o8iBnbD81/9
d6yZwp8Hiy5pay6RwsgUMlv+pghCSFQvWBEuErymmmJU34KLz4ITx/WxPC2o/yURWs3gPWF9KvZI
f0hqKrNlIg92vAxSzofxAo9cyfZeRKeFq9hWnkeTjFJRzIUmLXF6I2qV5khQBSoynX30SsHPErHp
mDlLoaldd/jrmMyFLqlqBmijHxJD8M1/ZciErdGkVBZAwF/6AEbQbeg95y2blL1034G+7MfPX1Ny
T7DPxGFS5BNSft5/JCWr8kJ/Memg8JmI3Jul/hi9WgfV+gYyHP8ELRUANQJLmh3n1EfDOkAQ5kSV
59TU57ocNGr6U63A3pT7IEK31Qy3varWQanuoEcslgg4F6RcZ8GbJfn9rsyRf0+ZJ+uN5rJ3t6kk
PosvMq3OwIjxoainuTxGEtQyFh5hZsHIE2sH85a6HaGj9F/bC5mH61NzaxfKGByYL7/HXH/EewHW
/z7pff2xUZLsvHRYvySJPQprhiQiN21kN7aes7S1gw3bc8Y/vr5iM+qPkIikNi7Prjkno7tlY9n1
x68xJDEytaMcLYgRzD/oxNtuuMfVtgCclU+XTM5c4JA9DlI/Z3RuqmF0EbXTH6YeNZvzbwfQIRK9
3GEoT2cO0zRGYb4n83h2einomKF/xrQEg3M7mqdsetf7pFybeFGMQY7lAjXJ+xpqbNMp/eLHUrGT
JL9UirRHPgy99cuyNzXmGt0sLOAd9wrTHiQFHFSsoyCuhW5uGCgdWPHErIJbQJpiXtI74AcTSBJt
zMlBDSchZPkFTbWrJOmtm5DoaeFigNg+2zR0hJddmKKUKDjtqiPftQ+T9MUGWpz5Us6yVVpKWxxT
aOiUUVNslcySvVYlBjXNNCsm2zZTT5frULH5S6tnem3b9/tHgvyufbVpX56BWYVLrcgZtKftABZH
s3lsTiWW/eDwR6n5CCvXyamusF1aRdsxTfjOOjXsJVpsHU5MlGNKEU8+g7bFhqiFNQKqNdGt9+LU
s2ylmYKOqkGOadUXIpsG8QPtwMEO6BRtC1PQGSYxazFMZAbApOVoyVQd6J+hxsu2o6Cupjgg3l2y
Rj0iuhtOvlCVm9O9fOHymUk4mMfG+dcrTyWCuhXmRBjClXOLyUsEWqjwQStzNcxqye/oWaLVCFBJ
xDQllkeTPK2IVSdzmEHZh4tEsOh4iTwLG7l+gbRXj1kIFiWDwEDmnkc7uzvPpOcSL3++YT2LcNDD
Ft217O8HHEjSDSxerOiOQbVxqRM/S2eJ4nwK+2M4W9OO8aTiDVxxi/GBmstMbeA1Lu2WK5aKFTAt
KWdEOIYiSHGpCmyHjCHZUzaSuLjMbngCyPEnJZHcd1scyZ2OXVsYyTxPytt2pZBTmPbh14CL7kcb
65sP/BLRoZBluaN9L7rFbEUYCrVZla/4kD3GQ9vReo28MaTnz67CESlzUXrLm243e1t9lXuOn9FN
1SJx2Zfj9s96ve+ajFcqR7ukVTVteWM3g/Bg/H5zKAZFy5orc1gzWWxxztgemLUrvxoUEJ7S8OeP
n3FBPBL81HW54dwbDyqpt1K6bDlr82J4icFNgw3w280zwmtrzDPyg2eeCSxdX8484xOdSUeus1yE
aeTckJ9ZzRe89Oqgqc9hnQjzwq11InjPl7ROBPNhrBNhJwXQgHt2pZUiaOqzWClENa0zGYjWyz8b
o7c3ME9ZdeZypdSgl23/Fa2b6OHqBFqlh4caOKqKsSG3YjeQy1eo6oxaJlqTomEZ3SlU00vciblf
ytwvrUbY13A+j+t9mmZeHZzea4dm7ryZDu+pfDJgMwMr1XBAH/BIR1U+fxWyVrDGY2AllBa55wVI
iCNohdJuPoL2Vf0tPBSqB0yd0cLRZ9bEfzyLBP2pk3u9aaJ+XMYq8amWCJ1uPVDKRgm/y2KvpL96
xnX81EFUX2dO4BGo50PsD9cfICuMAIpRsFrfYyuB7CW2E1TnlAZM/y/SadFiYtIvHm4EQ4oJ2JtM
UFsqphqpFnYIrRtn6sUxzDdvtoWNxDNHe53lONRsy7FJ3mnD2muO3JtP1XP9N7XKVtbgNGp+mH+I
5kiJgcjo3arJXflci0864L+vTL/CJMx0zHnC0HAlThTxKh1JbetMkuwEAZRsTdF8fAMhFSTKaa0D
z+3Xo4ZCjPdxzjGG8WKBNB4TkSohPl5THOOnodYuiDABYrYoNxcAvkanx1z09tgFrB6HWXY2yHVt
y4SSdKP/ljrdxOldwKZLngpoKMh2Y1Asa2AQuq6EtoVmhmA5Q4qeMR3PQvd5v1Ul4wpF1lt8aH2D
sDtfQQ80c86ims/LGXc/c9COk+UQK+ti0SyAKoxfvG+k0reUPcHe8tuK/bhXsITowbfOFOeC1+AV
aCFsIp1oBdW234yF/TRO5iqN3XTdjL2n4LJ8LlbR10ErNiT7UFcJpWZOu8kMqApz0jJIJL/KohY2
X2tOMz0p22FcR1RPrH972a8kHJw1bo8VrQpr8oJDXaFkPeau5EQiF/dr5GIbNudbn4leTC1II7e8
l38/RvEx4HDfr4y8+hMLzmXLs47TGR70grU8eBPRDWsy/962h39Xvdmfwd9Jcf79jRYeXfxftfx8
gvXhOPPODEhzy0cPdKReVPzhJSlO0yP+m6tQu60+1lDHPh/CTe+hn/Ze/LW/e7CPYij2dpZRxh+i
MXC2OC6yXkpZb91m4P4nfcL836cocEWH4XTyOd9xTf3XzQdb31TrP97m/36RzxuEzZIW8fYOkAKJ
TTcCimjcMe4W+mW9u9Fdb9xJxM+CK5vrmxuNOwB5gieNLuxQc6dJZxP3jZNiNE9n5l5U/gOXQWYA
Z/PaADGXf2yKP5Icu8xQZMlYFRt37rwx4VujNCne3rERZAgE3gZKKPxz9J5ud83/rUEsnvky3+SN
ZqPRdsXKSI1szBedKSnSaWdxivOJfm5kCXIMGmneWS7SCf6cxqgghr/AbPEvTsvGW3rL11HDIt82
4LcxEErsbr6+HJv6jLhojcCESWk8W5KP3uAX5XOl8qRk672iTiSPXnj5tlI+TTM2wmp08E5+7WUJ
GvCmtQD9GBg30BpoMXsmpw5o0Q14MhuoRUdqndRYgbZhS9N10bZBWL6qwJo6ytDcPb/Emmbb8QMt
r76Jpv1S80EFOPR3Zcm3IEzW1GjIbdk4nc7uHQ0qLNHNendzi0aqYV4dj4RYwy8TlcyLRxkgmQVT
FwMDMekwgXbs+/CORw19f2eWTDkgEvvNXTwjOkUIqpDyHYGp7RiIW21BxBW9BcNjAB3zXYxiurMb
dxCjqF9o954m7+TLA3onPM12owVz8ai8izA2DEnCNCv3b2x8wtwR+dAm6/DsYMJk7PwXphWvAVs4
74SsYT46Sczrtho33P2wWPCiEIXLbkfz/2z2/Lt/wvOfYfjWPvc7cMh/8/Dhyvrv+FvO/62H32zQ
fRtbDzc2/yt6+Lk7Uvf5Dz//69Y/Y8yyPnQ5xu/5rWAwV8t/G1uPHpblv282t7Zu5b8v8UH29w9L
zvW3+F6gAnviV+KaBp1OlneIQAYcvdJzqCRiU2TZjitiStqkhtJANkhscWEkpnvJtIAT5OgtyZMn
wYPO+NlkyRXYOF5QM2isBwrCzpLBKhAQ5oUioTkOI+KWFMHOpkF6FlU2sRswfrychVOBf7HlilTE
MGVUTWa9TRv2JqOIjzkYDNnaAgzCqQ5SAdSkb/M26/WCZA2o9thwpUIZrZul1Nemz//6BHUvPvvG
Oek6qPcuL6XtBUGYjHMdrck2168wpVvHGftCAViXmwAKNo14Lm7n4LoypryxsfkNp39t9NYbavRR
I4dvY47Fa25DvSU+BVebrdLt13trV5i+xBHHAdb9K+LKS68zn5s5ic276qx0D9b/+Ojt4+rt1d6a
j1hJ2TxbZ6db8ZSat9Zb0YeK86RqOPWeyK7wR5sPmNEQornpC1vzrnkIn2EX+7QfF6M07ZNSlcxH
CJVZ4bA2n49X/grfDiZntX2xzqmz6rPKSX6z/tT/Ur1acrm3ygZQcwW0H/iyZUsav9/ttpTPp21L
1OstUcyw8Wz36f7fosMXR7vR693Dg/29w92/Z2ZSHn/icn39xrBpRgC1qxdgFZksCU6wTQSlFmd3
37gXtPQGHUVBuWH9WVelhkf7ffbRLsNHKjRkHiu7/D4HCXkZFM5jdxOCGtMh3yzdX5OuhWglG9ce
5q/ynZq/6nUDLsaC01b9ShAmrMOb4/obzez1wtmtv9lPhx02DMbUaQ44pSH8/fNL2G1mk8RDmnZ9
QhVESVRcW4u+63S8dAuBvgWV9biGEclDa2fJpQo8Nb4Q2SJeSKQ3ga1wE4uIUUySZNYsATlMSZ5L
AeWw3qqSjZL15yAb05SlDxd2f2PiKd3fqvZUiacumVw4lp9MXulS/ZIHmUvXkh2nMjUArpuMO2mm
MmyHQREVlaFR/yQyEPunJBagKlWDJfsOAMo7Uga2m7yLp4auPjdhlhLMQ3DcoN5n+FNNhU+Dn23v
Eb5HG3G+9J6s1KZzDa8ic03M9pb6M5E5DixSUPoaDVgS2suhAhWyWR00ENKweUVwWEmsFeOCikkW
S37FPqoTRB898GKyMi8Eog605SF8raYnoRS6eiAG3sEFOuB3sK1jjZ6ZTS4bFbenHbmDLrYCHfD3
OaYs2v/L7uvo4OXOiz1WiREeeMXBy9qmF5ztH659Vk/7DHodHMZyCNizl4G3HbAVa+VhutuUtwxR
7YVi/pAaK6ChohubZkhF7oSwhR5Q6QpksZZ57/7ey78J9zfNAbSJk/ssNFRmkdXZ7M/dZQdON4J/
AUk1mtvDaXQuU+VWtvj3li0sFBUuX+Tz8dUCxa2AcCsgfIKAEEcny6RglM0ryOtWLPgCYoHRY2vF
AyClXOZLl/7xp0Z9R6+UCegA4yIgX1wyKMHALnIJfzUZAGIPM70LwobFduUJDlk7Wm9HDXkfvWp3
/4c2SjD1ovcIl2xHzlRUF2v8/qPESRfJQhI/ixx1YSW0+3epjVDn//lsjh/9XO3/efjwm4ePSv6/
h4++eXDr//kSn5X+H5QjUzqwGPfAxusUXIpQCv+ZH0juZD+HBxmhv5jYHgZ+9n/mHGbNqa44jQSn
H/Dy4+V0ehk1/jqPEZMyREZ4A/w3Nyln8NSUPUWxX5obTbGbhyErrRcIp0lkYWHjucS2o4cSgmPK
F3ElGalCYAFfEy2QMDo1gNzYPrLjRdr6Db6bGpCx9yE+WdvU6z04GxXfCvTYb0Ym/tKOH/P1aMI+
IC5lPDnuC3WJgbm5ApatbvzejwZxzrdhglrpYOHIkF7vhOu70vHFsOHI1HJv5sPJBsFhK4hAFwgs
b8uCnXlHX0q0409OoO2OXXlo/96z5FJvrQ5FTjuubIycW9Ii0znQl1Kuwtj3S7p//kKQZhDlcrwc
H86viK4tDIkivZXCkHSxWhhSWtTH7bvbZnraeKpV44+4dRG6z62LkD/AIMSxwOlp7OnrwNVnyy7I
qTaKSb5LJpPrmrJ6rebE0BlxwdgbzfOiG5wNXp3Cus+t5/KTfvntnksGXJ1z6dPBIl/Ek4HLdUPB
Aqn5gkINo7bUcxYclRnb0rKoiWNdkF5Shy8J8Mh3iHfh9omFtoBsdYz6pygWx4QFiMloAnqJRqfL
7EwQqOiIWSLsFFhYKkUh9helCeVaAQk0zTi4dc7RtfwOVOT14lwZql5UaDb9SdFXMbU1TM0Qxsgi
hpBLNxoA0J9rbrNg4NMe4NZRuA+QswKs1POgxjuMyU1nPcta0S/LZAntCLiAGq07g/y0iAbQ6jd6
vVc7f+1/v//sb/3v/3a0ezjg5km4IoGLZhyjsGZCYMMXbWshvDjNURnSQNDLKxKHAB+AgnGW4yJG
NSJ+A10S9CI0GjFSUIcO5xlDhydAUXABy93y8cETbc4PJpIeKj/9b3J7lnzKWcJUbgF36WXN9W73
0cOHW49kMiXpKP0QNdPo/7GbZvktyUO0aFDIa7iZOaTAoxYcxrvOrVXvpL0xSex930W8kCv4lvE5
yGpHHfMY9THNmjyQ7iTJglKG/qeGc/JDn8o7r+KZ9RzRjO8P29H1UAo34o47TAlSi8EveskaGYL8
Cle9TPoL0Pe9nETxy0FLsaU5Zh5W/YRx1eJFuT4Gm1C0OkDC+3h4yWXNMhhFgGxN3zkcHaB+UAzB
PnFcoo5Bz9TmYAeHsdJITYjliTCzkIdFXF1CS45F921a831TrSComKC1JibjkvFHCkMU7OpqQ6ub
zhaAyvdZ0TAB454kx1LwqSiWUowpEZ7DJc4KwZmzkGYLLoVU5kM8R32cSZyMG0i0TQ9+slQ85zuz
TfmCLMyT1j+PWYnlmo+j7VJXRdOo6a+qIJUWJMlVzOr4HqpON2CLv4kHXmun5JuqnPfT5eGqHFzP
NIJZ6WY8d/0Svqz/uRnmivbAGB3v1N8ZspCmwJFKh+qUstsgsV97mIIpe7KhiEI8i0ZmRImtx4JP
eJGIMMT4pXVN+dqJZMWh+CHJTly2WCoWlh/79wlTC0LTmmKFPEsuxVTA/ljPiuTI5dbR/Bi0wZQD
/8IcGJxr47QY4agTTeR4nqBw1nzxb+2S/lXhbgzzYA2S0fugaASfA7jwti11IOg/3TRb5ESLH1u3
Tu1/L6f2NabdVZ7sGz/2WWPcmC7B2T67R1sSLu3l/0CX9hWRbrbkmyz6f1ak29Hz1/s//fm5cd19
aqTbqrg2hquG3sXXLFtXt9rtsX4bP3Zl/NjtCf37nNAB2Bw7xXNTgl4qdqTjpFvuyH/mWf6rwtFu
T/Df7wRHZUzANSTHdOypF8NFNsPXB5zaqGk8DlIzU0tlsiGjZdrRipI4PRn1ji2MLBhEE7T4OEpS
NgGiinzKpeDFCMDOIxxMpiWbq8wnY8duK+Po4POR3jcC3k7MNeo5ikTipe0U/ocG28GNKxMde9bi
pkDBtSKVbjQ+DqFxYhQROzMsxqTgmoZkpgUa00Sz0xfYrE3cjufjvVdwXBGjE5H0JCvxRWL/knJL
SRflhYE3x9ZU7B0GnPuRrvrIwa8xEeZ4M+b9157Pz0/kX+0lHC5PejWOSFuo15skfkMTkLTiBGS/
Ideu6Igjzr5jOabbxdln74S9fSlBXK6aPIobJwwalJ6LhX+STlPY1vMWL6ea0FEx45xT673TCag+
RM6As+XqLdkiHqGAFWAlI4ZqKuBzmqLYNTrI7TtvYaHeWxjHitDKf5ZKcVPxjPJ8dlcbsPo8lX07
hcbFuJyfU6eLvnSsLz3qM8wUAo/YI2pFXyl0fLR/hFrR7PSi7bmlIIv6D1txtqJX6fd0IqUnJ9Yp
kS9OI7hiD/ZfvuwbU534ZKPmBh5o8RTVem2j5ibf4RjIbxPBAwcrD+hWEP/XFsRvrWb/QjL5f7yk
fWs1+5eUuYN30QIldLaNAxmTeb0nZuJGEoFKURwSuYHr38kTJQfudTazzfV6udR06Q013e2+9WTU
mnHxpetlVZGFFpyHkRanIobgBoEIcgFMwC0Eqj6X9UohX8RZcZzMG6VeVJ2FKvlliZUhy3EU4yiJ
54hDEOWE4xze0yA/IsbqPU/hRwlz88tWYIJd2IiHv25E1HLsjp7UNw3b8SRWM/Nt2zaNQqZO5LYx
l2CDIxJ7e8kgUDmC6LWomVoZrxJgi8VydNYx081CKybHCGlEDyRJiornQ0uxWiBKQCHBaRqPgoeW
Bf6ISRBkVxg/1baKAukMEAMxGO2DVqxn7l2oeGqiRGSp7qz54aMm3sTvEOJbOFbQ3jUmhSO/lBLX
JPYiaTYhyXhZUKNZruj80GXG6VjbTwuPADkRgqYJCx4PQcUeYdKkDPP8DOWFOGcXpeA4dgWD5Ezi
MhrXIreDMP0v0gXvCtQW4Ija2P7EeJ0YEx3wM2qWRrQwa8LTG2NVTk6k3IfGybQ1iG8s1QlS4vWI
2OX7vZ6IJkD60EkX0Kvvoo1GS4MRRbljl6XWGo+5WiE/u1pSV4phG7ThIPKyvllHCcsRM7UO0r+N
FuhXGqubngDXjmzTElBhReBVQUG3AvStAH0rQN8K0LcC9L+oAF1L6L/ZyUzH5J9TQdCITdwtwk4N
BgjRRTycsGSqhbFhoTZtayKjOavVyn2RRJdxdkZtdj9t4jYrE1cCKTEd9IJ3e550JrkFxx5ACAmp
HHxEnYbsSMOCKc8WSla5DTJb5iQKJ6sVNxbWWLhnkyZjWJkXKNYnSjAbg3PjJM/Hw8ukYWyNJofV
kHjENbLampMASUs8CtQtdJerOncdjzIkYJjTdQb3UDCQmM8UksS1JvdA0Wj4C+/JVJDBRXhS1cI4
PKxR1U0v/YrZ0SDEvwfti8wnsYoQLiGXZSr50VpURT/k0ECJgrW24VjANYL/RQ5RHyHgSEeBxHic
vuMU3RMW43tRc8OroIxKYh26q8Nxt8sZ6jKVQ9OxORYLte7yPplh66P50Whp03WSjLeQ1p9HdDmH
zGOsHa7TWY4bp802T4sz6szTZ3trUjHNaCgpu1zm6ckpyYoygiEx5BmUVwZW454W1mYdFVPs51lO
5KYZQfS20XI+F7O3eXHxmDve3JTAfGqZpw1zwilCmmMk00qnSDzX1JpRguwiUr247YHWLFSuhvYH
UiecBjUgeZbe9tXAZvIgwF16zG9Hk/xFSnQXmkvAJcDgfJOEJtoLFS+c9JqLDdCwdl8cPd99rZq2
0p5kQOnLVPTPL1Brjr0QwtHkBaYXp/Q/zQGC5nxua5GbQtrQQyayFFLCLhXVNMupcxls6jbdlsuE
i9dA6IBDaHkPd6MfzDoObMmfAetYMMZrYIvJ4VInxpDzK9LpNBmnUoZPiUeQ+YdqgZCUB27HmR7U
MV8sRyNaTw7t7UY70aPo1fe2FB7K0jPlaAraCdwP/AKdwjJVswOOrQvmNVJdUJH+1GszyseJy9zy
8u/vFTo5M6IceZ1bCOYazIJR04InYJiYpcFEMVtPpUDFap1NfCvSf+dScduhj1fQSdNPsz6bE26D
iW5VsFsV7FYFu1XB/s1UsM+qfq32qT8q+dS9O58+/2nvR3cnoBHcdtFD9mZm841VZvNVFnhTRRSZ
Xk1tbvghGoJWKjAAQavurBMvCB2Tp/HkuG0TaRP+3vJDisDF+rb8ZmmEfZI+JOfM61cFxERaXsTF
mVuvK7KdINGwVAIhpfKirggsTV6AcgqtG4OnR/MDq1OwXArSKrcVbxIG5hzFs3iULi41VuG68O6w
7iXu4zmfcyHua3xXW+y7KpXYFIeY6ZpkItf4xszbsD/sKtdmHK5ISftNRTVt95J3C+inPpCLjWyq
zj//E+x0Rze1nfXmssY/pyYM6YwI9RO7nRTqAVKDcYTVOKlkfp2rynxvqIg8TsdsEFBRU6OKjGrm
qWEqd17xqtAfxp0Djsj1TrAdq7rDlgKKIY0JWdocrxRrCrcPdNVmTAkoXwpCEWBdWAUhFoE9hK6o
IlUYGb5Dx+A5FNUkUWAwP0jKKgMGPYP1BfwuCjFrGKRGdqPXquc2MbEgAPqCgCTVzGysGcfnwUqU
cEb4wjg+C46WLNQUwa2r3wuZBqaUMRSnku+UbTGlTFVMlJHPyjz9Pz1r1TsFVvF+87l5gmvt2Wrr
B1ezleuOiisPCPOp4jQEp8RnR2j4NfgLq/zbVm32raRM96MJsRZcAfbBoF4dLpmIKjrxoIyXQK+X
NnpsUGGTre0CByYK/iQJfOKsrbVMrbBKRc3Bs/2f917u7zzrH+y83nn5cvfli8NXg1bbc1mjwKON
ydTA0YLZkcZ6cgZzGPBJ9EDMKT0+TviVPDTLiy6FuRp4N7aGEGdzLnPOmS7U8S7P0slFbUV/0JfE
6XRNSKCTZx2Ejy+pRUHBKZJpjCxlaod2mLMrCSwF+ppmYsO2SD3awXlyQnM/oVVvq6vabDFh1WqU
IQ6GGqAuXLVQC6G/APxePXqus5mY9fw9rCbGgv4shFQqD4i4QyamOoaPjyPaj+M5D/JdhznB8Zxo
XGyGBQbncMunNG18aN5ziEJBmLGzl9LF43w5dxSso+t+ohbwecT8K01KNaeP4a+3FqZbC9OthenW
wnRrYfq3sDCZRstml/6NbC6/s1niX9YIceNwV/VMv6+Jcm2X+ll6xW83VcifVfODszuwu3XJiVAi
ytmYCxvc0DCrfIURwkgA/jBqDQl6I02XkXGsvYNTCVkADewK6C/NHAt3Ylqo4n/X4b//skxHn6/6
7/X1f7/55lGp/u+jb+jnW/z3L/C5Cf671VD/56cXT9dQ/aiz1dl5ebDn6gL3oljr7V4FE4/n/dJD
WXKSL1IxOXF7jdOtRqstNYCvwo+P5unY7kF2V3PTBbPwMri8diysSvyrweW1c5VywpkDhVcNU6GD
m+lCIoUYc7AgHpsh9mLGNrKvFJfVq688zkdLBFFhz18kMWoqQQ3tKGfUrMmldG5VgWFsYdQTnubj
5STxywrzYl6cXrLbnfXowlrfuCle3xE0cChp+RilljGZnXEyyi87QCLzwY//g3DuMalXoN3/D/1c
QrzHpUCx+ReGusfobvHub/Hu/9UN1Ld49/y5BZb/pF9+u+n+s9RYhg20D077e4eo/RtYAn87HmXl
eP1d7Ya/zfiywuhnfy8Z/35/y9/D/0uWv4rs9c+0/l0lSX0ZW97vaVarpZt/OcjGCIvwH43byCrx
p4I32vPp+vLE/7kH17/icXQjIMXbM+j2DPqd8Q3/r548/zKQfFtXnDt+9AAJ1z9ljM0A1gCjXmBl
XGXRa4tBEnY/NjvaTEw1P7L9cjEhPqF4iMp4xtxpybJsCloHZl7Nomz6jE1TfMrZZCLP+ZMiRIZB
/kxlGQ8EcI1h/7rRzzDCakuMv/E7wvyVK/OuOLezSyl0BYusCnIu8NM2Roo96/bX4QZmubRGLd8I
QpAalX56HfUmVdASOY2zppyw4RfCXtZ+Fx8DvDzfPHy4wv8jf4f+n82H65v/FT38XXpT+vyH+39K
61/MR5+fBj59/bc2v9m4Xf8v8alZ/ynJh5+r9Dd/rvH/PtjcLPt/Hzz85tb/+0U+8PgZhVFogFQP
jueMF+rHHMXTfHk8gZRw9PIwyDjwbZ+FujORLwGx3bRaKfo9iS+L0GoKyeT4OB0ZuAoN8f9KU8Xh
n137y+Zr56WNmoNOR87zQasb7Zg0Aqm+VmT3kKN9Hk/SsekGN6cxxJxWHmCet1kYAASFquH01vO0
SBf5HHn8Q+A+n+ZsreSGBIyAC3+TOMUNkuBxGs/HnYsUwa0k/cRIMPf9zdRlI2UN/IriNkP81JTA
lB6QZp+zJVRm4SIZ6gp18TS38FNBq9LjP6Mo3MpRpyPiaLTOitJ678GDrcjMWuT0p7++3vnbwf7r
I23F/7gOe/d/u07XZ8VZ5xjhQgc7R89rn2Q3JOJjWN/szpIpXSTdMprN03PomHSl5sE3nY4VUxmr
9gM0mbe4nuWdxaR4awc/8G9lh3dUXKQL8b/nGmc+i+H9vCJygZtq1vrPW37Nd47QT45jZHihobWN
7kYH5pLO0dODDjZGniW8MtGLBYdxFxypzla9n54dSCWuJtPX02d7QqoFiXzs9QWSCwAjkEOPvrY0
bv0rSMJEWnv7R4zQPCwW6WK5SGxIBgv26qWnZjukKAgIR7GcYXiy6dJFYabMkqAXSZCLFyMy4e6A
PpfIgybrACr8r4nwL/EUXhYQI114BW5ZreCSZS0TpLAyQCG/yLi9mgiFbthdgK6zf1CxBJcZ41Ok
mdNYuj5tCLkMomao+wh4IrrFISPx5ALsCHAIKZAraCHbNF1ITYjnWoxXuJqJfdSC0oJ5M0/+IUI7
4vVqKLIVFWeAmaZmuSGwvLlBq+aNSi+a0AbhhXyMFrBxBmsD3iyDCKolOCUnpGkvx0JmQhPi4J90
Zss5KgKXaQSEuWoNAlvV4F5RuxAGk+dCYO3TgsEaFPYjYVaL5ljlwUVAOijh3iscTBEpZPOctj42
Y5M4HU2QDTTlFWEoCFu1M1rORIHkpnj7SfrGiHMoGBCQ91Hbgnp4pxZTIUZudol0Q1dg7J8Dojwq
vJDDMeIuneYzZSTTINBFA/0xa73e87g4fRXPvGiX4yKIcOnfIMAliG2pjzqBXbU+oKTmmfd+XEpw
v/l6NDGxKETn9CCdCoWEFuiAvjtkaxHdz/8+8ay+bHKh+6Ntc3MQYMFhBPOTc8mfMI9rZdAkO+/1
5GVdbI3mRm1+NF6RAjVWLkloahp9xw1raKpnXZMIE5hn6Oc36dsuvXTah2S36LNunxTNRqfTaPlm
MOfwlXzLPGdTAyQdpClCflgSB0ulUq4P2XJMHc4vBPolziTf0WuL3oRGGlrk1iB4gtyYcC1ziqon
mK1foG1xHupFjPcF7GWArBPH5WircXe7wZxkybtFPy36PCSZnC5M+Gn0h2iDM1n6+by5mC9JNvtQ
fIiKLk9Z0Qc3kwnzZgkt8kuoKSQS+42HTv0GmgxMjs63HiWTohyskQKmdqMUJawrqaFErgF3G8io
S0c07akmuyBkxdwNfrvi1McjcIgQ3S8hO/UZdqc5LU560V3qLO+Ar7R7CfGrbDHJvmo2QtmqF72n
Jz6avF93n31zg1vv/VqZDPLYSunLg+EqCWI3FLtuIGQ1+B06Pt64yntpB79LF81N8Ssh0QzpZc6x
0ISY481lnF2e5he93mvO5/4OHGFFqNsTn8WwAWw7Oqb3sY0Trbb+FMaeFb3Ia7X/pB31wWYM102m
mBfi1rhVjKRoFYFeEo3VqnCe/TN2aBV/avmDo1m7ZlQBF3cDuuF4yh2eSWv83tpu/8kZqfMz2sF9
bKnmhw+2W/IvkS1xMW2N+aOoLSRsvMf7iX5bgXMQir/nHMTXZt1wmy0zNKKiEWPUktAxmqdDDuab
Lrzt2uVEBnUdcl5I6bd8uejDrOo/A5C4IENCTxv/qHK0oFtqWza3bQQvbMhvvkeV+cm4WfGx+vPo
s4aG3bOpFRPHjVbFtVn/fvntN75fX7Dq/ZZL1PbA/Pob+2BfsqoXxIj6zIhqe2HY1G/sheV25V64
briIbG+73TW9u+JlSfi2uyQ7kuhAm8iAzkmKj89z35tmP9KJkGA/BVAqXk/cF9cBnI0z2jrHx+m7
5rDx94BMOctUj+Twtnmj5freLFp1Q6IB2xd6vxtnnjdfkrKli0b8MEP9moJ5T0POgoZP6vbU0AeE
yM3VRsvrN0SwZiBwef3uqypt+wKBQrpy967/mu2owZEcnsRQogkVpcTqo1qvUcjK8lXUXKX0iQ3H
0/tKOh/LYVY7YVWBBR9kq0OObZlp+mgTo+UwXpPjN2bMEqFYUl2RCk469j0o21lkB2G1eVcHTFbH
TY+bB2TRySvLMpWNzmabQ2lDuk2JW8rVCSqb8mYbk8UOb1NGTR2jGVqrIkpKqPdV/aM7PlP3sAKf
1jsn0SBAuSTj3LWTa85wb1Dmfj6+zSD9+9hj3nTNcfyMbuOPuh3EIWmJl0//RRg922hEH6IGpLdG
NVrYC9BYFZFiu82nWzUeWU6d6nXrKa784nhOTWvIC6X/CIOojP6DU0uDBGn+1SZCm8/HKwt7uMBe
ZR2V2bGhS34X4Hen/pkQLdIZR2dAxx3m5yTI2y3KfIV5iTE8GBuQX3oDH1HcvZW4Kj7o167GVXPu
jbDyG/SlXzWnrO1iSusPS5/jsnd+mER/Zyr9O+vDf+c1+XuD3dr07T239/HvDdqBrpDdP9sr8p/z
Kfn/nhKZ5XRmTyef8R1X+//ot28elP1/Dx5s3Pr/vsTnzYxYOW3kt3eymGOPSqaOxh010+Kn9e5G
d71xJxmnC72yub650bgDvTRjObexM0PAaGcT9915M05mSTZOslGaFG/vBLnGdPP7SM//Rre7FvzY
IC4ganFH1WJ+WcNePEs7bFLFZeoAK7DcotfbDWIyx0ksiNTb0ZvGfNHhyoudxSk4N/3cmDJ+TOMt
vU91WR1nw3zvON22/IL17ha1oZJsx3uV4B+ELye1GC8k3pjy60Sn1v7fefNmSLr36kUwE+X55xu3
XPL2c/u5/dx+bj+3n9vP7ef2c/u5/dx+bj+3n9vP7ef2c+3n/wfGQ9heAMADAA==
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
