# OpenClaw en TrueNAS SCALE

Instalación de [OpenClaw](https://docs.openclaw.ai/install/docker) en TrueNAS SCALE 24.10 o posterior mediante Docker Compose.

## Qué incluye

- `docker-compose.yml`: contenedor, puertos, volúmenes, límites y red Docker.
- `install-openclaw.sh`: prepara el almacenamiento, configura el gateway y administra el ciclo de vida del contenedor.
- `.env.example`: referencia de las variables disponibles; no contiene credenciales.

El instalador crea el archivo activo `$DATA_DIR/.env` con permisos `600`. No subas ese archivo ni pegues tokens en este repositorio.

## Requisitos

1. En TrueNAS, abre **Apps → Settings** y selecciona un pool para Apps.
2. Crea un dataset para los datos persistentes, por ejemplo `apps/openclaw`, con el preset **Apps**.
3. Copia esta carpeta al NAS y ejecuta el instalador como `root` por SSH o desde Shell.

La ruta de datos debe estar bajo `/mnt/<pool>/`; el sistema de archivos raíz de TrueNAS es de solo lectura.

## Instalación rápida

Usa un token nuevo de Telegram, generado con [BotFather](https://t.me/BotFather). No reutilices el token anterior: se considera expuesto.

```bash
chmod +x install-openclaw.sh
TELEGRAM_BOT_TOKEN='TOKEN_NUEVO' \
DATA_DIR=/mnt/POOL/apps/openclaw \
./install-openclaw.sh
```

Para configurar OmniRoute, añade su clave:

```bash
TELEGRAM_BOT_TOKEN='TOKEN_NUEVO' \
OMNIROUTE_API_KEY='CLAVE_DE_OMNIROUTE' \
DATA_DIR=/mnt/POOL/apps/openclaw \
./install-openclaw.sh
```

El instalador genera y guarda el token del gateway en `$DATA_DIR/.env`, configura `gateway.mode=local` y levanta el contenedor. Abre `http://IP_DE_TRUENAS:18789/` y consulta el token directamente en ese archivo para iniciar sesión. El instalador no lo imprime en la terminal.

Telegram se configura con la política `pairing`: escribe al bot y aprueba el código desde el contenedor:

```bash
docker exec openclaw node dist/index.js pairing list telegram
docker exec openclaw node dist/index.js pairing approve telegram <CODE>
```

## OmniRoute

El instalador crea la red Docker externa `openclaw-omniroute` si aún no existe. Conecta el contenedor de OmniRoute a esa misma red y configura el proveedor en OpenClaw para usar `http://omniroute:20128/v1`.

Si el contenedor OpenClaw ya existe y quieres aplicar cambios de imagen, clave o configuración, vuelve a ejecutarlo con `RECREATE=1`:

```bash
TELEGRAM_BOT_TOKEN='TOKEN_NUEVO' \
RECREATE=1 DATA_DIR=/mnt/POOL/apps/openclaw \
./install-openclaw.sh
```

Esto elimina y vuelve a crear el contenedor, pero conserva los datos persistentes.

Para usar OmniRoute desde otro equipo sin publicar el puerto en la red, publica el puerto de OmniRoute solo en la interfaz local del NAS:

```yaml
ports:
  - "127.0.0.1:20128:20128"
```

Después de recrear ese contenedor, crea el túnel SSH desde tu equipo:

```bash
ssh -N -L 20128:127.0.0.1:20128 USUARIO@IP_DE_TRUENAS
```

La API estará disponible localmente en `http://127.0.0.1:20128/v1`. No publiques el puerto como `20128:20128` ni `0.0.0.0:20128:20128`.

Para instalar el proveedor OmniRoute, OpenClaw debe ser la versión 2026.7.1 o posterior:

```bash
docker exec openclaw node dist/index.js --version
docker exec -it openclaw node dist/index.js plugins install clawhub:@ekinnee/omniroute-provider
docker exec openclaw node dist/index.js config set models.providers.omniroute \
  '{"api":"openai-completions","baseUrl":"http://omniroute:20128/v1","models":[]}' \
  --strict-json
docker exec openclaw node dist/index.js models list
```

## Configuración

Consulta [.env.example](./.env.example) para ver las variables principales. Entre ellas:

| Variable | Valor predeterminado | Descripción |
| --- | --- | --- |
| `DATA_DIR` | `/mnt/data/apps/openclaw` | Directorio persistente del host |
| `OPENCLAW_IMAGE` | `ghcr.io/openclaw/openclaw:latest` | Imagen del contenedor |
| `CONTAINER_NAME` | `openclaw` | Nombre del contenedor |
| `OPENCLAW_GATEWAY_PORT` | `18789` | Puerto de la interfaz web |
| `OPENCLAW_BRIDGE_PORT` | `18790` | Puerto del bridge |
| `OPENCLAW_MSTEAMS_PORT` | `3978` | Puerto de Microsoft Teams |
| `OPENCLAW_GATEWAY_BIND` | `lan` | Dirección de escucha del gateway |
| `OPENCLAW_TZ` | `UTC` | Zona horaria del contenedor |
| `TELEGRAM_BOT_TOKEN` | Obligatorio en la primera instalación | Token del bot de Telegram |
| `OMNIROUTE_API_KEY` | Vacío | Clave API opcional de OmniRoute |
| `OMNIROUTE_NETWORK` | `openclaw-omniroute` | Red compartida con OmniRoute |
| `RECREATE` | `0` | Usa `1` para recrear un contenedor existente |

El instalador guarda la configuración generada en `$DATA_DIR/.env`; al repetir la instalación recupera de ahí el token del gateway y las claves de integración que no se vuelvan a proporcionar. Protege ese archivo y sus copias de seguridad.

Para usar una imagen que incluya Chromium:

```bash
TELEGRAM_BOT_TOKEN='TOKEN_NUEVO' \
OPENCLAW_IMAGE=ghcr.io/openclaw/openclaw:latest-browser \
RECREATE=1 DATA_DIR=/mnt/POOL/apps/openclaw \
./install-openclaw.sh
```

## Operación

```bash
docker logs -f openclaw
docker restart openclaw
docker exec -it openclaw node dist/index.js --help
```

El contenedor no se administra desde la interfaz de TrueNAS Apps. Usa la política `unless-stopped` para reiniciarse automáticamente. No expongas el puerto del gateway a Internet sin TLS y autenticación; úsalo en la LAN o detrás de un proxy inverso.
