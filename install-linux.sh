#!/bin/bash
# =============================================================================
# Script universal de instalación de GLPI Agent v1.17 — LINUX
# Compatible con: Ubuntu, Debian, RHEL, CentOS, Rocky, Alma, Fedora, etc.
# Servidor: glpi-service.mundopacifico.cl (HTTPS)
#
# Uso:
#   curl -fsSL <url-del-script> | sudo bash
#   curl -fsSL <url-del-script> | sudo bash -s -- --permitir-http
#   curl -fsSL <url-del-script> | sudo bash -s -- --desinstalar
#
# Opciones:
#   --permitir-http   Acepta HTTP (80) si HTTPS no está disponible (sin cifrar)
#   --desinstalar     Elimina el agente y su configuración (guarda un respaldo)
#   --ayuda           Muestra esta ayuda
#
# Características:
#  - Comprueba HTTPS con validación real del certificado, no solo el puerto
#  - Sin conectividad NO modifica el equipo: un agente ya instalado se conserva
#  - Diagnóstico de red listo para adjuntar al ticket de redes
#  - Detección y corrección automática de DNS incorrecto (vía /etc/hosts)
#  - Descargas validadas con SHA256 antes de instalar
#  - Purga de instalaciones previas conflictivas, con respaldo y solo después
#    de tener el instalador validado
#  - Elimina la unidad de servicio que deja una instalación previa con AppImage
#  - Espera a que dpkg / unattended-upgrades terminen, sin matar procesos
#  - Instalación 100% silenciosa (sin diálogos PAM ni debconf)
#  - Log persistente en /var/log/glpi-agent-install.log
#
# Códigos de salida:
#   0 = instalado (o desinstalado)
#   1 = error durante la instalación
#   2 = sin conectividad con el servidor GLPI (el equipo no se modificó)
# =============================================================================

set -uo pipefail   # (sin -e: los errores se manejan explícitamente)

# --- Colores ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# --- Variables ---
GLPI_VERSION="1.17"
GLPI_HOST="glpi-service.mundopacifico.cl"
GLPI_IP="172.16.2.55"          # IP interna conocida del servidor (fallback si el DNS falla)
GLPI_SERVER=""                 # se define automáticamente
SERVIDOR_VIEJO="iplg.mundopacifico.cl"
BASE_URL="https://github.com/glpi-project/glpi-agent/releases/download/${GLPI_VERSION}"
CFG_FILE="/etc/glpi-agent/conf.d/00-install.cfg"
LOG_FILE="/var/log/glpi-agent-install.log"
RESPALDO_DIR="/var/backups/glpi-agent"
MARCA_HOSTS="# glpi-installer"
TMP_DIR=""                     # se crea con mktemp al iniciar
DPKG_ESPERA_MAX=600            # segundos máximos esperando a que se libere dpkg
SALIDA_SIN_CONECTIVIDAD=2

# SHA256 publicados por glpi-project en el release 1.17 (actualizar junto con GLPI_VERSION)
SHA256_DEB="e2203aa3c389a1f6c148c387542cb64711090e2c622f079290d26b225aa22ebe"
SHA256_PERL="ae0ecb8c44f3917836ed181338495c0f9c5a3c47f94b1842ef2c673946cd2176"
SHA256_APPIMAGE="1c75ab59201d74123397f9edc4c0f089f2879f2b2e666ba806544b654971c355"

# --- Opciones ---
PERMITIR_HTTP=0
DESINSTALAR=0
ULTIMO_ERROR_HTTPS=""

# --- Funciones de log ---
info()      { echo -e "${BLUE}[INFO]${NC}  $1"; }
ok()        { echo -e "${GREEN}[OK]${NC}    $1"; }
warn()      { echo -e "${YELLOW}[WARN]${NC}  $1"; }
error()     { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }
error_no_exit() { echo -e "${RED}[ERROR]${NC} $1"; }
separador() { echo -e "${BLUE}────────────────────────────────────────────${NC}"; }

mostrar_ayuda() {
    echo "Uso: curl -fsSL <url-del-script> | sudo bash [-s -- OPCIONES]"
    echo ""
    echo "  --permitir-http   Acepta HTTP (80) si HTTPS no está disponible (sin cifrar)"
    echo "  --desinstalar     Elimina el agente y su configuración (guarda un respaldo)"
    echo "  --ayuda           Muestra esta ayuda"
}

limpiar_temporales() {
    if [[ -n "${TMP_DIR}" ]]; then
        rm -rf "${TMP_DIR}"
    fi
}

# =============================================================================
# HELPERS DE CONECTIVIDAD
# =============================================================================
estado_puerto() {
    # $1 = host o IP, $2 = puerto
    # Imprime: abierto | rechazado | sin-ruta | no-resuelve | sin-respuesta
    local salida rc
    salida=$(LC_ALL=C timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2" 2>&1)
    rc=$?

    if [[ ${rc} -eq 0 ]]; then
        echo "abierto"
    elif [[ ${rc} -eq 124 ]]; then
        echo "sin-respuesta"
    else
        case "${salida}" in
            *"Connection refused"*)     echo "rechazado" ;;
            *"No route to host"*|*"Network is unreachable"*) echo "sin-ruta" ;;
            *"Name or service not known"*|*"Temporary failure"*|*"No address"*) echo "no-resuelve" ;;
            *)                          echo "sin-respuesta" ;;
        esac
    fi
}

puerto_accesible() {
    # $1 = host o IP, $2 = puerto
    [[ "$(estado_puerto "$1" "$2")" == "abierto" ]]
}

probar_https() {
    # Conexión HTTPS real al servidor, validando el certificado.
    # Cualquier respuesta HTTP sirve: lo que se comprueba es la conexión y el TLS.
    # Argumentos adicionales se pasan a curl (ej: --resolve para probar por IP).
    ULTIMO_ERROR_HTTPS=$(curl -sS -o /dev/null --connect-timeout 5 --max-time 15 "$@" "https://${GLPI_HOST}/" 2>&1)
}

# =============================================================================
# CORRECCIÓN AUTOMÁTICA DE DNS (vía /etc/hosts)
# Caso real detectado: equipos con doble interfaz (cable corporativo + WiFi
# externo) resuelven el dominio con un DNS equivocado hacia una IP pública
# inalcanzable, cuando el servidor real está en la IP interna.
# =============================================================================
corregir_dns_hosts() {
    local respaldo="/etc/hosts.glpi-installer.bak"
    local host_regex="${GLPI_HOST//./\\.}"

    warn "El nombre ${GLPI_HOST} no es alcanzable, pero la IP interna ${GLPI_IP} sí."
    warn "Esto indica un problema de DNS (típico en equipos con doble red: cable + WiFi)."
    info "Fijando la resolución correcta en /etc/hosts (respaldo: ${respaldo})..."

    cp -p /etc/hosts "${respaldo}" || return 1

    # Eliminar entradas previas del host para evitar duplicados o valores viejos
    sed -i -E "/[[:space:]]${host_regex}[[:space:]]*(#.*)?$/d" /etc/hosts 2>/dev/null || true

    echo "${GLPI_IP}  ${GLPI_HOST}  ${MARCA_HOSTS}" >> /etc/hosts

    # Verificar que ahora resuelve bien; si no, dejar /etc/hosts como estaba
    if getent hosts "${GLPI_HOST}" | grep -q "${GLPI_IP}"; then
        ok "DNS corregido: ${GLPI_HOST} → ${GLPI_IP} (vía /etc/hosts)."
        return 0
    fi

    warn "No se pudo verificar la corrección de DNS. Restaurando /etc/hosts."
    cp -p "${respaldo}" /etc/hosts
    return 1
}

# =============================================================================
# SELECCIÓN AUTOMÁTICA DE PROTOCOLO Y CORRECCIÓN DE DNS
# Orden de decisión:
#   1. HTTPS por nombre
#   2. HTTP por nombre (solo con --permitir-http)
#   3. HTTPS o HTTP por IP → problema de DNS → corregir /etc/hosts → reintentar
#   4. nada responde → sin conectividad real → informar sin tocar el equipo
# =============================================================================
seleccionar_servidor() {
    local error_por_nombre

    separador
    info "Verificando conectividad hacia el servidor GLPI (${GLPI_HOST})..."

    # Intento 1: por nombre
    if probar_https; then
        GLPI_SERVER="https://${GLPI_HOST}/"
        ok "HTTPS operativo y certificado válido: ${GLPI_SERVER}"
        return 0
    fi
    error_por_nombre="${ULTIMO_ERROR_HTTPS}"

    if [[ ${PERMITIR_HTTP} -eq 1 ]] && puerto_accesible "${GLPI_HOST}" 80; then
        GLPI_SERVER="http://${GLPI_HOST}/"
        warn "HTTPS no disponible. Se usará HTTP SIN CIFRAR por --permitir-http: ${GLPI_SERVER}"
        return 0
    fi

    warn "El nombre ${GLPI_HOST} no responde. Probando la IP interna ${GLPI_IP}..."

    # Intento 2: por IP interna (detecta problema de DNS)
    if probar_https --resolve "${GLPI_HOST}:443:${GLPI_IP}"; then
        if corregir_dns_hosts && probar_https; then
            GLPI_SERVER="https://${GLPI_HOST}/"
            ok "HTTPS operativo tras corrección DNS: ${GLPI_SERVER}"
            return 0
        fi
    elif [[ ${PERMITIR_HTTP} -eq 1 ]] && puerto_accesible "${GLPI_IP}" 80; then
        if corregir_dns_hosts && puerto_accesible "${GLPI_HOST}" 80; then
            GLPI_SERVER="http://${GLPI_HOST}/"
            warn "Se usará HTTP SIN CIFRAR por --permitir-http tras corrección DNS: ${GLPI_SERVER}"
            return 0
        fi
    fi

    ULTIMO_ERROR_HTTPS="${error_por_nombre}"
    warn "Sin conectividad hacia ${GLPI_HOST} (ni por nombre ni por IP interna)."
    return 1
}

# Verificación reutilizable post-instalación
verificar_conectividad_glpi() {
    puerto_accesible "${GLPI_HOST}" 443 || puerto_accesible "${GLPI_HOST}" 80
}

# =============================================================================
# DIAGNÓSTICO CUANDO NO HAY CONECTIVIDAD
# No modifica nada: un agente ya instalado se conserva y seguirá reintentando.
# =============================================================================
agente_presente() {
    command -v glpi-agent &>/dev/null || [[ -d /etc/glpi-agent ]]
}

informar_sin_conectividad() {
    local origen resuelto h443 h80 i443 i80

    origen=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | paste -sd ' ' -)
    resuelto=$(getent ahostsv4 "${GLPI_HOST}" 2>/dev/null | awk '{print $1}' | sort -u | paste -sd ' ' -)
    h443=$(estado_puerto "${GLPI_HOST}" 443)
    h80=$(estado_puerto "${GLPI_HOST}" 80)
    i443=$(estado_puerto "${GLPI_IP}" 443)
    i80=$(estado_puerto "${GLPI_IP}" 80)

    separador
    error_no_exit "SIN CONECTIVIDAD: no fue posible validar HTTPS hacia ${GLPI_HOST}."

    separador
    info "Diagnóstico de red (adjúntalo al ticket de redes):"
    echo "  Equipo:        $(hostname)"
    echo "  Direcciones:   ${origen:-desconocidas}"
    echo "  Ruta default:  $(ip route show default 2>/dev/null | head -1)"
    echo "  Ruta al GLPI:  $(ip route get "${GLPI_IP}" 2>/dev/null | head -1)"
    echo "  DNS del equipo: $(awk '/^nameserver/ {print $2}' /etc/resolv.conf 2>/dev/null | paste -sd ' ' -)"
    echo "  ${GLPI_HOST} resuelve a: ${resuelto:-(no resuelve)}"
    echo "  ${GLPI_HOST}:443 → ${h443}"
    echo "  ${GLPI_HOST}:80  → ${h80}"
    echo "  ${GLPI_IP}:443 → ${i443}"
    echo "  ${GLPI_IP}:80  → ${i80}"
    echo "  Error HTTPS:   ${ULTIMO_ERROR_HTTPS:-(ninguno)}"

    separador
    info "Causa probable:"
    if [[ "${h443}" == "abierto" || "${i443}" == "abierto" ]]; then
        echo "  El puerto 443 responde, pero HTTPS falló. Revisa la hora del equipo,"
        echo "  el certificado o si un proxy intercepta la conexión (ver Error HTTPS)."
    elif [[ "${i443}" == "sin-ruta" ]]; then
        echo "  El equipo no tiene ruta hacia ${GLPI_IP}. Revisa gateway y VLAN."
    elif [[ "${i443}" == "rechazado" ]]; then
        echo "  ${GLPI_IP} rechaza la conexión al 443: regla REJECT de firewall o servicio detenido."
    else
        echo "  Los paquetes hacia ${GLPI_IP}:443 no obtienen respuesta: típico de un"
        echo "  firewall que los descarta o de una ruta de vuelta inexistente."
    fi
    if [[ -z "${resuelto}" ]]; then
        echo "  Además, el DNS de este equipo no resuelve ${GLPI_HOST}."
    elif [[ " ${resuelto} " != *" ${GLPI_IP} "* ]]; then
        echo "  Además, el nombre resuelve a una IP distinta de ${GLPI_IP}: revisa el DNS."
    fi
    if [[ "${h80}" == "abierto" || "${i80}" == "abierto" ]]; then
        echo "  El puerto 80 sí responde: --permitir-http funcionaría, pero sin cifrar."
    fi

    separador
    echo -e "${RED}"
    echo "  ╔══════════════════════════════════════════════════╗"
    echo "  ║  INSTALACIÓN ABORTADA: SIN CONECTIVIDAD AL GLPI  ║"
    echo "  ╚══════════════════════════════════════════════════╝"
    echo -e "${NC}"
    if agente_presente; then
        echo -e "  El agente que ya tenía este equipo ${GREEN}se conservó sin cambios${NC}."
    else
        echo -e "  No se instaló ni se modificó nada en este equipo."
    fi
    echo -e "  Solicita a la persona encargada de redes que habilite HTTPS (443/TCP)"
    echo -e "  desde ${BLUE}${origen:-este equipo}${NC} hacia ${BLUE}${GLPI_HOST}${NC} (${GLPI_IP})"
    echo -e "  y vuelve a ejecutar el script."
    echo -e "  Log: ${LOG_FILE}"
    separador

    exit "${SALIDA_SIN_CONECTIVIDAD}"
}

# =============================================================================
# RESPALDO Y DESINSTALACIÓN EXPLÍCITA (--desinstalar)
# =============================================================================
respaldar_configuracion() {
    local rutas=() destino

    [[ -d /etc/glpi-agent ]] && rutas+=(etc/glpi-agent)
    [[ -d /var/lib/glpi-agent ]] && rutas+=(var/lib/glpi-agent)
    [[ ${#rutas[@]} -eq 0 ]] && return 0

    destino="${RESPALDO_DIR}/glpi-agent-$(date +%Y%m%d-%H%M%S).tar.gz"
    mkdir -p -m 700 "${RESPALDO_DIR}"
    if tar -czf "${destino}" -C / "${rutas[@]}" 2>/dev/null; then
        chmod 600 "${destino}"
        ok "Configuración anterior respaldada en ${destino}"
    else
        warn "No se pudo crear el respaldo ${destino}."
    fi
}

limpiar_restos_appimage() {
    # AppImage escribe /etc/systemd/system/glpi-agent.service con ExecStart en
    # /usr/local/bin. Esa unidad tiene prioridad sobre la del paquete: si queda
    # sin su ejecutable, el servicio falla con status=203/EXEC.
    local unidad="/etc/systemd/system/glpi-agent.service"
    local archivo

    grep -qs '^ExecStart=/usr/local/bin/glpi-agent' "${unidad}" || return 0

    warn "Se detectó una unidad de servicio de AppImage (${unidad}). Eliminándola para usar la del paquete..."
    mkdir -p -m 700 "${RESPALDO_DIR}"
    cp -p "${unidad}" "${RESPALDO_DIR}/glpi-agent.service.$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true

    systemctl stop glpi-agent 2>/dev/null || true
    systemctl disable glpi-agent 2>/dev/null || true
    rm -f "${unidad}"

    # Solo el AppImage y los lanzadores que creó, no otros archivos de esa carpeta
    rm -f /usr/local/bin/glpi-agent*.AppImage
    for archivo in /usr/local/bin/glpi-*; do
        if grep -qs 'GLPIAGENT_SCRIPT=' "${archivo}"; then
            rm -f "${archivo}"
        fi
    done
    rm -f /var/lib/glpi-agent/.APPIMAGE /var/lib/glpi-agent/.INSTALLPATH

    systemctl daemon-reload 2>/dev/null || true
    ok "Restos de AppImage eliminados."
}

quitar_paquete_glpi() {
    if command -v dpkg &>/dev/null && dpkg -s glpi-agent &>/dev/null; then
        esperar_dpkg
        DEBIAN_FRONTEND=noninteractive apt-get remove --purge -y -o DPkg::Lock::Timeout="${DPKG_ESPERA_MAX}" glpi-agent || true
    elif command -v rpm &>/dev/null && rpm -q glpi-agent &>/dev/null; then
        if command -v dnf &>/dev/null; then
            dnf remove -y glpi-agent || true
        else
            yum remove -y glpi-agent || true
        fi
    fi
}

desinstalar_agente() {
    separador
    info "Desinstalando GLPI Agent (--desinstalar)..."
    respaldar_configuracion

    systemctl stop glpi-agent 2>/dev/null || true
    systemctl disable glpi-agent 2>/dev/null || true
    limpiar_restos_appimage
    quitar_paquete_glpi

    rm -rf /etc/glpi-agent /var/lib/glpi-agent /opt/glpi-agent
    rm -f /usr/local/bin/glpi-agent
    sed -i "/${MARCA_HOSTS}$/d" /etc/hosts 2>/dev/null || true

    ok "GLPI Agent eliminado. Log: ${LOG_FILE}"
}

# =============================================================================
# DETECCIÓN DEL SISTEMA
# =============================================================================
detectar_sistema() {
    separador
    info "Detectando sistema operativo..."

    ARCH=$(uname -m)
    OS_ID=""
    OS_VERSION=""
    OS_FAMILY=""

    if [[ -f /etc/os-release ]]; then
        . /etc/os-release
        OS_ID="${ID:-unknown}"
        OS_VERSION="${VERSION_ID:-unknown}"
        OS_NAME="${PRETTY_NAME:-unknown}"
    else
        error "No se pudo detectar el sistema operativo (/etc/os-release no encontrado)."
    fi

    case "${OS_ID}" in
        ubuntu|debian|linuxmint|pop|kali|raspbian)
            OS_FAMILY="deb" ;;
        rhel|centos|rocky|almalinux|fedora|ol|amzn)
            OS_FAMILY="rpm" ;;
        *)
            # Derivadas no listadas (Zorin, elementary, etc.)
            case " ${ID_LIKE:-} " in
                *" debian "*|*" ubuntu "*)
                    OS_FAMILY="deb" ;;
                *" rhel "*|*" fedora "*|*" centos "*)
                    OS_FAMILY="rpm" ;;
                *)
                    OS_FAMILY="unknown" ;;
            esac
            ;;
    esac

    ok "Sistema detectado: ${OS_NAME}"
    info "Arquitectura: ${ARCH}"
    info "Familia: ${OS_FAMILY}"
}

# =============================================================================
# DETECCIÓN DE DISTROS EOL (sin repositorios activos)
# =============================================================================
es_eol() {
    EOL_UBUNTU=("14.04" "16.04" "18.04" "18.10" "19.04" "19.10" "20.10" "21.04" "21.10" "22.10" "23.04" "23.10" "24.10" "25.04" "25.10")
    if [[ "${OS_ID}" == "ubuntu" ]]; then
        for v in "${EOL_UBUNTU[@]}"; do
            [[ "${OS_VERSION}" == "$v" ]] && return 0
        done
    fi
    # Debian testing/sid no define VERSION_ID: solo se compara si es numérica
    [[ "${OS_VERSION}" =~ ^[0-9]+ ]] || return 1
    if [[ "${OS_ID}" == "debian" ]] && [[ "${OS_VERSION%%.*}" -le 10 ]]; then
        return 0
    fi
    if [[ "${OS_ID}" == "centos" ]] && [[ "${OS_VERSION%%.*}" -le 8 ]]; then
        return 0
    fi
    return 1
}

# =============================================================================
# ELECCIÓN DEL MÉTODO DE INSTALACIÓN
# =============================================================================
elegir_metodo() {
    separador
    info "Determinando método de instalación óptimo..."

    if [[ "${ARCH}" != "x86_64" ]]; then
        warn "Arquitectura ${ARCH} detectada. Usando AppImage no es posible; se usará el paquete correspondiente si existe."
        # El .deb oficial es 'all' (independiente de arquitectura), sirve en ARM también si hay perl
        if [[ "${OS_FAMILY}" == "deb" ]]; then
            METODO="deb"
        elif [[ "${OS_FAMILY}" == "rpm" ]]; then
            METODO="rpm"
        else
            error "Arquitectura ${ARCH} con distro desconocida: instalación no soportada automáticamente."
        fi
        ok "Método seleccionado: ${METODO}"
        return
    fi

    if es_eol; then
        warn "Distro EOL detectada (${OS_NAME}). Usando AppImage para evitar problemas de dependencias."
        METODO="appimage"
        ok "Método seleccionado: ${METODO}"
        return
    fi

    case "${OS_FAMILY}" in
        deb)
            info "Distro Debian/Ubuntu detectada. Usando paquete .deb oficial (apt-get)."
            METODO="deb"
            ;;
        rpm)
            info "Distro RPM detectada. Usando instalador Perl nativo."
            METODO="rpm"
            ;;
        *)
            warn "Familia de distro desconocida. Usando AppImage como método seguro."
            METODO="appimage"
            ;;
    esac

    ok "Método seleccionado: ${METODO}"
}

# =============================================================================
# DESCARGA VALIDADA CON SHA256
# =============================================================================
descargar() {
    # $1 = URL, $2 = destino, $3 = SHA256 esperado
    curl -fsSL --retry 3 --retry-delay 3 --connect-timeout 15 "$1" -o "$2" || return 1

    if ! echo "$3  $2" | sha256sum -c --status -; then
        error_no_exit "El SHA256 de $(basename "$2") no coincide con el publicado. Se descarta el archivo."
        rm -f "$2"
        return 1
    fi
    ok "Descarga validada con SHA256."
}

# =============================================================================
# LIMPIEZA DE INSTALACIONES PREVIAS CONFLICTIVAS
# (ej: glpi-agent 1.4 del repositorio genérico de Ubuntu)
# =============================================================================
limpiar_instalacion_previa_conflictiva() {
    local version_instalada=""

    if command -v dpkg &>/dev/null; then
        version_instalada=$(dpkg -l 2>/dev/null | awk '/^ii[[:space:]]+glpi-agent[[:space:]]/ {print $3}')
    elif command -v rpm &>/dev/null; then
        version_instalada=$(rpm -q --qf '%{VERSION}' glpi-agent 2>/dev/null | grep -v "not installed" || true)
    fi

    if [[ -n "${version_instalada}" ]]; then
        if [[ "${version_instalada}" == *"${GLPI_VERSION}"* ]]; then
            info "GLPI Agent ${GLPI_VERSION} ya se encuentra instalado. Se reinstalará/reconfigurará sobre él."
            return 0
        fi

        warn "Instalación previa de glpi-agent detectada (versión: ${version_instalada}), distinta a la oficial ${GLPI_VERSION}."
        warn "Purgando para evitar conflictos..."

        respaldar_configuracion
        systemctl stop glpi-agent 2>/dev/null || true
        quitar_paquete_glpi
        rm -rf /etc/glpi-agent /var/lib/glpi-agent

        ok "Instalación previa eliminada."
    fi
}

# =============================================================================
# ESPERA DE DPKG (unattended-upgrades y locks)
# Nunca se matan procesos ni se borran locks: interrumpir una actualización
# puede dañar la base de paquetes.
# =============================================================================
esperar_dpkg() {
    local esperado=0

    if command -v fuser &>/dev/null; then
        while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/cache/apt/archives/lock &>/dev/null; do
            if [[ ${esperado} -ge ${DPKG_ESPERA_MAX} ]]; then
                error "dpkg sigue ocupado tras ${DPKG_ESPERA_MAX} s. Espera a que termine la actualización en curso y vuelve a ejecutar el script."
            fi
            info "dpkg está ocupado por otra actualización. Esperando... (${esperado}/${DPKG_ESPERA_MAX} s)"
            sleep 15
            esperado=$((esperado + 15))
        done
    fi
}

reparar_dpkg() {
    # Solo actúa si dpkg informa paquetes a medio configurar
    if [[ -n "$(dpkg --audit 2>/dev/null)" ]]; then
        warn "dpkg tiene paquetes a medio configurar. Reparando..."
        DEBIAN_FRONTEND=noninteractive dpkg --configure -a --force-confold || true
    fi
}

# =============================================================================
# INSTALACIÓN VIA .DEB DIRECTO (Ubuntu/Debian)
# =============================================================================
instalar_deb() {
    local install_log="${TMP_DIR}/deb-install.log"
    local deb_file="${TMP_DIR}/glpi-agent.deb"
    local url="${BASE_URL}/glpi-agent_${GLPI_VERSION}-1_all.deb"
    local apt_opts=(-o DPkg::Lock::Timeout="${DPKG_ESPERA_MAX}" -o Dpkg::Options::="--force-confold" -o Dpkg::Options::="--force-confmiss")

    # Modo 100% silencioso: ningún paquete puede lanzar diálogos (PAM, debconf, etc.)
    export DEBIAN_FRONTEND=noninteractive
    export DEBCONF_NONINTERACTIVE_SEEN=true
    export UCF_FORCE_CONFFOLD=1

    # Primero el instalador: si la descarga falla, el agente anterior sigue intacto
    info "Descargando paquete .deb oficial de GLPI Agent..."
    descargar "${url}" "${deb_file}" "${SHA256_DEB}" \
        || error "Falló la descarga o validación del paquete .deb (verifica acceso a github.com)."

    esperar_dpkg
    reparar_dpkg
    limpiar_instalacion_previa_conflictiva
    limpiar_restos_appimage

    info "Instalando via apt-get (resuelve dependencias automáticamente)..."
    if apt-get install -y --reinstall "${apt_opts[@]}" "${deb_file}" 2>&1 | tee -a "${install_log}"; then
        ok "Instalación via .deb completada."
        return 0
    fi

    warn "apt-get falló. Intentando con dpkg + reparación de dependencias..."
    esperar_dpkg
    dpkg -i --force-confold --force-confmiss "${deb_file}" 2>&1 | tee -a "${install_log}" || true
    apt-get install -f -y "${apt_opts[@]}" 2>&1 | tee -a "${install_log}" || true

    if dpkg -l 2>/dev/null | grep -q "^ii[[:space:]]*glpi-agent[[:space:]]"; then
        ok "GLPI Agent instalado correctamente (via dpkg + fix de dependencias)."
        return 0
    fi

    warn "Detalle del error (últimas 20 líneas):"
    separador
    tail -n 20 "${install_log}" 2>/dev/null || true
    separador
    error_no_exit "Falló la instalación del paquete .deb."
    return 1
}

# =============================================================================
# INSTALACIÓN VIA INSTALADOR PERL (RHEL, CentOS, Rocky, Alma, Fedora)
# =============================================================================
instalar_perl_rpm() {
    if ! command -v perl &>/dev/null; then
        info "Perl no encontrado. Instalando..."
        yum install -y perl 2>/dev/null || dnf install -y perl 2>/dev/null \
            || error "No se pudo instalar Perl."
    fi

    info "Descargando instalador Perl oficial..."
    local url="${BASE_URL}/glpi-agent-${GLPI_VERSION}-linux-installer.pl"
    local dest="${TMP_DIR}/glpi-install.pl"
    local install_log="${TMP_DIR}/perl-install.log"

    # Primero el instalador: si la descarga falla, el agente anterior sigue intacto
    descargar "${url}" "${dest}" "${SHA256_PERL}" \
        || error "Falló la descarga o validación del instalador Perl."

    limpiar_instalacion_previa_conflictiva
    limpiar_restos_appimage

    info "Instalando via Perl (RPM)..."
    if perl "${dest}" --install --server "${GLPI_SERVER}" 2>&1 | tee "${install_log}"; then
        ok "Instalación via Perl completada."
    else
        warn "Detalle del error (últimas 20 líneas):"
        separador
        tail -n 20 "${install_log}" 2>/dev/null || true
        separador
        error "Falló la instalación via Perl. Log completo: ${LOG_FILE}"
    fi
}

# =============================================================================
# INSTALACIÓN VIA APPIMAGE (distros EOL o desconocidas)
# =============================================================================
instalar_appimage() {
    info "Descargando AppImage (autocontenido, sin dependencias)..."
    local url="${BASE_URL}/glpi-agent-${GLPI_VERSION}-x86_64.AppImage"
    local dest="${TMP_DIR}/glpi-agent.AppImage"
    local install_log="${TMP_DIR}/appimage-install.log"

    descargar "${url}" "${dest}" "${SHA256_APPIMAGE}" \
        || error "Falló la descarga o validación del AppImage."

    chmod +x "${dest}"

    info "Instalando via AppImage..."
    if "${dest}" --install --server "${GLPI_SERVER}" 2>&1 | tee "${install_log}"; then
        ok "Instalación via AppImage completada."
    else
        warn "Detalle del error (últimas 20 líneas):"
        separador
        tail -n 20 "${install_log}" 2>/dev/null || true
        separador
        error "Falló la instalación via AppImage. Log completo: ${LOG_FILE}"
    fi
}

# =============================================================================
# CONFIGURACIÓN POST-INSTALACIÓN
# =============================================================================
configurar_agente() {
    separador
    info "Aplicando configuración del agente..."

    # Red de seguridad: si falta el archivo de configuración principal
    # (caso real: dpkg no restaura conffiles borrados manualmente en el pasado),
    # crearlo con el mínimo necesario para que el agente arranque y lea conf.d
    if [[ ! -f /etc/glpi-agent/agent.cfg ]]; then
        warn "Falta /etc/glpi-agent/agent.cfg (probable instalación previa dañada). Creándolo..."
        mkdir -p /etc/glpi-agent/conf.d
        cat > /etc/glpi-agent/agent.cfg <<'EOF'
# Archivo de configuración principal de GLPI Agent
# (regenerado por el script de instalación)
# La configuración específica está en conf.d/
include "conf.d/"
EOF
        ok "agent.cfg regenerado."
    fi

    # Corregir configuraciones apuntando al servidor GLPI antiguo (iplg)
    if grep -rq "${SERVIDOR_VIEJO}" /etc/glpi-agent/ 2>/dev/null; then
        warn "Se detectó configuración apuntando al servidor antiguo (${SERVIDOR_VIEJO}). Corrigiendo..."
        grep -rl "${SERVIDOR_VIEJO}" /etc/glpi-agent/ 2>/dev/null | while read -r archivo_viejo; do
            sed -i "s|https\?://${SERVIDOR_VIEJO}[^\"' ]*|${GLPI_SERVER}|g" "${archivo_viejo}"
        done
        ok "Configuraciones antiguas corregidas."
    fi

    # Configuración principal: servidor + trust localhost (permite forzar
    # inventario desde http://localhost:62354/now sin token)
    mkdir -p "$(dirname "${CFG_FILE}")"
    cat > "${CFG_FILE}" <<EOF
server = ${GLPI_SERVER}
httpd-trust = 127.0.0.1
EOF
    ok "Servidor configurado: ${GLPI_SERVER}"
}

# =============================================================================
# VERIFICACIÓN DEL SERVICIO
# =============================================================================
verificar_servicio() {
    separador
    info "Verificando estado del servicio glpi-agent..."

    systemctl daemon-reload 2>/dev/null || true
    systemctl enable glpi-agent 2>/dev/null || true
    systemctl restart glpi-agent 2>/dev/null || true
    sleep 3

    if systemctl is-active --quiet glpi-agent; then
        ok "Servicio glpi-agent ACTIVO."
        return 0
    fi

    warn "Servicio no activo. Intentando iniciar..."
    systemctl start glpi-agent 2>/dev/null || true
    sleep 3

    if systemctl is-active --quiet glpi-agent; then
        ok "Servicio iniciado correctamente."
        return 0
    fi

    warn "El servicio no pudo iniciarse. Últimas líneas del log del servicio:"
    separador
    systemctl show -p FragmentPath glpi-agent 2>/dev/null || true
    journalctl -u glpi-agent -n 15 --no-pager 2>/dev/null || true
    separador
    error "El servicio glpi-agent no pudo iniciarse. Revisa el log de arriba."
}

# =============================================================================
# ENVÍO DE INVENTARIO INICIAL
# =============================================================================
enviar_inventario() {
    separador
    info "Forzando envío de inventario inicial al servidor..."

    # Método 1: endpoint local /now (actúa sobre el agente ya corriendo)
    sleep 2
    if curl -sf --max-time 10 "http://127.0.0.1:62354/now" -o /dev/null 2>/dev/null; then
        ok "Inventario forzado via endpoint local (127.0.0.1:62354/now)."
        return 0
    fi

    # Método 2: set-forcerun + restart
    if glpi-agent --server "${GLPI_SERVER}" --set-forcerun 2>/dev/null; then
        systemctl restart glpi-agent 2>/dev/null || true
        ok "Inventario forzado via set-forcerun (se enviará al reiniciar el servicio)."
        return 0
    fi

    # El agente ya quedó instalado y activo: reintentará solo cuando haya conexión
    warn "No se pudo forzar el inventario inmediato."
    if verificar_conectividad_glpi; then
        warn "El servidor está accesible; el agente enviará el inventario en su próximo ciclo programado."
    else
        warn "El servidor dejó de responder; el agente reintentará cuando vuelva la conectividad."
    fi
}

# =============================================================================
# FLUJO PRINCIPAL
# =============================================================================
main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --permitir-http) PERMITIR_HTTP=1 ;;
            --desinstalar)   DESINSTALAR=1 ;;
            --ayuda|-h)      mostrar_ayuda; exit 0 ;;
            *)               mostrar_ayuda; error "Opción desconocida: $1" ;;
        esac
        shift
    done

    # Root
    if [[ $EUID -ne 0 ]]; then
        error "Ejecuta el script como root: curl -fsSL <url-del-script> | sudo bash"
    fi

    # Log completo de ejecución (se conserva siempre para diagnóstico)
    [[ -e "${LOG_FILE}" ]] || install -m 600 /dev/null "${LOG_FILE}"
    exec > >(tee -a "${LOG_FILE}") 2>&1

    separador
    info "$(date '+%Y-%m-%d %H:%M:%S') — $(hostname)"

    if [[ ${DESINSTALAR} -eq 1 ]]; then
        desinstalar_agente
        exit 0
    fi

    info "Iniciando instalación de GLPI Agent v${GLPI_VERSION}..."

    # Herramientas mínimas
    local herramienta
    for herramienta in curl sha256sum timeout; do
        command -v "${herramienta}" &>/dev/null \
            || error "${herramienta} no está instalado. Instálalo primero (apt install ${herramienta} / yum install ${herramienta})."
    done

    # Directorio temporal exclusivo de root (nombre impredecible, permisos 700)
    TMP_DIR=$(mktemp -d /tmp/glpi-agent-install.XXXXXX) || error "No se pudo crear el directorio temporal."
    trap limpiar_temporales EXIT

    # Conectividad a GitHub (necesaria para descargar el instalador)
    if ! curl -sS --max-time 10 "https://github.com" -o /dev/null; then
        error "Sin acceso a github.com (necesario para descargar el instalador). Verifica la conexión a internet."
    fi
    ok "Conexión a internet verificada."

    seleccionar_servidor || informar_sin_conectividad

    detectar_sistema
    elegir_metodo

    separador
    info "Iniciando instalación (método: ${METODO})..."

    case "${METODO}" in
        appimage) instalar_appimage ;;
        deb)
            if ! instalar_deb; then
                [[ "${ARCH}" == "x86_64" ]] || error "Falló la instalación del paquete .deb. Log completo: ${LOG_FILE}"
                warn "Se intentará con AppImage, que no depende de los repositorios del sistema."
                dpkg --purge glpi-agent 2>/dev/null || true
                METODO="appimage"
                instalar_appimage
            fi
            ;;
        rpm)      instalar_perl_rpm ;;
        *)        error "Método de instalación desconocido." ;;
    esac

    ok "Instalación completada."

    configurar_agente
    verificar_servicio
    enviar_inventario

    # =========================================================================
    # RESUMEN FINAL
    # =========================================================================
    separador
    echo -e "${GREEN}"
    echo "  ╔══════════════════════════════════════════════╗"
    echo "  ║       INSTALACIÓN COMPLETADA CON ÉXITO       ║"
    echo "  ╚══════════════════════════════════════════════╝"
    echo -e "${NC}"
    echo -e "  ${BLUE}Sistema:${NC}   ${OS_NAME}"
    echo -e "  ${BLUE}Método:${NC}    ${METODO}"
    echo -e "  ${BLUE}Servidor:${NC}  ${GLPI_SERVER}"
    echo -e "  ${BLUE}Versión:${NC}   ${GLPI_VERSION}"
    echo -e "  ${BLUE}Servicio:${NC}  $(systemctl is-active glpi-agent 2>/dev/null)"
    echo -e "  ${BLUE}Log:${NC}       ${LOG_FILE}"
    echo ""
    echo -e "  Comandos útiles:"
    echo -e "  ${YELLOW}systemctl status glpi-agent${NC}          → Estado del servicio"
    echo -e "  ${YELLOW}systemctl restart glpi-agent${NC}         → Reiniciar el agente"
    echo -e "  ${YELLOW}curl http://127.0.0.1:62354/now${NC}      → Forzar inventario inmediato"
    echo -e "  ${YELLOW}journalctl -u glpi-agent -f${NC}          → Logs en tiempo real"
    separador
}

# Se invoca al final para que bash lea el script completo antes de ejecutar nada
# (protege de descargas cortadas). Con "curl | bash" la entrada estándar es el
# propio script: se redirige para que apt, dpkg o perl no puedan consumirla.
main "$@" </dev/null
exit $?
