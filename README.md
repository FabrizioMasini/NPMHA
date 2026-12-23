# Nginx Proxy Manager HA con Keepalived y Docker

Instalador Bash para desplegar **Nginx Proxy Manager (NPM) en alta disponibilidad activo/pasivo sobre dos servidores**, utilizando Docker Compose, Keepalived/VRRP para administrar una IP virtual (VIP) y SSH + rsync para replicar los datos entre nodos.

> **Versión:** 1.1  
> **Plataforma prevista:** Ubuntu / Debian  
> **Base de datos prevista:** SQLite  
> **Estado:** sintaxis Bash validada. El comportamiento de red, failover, failback y sincronización debe probarse en la infraestructura destino antes de producción.

## Arquitectura

```text
                         Clientes / DNS
                               |
                         IP Virtual (VIP)
                               |
                 +-------------+-------------+
                 |                           |
          +------v------+              +-----v-------+
          | Nodo 1      |              | Nodo 2      |
          | Preferido   |              | Respaldo    |
          | Prioridad   |              | Prioridad   |
          | 150         |              | 100         |
          |             |              |             |
          | Docker      |              | Docker      |
          | - app (NPM) |              | - app (NPM) |
          | - Keepalived|              | - Keepalived|
          +------+------+              +------+------+ 
                 |                            |
                 +---------- SSH / rsync ------+
                              cada 3 horas
```

Los dos servidores ejecutan NPM. Keepalived utiliza VRRP unicast entre las IP reales de los nodos y asigna la VIP al nodo activo. El chequeo de salud consulta `http://127.0.0.1:81/` desde el contenedor Keepalived, que utiliza la red del host.

La sincronización identifica qué nodo posee la VIP y copia los datos de ese nodo hacia el pasivo. Si el secundario está activo cuando se ejecuta la sincronización, primero replica sus datos al principal e intenta realizar un *failback* controlado.

**Importante:** esta solución es activo/pasivo a nivel de VIP, no una base de datos compartida ni replicación en tiempo real. Ambos contenedores NPM están ejecutándose, pero los clientes deben utilizar la VIP y no las IP reales de los nodos.

## Compose utilizado

El servicio NPM sigue el formato del Compose oficial de Nginx Proxy Manager, utilizando la imagen fijada en `2.17.1`, el servicio `app`, los puertos y los volúmenes indicados. El instalador agrega un segundo servicio para Keepalived:

```yaml
services:
  app:
    image: 'jc21/nginx-proxy-manager:2.17.1'
    restart: unless-stopped
    environment:
      TZ: "America/Argentina/Cordoba"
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
```

La zona horaria se configura en `America/Argentina/Cordoba`, correspondiente a la ubicación prevista para esta instalación. Para utilizar otra zona horaria, modificá `TZ_NAME` al comienzo de `npm-ha-instalar.sh` antes de ejecutarlo.

NPM utiliza SQLite por defecto en `/data/database.sqlite` cuando no se configuran parámetros de conexión a MySQL/MariaDB o PostgreSQL. El instalador sincroniza esa base de datos junto con los directorios persistentes `data` y `letsencrypt`.

Referencia: [documentación oficial de instalación de Nginx Proxy Manager](https://nginxproxymanager.com/guide/).

## Componentes

- **Nginx Proxy Manager:** `jc21/nginx-proxy-manager:2.17.1`.
- **Keepalived:** contenedor construido desde Alpine con Keepalived y curl.
- **Docker Compose v2:** administración de los contenedores.
- **SSH Ed25519:** autenticación automatizada entre nodos.
- **rsync:** replicación de datos y certificados.
- **SQLite:** base de datos de NPM; se genera una copia consistente con `.backup` antes de transferirla.
- **cron:** sincronización automática cada tres horas.

## Requisitos

### Servidores

- Dos servidores Ubuntu o Debian.
- Acceso `root` en el nodo principal para ejecutar el instalador.
- Conectividad SSH desde el principal hacia el secundario.
- Docker Engine y Docker Compose v2. El instalador los instala si no están disponibles mediante los paquetes de la distribución.
- Puertos TCP `80`, `81` y `443` libres en ambos servidores.
- Direcciones IPv4 estáticas y distintas para ambos nodos.
- Una VIP libre, perteneciente a la misma subred de las interfaces utilizadas por ambos nodos.
- Conectividad de red compatible con VRRP unicast entre ambos nodos.

### Red y firewall

Permitir entre los dos nodos:

| Protocolo | Puerto | Uso |
|---|---:|---|
| TCP | 22 | SSH, rsync y administración remota |
| IP | 112 | VRRP / Keepalived (no es un puerto TCP ni UDP) |

Permitir desde las redes cliente hacia la VIP:

| Protocolo | Puerto | Uso |
|---|---:|---|
| TCP | 80 | HTTP |
| TCP | 81 | Panel de administración de NPM |
| TCP | 443 | HTTPS |

> La VIP no debe estar asignada manualmente ni ser utilizada por otro equipo. Validá que switches, hipervisores, redes virtuales y firewalls permitan VRRP y el movimiento de la VIP entre los nodos.

### Usuario SSH del nodo secundario

El usuario predeterminado es `admingp`, aunque el instalador permite indicar otro. La cuenta debe:

- Permitir el primer acceso SSH con contraseña, para que `ssh-copy-id` instale la clave pública.
- Ser `root`, o tener `sudo` sin contraseña para ejecutar los comandos administrativos y `rsync` requeridos por el instalador.

También puede utilizarse `root` remoto si el acceso SSH de root está habilitado de forma segura. Se recomienda una cuenta dedicada y permisos `sudoers` limitados a las operaciones necesarias.

## Instalación

Cloná el repositorio en el **nodo principal**:

```bash
git clone <URL-DEL-REPOSITORIO>
cd <NOMBRE-DEL-REPOSITORIO>
```

Ejecutá el instalador como root:

```bash
chmod +x npm-ha-instalar.sh
sudo ./npm-ha-instalar.sh
```

El menú principal ofrece estas opciones:

```text
================================================
 NPM + KEEPALIVED HA - Instalador v1.1
================================================
1) Configurar los dos nodos (Docker + NPM + Keepalived + SSH + Cron)
2) Sincronizar ahora
3) Ver estado del cluster
0) Salir
```

### Configuración inicial

Seleccioná la opción `1`. El instalador solicita:

| Dato | Descripción |
|---|---|
| IP del nodo secundario | IP real del segundo servidor, accesible por SSH desde el principal. |
| IP virtual (VIP) | IP libre que utilizarán los clientes para acceder a NPM. |
| Usuario SSH | Usuario del secundario. Predeterminado: `admingp`. |
| VRID | Identificador VRRP. Predeterminado: `51`; debe ser único en el segmento de red correspondiente. |

Después realiza estas tareas:

1. Instala o verifica dependencias en el principal.
2. Detecta las interfaces, IP y máscara de red utilizadas para comunicarse con el secundario.
3. Valida que las direcciones de ambos nodos estén en la misma subred y que la VIP pertenezca a esa subred.
4. Genera una clave SSH Ed25519 sin passphrase en el principal y copia la clave pública al secundario. En esta etapa se solicita la contraseña SSH inicial.
5. Prepara Docker y Docker Compose en el secundario.
6. Genera el Compose de NPM + Keepalived y la configuración VRRP específica de cada nodo.
7. Inicia NPM y Keepalived en ambos nodos.
8. Instala el script de sincronización y configura cron cada tres horas.
9. Intenta realizar una primera sincronización.

> **Instalaciones existentes:** el instalador verifica que los puertos `80`, `81` y `443` estén libres. Si ya tenés NPM ejecutándose, planificá primero su migración, preservá `data` y `letsencrypt`, y liberá esos puertos antes de ejecutar el instalador. El script no migra automáticamente una instalación previa con MariaDB/MySQL.

## Sincronización

El script de sincronización se instala en el principal:

```bash
/usr/local/sbin/npm-ha-sync.sh
```

También puede ejecutarse desde el menú con la opción `2`.

El proceso:

1. Comprueba qué nodo posee la VIP. Si ambos parecen activos o ninguno la tiene, no aplica cambios.
2. Genera una copia consistente de la base SQLite con `sqlite3` y comprueba su integridad.
3. Prepara en staging los datos y certificados del nodo activo.
4. Vuelve a comprobar el propietario de la VIP antes de aplicar los cambios.
5. Detiene brevemente el servicio Compose `app` en el nodo pasivo, actualiza los datos y vuelve a iniciarlo.
6. Si el secundario era el activo, replica primero sus datos al principal e intenta devolver la VIP al principal mediante un *failback* controlado.

Se utiliza `flock` para evitar sincronizaciones simultáneas.

### Frecuencia automática

El instalador crea `/etc/cron.d/npm-ha-sync` con esta programación:

```cron
0 */3 * * * root /usr/local/sbin/npm-ha-sync.sh >> /var/log/npm-ha-sync.log 2>&1
```

Se ejecuta a las `00:00`, `03:00`, `06:00`, `09:00`, `12:00`, `15:00`, `18:00` y `21:00`, según la hora local del servidor.

## Archivos y directorios

| Ruta | Descripción |
|---|---|
| `/opt/npm-ha/` | Directorio de trabajo de Docker Compose. |
| `/opt/npm-ha/docker-compose.yml` | Definición de los servicios `app` y `keepalived`. |
| `/opt/npm-ha/data/` | Datos persistentes y base SQLite de NPM. |
| `/opt/npm-ha/letsencrypt/` | Certificados y datos de Let's Encrypt. |
| `/opt/npm-ha/keepalived/keepalived.conf` | Configuración local de Keepalived. |
| `/opt/npm-ha/keepalived/Dockerfile` | Imagen personalizada del contenedor Keepalived. |
| `/etc/npm-ha.conf` | Configuración del cluster y parámetros SSH. Permisos restringidos. |
| `/root/.ssh/npm-ha-ed25519` | Clave privada de sincronización. |
| `/root/.ssh/npm-ha-ed25519.pub` | Clave pública instalada en el secundario. |
| `/usr/local/sbin/npm-ha-sync.sh` | Script de sincronización. |
| `/etc/cron.d/npm-ha-sync` | Programación automática. |
| `/var/log/npm-ha-sync.log` | Registro de sincronizaciones. |

## Administración y diagnóstico

### Acceso a Nginx Proxy Manager

```text
http://<VIP>:81
```

Los sitios publicados reciben tráfico por la VIP en los puertos `80` y `443`. Restringí el acceso al puerto `81` a las redes administrativas. Como los puertos se publican en ambos hosts, también conviene controlar el acceso directo a las IP reales de los nodos mediante firewall.

### Estado de los servicios

En cualquiera de los nodos:

```bash
cd /opt/npm-ha
docker compose ps
```

### Logs de NPM

```bash
cd /opt/npm-ha
docker compose logs -f app
```

### Logs de Keepalived

```bash
cd /opt/npm-ha
docker compose logs -f keepalived
```

### Verificar la VIP

```bash
ip -4 addr show
```

### Ver el log de sincronización

En el principal:

```bash
tail -f /var/log/npm-ha-sync.log
```

### Verificar cron

```bash
cat /etc/cron.d/npm-ha-sync
systemctl status cron
```

## Seguridad y consideraciones operativas

- La clave privada SSH permite ejecutar operaciones administrativas en el secundario. Protegé `/root/.ssh/npm-ha-ed25519` y `/etc/npm-ha.conf`; no los publiques en Git ni los compartas.
- La clave se genera sin passphrase para permitir la ejecución no interactiva desde cron. Restringí su uso y acceso al principal.
- No subas al repositorio bases SQLite, certificados, claves privadas, configuraciones reales ni logs del entorno.
- El instalador está preparado para NPM con **SQLite**. No sincroniza una base MariaDB/MySQL o PostgreSQL ni migra automáticamente una instalación existente basada en esos motores.
- La replicación es periódica, no en tiempo real. Los cambios posteriores a la última sincronización pueden no estar presentes en el otro nodo ante una caída abrupta.
- SQLite se respalda con el comando `.backup`; los datos persistentes y certificados se replican con rsync. La sincronización puede pausar brevemente NPM en el nodo pasivo.
- El chequeo de Keepalived valida la respuesta HTTP del puerto `81`; no sustituye la monitorización de DNS, proxy hosts, certificados, conectividad externa ni aplicaciones publicadas.
- No hay un tercer miembro de quorum ni mecanismo de fencing. Ante una partición de red puede producirse *split brain*. Evaluá controles de red y fencing adecuados antes de producción.
- El cron se ejecuta desde el nodo principal. Si ese servidor permanece apagado, la sincronización no se ejecutará durante ese período.
- Mantené un backup externo e independiente de ambos nodos. La sincronización HA no reemplaza una política de backup.
- Probá failover, failback, recuperación de SQLite y restauración de certificados en un entorno controlado antes de producción.

## Desinstalación

El instalador no incluye una opción de desinstalación automática. Antes de retirar la solución, definí qué nodo conservará los datos y la VIP, y realizá backups. Para detener los servicios en cada nodo:

```bash
cd /opt/npm-ha
docker compose down
```

No borres `/opt/npm-ha/data` ni `/opt/npm-ha/letsencrypt` hasta verificar que existe una copia recuperable. El cron, los scripts instalados, la configuración SSH y la clave generada deben retirarse manualmente si ya no se necesitan.

## Contribuciones

Los reportes de errores y mejoras son bienvenidos. Para facilitar el diagnóstico, incluí:

- Distribución y versión de Linux.
- Versiones de Docker y Docker Compose.
- Salida relevante de `docker compose ps` y logs, sin secretos ni datos sensibles.
- Logs de Keepalived y de sincronización, ocultando IP públicas, dominios y credenciales cuando corresponda.

## Licencia

Definí aquí la licencia del proyecto antes de publicar el repositorio. Por ejemplo, MIT si querés permitir reutilización y modificación bajo sus términos.
