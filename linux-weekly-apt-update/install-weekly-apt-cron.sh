#!/bin/bash
# Instalador: copia el script, programa viernes 09:00 (cron o systemd) y logrotate.
# Uso: sudo bash install-weekly-apt-cron.sh
#      sudo bash install-weekly-apt-cron.sh --systemd

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="/usr/local/sbin/weekly-apt-update.sh"
CRON_FILE="/etc/cron.d/weekly-apt-update"
LOGROTATE_FILE="/etc/logrotate.d/weekly-apt-update"
DEFAULT_FILE="/etc/default/weekly-apt-update"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Este instalador debe ejecutarse como root (sudo)." >&2
  exit 1
fi

USE_SYSTEMD=0
if [[ "${1:-}" == "--systemd" ]]; then
  USE_SYSTEMD=1
fi

install -m 0755 "$SCRIPT_DIR/weekly-apt-update.sh" "$TARGET"
mkdir -p /var/log/apt-weekly-updates
chmod 755 /var/log/apt-weekly-updates

if [[ ! -f "$DEFAULT_FILE" ]]; then
  install -m 0644 "$SCRIPT_DIR/default.weekly-apt-update" "$DEFAULT_FILE"
fi

if [[ "$USE_SYSTEMD" -eq 1 ]]; then
  rm -f "$CRON_FILE"
  install -m 0644 "$SCRIPT_DIR/weekly-apt-update.service" /etc/systemd/system/weekly-apt-update.service
  install -m 0644 "$SCRIPT_DIR/weekly-apt-update.timer" /etc/systemd/system/weekly-apt-update.timer
  systemctl daemon-reload
  systemctl enable --now weekly-apt-update.timer
else
  cat >"$CRON_FILE" <<'EOF'
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Viernes 09:00 (persistente). El script carga /etc/default y /etc/weekly-apt-update.notify.conf.
0 9 * * fri root /usr/local/sbin/weekly-apt-update.sh
EOF
  chmod 0644 "$CRON_FILE"
fi

cat >"$LOGROTATE_FILE" <<'EOF'
/var/log/apt-weekly-updates/*.log {
    monthly
    rotate 3
    missingok
    notifempty
    compress
    delaycompress
}
EOF
chmod 0644 "$LOGROTATE_FILE"

echo "Instalado:"
echo "  Script:        $TARGET"
echo "  Opciones:      $DEFAULT_FILE y /etc/weekly-apt-update.notify.conf (creado al elegir modo en la 1ª ejecución con terminal)"
if [[ "$USE_SYSTEMD" -eq 1 ]]; then
  echo "  Programación:  systemd timer weekly-apt-update.timer (viernes 09:00, Persistent=true)"
else
  echo "  Programación:  $CRON_FILE"
fi
echo "  Logrotate:     $LOGROTATE_FILE"
echo ""
echo "Elige solo un programador: por defecto cron; con --systemd se usa el timer y se elimina el cron."
echo "Comprobar:  systemctl list-timers weekly-apt-update.timer   |   grep weekly /etc/cron.d/weekly-apt-update"
echo "Prueba:      sudo /usr/local/sbin/weekly-apt-update.sh"
