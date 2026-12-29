#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
DOMAINS_CONF="$PROJECT_DIR/certbot/domains.conf"
TEMPLATE="$PROJECT_DIR/templates/site.conf.template"
CONF_DIR="$PROJECT_DIR/nginx/conf.d"

# --- Validar argumentos ---
if [ $# -lt 2 ]; then
  echo "Uso: $0 <dominio> <backend> [dominio_raiz_opcional]"
  echo "Ejemplo: $0 app.example.com my-backend:80"
  echo "Ejemplo con custom root: $0 cameras.com.ar cameras-landing:80 cameras.com.ar"
  exit 1
fi

DOMAIN="$1"
BACKEND="$2"

# --- Determinar root domain y cert name ---
SLD_CCTLD_REGEX='(com|net|org|gob|edu|gov|tur|int|mil|co|ac|nom)\.[a-z]{2}'

get_root_domain() {
  local dom="$1"
  dom="${dom%.}" # Eliminar punto final si existe
  
  local dots
  dots=$(echo "$dom" | tr -cd '.' | wc -c)
  if [ "$dots" -le 1 ]; then
    echo "$dom"
    return
  fi
  
  # Si termina en ccTLD de dos niveles (ej: .com.ar, .co.uk, .com.br, .org.es)
  if [[ "$dom" =~ \.${SLD_CCTLD_REGEX}$ ]]; then
    local suffix="${BASH_REMATCH[0]}"
    local prefix="${dom%$suffix}"
    local main="${prefix##*.}"
    echo "${main}${suffix}"
  else
    # TLD estándar de un nivel (ej: .com, .org, .net, .io)
    local suffix="${dom##*.}"
    local prefix="${dom%.$suffix}"
    local main="${prefix##*.}"
    echo "${main}.${suffix}"
  fi
}

if [ $# -ge 3 ]; then
  ROOT_DOMAIN="$3"
  echo "Usando root domain especificado: $ROOT_DOMAIN"
else
  ROOT_DOMAIN=$(get_root_domain "$DOMAIN")
fi

# Validar que ROOT_DOMAIN no sea un TLD pelado (ej: ar, com.ar)
if [[ "$ROOT_DOMAIN" != *.* ]] || [[ "$ROOT_DOMAIN" =~ ^${SLD_CCTLD_REGEX}$ ]]; then
  echo "ERROR: '$ROOT_DOMAIN' es un TLD inválido y no se puede emitir un certificado para él." >&2
  exit 1
fi

CERT_NAME="$ROOT_DOMAIN"
WILDCARD_ENTRY="*.${ROOT_DOMAIN},${ROOT_DOMAIN}"

echo "Dominio:    $DOMAIN"
echo "Root:       $ROOT_DOMAIN"
echo "Cert name:  $CERT_NAME"
echo "Wildcard:   $WILDCARD_ENTRY"
echo ""

# --- 1. Agregar wildcard a domains.conf si no existe ---
ESCAPED_ROOT="${ROOT_DOMAIN//./\\.}"
if grep -Eq "^\*\.${ESCAPED_ROOT}(,|$)" "$DOMAINS_CONF" 2>/dev/null; then
  echo "[domains.conf] Wildcard *.${ROOT_DOMAIN} ya existe, no se agrega."
else
  echo "$WILDCARD_ENTRY" >> "$DOMAINS_CONF"
  echo "[domains.conf] Agregado: $WILDCARD_ENTRY"
fi

# --- 2. Generar nginx conf desde template ---
CONF_FILE="$CONF_DIR/${DOMAIN}.conf"
if [ -f "$CONF_FILE" ]; then
  echo "[nginx] $CONF_FILE ya existe, se sobreescribe."
fi

sed -e "s/{{DOMAIN}}/$DOMAIN/g" \
    -e "s/{{CERT_NAME}}/$CERT_NAME/g" \
    -e "s|{{BACKEND}}|$BACKEND|g" \
    "$TEMPLATE" > "$CONF_FILE"

echo "[nginx] Creado: $CONF_FILE"

# --- 3. Restart certbot para que genere el cert ---
echo "[certbot] Reiniciando certbot..."
docker compose -f "$PROJECT_DIR/docker-compose.yml" restart certbot

# --- 4. Esperar a que el cert exista (chequea dentro del container) ---
echo "[certbot] Esperando certificado para $CERT_NAME..."
CERT_CONTAINER_PATH="/etc/letsencrypt/live/$CERT_NAME/fullchain.pem"
TRIES=0
MAX_TRIES=60
while ! docker exec certbot test -f "$CERT_CONTAINER_PATH" 2>/dev/null; do
  TRIES=$((TRIES + 1))
  if [ "$TRIES" -ge "$MAX_TRIES" ]; then
    echo "ERROR: Timeout esperando certificado en $CERT_CONTAINER_PATH"
    exit 1
  fi
  sleep 5
done
echo "[certbot] Certificado listo."

# --- 5. Reload nginx ---
echo "[nginx] Recargando nginx..."
docker exec nginx nginx -s reload
echo ""
echo "Listo: https://$DOMAIN"
