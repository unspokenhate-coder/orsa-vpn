#!/bin/bash
set -e

HYSTERIA_PORT=8443
CONFIG_DIR=/etc/hysteria
SERVICE_FILE=/etc/systemd/system/hysteria2.service
LOG_PREFIX="[Hysteria2 Setup]"

echo "$LOG_PREFIX Starting Hysteria2 installation..."

# ── 1. Установка Hysteria2 ────────────────────────────────────────────────────
if ! command -v hysteria &>/dev/null; then
    echo "$LOG_PREFIX Downloading Hysteria2..."
    bash <(curl -fsSL https://get.hy2.sh/)
else
    echo "$LOG_PREFIX Hysteria2 already installed: $(hysteria version 2>/dev/null | head -1)"
fi

mkdir -p "$CONFIG_DIR"

# ── 2. TLS-сертификат ─────────────────────────────────────────────────────────
# Ищем Let's Encrypt сертификаты (уже есть от веб-сервера)
LE_DIR=/etc/letsencrypt/live
CERT_FOUND=false

if [ -d "$LE_DIR" ]; then
    DOMAIN=$(ls "$LE_DIR" | grep -v README | head -1)
    if [ -n "$DOMAIN" ] && [ -f "$LE_DIR/$DOMAIN/fullchain.pem" ]; then
        echo "$LOG_PREFIX Found Let's Encrypt cert for: $DOMAIN"
        cp "$LE_DIR/$DOMAIN/fullchain.pem" "$CONFIG_DIR/cert.pem"
        cp "$LE_DIR/$DOMAIN/privkey.pem" "$CONFIG_DIR/key.pem"
        chmod 600 "$CONFIG_DIR/key.pem"
        CERT_FOUND=true
    fi
fi

if [ "$CERT_FOUND" = false ]; then
    echo "$LOG_PREFIX No Let's Encrypt cert found. Generating self-signed certificate..."
    SERVER_IP=$(curl -s ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')
    openssl req -x509 -newkey rsa:4096 -keyout "$CONFIG_DIR/key.pem" \
        -out "$CONFIG_DIR/cert.pem" -days 3650 -nodes \
        -subj "/CN=$SERVER_IP" \
        -addext "subjectAltName=IP:$SERVER_IP" 2>/dev/null
    chmod 600 "$CONFIG_DIR/key.pem"
    echo "$LOG_PREFIX Self-signed cert created for IP: $SERVER_IP"
    echo "$LOG_PREFIX NOTE: Client will need --insecure or tls.insecure: true in config"
    DOMAIN="$SERVER_IP"
fi

# ── 3. Генерация пароля ───────────────────────────────────────────────────────
PASS_FILE="$CONFIG_DIR/.password"
if [ -f "$PASS_FILE" ]; then
    HYSTERIA_PASSWORD=$(cat "$PASS_FILE")
    echo "$LOG_PREFIX Using existing password."
else
    HYSTERIA_PASSWORD=$(openssl rand -base64 32 | tr -d '/+=')
    echo "$HYSTERIA_PASSWORD" > "$PASS_FILE"
    chmod 600 "$PASS_FILE"
    echo "$LOG_PREFIX Generated new password."
fi

# ── 4. Запись конфига ─────────────────────────────────────────────────────────
cat > "$CONFIG_DIR/config.yaml" <<EOF
listen: :${HYSTERIA_PORT}

tls:
  cert: ${CONFIG_DIR}/cert.pem
  key: ${CONFIG_DIR}/key.pem

auth:
  type: password
  password: ${HYSTERIA_PASSWORD}

masquerade:
  type: proxy
  proxy:
    url: https://news.ycombinator.com/
    rewriteHost: true

log:
  level: warn
EOF

echo "$LOG_PREFIX Server config written to $CONFIG_DIR/config.yaml"

# ── 5. Systemd-сервис ─────────────────────────────────────────────────────────
cat > "$SERVICE_FILE" <<'SVCEOF'
[Unit]
Description=Hysteria2 VPN Server
After=network.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/hysteria server -c /etc/hysteria/config.yaml
Restart=always
RestartSec=5
LimitNOFILE=1048576
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
SVCEOF

systemctl daemon-reload
systemctl enable hysteria2
systemctl restart hysteria2
sleep 2

if systemctl is-active --quiet hysteria2; then
    echo "$LOG_PREFIX Hysteria2 is running!"
else
    echo "$LOG_PREFIX ERROR: Hysteria2 failed to start. Check: journalctl -u hysteria2 -n 50"
    exit 1
fi

# ── 6. Открываем порт в firewall ──────────────────────────────────────────────
if command -v ufw &>/dev/null; then
    ufw allow ${HYSTERIA_PORT}/udp comment "Hysteria2" || true
    echo "$LOG_PREFIX ufw: opened UDP $HYSTERIA_PORT"
elif command -v firewall-cmd &>/dev/null; then
    firewall-cmd --permanent --add-port=${HYSTERIA_PORT}/udp || true
    firewall-cmd --reload || true
    echo "$LOG_PREFIX firewalld: opened UDP $HYSTERIA_PORT"
fi

# ── 7. Вывод клиентского конфига ──────────────────────────────────────────────
SERVER_IP=$(curl -s ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')

echo ""
echo "════════════════════════════════════════════════════════════"
echo "  HYSTERIA2 DEPLOYED SUCCESSFULLY"
echo "════════════════════════════════════════════════════════════"
echo "  Server:   ${DOMAIN:-$SERVER_IP}:${HYSTERIA_PORT}"
echo "  Password: $HYSTERIA_PASSWORD"
echo "════════════════════════════════════════════════════════════"
echo ""
echo "CLIENT CONFIG (save as client.yaml on your workstation):"
echo ""

if [ "$CERT_FOUND" = true ]; then
cat <<CLIENTEOF
server: ${DOMAIN}:${HYSTERIA_PORT}
auth: ${HYSTERIA_PASSWORD}

socks5:
  listen: 127.0.0.1:1080

http:
  listen: 127.0.0.1:8080
CLIENTEOF
else
cat <<CLIENTEOF
server: ${SERVER_IP}:${HYSTERIA_PORT}
auth: ${HYSTERIA_PASSWORD}

tls:
  insecure: true  # самоподписанный сертификат

socks5:
  listen: 127.0.0.1:1080

http:
  listen: 127.0.0.1:8080
CLIENTEOF
fi

echo ""
echo "════════════════════════════════════════════════════════════"
echo "  Password is saved on server at: $PASS_FILE"
echo "  To check status: systemctl status hysteria2"
echo "  To view logs:    journalctl -u hysteria2 -f"
echo "════════════════════════════════════════════════════════════"
