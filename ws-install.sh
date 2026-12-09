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
zbiV/97b3Ym2Xj5z9K2hxgvaDPlggP+92yousvErBs+yf26/Xei3X7ED/b/ppw82yhig5ZoA8uPf
9rf3PICp6DajDz3wKx3sPvlb+b5Nvc/eHgYhi77mQodPk8VxPhmgmBQWzl6fERlWrwpxFwNO2Wzr
r3pX55G7j6bsYmDyOrs20Ha/tHHiwmgpRB2Hh94uMool0RNAvfS90R9sU3iDaJMnyWyheE/szFlb
ZmHNWaekZiKza+i7bYr60qNlF++XVnQ6jKdThlYueLlCyD1eAUwo26zyU9sUwB2IyiaAbcl6jKM8
T+MprQxw/cUkNJeg9VkOok1tPhwen6QFNvsyLY5RTbcDYB2iV+S1wXCVI3TZRSTP43Nvjj+UFlqx
+dxKI35uCfjYjftuoZDlm2eD6OYtCa/D85+93C5YvUxth5m2aTBAEL1Ib6e3clCuorIIGmsplFg7
E7r5SnBKfE0AlNonwNF/H530k9+G6VFGcz6Mi3GaDlGXpY0Xd6pZkPTcsBud0XNnjL+ygHW0FGdc
M7cagO9Pce3UXjVCn9sJnanSXHjNX5/a6h52YVaH+esQ2BOm6+PCvN0SdQ3YN0/Ds2yR/yC08Khu
XP6iCdIFTzq89gU/BV2bGzTwNqVY96YeYlBe/wLia+wI7iLuiH9q36J4UeDVAlzgyzWDwNgFntS1
LGk5MyzjYBpnJ/Kr1jpKMotWUD6luCfKBtvryEpgEWHhDGRSSIzhJhWDCtJRjnKeMy7DocdxZE7g
jkMVGO2etIHX0xlBOIlJ9EmIcW3v/uSX8UJVCuXDAo3QjpmZ9mLY+/0aaBZ+nUtZCYwVbahTKeGU
LM5hGzEyYEegnWIccBH7XePJUH/84dXAnYnE13/JZmn2qD1XPEdOLnjFa0idO87PbWVRZQzKUR75
aGycO0u8kClXDF/0QsH/nuRL4qPD8Xx6qC/p9GOg8f+pXD1BE0DNvKnL3hlV2bXwUFKKiHxNcuvi
8Pv2TfvyP4VWYJACbM74rV/Mpumi3fr7/O+Zb5zXiRnyQfdQHmEMmwDsrNUqGZjpmFkUPFb3uLwi
a9/pRreiW/4DfMYD8gZP1bbu70rf1L84/sjHiJDldX4Zi/fvuan6yhZmpQ/o9P6m3SKiIuo89c5t
jM3BY/sLgv33UI5c5VtFm2fQXwnFzxhqvMtDfXIIkXg5a9/UBwF9rltU7mx5mHt8MpzhUOCXDQYK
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
f64/15/rz/Xn+nP9uf581Of/B8C5hXcA6AMA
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
