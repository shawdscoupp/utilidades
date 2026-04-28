#!/bin/bash
# Actualización semanal (viernes 09:00) como root vía cron/systemd.
# Requisitos: Ubuntu/Kali/Debian con apt.
#
# Notificaciones gráficas: por defecto se detecta el usuario con sesión gráfica
# activa en cada ejecución. Opcional: /etc/weekly-apt-update.notify.conf (modo
# auto|fixed|none) o WEEKLY_APT_NOTIFY_USER en el entorno /etc/default.

set -o pipefail

readonly NOTIFY_CONF="/etc/weekly-apt-update.notify.conf"
readonly LOG_DIR="/var/log/apt-weekly-updates"
readonly STAMP_FILE="/run/weekly-apt-update.last"
readonly ALERT_FLAG="/run/weekly-apt-update.FAILURE"

umask 022

load_defaults() {
  if [[ "$(id -u)" -ne 0 ]]; then
    return 0
  fi
  set -a
  [[ -f /etc/default/weekly-apt-update ]] && . /etc/default/weekly-apt-update
  [[ -f "$NOTIFY_CONF" ]] && . "$NOTIFY_CONF"
  set +a
  : "${WEEKLY_APT_NOTIFY_MODE:=auto}"
  : "${WEEKLY_APT_NOTIFY_USER:=}"
}

# Primera ejecución en terminal: elige modo (auto / usuario fijo / solo wall).
interactive_notify_setup_once() {
  [[ "$(id -u)" -eq 0 ]] || return 0
  [[ -f "$NOTIFY_CONF" ]] && return 0
  [[ -t 0 ]] && [[ -r /dev/tty ]] || return 0

  echo "=== weekly-apt-update: notificaciones gráficas (notify-send) ===" >&2
  echo "  1) Automático: en cada ejecución se usa quien tenga sesión gráfica activa [predeterminado]" >&2
  echo "  2) Fijar un usuario concreto del escritorio" >&2
  echo "  3) Solo consola (wall), sin notify-send" >&2
  read -r -p "Seleccione 1-3 [Enter=1]: " choice </dev/tty || return 0
  choice="${choice:-1}"

  case "$choice" in
    2)
      read -r -p "Nombre de usuario: " nu </dev/tty || return 0
      nu="${nu//[[:space:]]/}"
      if [[ -z "$nu" ]] || ! id "$nu" &>/dev/null; then
        echo "Usuario no válido; se guardará modo automático." >&2
        write_notify_conf auto ""
        return 0
      fi
      write_notify_conf fixed "$nu"
      ;;
    3)
      write_notify_conf none ""
      ;;
    *)
      write_notify_conf auto ""
      ;;
  esac
}

write_notify_conf() {
  local mode="$1"
  local user="$2"
  umask 077
  {
    echo "# Generado por weekly-apt-update.sh — no editar a mano salvo que sepas qué haces."
    echo "WEEKLY_APT_NOTIFY_MODE=$mode"
    echo "WEEKLY_APT_NOTIFY_USER=$user"
  } >"$NOTIFY_CONF"
  chmod 0644 "$NOTIFY_CONF"
  umask 022
}

# Escribe en variables: _EFFECTIVE_NOTIFY_USER, _EFFECTIVE_DISPLAY, _EFFECTIVE_XAUTHORITY, _EFFECTIVE_DBUS
resolve_notify_context() {
  _EFFECTIVE_NOTIFY_USER=""
  _EFFECTIVE_DISPLAY=""
  _EFFECTIVE_XAUTHORITY=""
  _EFFECTIVE_DBUS=""

  load_defaults

  if [[ "${WEEKLY_APT_NOTIFY_MODE:-auto}" == "none" ]]; then
    return 0
  fi

  # Usuario fijado en /etc/default o en notify.conf (modo fixed), o anulación manual.
  if [[ -n "${WEEKLY_APT_NOTIFY_USER:-}" ]]; then
    _EFFECTIVE_NOTIFY_USER="$WEEKLY_APT_NOTIFY_USER"
    _EFFECTIVE_DISPLAY="${WEEKLY_APT_DISPLAY:-:0}"
    _EFFECTIVE_XAUTHORITY="${WEEKLY_APT_XAUTHORITY:-}"
    _EFFECTIVE_DBUS="${WEEKLY_APT_DBUS:-}"
    if [[ -z "$_EFFECTIVE_XAUTHORITY" ]]; then
      local h
      h=$(getent passwd "$_EFFECTIVE_NOTIFY_USER" | cut -d: -f6)
      _EFFECTIVE_XAUTHORITY="${h}/.Xauthority"
    fi
    return 0
  fi

  # Modo auto: sesión gráfica activa (loginctl) o respaldos.
  detect_active_graphical_session
}

# Detecta usuario (y si se puede, DISPLAY) de la sesión gráfica activa.
detect_active_graphical_session() {
  local sid uid user stype state disp home ubus

  if command -v loginctl &>/dev/null; then
    while read -r sid uid user _; do
      [[ -n "$sid" ]] || continue
      stype=$(loginctl show-session "$sid" -p Type --value 2>/dev/null) || continue
      state=$(loginctl show-session "$sid" -p State --value 2>/dev/null) || continue
      [[ "$state" == "active" ]] || continue
      case "$stype" in
        x11|wayland|mir) ;;
        *) continue ;;
      esac
      [[ "$user" == "root" ]] && continue
      disp=$(loginctl show-session "$sid" -p Display --value 2>/dev/null | head -1)
      disp="${disp#Display=}"
      [[ -z "$disp" || "$disp" == "(not set)" ]] && disp=":0"
      _EFFECTIVE_NOTIFY_USER="$user"
      _EFFECTIVE_DISPLAY="$disp"
      home=$(getent passwd "$user" | cut -d: -f6)
      _EFFECTIVE_XAUTHORITY="${home}/.Xauthority"
      ubus=$(id -u "$user" 2>/dev/null || true)
      if [[ -n "$ubus" && -S "/run/user/$ubus/bus" ]]; then
        _EFFECTIVE_DBUS="unix:path=/run/user/$ubus/bus"
      fi
      return 0
    done < <(loginctl list-sessions --no-legend 2>/dev/null)
  fi

  # Quien invocó sudo desde escritorio (útil en prueba manual).
  if [[ -n "${SUDO_USER:-}" ]] && id "$SUDO_USER" &>/dev/null && [[ "$SUDO_USER" != "root" ]]; then
    local suid
    suid=$(id -u "$SUDO_USER" 2>/dev/null || true)
    if [[ -n "$suid" && -S "/run/user/$suid/bus" ]]; then
      _EFFECTIVE_NOTIFY_USER="$SUDO_USER"
      _EFFECTIVE_DISPLAY="${WEEKLY_APT_DISPLAY:-:0}"
      _EFFECTIVE_XAUTHORITY="$(getent passwd "$SUDO_USER" | cut -d: -f6)/.Xauthority"
      _EFFECTIVE_DBUS="unix:path=/run/user/$suid/bus"
      return 0
    fi
  fi

  # Último recurso: primer UID ≥ 1000 con bus de sesión (sesión típica de usuario).
  local dir uid2
  for dir in /run/user/*; do
    [[ -d "$dir" ]] || continue
    uid2="${dir#/run/user/}"
    [[ "$uid2" =~ ^[0-9]+$ ]] || continue
    [[ "$uid2" -lt 1000 ]] && continue
    [[ -S "$dir/bus" ]] || continue
    user=$(getent passwd "$uid2" | cut -d: -f1)
    [[ -n "$user" && "$user" != "nobody" ]] || continue
    _EFFECTIVE_NOTIFY_USER="$user"
    _EFFECTIVE_DISPLAY=":0"
    _EFFECTIVE_XAUTHORITY="$(getent passwd "$user" | cut -d: -f6)/.Xauthority"
    _EFFECTIVE_DBUS="unix:path=$dir/bus"
    return 0
  done

  return 1
}

log_line() {
  printf '%s %s\n' "$(date -Is)" "$*" | tee -a "$LOG_FILE"
}

cleanup_old_logs() {
  mkdir -p "$LOG_DIR" || return 1
  find "$LOG_DIR" -maxdepth 1 -type f -name 'update-*.log' -mtime +30 -delete 2>/dev/null || true
}

visual_alert() {
  local title="$1"
  local body="$2"
  touch "$ALERT_FLAG" 2>/dev/null || true

  {
    echo "========== ALERTA ACTUALIZACIÓN APT (root) =========="
    echo "$title"
    echo "$body"
    echo "Log: $LOG_FILE"
    echo "======================================================"
  } | wall 2>/dev/null || true

  resolve_notify_context

  if [[ "${WEEKLY_APT_NOTIFY_MODE:-auto}" == "none" ]]; then
    :
  elif [[ -n "$_EFFECTIVE_NOTIFY_USER" ]] && id "$_EFFECTIVE_NOTIFY_USER" &>/dev/null; then
    local disp xauth dbus home
    disp="${_EFFECTIVE_DISPLAY:-:0}"
    home=$(getent passwd "$_EFFECTIVE_NOTIFY_USER" | cut -d: -f6)
    xauth="$_EFFECTIVE_XAUTHORITY"
    [[ -z "$xauth" ]] && xauth="${home}/.Xauthority"
    [[ -r "$xauth" ]] || xauth=""
    dbus="$_EFFECTIVE_DBUS"

    if [[ -n "$dbus" ]]; then
      sudo -u "$_EFFECTIVE_NOTIFY_USER" env \
        DISPLAY="$disp" \
        XAUTHORITY="${xauth:-$home/.Xauthority}" \
        DBUS_SESSION_BUS_ADDRESS="$dbus" \
        notify-send -u critical "$title" "$body" 2>/dev/null || true
    elif [[ -n "$xauth" ]]; then
      sudo -u "$_EFFECTIVE_NOTIFY_USER" env \
        DISPLAY="$disp" \
        XAUTHORITY="$xauth" \
        notify-send -u critical "$title" "$body" 2>/dev/null || true
    fi
  fi

  if [[ -n "$DISPLAY" ]] && command -v zenity &>/dev/null; then
    zenity --error --text="$title\n$body" --title="APT semanal" 2>/dev/null || true
  fi
}

count_upgradable() {
  apt-get -s -qq dist-upgrade 2>/dev/null | grep -c '^Inst ' || true
}

main() {
  load_defaults
  interactive_notify_setup_once
  load_defaults

  cleanup_old_logs || true

  readonly LOG_FILE="$LOG_DIR/update-$(date +%Y-%m-%d_%H%M%S).log"
  : >"$LOG_FILE" || {
    echo "No se pudo crear $LOG_FILE" >&2
    exit 1
  }

  log_line "=== Inicio ejecución actualización semanal ==="
  log_line "Host: $(hostname -f 2>/dev/null || hostname)"

  resolve_notify_context
  if [[ -n "$_EFFECTIVE_NOTIFY_USER" ]]; then
    log_line "Notificaciones gráficas (si fallo): usuario efectivo=$_EFFECTIVE_NOTIFY_USER (modo ${WEEKLY_APT_NOTIFY_MODE:-auto})"
  else
    log_line "Notificaciones gráficas: sin usuario detectado (solo wall salvo que configures $NOTIFY_CONF)."
  fi

  export DEBIAN_FRONTEND=noninteractive
  export APT_LISTCHANGES_FRONTEND=none

  local err=0
  local pending=0

  if ! apt-get update -qq 2>&1 | tee -a "$LOG_FILE"; then
    log_line "ERROR: apt-get update falló."
    visual_alert "Fallo apt-get update" "Revisa el log en $LOG_FILE"
    exit 1
  fi

  pending=$(count_upgradable)
  log_line "Paquetes nuevos a instalar (simulación dist-upgrade): $pending"

  if [[ "$pending" -eq 0 ]]; then
    log_line "Sin actualizaciones pendientes. No se ejecuta upgrade ni limpieza agresiva."
    log_line "=== Fin (sin cambios) ==="
    date -Is >"$STAMP_FILE" 2>/dev/null || true
    rm -f "$ALERT_FLAG" 2>/dev/null || true
    exit 0
  fi

  log_line "Hay actualizaciones; iniciando descarga e instalación (dist-upgrade)..."

  if ! apt-get -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" \
    dist-upgrade 2>&1 | tee -a "$LOG_FILE"; then
    log_line "ERROR: dist-upgrade terminó con fallo."
    err=1
  fi

  log_line "Ejecutando autoremove y autoclean..."
  if ! apt-get -y autoremove 2>&1 | tee -a "$LOG_FILE"; then
    log_line "ADVERTENCIA: autoremove devolvió error."
    err=1
  fi
  if ! apt-get -y autoclean 2>&1 | tee -a "$LOG_FILE"; then
    log_line "ADVERTENCIA: autoclean devolvió error."
    err=1
  fi

  pending=$(count_upgradable)
  log_line "Tras la operación, paquetes aún pendientes (simulación): $pending"

  if [[ "$err" -ne 0 ]]; then
    log_line "=== Fin con ERRORES ==="
    visual_alert "Actualización APT incompleta o con errores" "Detalle en $LOG_FILE. Pendientes simulados: $pending"
    date -Is >"$STAMP_FILE" 2>/dev/null || true
    exit 1
  fi

  if [[ "$pending" -gt 0 ]]; then
    log_line "ADVERTENCIA: aún quedan actualizaciones pendientes tras dist-upgrade."
    visual_alert "Actualización APT: quedan pendientes" "Revisa $LOG_FILE. Simulación reporta $pending paquetes."
    date -Is >"$STAMP_FILE" 2>/dev/null || true
    exit 1
  fi

  log_line "=== Fin correcto ==="
  date -Is >"$STAMP_FILE" 2>/dev/null || true
  rm -f "$ALERT_FLAG" 2>/dev/null || true
  exit 0
}

main "$@"
