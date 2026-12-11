#!/usr/bin/env bash
# Instala OpenClaw en TrueNAS SCALE (24.10+ / Electric Eel) usando Docker Compose.
# Uso (como root, por SSH o Shell):
#   TELEGRAM_BOT_TOKEN='token' DATA_DIR=/mnt/data/apps/openclaw ./install-openclaw.sh
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="${SCRIPT_DIR}/docker-compose.yml"

# --- Configuración (sobrescribible por entorno o por $DATA_DIR/.env) ---
DATA_DIR="${DATA_DIR:-/mnt/data/apps/openclaw}"
ENV_FILE="${DATA_DIR}/.env"

saved_env_value() {
  [[ -r "${ENV_FILE}" ]] || return 0
  awk -F= -v key="$1" '$1 == key { value = substr($0, index($0, "=") + 1) } END { print value }' "${ENV_FILE}"
}

CONTAINER_NAME="${CONTAINER_NAME:-$(saved_env_value CONTAINER_NAME)}"
CONTAINER_NAME="${CONTAINER_NAME:-openclaw}"
IMAGE="${OPENCLAW_IMAGE:-$(saved_env_value OPENCLAW_IMAGE)}"
IMAGE="${IMAGE:-ghcr.io/openclaw/openclaw:latest}"
GATEWAY_PORT="${OPENCLAW_GATEWAY_PORT:-$(saved_env_value OPENCLAW_GATEWAY_PORT)}"
GATEWAY_PORT="${GATEWAY_PORT:-18789}"
BRIDGE_PORT="${OPENCLAW_BRIDGE_PORT:-$(saved_env_value OPENCLAW_BRIDGE_PORT)}"
BRIDGE_PORT="${BRIDGE_PORT:-18790}"
MSTEAMS_PORT="${OPENCLAW_MSTEAMS_PORT:-$(saved_env_value OPENCLAW_MSTEAMS_PORT)}"
MSTEAMS_PORT="${MSTEAMS_PORT:-3978}"
GATEWAY_BIND="${OPENCLAW_GATEWAY_BIND:-$(saved_env_value OPENCLAW_GATEWAY_BIND)}"
GATEWAY_BIND="${GATEWAY_BIND:-lan}"
TZ="${OPENCLAW_TZ:-$(saved_env_value OPENCLAW_TZ)}"
TZ="${TZ:-UTC}"
TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-$(saved_env_value TELEGRAM_BOT_TOKEN)}"
OMNIROUTE_API_KEY="${OMNIROUTE_API_KEY:-$(saved_env_value OMNIROUTE_API_KEY)}"
OMNIROUTE_NETWORK="${OMNIROUTE_NETWORK:-$(saved_env_value OMNIROUTE_NETWORK)}"
OMNIROUTE_NETWORK="${OMNIROUTE_NETWORK:-openclaw-omniroute}"
CONTAINER_UID="${CONTAINER_UID:-$(saved_env_value CONTAINER_UID)}"
CONTAINER_UID="${CONTAINER_UID:-1000}"
CONTAINER_GID="${CONTAINER_GID:-$(saved_env_value CONTAINER_GID)}"
CONTAINER_GID="${CONTAINER_GID:-1000}"
RECREATE="${RECREATE:-0}"

CONFIG_DIR="${DATA_DIR}/config"
WORKSPACE_DIR="${DATA_DIR}/workspace"
SECRETS_DIR="${DATA_DIR}/auth-profile-secrets"

die() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }

usage() {
  cat <<EOF
Uso: [VARIABLE=valor ...] $0

Instala o inicia OpenClaw en TrueNAS SCALE mediante docker-compose.yml.

Variables principales:
  DATA_DIR                 Ruta persistente bajo /mnt/<pool>/ (por defecto: ${DATA_DIR})
  TELEGRAM_BOT_TOKEN       Token nuevo del bot de Telegram (obligatorio)
  OMNIROUTE_API_KEY        Clave opcional de OmniRoute
  OPENCLAW_IMAGE           Imagen Docker (por defecto: ${IMAGE})
  RECREATE=1               Recrea el contenedor existente

Consulta README.md y .env.example para ver todas las opciones.
EOF
}

list_pools() {
  echo "Pools montados en /mnt:" >&2
  if ! ls -1d /mnt/*/ 2>/dev/null | sed 's|/*$||'; then
    echo "  (ninguno encontrado)" >&2
  fi
}

require_root() {
  [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "Ejecuta este script como root (TrueNAS Shell / SSH)."
}

require_docker() {
  command -v docker >/dev/null 2>&1 || die "Docker no está disponible. En TrueNAS SCALE 24.10+: Apps → Settings → elige un pool para Apps."
  docker info >/dev/null 2>&1 || die "El daemon de Docker no responde. Comprueba que Apps está inicializado."
  docker compose version >/dev/null 2>&1 || die "Docker Compose no está disponible. Comprueba la instalación de Docker en TrueNAS SCALE."
}

require_data_dir() {
  [[ "${DATA_DIR}" == /mnt/* ]] || die "DATA_DIR debe estar bajo /mnt/<pool>/... (el root de TrueNAS es de solo lectura). Valor actual: ${DATA_DIR}"

  local pool
  pool="$(printf '%s' "${DATA_DIR}" | awk -F/ '{print $3}')"
  [[ -n "${pool}" && "${pool}" != "." && "${pool}" != ".." ]] || die "DATA_DIR no incluye un pool: ${DATA_DIR}"

  if [[ ! -d "/mnt/${pool}" ]]; then
    echo "ERROR: no existe el pool /mnt/${pool} (DATA_DIR=${DATA_DIR})." >&2
    echo "La ruta debe ser /mnt/<nombre-del-pool>/..., p. ej. /mnt/data/apps/openclaw" >&2
    list_pools
    echo "Ejemplo:" >&2
    echo "  DATA_DIR=/mnt/data/apps/openclaw ./install-openclaw.sh" >&2
    exit 1
  fi

  mkdir -p "${DATA_DIR}" || die "No se pudo crear DATA_DIR=${DATA_DIR}"
}

prepare_storage() {
  info "Creando almacenamiento persistente en ${DATA_DIR}"
  mkdir -p "${CONFIG_DIR}" "${WORKSPACE_DIR}" "${SECRETS_DIR}"
  chown -R "${CONTAINER_UID}:${CONTAINER_GID}" "${CONFIG_DIR}" "${WORKSPACE_DIR}" "${SECRETS_DIR}"
  chmod 700 "${SECRETS_DIR}"
}

ensure_token() {
  if [[ -n "${OPENCLAW_GATEWAY_TOKEN:-}" ]]; then
    GATEWAY_TOKEN="${OPENCLAW_GATEWAY_TOKEN}"
  elif [[ -f "${ENV_FILE}" ]] && grep -q '^OPENCLAW_GATEWAY_TOKEN=' "${ENV_FILE}"; then
    GATEWAY_TOKEN="$(grep '^OPENCLAW_GATEWAY_TOKEN=' "${ENV_FILE}" | tail -n1 | cut -d= -f2-)"
  else
    GATEWAY_TOKEN="$(openssl rand -hex 32 2>/dev/null || head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  fi
  [[ -n "${GATEWAY_TOKEN}" ]] || die "No se pudo generar OPENCLAW_GATEWAY_TOKEN"
}

ensure_gateway_config() {
  local cfg="${CONFIG_DIR}/openclaw.json"
  info "Asegurando gateway.mode=local y Telegram en ${cfg}"
  if command -v python3 >/dev/null 2>&1; then
    python3 - "${cfg}" "${GATEWAY_TOKEN}" "${GATEWAY_BIND}" "${GATEWAY_PORT}" "${TELEGRAM_BOT_TOKEN}" <<'PY'
import json, os, sys

path, token, bind, port, telegram_token = sys.argv[1:6]
data = {}
if os.path.isfile(path) and os.path.getsize(path) > 0:
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)

gateway = data.setdefault("gateway", {})
gateway["mode"] = "local"
gateway["bind"] = bind
auth = gateway.setdefault("auth", {})
auth.setdefault("mode", "token")
if token and not auth.get("token"):
    auth["token"] = token
ui = gateway.setdefault("controlUi", {})
if not ui.get("allowedOrigins"):
    ui["allowedOrigins"] = [
        f"http://localhost:{port}",
        f"http://127.0.0.1:{port}",
    ]

if telegram_token:
    telegram = data.setdefault("channels", {}).setdefault("telegram", {})
    telegram["enabled"] = True
    telegram["botToken"] = telegram_token
    telegram.setdefault("dmPolicy", "pairing")
    telegram.setdefault("groups", {"*": {"requireMention": True}})

os.makedirs(os.path.dirname(path), exist_ok=True)
with open(path, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2)
    fh.write("\n")
PY
  else
    docker compose \
      --project-directory "${SCRIPT_DIR}" \
      --env-file "${ENV_FILE}" \
      -f "${COMPOSE_FILE}" \
      run --rm --no-deps --entrypoint node openclaw \
      dist/index.js config set --batch-json "[{\"path\":\"gateway.mode\",\"value\":\"local\"},{\"path\":\"gateway.bind\",\"value\":\"${GATEWAY_BIND}\"},{\"path\":\"gateway.auth.mode\",\"value\":\"token\"},{\"path\":\"gateway.auth.token\",\"value\":\"${GATEWAY_TOKEN}\"},{\"path\":\"channels.telegram.enabled\",\"value\":true},{\"path\":\"channels.telegram.botToken\",\"value\":\"${TELEGRAM_BOT_TOKEN}\"},{\"path\":\"channels.telegram.dmPolicy\",\"value\":\"pairing\"}]"
  fi
  chown "${CONTAINER_UID}:${CONTAINER_GID}" "${cfg}" 2>/dev/null || true
}

write_env() {
  umask 077
  local backup_file=""
  local temp_file
  if [[ -f "${ENV_FILE}" ]]; then
    backup_file="$(mktemp "${ENV_FILE}.bak.$(date +%Y%m%d%H%M%S).XXXXXX")"
    cp -p "${ENV_FILE}" "${backup_file}"
    chmod 600 "${backup_file}"
    info "Copia de seguridad de configuración guardada en ${backup_file}"
  fi

  temp_file="$(mktemp "${ENV_FILE}.XXXXXX")"
  if [[ -n "${backup_file}" ]]; then
    awk '
      /^[[:space:]]*#/ || /^[[:space:]]*$/ { print; next }
      /^[A-Za-z_][A-Za-z0-9_]*=/ {
        name = $0
        sub(/=.*/, "", name)
        if (name !~ /^(DATA_DIR|CONTAINER_NAME|OPENCLAW_IMAGE|OPENCLAW_GATEWAY_TOKEN|OPENCLAW_GATEWAY_PORT|OPENCLAW_BRIDGE_PORT|OPENCLAW_MSTEAMS_PORT|OPENCLAW_GATEWAY_BIND|OPENCLAW_TZ|TELEGRAM_BOT_TOKEN|OPENCLAW_CONFIG_DIR|OPENCLAW_WORKSPACE_DIR|OPENCLAW_AUTH_PROFILE_SECRET_DIR|OMNIROUTE_API_KEY|OMNIROUTE_NETWORK|CONTAINER_UID|CONTAINER_GID)$/) print
        next
      }
      { print }
    ' "${backup_file}" > "${temp_file}"
  fi
  cat >> "${temp_file}" <<EOF
# Generado por install-openclaw.sh — contiene secretos; no lo publiques.
DATA_DIR=${DATA_DIR}
CONTAINER_NAME=${CONTAINER_NAME}
OPENCLAW_IMAGE=${IMAGE}
OPENCLAW_GATEWAY_TOKEN=${GATEWAY_TOKEN}
OPENCLAW_GATEWAY_PORT=${GATEWAY_PORT}
OPENCLAW_BRIDGE_PORT=${BRIDGE_PORT}
OPENCLAW_MSTEAMS_PORT=${MSTEAMS_PORT}
OPENCLAW_GATEWAY_BIND=${GATEWAY_BIND}
OPENCLAW_TZ=${TZ}
TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN}
OMNIROUTE_API_KEY=${OMNIROUTE_API_KEY}
OPENCLAW_CONFIG_DIR=${CONFIG_DIR}
OPENCLAW_WORKSPACE_DIR=${WORKSPACE_DIR}
OPENCLAW_AUTH_PROFILE_SECRET_DIR=${SECRETS_DIR}
OMNIROUTE_NETWORK=${OMNIROUTE_NETWORK}
CONTAINER_UID=${CONTAINER_UID}
CONTAINER_GID=${CONTAINER_GID}
EOF
  mv "${temp_file}" "${ENV_FILE}"
  chmod 600 "${ENV_FILE}"
}

ensure_omniroute_network() {
  if ! docker network inspect "${OMNIROUTE_NETWORK}" >/dev/null 2>&1; then
    info "Creando la red Docker ${OMNIROUTE_NETWORK}"
    docker network create "${OMNIROUTE_NETWORK}" >/dev/null ||
      die "No se pudo crear la red Docker ${OMNIROUTE_NETWORK}"
  fi
}

container_exists() {
  docker container inspect "${CONTAINER_NAME}" >/dev/null 2>&1
}

start_container() {
  if container_exists; then
    if [[ "${RECREATE}" == "1" ]]; then
      info "Eliminando contenedor existente ${CONTAINER_NAME}"
      docker rm -f "${CONTAINER_NAME}" >/dev/null
    else
      if [[ -n "${OMNIROUTE_API_KEY}" ]]; then
        die "OMNIROUTE_API_KEY está configurada, pero ${CONTAINER_NAME} ya existe. Usa RECREATE=1 para aplicar la clave y la red ${OMNIROUTE_NETWORK}."
      fi
      info "El contenedor ${CONTAINER_NAME} ya existe. Arrancándolo (RECREATE=1 para recrearlo)."
      docker start "${CONTAINER_NAME}" >/dev/null
      return
    fi
  fi

  info "Creando contenedor ${CONTAINER_NAME} con Docker Compose"
  docker compose \
    --project-directory "${SCRIPT_DIR}" \
    --env-file "${ENV_FILE}" \
    -f "${COMPOSE_FILE}" \
    up -d
}

wait_healthy() {
  info "Esperando a que el gateway responda en el puerto ${GATEWAY_PORT}"
  local i
  for i in $(seq 1 30); do
    if docker exec "${CONTAINER_NAME}" node -e "fetch('http://127.0.0.1:18789/healthz').then((r)=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" 2>/dev/null; then
      info "Gateway listo."
      return
    fi
    sleep 2
  done
  echo "AVISO: el contenedor arrancó, pero /healthz aún no responde. Revisa: docker logs ${CONTAINER_NAME}" >&2
}

print_summary() {
  local host_ip
  host_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  host_ip="${host_ip:-<IP-de-TrueNAS>}"
  cat <<EOF

OpenClaw está en marcha.

  Contenedor : ${CONTAINER_NAME}
  Imagen     : ${IMAGE}
  Datos      : ${DATA_DIR}
  UI         : http://${host_ip}:${GATEWAY_PORT}/
  Token      : guardado en ${ENV_FILE} (no se muestra por seguridad)

Consulta el token en ${ENV_FILE} y pégalo en Settings de la Control UI.

Telegram queda habilitado (dmPolicy=pairing). Escribe al bot y aprueba:
  docker exec ${CONTAINER_NAME} node dist/index.js pairing list telegram
  docker exec ${CONTAINER_NAME} node dist/index.js pairing approve telegram <CODE>

Comandos útiles:
  docker logs -f ${CONTAINER_NAME}
  docker restart ${CONTAINER_NAME}
  docker exec -it ${CONTAINER_NAME} node dist/index.js --help

Imagen con Chromium (panel Browser):
  OPENCLAW_IMAGE=ghcr.io/openclaw/openclaw:latest-browser RECREATE=1 DATA_DIR=${DATA_DIR} $0

EOF
}

main() {
  if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    usage
    return
  fi
  [[ "$#" -eq 0 ]] || die "Argumento no reconocido: $1 (usa --help)"

  require_root
  require_docker
  require_data_dir
  [[ -n "${TELEGRAM_BOT_TOKEN}" ]] || die "Define TELEGRAM_BOT_TOKEN con el token nuevo de Telegram antes de ejecutar el instalador; no reutilices el token expuesto en la versión anterior."
  prepare_storage
  ensure_token
  write_env
  ensure_omniroute_network
  ensure_gateway_config
  start_container
  wait_healthy
  print_summary
}

main "$@"
