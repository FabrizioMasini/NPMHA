#!/usr/bin/env bash
# Instalador HA para Nginx Proxy Manager + Keepalived en dos nodos Docker.
# Ejecutar como root en el nodo principal. Orientado a Ubuntu/Debian + SQLite.
set -Eeuo pipefail

VERSION="1.1.1"
NPM_HOME="/opt/npm-ha"
CONF_FILE="/etc/npm-ha.conf"
SYNC_SCRIPT="/usr/local/sbin/npm-ha-sync.sh"
CRON_FILE="/etc/cron.d/npm-ha-sync"
SSH_KEY="/root/.ssh/npm-ha-ed25519"
NPM_IMAGE="jc21/nginx-proxy-manager:latest"
TZ_NAME="America/Argentina/Cordoba"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

require_root() {
  [[ "$(id -u)" -eq 0 ]] || die "Ejecutá el instalador como root: sudo -i && bash $0"
}

valid_ipv4() {
  python3 - "$1" <<'PY' >/dev/null 2>&1
import ipaddress, sys
ipaddress.IPv4Address(sys.argv[1])
PY
}

apt_prepare() {
  [[ -r /etc/os-release ]] || die "No puedo identificar la distribución."
  . /etc/os-release
  [[ "${ID:-}" == "ubuntu" || "${ID:-}" == "debian" ]] || die "Este instalador está preparado para Ubuntu/Debian."
  command -v apt-get >/dev/null 2>&1 || die "No se encontró apt-get."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y ca-certificates curl iproute2 openssh-client rsync sqlite3 python3 cron openssl util-linux
  if ! command -v docker >/dev/null 2>&1; then
    apt-get install -y docker.io
  fi
  if ! docker compose version >/dev/null 2>&1; then
    if apt-cache show docker-compose-v2 >/dev/null 2>&1; then
      apt-get install -y docker-compose-v2
    elif apt-cache show docker-compose-plugin >/dev/null 2>&1; then
      apt-get install -y docker-compose-plugin
    else
      die "No encuentro un paquete Docker Compose v2. Instalá el plugin 'docker compose' y volvé a ejecutar."
    fi
  fi
  docker compose version >/dev/null 2>&1 || die "Docker Compose v2 no quedó disponible."
  systemctl enable --now docker
  systemctl enable --now cron
}

route_info_local() {
  local peer="$1" result
  result="$(ip -4 route get "$peer" 2>/dev/null | awk '{for(i=1;i<=NF;i++){if($i=="dev") d=$(i+1); if($i=="src") s=$(i+1)}} END{if(d!="" && s!="") print d, s}')"
  [[ -n "$result" ]] || die "No pude determinar la interfaz/IP local para llegar a $peer."
  printf '%s\n' "$result"
}

prefix_for_ip_local() {
  local iface="$1" ipaddr="$2" cidr
  cidr="$(ip -o -4 addr show dev "$iface" | awk -v ip="$ipaddr" '$4 ~ ("^" ip "/") {print $4; exit}')"
  [[ -n "$cidr" ]] || die "No encontré la máscara de $ipaddr en $iface."
  printf '%s\n' "${cidr#*/}"
}

write_keepalived_conf() {
  local file="$1" state="$2" router="$3" iface="$4" node_ip="$5" peer_ip="$6" priority="$7" vip="$8" prefix="$9" vrid="${10}" auth="${11}"
  cat > "$file" <<EOF2
global_defs {
    router_id ${router}
    enable_script_security
}

vrrp_script chk_npm {
    script "/usr/bin/curl -fsS --max-time 1 http://127.0.0.1:81/ >/dev/null"
    interval 2
    timeout 2
    fall 2
    rise 2
}

vrrp_instance VI_NPM {
    state ${state}
    interface ${iface}
    virtual_router_id ${vrid}
    priority ${priority}
    advert_int 1
    nopreempt
    unicast_src_ip ${node_ip}
    unicast_peer {
        ${peer_ip}
    }
    authentication {
        auth_type PASS
        auth_pass ${auth}
    }
    virtual_ipaddress {
        ${vip}/${prefix} dev ${iface}
    }
    track_script {
        chk_npm
    }
}
EOF2
  chmod 0644 "$file"
}

write_compose() {
  mkdir -p "$NPM_HOME/keepalived" "$NPM_HOME/data" "$NPM_HOME/letsencrypt"
  cat > "$NPM_HOME/docker-compose.yml" <<EOF2
services:
  app:
    image: '${NPM_IMAGE}'
    restart: unless-stopped
    environment:
      TZ: "${TZ_NAME}"
    ports:
      - '80:80'
      - '81:81'
      - '443:443'
    volumes:
      - ./data:/data
      - ./letsencrypt:/etc/letsencrypt

  keepalived:
    build: ./keepalived
    container_name: keepalived
    restart: unless-stopped
    network_mode: host
    cap_add:
      - NET_ADMIN
      - NET_BROADCAST
      - NET_RAW
    volumes:
      - ./keepalived/keepalived.conf:/etc/keepalived/keepalived.conf:ro
    depends_on:
      - app
EOF2
  cat > "$NPM_HOME/keepalived/Dockerfile" <<'EOF2'
FROM alpine:3.22
RUN apk add --no-cache keepalived curl
ENTRYPOINT ["/usr/sbin/keepalived"]
CMD ["-n", "-l", "-f", "/etc/keepalived/keepalived.conf"]
EOF2
  chmod 0644 "$NPM_HOME/docker-compose.yml" "$NPM_HOME/keepalived/Dockerfile"
}

save_config() {
  local secondary_ip="$1" secondary_user="$2" primary_ip="$3" secondary_node_ip="$4"
  local primary_if="$5" secondary_if="$6" prefix="$7" vip="$8" vrid="$9" auth="${10}" remote_is_root="${11}"
  umask 077
  cat > "$CONF_FILE" <<EOF2
SSH_USER=$(printf '%q' "$secondary_user")
SECONDARY_IP=$(printf '%q' "$secondary_ip")
SSH_TARGET=$(printf '%q' "${secondary_user}@${secondary_ip}")
SSH_KEY=$(printf '%q' "$SSH_KEY")
PRIMARY_IP=$(printf '%q' "$primary_ip")
SECONDARY_NODE_IP=$(printf '%q' "$secondary_node_ip")
PRIMARY_IF=$(printf '%q' "$primary_if")
SECONDARY_IF=$(printf '%q' "$secondary_if")
VIP=$(printf '%q' "$vip")
VIP_PREFIX=$(printf '%q' "$prefix")
VRID=$(printf '%q' "$vrid")
AUTH_PASS=$(printf '%q' "$auth")
REMOTE_IS_ROOT=$(printf '%q' "$remote_is_root")
NPM_HOME=$(printf '%q' "$NPM_HOME")
EOF2
  chmod 0600 "$CONF_FILE"
}

write_sync_script() {
  cat > "$SYNC_SCRIPT" <<'EOF2'
#!/usr/bin/env bash
set -Eeuo pipefail
source /etc/npm-ha.conf

LOG_PREFIX="[npm-ha-sync]"
log() { printf '%s [%s] %s\n' "$LOG_PREFIX" "$(date '+%F %T')" "$*"; }

exec 9>/run/lock/npm-ha-sync.lock
if ! flock -n 9; then log "Ya hay una sincronización en ejecución; salgo."; exit 0; fi

SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10)
remote_exec() {
  local command="$1" quoted
  printf -v quoted '%q' "$command"
  if [[ "$REMOTE_IS_ROOT" == "yes" ]]; then
    ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "bash -lc $quoted"
  else
    ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "sudo -n bash -lc $quoted"
  fi
}

has_local_vip() {
  ip -o -4 addr show | awk -v target="$VIP" '$4 ~ ("^" target "/") {found=1} END {exit !found}'
}
remote_has_vip() {
  remote_exec "ip -o -4 addr show | grep -Fq '$VIP/'"
}

LOCAL_ACTIVE="no"
REMOTE_ACTIVE="no"
if has_local_vip; then LOCAL_ACTIVE="yes"; fi
if remote_has_vip; then REMOTE_ACTIVE="yes"; fi

if [[ "$LOCAL_ACTIVE" == "yes" && "$REMOTE_ACTIVE" == "yes" ]]; then
  log "ERROR: ambos nodos anuncian la VIP. Revisá Keepalived; no sincronizo."
  exit 1
elif [[ "$LOCAL_ACTIVE" == "no" && "$REMOTE_ACTIVE" == "no" ]]; then
  log "Ningún nodo tiene la VIP (o el secundario no responde). No sincronizo."
  exit 0
fi

if [[ "$LOCAL_ACTIVE" == "yes" ]]; then
  SOURCE_NODE="local"
  DEST_NODE="remote"
  SOURCE_DB="$NPM_HOME/data/database.sqlite"
  log "La VIP está en el principal: sincronizaré principal -> secundario."
else
  SOURCE_NODE="remote"
  DEST_NODE="local"
  SOURCE_DB="$NPM_HOME/data/database.sqlite"
  log "La VIP está en el secundario: sincronizaré secundario -> principal para preservar los cambios del nodo activo."
fi

TMP_DIR="$(mktemp -d /var/tmp/npm-ha-sync.XXXXXX)"
LOCAL_STAGE="$TMP_DIR/staging"
REMOTE_STAGE="$NPM_HOME/.sync-staging"
REMOTE_DB_BACKUP="/var/tmp/npm-ha-source-database.sqlite"
LOCAL_STOPPED="no"
REMOTE_STOPPED="no"

if [[ "$REMOTE_IS_ROOT" == "yes" ]]; then REMOTE_RSYNC="rsync"; else REMOTE_RSYNC="sudo -n rsync"; fi
RSYNC_RSH="ssh -i $SSH_KEY -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10"

cleanup() {
  if [[ "$LOCAL_STOPPED" == "yes" ]]; then
    log "Intento volver a iniciar NPM local..."
    (cd "$NPM_HOME" && docker compose start app) || true
  fi
  if [[ "$REMOTE_STOPPED" == "yes" ]]; then
    log "Intento volver a iniciar NPM remoto..."
    remote_exec "docker compose -f '$NPM_HOME/docker-compose.yml' start app" || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

if [[ "$SOURCE_NODE" == "local" ]]; then
  [[ -s "$NPM_HOME/data/database.sqlite" ]] || { log "No encuentro la SQLite local."; exit 1; }
  log "Generando backup SQLite consistente en el principal..."
  sqlite3 "$NPM_HOME/data/database.sqlite" ".timeout 10000" ".backup '$TMP_DIR/database.sqlite'"
  [[ "$(sqlite3 "$TMP_DIR/database.sqlite" 'PRAGMA integrity_check;')" == "ok" ]] || { log "Falló integrity_check de SQLite local."; exit 1; }

  log "Preparando staging en el secundario..."
  remote_exec "rm -rf '$REMOTE_STAGE' && mkdir -p '$REMOTE_STAGE/data' '$REMOTE_STAGE/letsencrypt'"
  rsync -aH --delete \
    --exclude='database.sqlite' --exclude='database.sqlite-wal' --exclude='database.sqlite-shm' --exclude='database.sqlite-journal' \
    --rsync-path="$REMOTE_RSYNC" -e "$RSYNC_RSH" \
    "$NPM_HOME/data/" "$SSH_TARGET:$REMOTE_STAGE/data/"
  rsync -aH --delete --rsync-path="$REMOTE_RSYNC" -e "$RSYNC_RSH" \
    "$NPM_HOME/letsencrypt/" "$SSH_TARGET:$REMOTE_STAGE/letsencrypt/"
  rsync -a --rsync-path="$REMOTE_RSYNC" -e "$RSYNC_RSH" \
    "$TMP_DIR/database.sqlite" "$SSH_TARGET:$REMOTE_STAGE/database.sqlite.new"

  if ! has_local_vip || remote_has_vip; then
    log "Cambió el dueño de la VIP durante la preparación. No aplico el staging."
    exit 0
  fi

  log "Aplicando datos en el secundario (se pausa brevemente el NPM pasivo)..."
  remote_exec "docker compose -f '$NPM_HOME/docker-compose.yml' stop app"
  REMOTE_STOPPED="yes"
  remote_exec "set -e; rsync -aH --delete --exclude='database.sqlite' --exclude='database.sqlite-wal' --exclude='database.sqlite-shm' --exclude='database.sqlite-journal' '$REMOTE_STAGE/data/' '$NPM_HOME/data/'; rsync -aH --delete '$REMOTE_STAGE/letsencrypt/' '$NPM_HOME/letsencrypt/'; rm -f '$NPM_HOME/data/database.sqlite-wal' '$NPM_HOME/data/database.sqlite-shm' '$NPM_HOME/data/database.sqlite-journal'; mv -f '$REMOTE_STAGE/database.sqlite.new' '$NPM_HOME/data/database.sqlite'; docker compose -f '$NPM_HOME/docker-compose.yml' start app"
  REMOTE_STOPPED="no"
else
  remote_exec "test -s '$NPM_HOME/data/database.sqlite'"
  log "Generando backup SQLite consistente en el secundario activo..."
  remote_exec "rm -f '$REMOTE_DB_BACKUP'; sqlite3 '$NPM_HOME/data/database.sqlite' \".timeout 10000\" \".backup '$REMOTE_DB_BACKUP'\"; test \"\$(sqlite3 '$REMOTE_DB_BACKUP' 'PRAGMA integrity_check;')\" = ok"

  mkdir -p "$LOCAL_STAGE/data" "$LOCAL_STAGE/letsencrypt"
  log "Descargando los datos del secundario activo al staging local..."
  rsync -aH --delete \
    --exclude='database.sqlite' --exclude='database.sqlite-wal' --exclude='database.sqlite-shm' --exclude='database.sqlite-journal' \
    --rsync-path="$REMOTE_RSYNC" -e "$RSYNC_RSH" \
    "$SSH_TARGET:$NPM_HOME/data/" "$LOCAL_STAGE/data/"
  rsync -aH --delete --rsync-path="$REMOTE_RSYNC" -e "$RSYNC_RSH" \
    "$SSH_TARGET:$NPM_HOME/letsencrypt/" "$LOCAL_STAGE/letsencrypt/"
  rsync -a --rsync-path="$REMOTE_RSYNC" -e "$RSYNC_RSH" \
    "$SSH_TARGET:$REMOTE_DB_BACKUP" "$LOCAL_STAGE/database.sqlite.new"

  if has_local_vip || ! remote_has_vip; then
    log "Cambió el dueño de la VIP durante la preparación. No aplico el staging."
    exit 0
  fi

  log "Aplicando datos en el principal (se pausa brevemente el NPM pasivo)..."
  (cd "$NPM_HOME" && docker compose stop app)
  LOCAL_STOPPED="yes"
  rsync -aH --delete \
    --exclude='database.sqlite' --exclude='database.sqlite-wal' --exclude='database.sqlite-shm' --exclude='database.sqlite-journal' \
    "$LOCAL_STAGE/data/" "$NPM_HOME/data/"
  rsync -aH --delete "$LOCAL_STAGE/letsencrypt/" "$NPM_HOME/letsencrypt/"
  rm -f "$NPM_HOME/data/database.sqlite-wal" "$NPM_HOME/data/database.sqlite-shm" "$NPM_HOME/data/database.sqlite-journal"
  mv -f "$LOCAL_STAGE/database.sqlite.new" "$NPM_HOME/data/database.sqlite"
  (cd "$NPM_HOME" && docker compose start app)
  LOCAL_STOPPED="no"
  remote_exec "rm -f '$REMOTE_DB_BACKUP'" || true

  # Failback controlado: solo después de haber copiado la base activa al principal.
  log "Datos replicados. Intentando devolver la VIP al principal..."
  remote_exec "docker compose -f '$NPM_HOME/docker-compose.yml' stop keepalived" || {
    log "No pude detener Keepalived remoto; el secundario conserva la VIP."
    exit 0
  }
  failback_tries=0
  until has_local_vip; do
    ((failback_tries+=1))
    (( failback_tries > 15 )) && break
    sleep 1
  done
  remote_exec "docker compose -f '$NPM_HOME/docker-compose.yml' start keepalived" || true
  if has_local_vip; then
    log "Failback completado: el principal volvió a tomar la VIP."
  else
    log "El principal no tomó la VIP; el Keepalived secundario fue iniciado nuevamente. Revisá salud/interfaz/logs."
  fi
fi

log "Sincronización activa -> pasiva finalizada correctamente."

EOF2
  chmod 0750 "$SYNC_SCRIPT"
}

install_cron() {
  cat > "$CRON_FILE" <<EOF2
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
0 */3 * * * root $SYNC_SCRIPT >> /var/log/npm-ha-sync.log 2>&1
EOF2
  chmod 0644 "$CRON_FILE"
  systemctl restart cron
}

remote_run_as_root() {
  local cmd="$1" quoted
  printf -v quoted '%q' "$cmd"
  if [[ "$REMOTE_IS_ROOT" == "yes" ]]; then
    ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "bash -lc $quoted"
  else
    ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "sudo -n bash -lc $quoted"
  fi
}

setup_cluster() {
  local secondary_ip vip ssh_user vrid primary_if primary_ip secondary_route secondary_if secondary_node_ip
  local primary_prefix secondary_cidr secondary_prefix auth_pass remote_uid remote_bootstrap rsync_remote

  read -rp "IP del nodo secundario: " secondary_ip
  valid_ipv4 "$secondary_ip" || die "IP secundaria inválida: $secondary_ip"
  read -rp "IP virtual (VIP) de Keepalived: " vip
  valid_ipv4 "$vip" || die "VIP inválida: $vip"
  read -rp "Usuario SSH del nodo secundario [admingp]: " ssh_user
  ssh_user="${ssh_user:-admingp}"
  [[ "$ssh_user" =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*$ ]] || die "Nombre de usuario SSH inválido."
  read -rp "Virtual Router ID (VRID) [51]: " vrid
  vrid="${vrid:-51}"
  [[ "$vrid" =~ ^[0-9]+$ ]] && (( vrid >= 1 && vrid <= 255 )) || die "VRID debe ser un número entre 1 y 255."
  [[ "$secondary_ip" != "$vip" ]] || die "La VIP no puede ser igual a la IP del nodo secundario."

  log "Instalando/verificando dependencias en el principal..."
  apt_prepare
  mkdir -p /root/.ssh
  chmod 0700 /root/.ssh

  read -r primary_if primary_ip < <(route_info_local "$secondary_ip")
  primary_prefix="$(prefix_for_ip_local "$primary_if" "$primary_ip")"
  log "Principal detectado: $primary_ip/$primary_prefix por interfaz $primary_if"

  if [[ ! -s "$SSH_KEY" ]]; then
    log "Generando clave SSH Ed25519 sin passphrase para permitir cron..."
    ssh-keygen -q -t ed25519 -N '' -C "npm-ha-$(hostname -s)" -f "$SSH_KEY"
  fi
  chmod 0600 "$SSH_KEY"
  chmod 0644 "$SSH_KEY.pub"
  log "Instalando clave pública en ${ssh_user}@${secondary_ip}. Se solicitará la contraseña SSH inicial."
  ssh-copy-id -i "$SSH_KEY.pub" -o StrictHostKeyChecking=accept-new "${ssh_user}@${secondary_ip}"

  SSH_TARGET="${ssh_user}@${secondary_ip}"
  SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10)
  remote_uid="$(ssh "${SSH_OPTS[@]}" "$SSH_TARGET" 'id -u')" || die "No puedo autenticar por SSH con la clave recién instalada."
  if [[ "$remote_uid" == "0" ]]; then
    REMOTE_IS_ROOT="yes"
  else
    ssh "${SSH_OPTS[@]}" "$SSH_TARGET" 'sudo -n bash -c true && sudo -n rsync --version >/dev/null' >/dev/null 2>&1 || die "El usuario remoto no es root ni tiene sudo NOPASSWD para bash y rsync. Usá root o configurá sudo sin contraseña para ese usuario."
    REMOTE_IS_ROOT="no"
  fi

  secondary_route="$(ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "ip -4 route get '$primary_ip'" | awk '{for(i=1;i<=NF;i++){if($i=="dev") d=$(i+1); if($i=="src") s=$(i+1)}} END{if(d!="" && s!="") print d, s}')"
  [[ -n "$secondary_route" ]] || die "No pude determinar la interfaz/IP del nodo secundario para llegar a $primary_ip."
  read -r secondary_if secondary_node_ip <<< "$secondary_route"
  secondary_cidr="$(ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "ip -o -4 addr show dev '$secondary_if'" | awk -v ip="$secondary_node_ip" '$4 ~ ("^" ip "/") {print $4; exit}')"
  [[ -n "$secondary_cidr" ]] || die "No pude leer la máscara de $secondary_node_ip en el secundario."
  secondary_prefix="${secondary_cidr#*/}"
  log "Secundario detectado: $secondary_node_ip/$secondary_prefix por interfaz $secondary_if"

  python3 - "$primary_ip/$primary_prefix" "$secondary_node_ip/$secondary_prefix" "$vip" <<'PY'
import ipaddress, sys
p = ipaddress.ip_interface(sys.argv[1])
s = ipaddress.ip_interface(sys.argv[2])
v = ipaddress.ip_address(sys.argv[3])
if p.network != s.network:
    raise SystemExit(f"ERROR: los nodos no están en la misma subred: {p.network} vs {s.network}")
if v not in p.network:
    raise SystemExit(f"ERROR: la VIP {v} no pertenece a la subred {p.network}")
if v in (p.ip, s.ip):
    raise SystemExit("ERROR: la VIP coincide con la IP de uno de los nodos")
if v in (p.network.network_address, p.network.broadcast_address):
    raise SystemExit("ERROR: la VIP no puede ser la dirección de red ni broadcast")
print(f"Subred validada: {p.network}")
PY

  auth_pass="$(openssl rand -hex 4)"
  write_compose
  write_keepalived_conf "$NPM_HOME/keepalived/keepalived.conf" "BACKUP" "NPM_PRIMARY" "$primary_if" "$primary_ip" "$secondary_node_ip" 150 "$vip" "$primary_prefix" "$vrid" "$auth_pass"

  save_config "$secondary_ip" "$ssh_user" "$primary_ip" "$secondary_node_ip" "$primary_if" "$secondary_if" "$primary_prefix" "$vip" "$vrid" "$auth_pass" "$REMOTE_IS_ROOT"

  log "Preparando Docker en el secundario..."
  remote_bootstrap="$(mktemp)"
  cat > "$remote_bootstrap" <<'REMOTE'
#!/usr/bin/env bash
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
. /etc/os-release
[[ "${ID:-}" == "ubuntu" || "${ID:-}" == "debian" ]] || { echo "Se requiere Ubuntu/Debian" >&2; exit 1; }
apt-get update -y
apt-get install -y ca-certificates curl iproute2 rsync sqlite3
if ! command -v docker >/dev/null 2>&1; then apt-get install -y docker.io; fi
if ! docker compose version >/dev/null 2>&1; then
  if apt-cache show docker-compose-v2 >/dev/null 2>&1; then apt-get install -y docker-compose-v2
  elif apt-cache show docker-compose-plugin >/dev/null 2>&1; then apt-get install -y docker-compose-plugin
  else echo "No se encontró un paquete Docker Compose v2" >&2; exit 1; fi
fi
docker compose version >/dev/null
systemctl enable --now docker
mkdir -p /opt/npm-ha/data /opt/npm-ha/letsencrypt /opt/npm-ha/keepalived
REMOTE
  remote_run_as_root "bash -s" < "$remote_bootstrap" || { rm -f "$remote_bootstrap"; die "Falló la preparación del secundario."; }
  rm -f "$remote_bootstrap"

  mkdir -p "$NPM_HOME/keepalived"
  # El secundario recibe la misma versión de NPM, pero con Keepalived BACKUP y menor prioridad.
  local secondary_conf
  secondary_conf="$(mktemp)"
  write_keepalived_conf "$secondary_conf" "BACKUP" "NPM_SECONDARY" "$secondary_if" "$secondary_node_ip" "$primary_ip" 100 "$vip" "$primary_prefix" "$vrid" "$auth_pass"
  cp "$secondary_conf" "$NPM_HOME/keepalived/keepalived.conf.secondary"
  rm -f "$secondary_conf"

  log "Copiando configuración Docker al secundario..."
  if [[ "$REMOTE_IS_ROOT" == "yes" ]]; then rsync_remote="rsync"; else rsync_remote="sudo -n rsync"; fi
  local rsync_rsh="ssh -i $SSH_KEY -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10"
  rsync -a --rsync-path="$rsync_remote" -e "$rsync_rsh" \
    "$NPM_HOME/docker-compose.yml" "$SSH_TARGET:$NPM_HOME/"
  rsync -a --rsync-path="$rsync_remote" -e "$rsync_rsh" \
    "$NPM_HOME/keepalived/Dockerfile" "$SSH_TARGET:$NPM_HOME/keepalived/Dockerfile"
  rsync -a --rsync-path="$rsync_remote" -e "$rsync_rsh" \
    "$NPM_HOME/keepalived/keepalived.conf.secondary" "$SSH_TARGET:$NPM_HOME/keepalived/keepalived.conf"
  rm -f "$NPM_HOME/keepalived/keepalived.conf.secondary"

  # Evitar pisar una instancia NPM/NGINX que ya esté escuchando en los puertos requeridos.
  local port
  for port in 80 81 443; do
    if ss -lntH "sport = :$port" 2>/dev/null | grep -q .; then
      die "El puerto $port ya está ocupado en el principal. Migrá/detené la instancia actual antes de continuar."
    fi
  done
  remote_run_as_root "for p in 80 81 443; do if ss -lntH \"sport = :\$p\" 2>/dev/null | grep -q .; then echo \"El puerto \$p está ocupado en el secundario\" >&2; exit 1; fi; done" || die "Hay puertos ocupados en el secundario; liberá 80, 81 y 443 antes de continuar."

  log "Iniciando NPM + Keepalived en el principal..."
  (cd "$NPM_HOME" && docker compose up -d --build)
  log "Esperando que NPM responda en el principal antes de iniciar el backup..."
  local health_tries=0
  until curl -fsS --max-time 2 http://127.0.0.1:81/ >/dev/null 2>&1; do
    ((health_tries+=1))
    (( health_tries <= 90 )) || die "NPM no respondió en el puerto 81. Revisá: cd $NPM_HOME && docker compose logs app"
    sleep 2
  done
  log "Esperando que el principal gane la primera elección VRRP..."
  local primary_vip_tries=0
  until ip -o -4 addr show | grep -Fq "$vip/"; do
    ((primary_vip_tries+=1))
    (( primary_vip_tries <= 20 )) || die "El principal no tomó la VIP. Revisá Keepalived y el firewall (VRRP protocolo 112)."
    sleep 1
  done
  log "Iniciando NPM + Keepalived en el secundario..."
  remote_run_as_root "cd '$NPM_HOME' && docker compose up -d --build"

  write_sync_script
  install_cron
  log "Esperando la inicialización de la base SQLite en el principal..."
  local tries=0
  until [[ -s "$NPM_HOME/data/database.sqlite" ]]; do
    ((tries+=1))
    (( tries <= 60 )) || die "NPM no generó $NPM_HOME/data/database.sqlite. Revisá: cd $NPM_HOME && docker compose logs app"
    sleep 3
  done
  log "Esperando que el principal tome la VIP..."
  tries=0
  until ip -o -4 addr show | grep -Fq "$vip/"; do
    ((tries+=1))
    (( tries <= 20 )) || log "AVISO: la VIP todavía no aparece en el principal; revisá los logs de Keepalived y el firewall (VRRP protocolo 112)."
    (( tries <= 20 )) || break
    sleep 1
  done

  log "Ejecutando la primera sincronización..."
  "$SYNC_SCRIPT" || log "AVISO: la primera sincronización falló; quedó programada para reintentarse cada 3 horas."

  cat <<EOF2

============================================================
 HA NGINX PROXY MANAGER CONFIGURADO
============================================================
Principal:       ${primary_ip}
Secundario:      ${secondary_node_ip}
VIP:             ${vip}/${primary_prefix}
Interfaz:        ${primary_if} / ${secondary_if}
VRID:            ${vrid}
Directorio:      ${NPM_HOME}
Cron:            cada 3 horas (minuto 00)
Log de sync:     /var/log/npm-ha-sync.log
Clave SSH:       ${SSH_KEY}

Administración:
  NPM:           http://${vip}:81
  Estado:        cd ${NPM_HOME} && docker compose ps
  Logs NPM:      cd ${NPM_HOME} && docker compose logs -f app
  Logs Keepalived: cd ${NPM_HOME} && docker compose logs -f keepalived
  Sync manual:   ${SYNC_SCRIPT}

IMPORTANTE: la VIP requiere que ambos nodos estén en la misma red/VLAN L2
            y que el firewall permita VRRP (protocolo IP 112) entre ellos.
            Cada 3 horas se sincroniza el nodo que tiene la VIP hacia el pasivo.
            Si el secundario estaba activo, se replica primero y luego se intenta
            devolver la VIP al principal (failback controlado).
============================================================
EOF2
}

manual_sync() {
  [[ -f "$CONF_FILE" && -x "$SYNC_SCRIPT" ]] || { log "Primero ejecutá la opción 1 para configurar el cluster."; return 1; }
  "$SYNC_SCRIPT"
}

show_status() {
  if [[ ! -f "$CONF_FILE" ]]; then log "Todavía no hay configuración guardada."; return; fi
  # shellcheck disable=SC1090
  source "$CONF_FILE"
  echo
  echo "--- Principal ---"
  (cd "$NPM_HOME" && docker compose ps) || true
  echo "VIP local:"
  ip -o -4 addr show | grep -F "$VIP/" || echo "No está asignada en este nodo."
  echo
  echo "--- Secundario ---"
  local ssh_opts=(-i "$SSH_KEY" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=5)
  if [[ "$REMOTE_IS_ROOT" == "yes" ]]; then
    ssh "${ssh_opts[@]}" "$SSH_TARGET" "cd '$NPM_HOME' && docker compose ps" || true
    ssh "${ssh_opts[@]}" "$SSH_TARGET" "ip -o -4 addr show | grep -F '$VIP/' || true" || true
  else
    ssh "${ssh_opts[@]}" "$SSH_TARGET" "sudo -n bash -lc 'cd $NPM_HOME && docker compose ps'" || true
    ssh "${ssh_opts[@]}" "$SSH_TARGET" "sudo -n bash -lc \"ip -o -4 addr show | grep -F '$VIP/' || true\"" || true
  fi
  echo
  echo "Cron: $CRON_FILE"
  echo "Log:  /var/log/npm-ha-sync.log"
}

main_menu() {
  require_root
  while true; do
    echo
    echo "================================================"
    echo " NPM + KEEPALIVED HA - Instalador v${VERSION}"
    echo "================================================"
    echo "1) Configurar los dos nodos (Docker + NPM + Keepalived + SSH + Cron)"
    echo "2) Sincronizar ahora"
    echo "3) Ver estado del cluster"
    echo "0) Salir"
	echo "Script desarrollado por Fabrizio Masini"
    read -rp "Elegí una opción: " choice
    case "$choice" in
      1) setup_cluster ;;
      2) manual_sync ;;
      3) show_status ;;
      0) exit 0 ;;
      *) echo "Opción inválida." ;;
    esac
  done
}

main_menu "$@"
