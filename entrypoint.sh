#!/bin/bash
##################################################################
# Point d'entrée du conteneur : prépare le fichier d'options de
# mosquitto_pub, vérifie l'interface réseau, puis lance la boucle
# de publication.
##################################################################
set -e

# Ancien nom de variable accepté pour faciliter la migration
export PLC_INTERFACE="${PLC_INTERFACE:-${IFACE:-}}"
RUN_DIR=/run/plc2mqtt
mkdir -p "${RUN_DIR}"

##################################################################
# Identifiants MQTT : écrits dans le fichier d'options lu
# automatiquement par mosquitto_pub ($XDG_CONFIG_HOME/mosquitto_pub),
# lisible par root seulement, pour qu'ils n'apparaissent pas dans
# la liste des processus.
##################################################################
umask 077
export XDG_CONFIG_HOME="${RUN_DIR}"
MQTT_PASS="${MQTT_PASS:-${MQTT_PASSWORD:-}}"
{
    echo "-h ${MQTT_HOST:-localhost}"
    echo "-p ${MQTT_PORT:-1883}"
    if [[ -n "${MQTT_USER:-}" ]]; then
        echo "-u ${MQTT_USER}"
    fi
    if [[ -n "${MQTT_PASS}" ]]; then
        echo "-P ${MQTT_PASS}"
    fi
} > "${RUN_DIR}/mosquitto_pub"
unset MQTT_PASS MQTT_PASSWORD

##################################################################
# Interface réseau reliée à la prise CPL : nécessite
# network_mode: host
##################################################################
if [[ -z "${PLC_INTERFACE}" ]]; then
    echo "PLC_INTERFACE is not set (network interface connected to the powerline adapter)."
    exit 1
fi
if [[ ! -e "/sys/class/net/${PLC_INTERFACE}" ]]; then
    echo "Network interface ${PLC_INTERFACE} not found."
    echo "Check its name on the host ('ip link') and that the container runs with"
    echo "'network_mode: host'. Available interfaces:"
    for interface in /sys/class/net/*; do
        echo "  ${interface##*/}"
    done
    exit 1
fi

exec /app/plc2mqtt.sh
