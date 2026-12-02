#!/usr/bin/env bash
# subir-ubuntu-21-a-2404.sh
# Sube Ubuntu 21.04, 21.10 o 22.04 hasta 24.04 LTS sin cambiar de escritorio: si usaba Plasma (KDE)
# sigue con Plasma, si usaba GNOME sigue con GNOME, con la misma pantalla de inicio. No instala otro
# escritorio. Plasma y GNOME suben de versión junto con el sistema (las de 21.x no funcionan en 24.04),
# pero la configuración de cada usuario se conserva.
#
# Uso (como root):
#   sudo bash subir-ubuntu-21-a-2404.sh              Solo revisa y muestra el plan. No cambia nada.
#   sudo bash subir-ubuntu-21-a-2404.sh --subir      Prepara la subida y reinicia en 1 minuto.
#   sudo bash subir-ubuntu-21-a-2404.sh --cancelar   No hace los saltos que falten (el que esté en
#                                                    curso termina igual).
#
# Saltos, uno por arranque; el equipo se reinicia solo entre uno y otro:
#   21.04 -> 21.10   con apt desde old-releases.ubuntu.com (21.04 y 21.10 ya no tienen soporte)
#   21.10 -> 22.04   con do-release-upgrade (si no avanza, con apt)
#   22.04 -> 24.04   con do-release-upgrade
# Cada salto corre al arrancar, antes de la pantalla de inicio: mientras dura no se puede iniciar
# sesión y el avance se ve en pantalla. Por SSH o MeshCentral se sigue con: tail -f <registro>
# Total aproximado: 1,5 a 3 horas. Usar cable de red y, en notebooks, el cargador conectado.
# Si un salto falla, la subida se detiene y el equipo vuelve a arrancar normal.
# Los repositorios de terceros (Chrome, Wazuh, PPAs...) se apartan durante la subida y no se reactivan
# solos: al final el registro dice cuáles quedaron en el respaldo.
# Registro: /var/log/subir-ubuntu-2404.log   Respaldo de /etc/apt: /var/backups/subir-ubuntu-2404/

set -u

LOG=/var/log/subir-ubuntu-2404.log
ESTADO=/var/lib/subir-ubuntu-2404
RESPALDO=/var/backups/subir-ubuntu-2404
COPIA=/usr/local/sbin/subir-ubuntu-2404.sh
UNIDAD=subir-ubuntu-2404
SERVICIO=/etc/systemd/system/$UNIDAD.service
ESPACIO_MIN_GB=15
BOOT_MIN_MB=300
MAX_ARRANQUES=3    # arranques seguidos en la misma versión antes de rendirse
OLD=http://old-releases.ubuntu.com/ubuntu
APT=(apt-get -y -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1 RELEASE_UPGRADER_NO_SCREEN=1

# Paquetes de escritorio vigilados: los que estén instalados al empezar tienen que seguir al final.
ESCRITORIOS="kubuntu-desktop kubuntu-full kde-plasma-desktop kde-standard plasma-desktop plasma-workspace sddm
ubuntu-desktop ubuntu-desktop-minimal ubuntu-session gnome-shell gdm3
xubuntu-desktop lubuntu-desktop ubuntu-mate-desktop lightdm"

MODO=revisar
case "${1:-}" in
    "")          ;;
    --subir)     MODO=subir ;;
    --paso)      MODO=paso ;;       # uso interno: lo ejecuta el servicio en cada arranque
    --cancelar)  MODO=cancelar ;;
    -h|--help)   sed -n '2,/^$/p' "$0"; exit 0 ;;
    *)           echo "Opción desconocida: $1 (usa --help)" >&2; exit 2 ;;
esac

if [ "$(id -u)" -ne 0 ]; then
    echo "Ejecuta este script como root (sudo)." >&2
    exit 1
fi

log() { echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
instalado() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }
version_de() { dpkg-query -W -f='${Version}' "$1" 2>/dev/null | sed -E 's/^[0-9]+://; s/[-+~].*//'; }

siguiente() {
    case "$1" in
        21.04) echo 21.10 ;;
        21.10) echo 22.04 ;;
        22.04) echo 24.04 ;;
    esac
}

escritorio_actual() {
    local e=""
    instalado plasma-workspace && e="Plasma $(version_de plasma-workspace)"
    instalado gnome-shell && e="$e${e:+ y }GNOME $(version_de gnome-shell)"
    echo "${e:-no detectado}"
}

pantalla_inicio() {
    if [ -f /etc/X11/default-display-manager ]; then
        basename "$(cat /etc/X11/default-display-manager)"
    else
        echo ninguna
    fi
}

# ---------- Revisión ----------
revisar() {
    local p iface ps
    . /etc/os-release
    DISTRO=${ID:-desconocido}
    VER=${VERSION_ID:-?}
    DM=$(pantalla_inicio)
    ESCR=$(escritorio_actual)

    PAQ_ESCR=""
    for p in $ESCRITORIOS; do instalado "$p" && PAQ_ESCR="$PAQ_ESCR $p"; done
    PAQ_ESCR=${PAQ_ESCR# }

    LIBRE_GB=$(df -BG --output=avail / | tail -n 1 | tr -dc '0-9')
    BOOT_MB=$(df -BM --output=avail /boot | tail -n 1 | tr -dc '0-9')
    LIBRE_GB=${LIBRE_GB:-0}
    BOOT_MB=${BOOT_MB:-0}
    RETENIDOS=$(apt-mark showhold 2>/dev/null | paste -sd ' ' -)

    iface=$(ip route show default 2>/dev/null | awk '{print $5; exit}')
    RED=${iface:-sin red}
    WIFI=no
    if [ -n "$iface" ] && [ -d "/sys/class/net/$iface/wireless" ]; then
        WIFI=si
        RED="$iface (Wi-Fi)"
    fi

    EN_BATERIA=no
    for ps in /sys/class/power_supply/*; do
        [ "$(cat "$ps/type" 2>/dev/null)" = Mains ] && [ "$(cat "$ps/online" 2>/dev/null)" = 0 ] && EN_BATERIA=si
    done

    if [ -f /var/run/reboot-required ]; then REINICIO=si; else REINICIO=no; fi
    if [ -f "$SERVICIO" ]; then EN_CURSO=si; else EN_CURSO=no; fi

    PROBLEMAS=()
    AVISOS=()
    SUBIBLE=no
    case "$DISTRO-$VER" in
        ubuntu-21.04) PLAN="21.04 -> 21.10 -> 22.04 -> 24.04 (3 saltos)"; SUBIBLE=si ;;
        ubuntu-21.10) PLAN="21.10 -> 22.04 -> 24.04 (2 saltos)"; SUBIBLE=si ;;
        ubuntu-22.04) PLAN="22.04 -> 24.04 (1 salto)"; SUBIBLE=si ;;
        ubuntu-24.04) PLAN="ninguno: ya es 24.04" ;;
        *)            PLAN="ninguno"
                      PROBLEMAS+=("$DISTRO $VER: este script solo sube Ubuntu 21.04, 21.10 o 22.04") ;;
    esac
    if [ "$SUBIBLE" = si ]; then
        [ "$LIBRE_GB" -lt "$ESPACIO_MIN_GB" ] && PROBLEMAS+=("solo $LIBRE_GB GB libres en / (mínimo $ESPACIO_MIN_GB GB)")
        [ "$BOOT_MB" -lt "$BOOT_MIN_MB" ] && PROBLEMAS+=("solo $BOOT_MB MB libres en /boot (mínimo $BOOT_MIN_MB MB)")
        [ -n "$RETENIDOS" ] && PROBLEMAS+=("paquetes retenidos, bloquean la subida: $RETENIDOS (libéralos con apt-mark unhold)")
        [ "$EN_BATERIA" = si ] && PROBLEMAS+=("el cargador no está conectado (el equipo funciona solo con la batería): conéctalo y déjalo enchufado hasta el final")
        [ -z "$iface" ] && PROBLEMAS+=("el equipo no tiene red")
        [ "$WIFI" = si ] && AVISOS+=("red por Wi-Fi: si la clave está guardada solo para tu usuario, no habrá red antes de iniciar sesión y el salto se detendrá. Mejor con cable")
        [ "$ESCR" = "no detectado" ] && AVISOS+=("no se detectó Plasma ni GNOME")
        [ ${#PROBLEMAS[@]} -gt 0 ] && SUBIBLE=no
    fi
}

informe() {
    local p
    echo "=== $(hostname) ==="
    echo "Sistema:            ${PRETTY_NAME:-$DISTRO $VER}"
    echo "Escritorio:         $ESCR (pantalla de inicio: $DM)"
    echo "Paquetes vigilados: ${PAQ_ESCR:-ninguno}"
    echo "Espacio libre:      / $LIBRE_GB GB, /boot $BOOT_MB MB"
    echo "Red:                $RED"
    echo "Reinicio pendiente: $REINICIO"
    echo "Subida en curso:    $EN_CURSO"
    echo "Plan:               $PLAN"
    for p in "${PROBLEMAS[@]}"; do echo "PROBLEMA: $p"; done
    for p in "${AVISOS[@]}"; do echo "AVISO:    $p"; done
}

# ---------- Ayudantes de los saltos ----------
apt_ok() {
    if [ "$1" = update ]; then
        apt-get -o DPkg::Lock::Timeout=600 update >>"$LOG" 2>&1
    else
        "${APT[@]}" "$@" >>"$LOG" 2>&1
    fi
}

# Repositorios de una versión sin soporte (21.04 o 21.10), que solo quedan en old-releases.
fuentes_eol() {
    local cod=$1
    cat > /etc/apt/sources.list <<EOF
deb $OLD $cod main restricted universe multiverse
deb $OLD $cod-updates main restricted universe multiverse
deb $OLD $cod-security main restricted universe multiverse
deb $OLD $cod-backports main restricted universe multiverse
EOF
}

# Durante la subida solo se usan los repositorios de Ubuntu. Los de terceros (Chrome, Wazuh, PPAs...)
# se apartan: con claves vencidas dejan índices viejos que piden versiones que ya no existen (404),
# y además no deben subir programas como wazuh-agent por su cuenta. También se borran los índices
# descargados para que apt no use los viejos.
apartar_terceros() {
    local f
    mkdir -p "$RESPALDO/sources.list.d"
    for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [ -e "$f" ] || continue
        mv -f "$f" "$RESPALDO/sources.list.d/"
        log "Repositorio de terceros apartado: $(basename "$f")"
    done
    find /var/lib/apt/lists -maxdepth 1 -type f ! -name lock -delete 2>/dev/null
}

# Repositorios normales de una versión con soporte.
fuentes_normales() {
    local cod=$1
    cat > /etc/apt/sources.list <<EOF
deb http://archive.ubuntu.com/ubuntu $cod main restricted universe multiverse
deb http://archive.ubuntu.com/ubuntu $cod-updates main restricted universe multiverse
deb http://archive.ubuntu.com/ubuntu $cod-backports main restricted universe multiverse
deb http://security.ubuntu.com/ubuntu $cod-security main restricted universe multiverse
EOF
}

actualizar_paquetes() {
    apt_ok update || { log "ERROR: falló apt-get update."; return 1; }
    dpkg --configure -a >>"$LOG" 2>&1
    apt_ok -f install || { log "ERROR: dpkg tiene paquetes rotos."; return 1; }
    if ! apt_ok full-upgrade; then
        log "full-upgrade falló; se repara dpkg y se reintenta"
        dpkg --configure -a >>"$LOG" 2>&1
        apt_ok -f install
        apt_ok full-upgrade || { log "ERROR: falló apt-get full-upgrade."; return 1; }
    fi
}

limpiar() {
    apt_ok autoremove --purge
    apt-get clean
}

esperar_red() {
    local i
    for i in $(seq 1 60); do
        timeout 5 bash -c '</dev/tcp/archive.ubuntu.com/80' 2>/dev/null && return 0
        [ "$i" = 1 ] && log "Esperando conexión a internet (hasta 5 minutos)..."
        sleep 5
    done
    return 1
}

parar_apt_automatico() {
    systemctl stop apt-daily.timer apt-daily-upgrade.timer apt-daily.service \
        apt-daily-upgrade.service unattended-upgrades.service packagekit.service >/dev/null 2>&1
}

# Respuestas por defecto: misma pantalla de inicio y reinicio de servicios sin preguntar.
preparar_debconf() {
    local dm nombre
    debconf-set-selections <<EOF
libc6 libraries/restart-without-asking boolean true
libssl1.1 libraries/restart-without-asking boolean true
libssl3 libraries/restart-without-asking boolean true
EOF
    dm=$(cat "$ESTADO/dm" 2>/dev/null)
    if [ -n "$dm" ]; then
        nombre=$(basename "$dm")
        echo "$nombre shared/default-x-display-manager select $nombre" | debconf-set-selections
    fi
}

# Deja el escritorio como estaba: reinstala paquetes vigilados que falten y la misma pantalla de inicio.
restaurar_escritorio() {
    local p dm nombre u unidad=""
    for p in $(cat "$ESTADO/escritorio" 2>/dev/null); do
        instalado "$p" && continue
        log "Escritorio: reinstalando $p, que la subida quitó"
        apt_ok install "$p" || log "AVISO: no se pudo reinstalar $p (puede que ya no exista en esta versión)"
    done

    dm=$(cat "$ESTADO/dm" 2>/dev/null)
    [ -n "$dm" ] && [ -x "$dm" ] || return 0
    nombre=$(basename "$dm")
    for u in "/lib/systemd/system/$nombre.service" "/lib/systemd/system/${nombre%3}.service"; do
        [ -f "$u" ] && { unidad=$u; break; }
    done
    if [ "$(cat /etc/X11/default-display-manager 2>/dev/null)" != "$dm" ] || \
       { [ -n "$unidad" ] && [ "$(readlink -f /etc/systemd/system/display-manager.service)" != "$(readlink -f "$unidad")" ]; }; then
        echo "$dm" > /etc/X11/default-display-manager
        [ -n "$unidad" ] && ln -sf "$unidad" /etc/systemd/system/display-manager.service
        systemctl daemon-reload
        log "Escritorio: pantalla de inicio devuelta a $nombre"
    fi
}

detener() {
    systemctl disable "$UNIDAD" >/dev/null 2>&1
    rm -f "$SERVICIO"
    systemctl daemon-reload
}

# ---------- Saltos ----------
# 21.04 -> 21.10: ninguna de las dos tiene soporte, así que se hace con apt desde old-releases.
salto_apt() {
    local desde=$1 hacia=$2
    log "1/2: parches pendientes de $desde"
    fuentes_eol "$desde"
    actualizar_paquetes || return 1
    log "2/2: repositorios de $hacia y actualización de todos los paquetes (30 a 60 minutos)"
    fuentes_eol "$hacia"
    actualizar_paquetes || return 1
    limpiar
}

# 21.10 -> 22.04 y 22.04 -> 24.04 con do-release-upgrade. Devuelve 3 si hay que reiniciar antes.
salto_dru() {
    local cod=$1 sig=$2
    if [ "$cod" = impish ]; then
        fuentes_eol impish
    elif grep -q old-releases /etc/apt/sources.list 2>/dev/null || \
         ! grep -Eq "^deb .* $cod( |$)" /etc/apt/sources.list 2>/dev/null; then
        fuentes_normales "$cod"
        log "Repositorios de $cod restablecidos a archive.ubuntu.com"
    fi

    log "1/2: parches pendientes de $VER"
    actualizar_paquetes || return 1
    apt_ok install update-manager-core || { log "ERROR: no se pudo instalar update-manager-core."; return 1; }
    limpiar
    [ -f /var/run/reboot-required ] && return 3

    sed -i 's/^Prompt=.*/Prompt=lts/' /etc/update-manager/release-upgrades
    log "2/2: do-release-upgrade a $sig (30 a 90 minutos)"
    do-release-upgrade -f DistUpgradeViewNonInteractive >>"$LOG" 2>&1
    . /etc/os-release
    if [ "$cod" = impish ] && [ "$VERSION_ID" = 21.10 ]; then
        log "do-release-upgrade no avanzó desde 21.10; se sube con apt (método para versiones sin soporte)"
        fuentes_normales jammy
        actualizar_paquetes || return 1
    fi
    limpiar
}

terminar() {
    local s f
    log "=== El sistema ya es Ubuntu 24.04. Revisión final ==="
    if esperar_red; then
        parar_apt_automatico
        restaurar_escritorio
        limpiar
    else
        log "AVISO: sin red; no se pudo revisar si falta algún paquete de escritorio."
    fi
    log "Escritorio: $(escritorio_actual) (pantalla de inicio: $(pantalla_inicio))"
    for s in sssd wazuh-agent glpi-agent meshagent; do
        systemctl cat "$s.service" >/dev/null 2>&1 && log "Servicio $s: $(systemctl is-active "$s" 2>/dev/null)"
    done
    f=$(grep -l 'disabled on upgrade to' /etc/apt/sources.list.d/* 2>/dev/null | xargs -r -n1 basename | paste -sd ' ' -)
    [ -n "$f" ] && log "Repositorios de terceros desactivados por la subida: $f"
    f=$(ls "$RESPALDO/sources.list.d" 2>/dev/null | paste -sd ' ' -)
    [ -n "$f" ] && log "Repositorios de terceros apartados en $RESPALDO/sources.list.d: $f (reactívalos a mano los que necesites; las claves viejas pueden estar vencidas)"
    detener
    rm -f "$ESTADO"/arranques-*
    log "=== LISTO: Ubuntu 24.04 ==="
}

paso() {
    local n rc sig
    mkdir -p "$ESTADO"
    . /etc/os-release
    VER=${VERSION_ID:-?}
    if [ "$VER" = 24.04 ]; then
        terminar
        return 0
    fi
    sig=$(siguiente "$VER")
    if [ -z "$sig" ]; then
        log "ERROR: versión $VER inesperada. Se detiene la subida."
        detener
        return 1
    fi

    n=$(cat "$ESTADO/arranques-$VER" 2>/dev/null || echo 0)
    if [ "$n" -ge "$MAX_ARRANQUES" ]; then
        log "ERROR: van $n arranques en $VER sin pasar a $sig. Se detiene la subida."
        detener
        return 1
    fi
    echo $((n + 1)) > "$ESTADO/arranques-$VER"

    log "=== Salto $VER -> $sig. No apagues el equipo. ==="
    if ! esperar_red; then
        log "ERROR: sin conexión a internet. Se detiene la subida; vuelve a ejecutar --subir con cable de red."
        detener
        return 1
    fi
    parar_apt_automatico
    preparar_debconf
    apartar_terceros

    case "$VER" in
        21.04) salto_apt hirsute impish ;;
        21.10) salto_dru impish "$sig" ;;
        22.04) salto_dru jammy "$sig" ;;
    esac
    rc=$?
    . /etc/os-release

    if [ "$rc" = 3 ]; then
        log "Parches de $VER instalados; hay que reiniciar antes del salto. Reiniciando; sigue solo."
        systemctl --no-block reboot
    elif [ "$rc" = 0 ] && [ "$VERSION_ID" = "$sig" ]; then
        restaurar_escritorio
        log "Salto listo: ahora es Ubuntu $VERSION_ID. Reiniciando para seguir."
        systemctl --no-block reboot
    else
        restaurar_escritorio
        log "ERROR: el salto $VER -> $sig no terminó (sistema: $VERSION_ID). Revisa $LOG y /var/log/dist-upgrade/."
        log "Se detiene la subida; el equipo arranca normal."
        detener
        return 1
    fi
}

preparar() {
    mkdir -p "$ESTADO" "$RESPALDO"
    chmod 700 "$ESTADO" "$RESPALDO"
    if ! tar czf "$RESPALDO/apt-$(date +%Y%m%d-%H%M).tar.gz" -C / etc/apt >>"$LOG" 2>&1; then
        log "ERROR: no se pudo respaldar /etc/apt."; exit 1
    fi
    # Se guarda el escritorio de la primera vez, antes de cualquier salto.
    if [ ! -f "$ESTADO/escritorio" ]; then
        echo "$PAQ_ESCR" > "$ESTADO/escritorio"
        [ -f /etc/X11/default-display-manager ] && cp /etc/X11/default-display-manager "$ESTADO/dm"
    fi
    rm -f "$ESTADO"/arranques-*
    # Marcados como instalados a mano, autoremove no los quita.
    # shellcheck disable=SC2086
    [ -n "$PAQ_ESCR" ] && apt-mark manual $PAQ_ESCR >>"$LOG" 2>&1

    [ "$(readlink -f "$0")" != "$COPIA" ] && install -m 700 "$0" "$COPIA"
    cat > "$SERVICIO" <<EOF
[Unit]
Description=Subida de Ubuntu a 24.04 (un salto por arranque)
Wants=network-online.target
After=network-online.target
Before=display-manager.service

[Service]
Type=oneshot
ExecStartPre=-/bin/sh -c 'plymouth quit || true'
ExecStart=/usr/bin/systemd-inhibit --what=sleep:idle:handle-lid-switch --who=$UNIDAD "--why=Subiendo Ubuntu a 24.04" $COPIA --paso
TimeoutStartSec=infinity
StandardOutput=journal+console
StandardError=journal+console

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    if ! systemctl enable "$UNIDAD" >>"$LOG" 2>&1; then
        log "ERROR: no se pudo activar el servicio $UNIDAD."; rm -f "$SERVICIO"; exit 1
    fi
    log "Subida preparada. Plan: $PLAN. Escritorio que se mantiene: $ESCR ($DM)."
    log "El equipo se reinicia en 1 minuto y cada salto corre al arrancar. Registro: $LOG"
    shutdown -r +1 "Reinicio para subir Ubuntu a 24.04"
}

# ---------- Principal ----------
case "$MODO" in
    revisar)
        revisar
        informe
        ;;
    subir)
        revisar
        informe
        if [ "$EN_CURSO" = si ]; then
            echo "La subida ya está en curso. Síguela con: tail -f $LOG"; exit 0
        fi
        if [ "$SUBIBLE" = no ]; then
            [ ${#PROBLEMAS[@]} -eq 0 ] && { echo "No hay nada que subir."; exit 0; }
            echo "No se sube: corrige los problemas indicados arriba." >&2; exit 1
        fi
        preparar
        ;;
    paso)
        paso
        ;;
    cancelar)
        if [ -f "$SERVICIO" ]; then
            detener
            log "Subida cancelada: no se harán más saltos. Si hay uno en curso, termina igual."
        else
            echo "No hay una subida programada."
        fi
        ;;
esac
