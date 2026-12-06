#!/bin/bash
##################################################################
# plc2mqtt : publie l'état des prises CPL HomePlug AV (présence,
# débits émis et reçu) sur un broker MQTT, avec la découverte
# automatique de Home Assistant.
#
# Les informations proviennent de « plcstat -t » (open-plc-utils),
# qui interroge les prises par des trames Ethernet brutes envoyées
# sur l'interface reliée à la prise locale.
##################################################################
set -o pipefail

##################################################################
# Variables d'environnement et valeurs par défaut
# (les anciens noms IFACE, PLUGS et DISCOVERY_PREFIX sont acceptés)
##################################################################
PLC_INTERFACE="${PLC_INTERFACE:-${IFACE:-}}"
# Prises suivies : "MAC=Nom,MAC=Nom" (« ; » est aussi accepté)
PLC_DEVICES="${PLC_DEVICES:-${PLUGS:-}}"
# Fabricant affiché dans Home Assistant (vide = non renseigné)
PLC_MANUFACTURER="${PLC_MANUFACTURER:-}"
# Intervalle entre deux lectures (secondes)
INTERVAL="${INTERVAL:-60}"
MQTT_HOST="${MQTT_HOST:-localhost}"
MQTT_PORT="${MQTT_PORT:-1883}"
MQTT_ID="${MQTT_ID:-plc2mqtt}"
MQTT_TOPIC="${MQTT_TOPIC:-plc2mqtt}"
MQTT_OPTIONS="${MQTT_OPTIONS:--r}"
HA_DISCOVERY="${HA_DISCOVERY:-true}"
HA_DISCOVERY_PREFIX="${HA_DISCOVERY_PREFIX:-${DISCOVERY_PREFIX:-homeassistant}}"
# Republication périodique de la découverte (secondes)
DISCOVERY_REFRESH="${DISCOVERY_REFRESH:-3600}"
HEARTBEAT="${HEARTBEAT:-/run/plc2mqtt/heartbeat}"
PLCSTAT="${PLCSTAT:-plcstat}"

# Valeurs numériques invalides -> valeurs par défaut
[[ "${INTERVAL}" =~ ^[1-9][0-9]*$ ]] || INTERVAL=60
[[ "${DISCOVERY_REFRESH}" =~ ^[1-9][0-9]*$ ]] || DISCOVERY_REFRESH=3600
# Les capteurs deviennent « indisponibles » sans mise à jour pendant
# 3 intervalles (plcstat sans réponse, conteneur arrêté)
EXPIRE_AFTER=$(( INTERVAL * 3 ))

log() {
    echo "$(date -Iseconds) $*"
}

# Identifiant utilisable dans les topics : "Salon TV" -> "salon_tv"
slug() {
    local s="${1,,}"
    echo "${s//[^a-z0-9]/_}"
}

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    echo "${s%"${s##*[![:space:]]}"}"
}

##################################################################
# Contrôle de santé (HEALTHCHECK du Dockerfile) : le conteneur est
# sain si le dernier cycle réussi date de moins de 3 intervalles
##################################################################
if [[ "${1:-}" == "--healthcheck" ]]; then
    [[ -f "${HEARTBEAT}" ]] || exit 1
    last="$(cat "${HEARTBEAT}")"
    [[ "${last}" =~ ^[0-9]+$ ]] || exit 1
    (( $(date +%s) - last < 3 * INTERVAL + 30 ))
    exit $?
fi

##################################################################
# Publication MQTT : publish <topic> <message> [options en plus]
# Hôte, port et identifiants sont lus par mosquitto_pub dans son
# fichier d'options, préparé par entrypoint.sh.
##################################################################
publish() {
    local args=(-i "${MQTT_ID}" -t "$1" -m "$2")
    # MQTT_OPTIONS est volontairement découpé en plusieurs options (ex. "-r -q 1")
    # shellcheck disable=SC2206
    args+=(${MQTT_OPTIONS})
    args+=("${@:3}")
    if ! mosquitto_pub "${args[@]}"; then
        log "MQTT publish failed for topic $1"
        return 1
    fi
}

report_error() {
    log "Error: $1"
    publish "${MQTT_TOPIC}/status" "error"
    publish "${MQTT_TOPIC}/error" "$1"
}

##################################################################
# Prises suivies, à partir de PLC_DEVICES
# NAME : MAC -> nom affiché ; ID : MAC -> identifiant des topics
##################################################################
declare -A NAME=() ID=() USED_ID=()
IFS=',;' read -r -a entries <<< "${PLC_DEVICES}"
for entry in "${entries[@]}"; do
    entry="$(trim "${entry}")"
    [[ -n "${entry}" ]] || continue
    mac="$(trim "${entry%%=*}")"
    mac="${mac^^}"
    name="$(trim "${entry#*=}")"
    if [[ "${entry}" != *=* || ! "${mac}" =~ ^([0-9A-F]{2}:){5}[0-9A-F]{2}$ ]]; then
        log "Warning: invalid entry '${entry}' in PLC_DEVICES (expected MAC=Name), ignored"
        continue
    fi
    id="$(slug "${name}")"
    if [[ "${id//_/}" == "" ]]; then
        log "Warning: no valid name for ${mac} in PLC_DEVICES, ignored"
        continue
    fi
    if [[ -n "${USED_ID[${id}]:-}" ]]; then
        log "Warning: name '${name}' used twice in PLC_DEVICES, ${mac} ignored"
        continue
    fi
    NAME["${mac}"]="${name}"
    ID["${mac}"]="${id}"
    USED_ID["${id}"]=1
done

##################################################################
# Lecture de « plcstat -t »
# Colonnes : P/L NET TEI MAC BDA TX RX CHIPSET FIRMWARE
# CHIPSET et FIRMWARE manquent si une prise ne répond pas à la
# demande de version ; TX et RX valent « n/a » pour la prise locale.
# Remplit les tableaux S_* indexés par adresse MAC.
##################################################################
declare -A S_ROLE=() S_TX=() S_RX=() S_CHIPSET=() S_FIRMWARE=()
LOCAL_MAC=""
SCAN_ERROR=""

scan() {
    local out role mac tx rx chipset firmware
    S_ROLE=() S_TX=() S_RX=() S_CHIPSET=() S_FIRMWARE=()
    LOCAL_MAC=""
    SCAN_ERROR=""
    out="$("${PLCSTAT}" -t -i "${PLC_INTERFACE}" 2>&1)"
    while read -r role mac tx rx chipset firmware; do
        S_ROLE["${mac}"]="${role}"
        S_TX["${mac}"]="${tx}"
        S_RX["${mac}"]="${rx}"
        S_CHIPSET["${mac}"]="${chipset}"
        S_FIRMWARE["${mac}"]="${firmware}"
        [[ "${role}" == "LOC" ]] && LOCAL_MAC="${mac}"
    done < <(awk '$1 == "LOC" || $1 == "REM" {
                  fw = ""
                  for (i = 9; i <= NF; i++) fw = fw (i > 9 ? " " : "") $i
                  print $1, toupper($4), $6, $7, ($8 == "" ? "-" : $8), (fw == "" ? "-" : fw)
              }' <<< "${out}")
    if [[ -z "${LOCAL_MAC}" ]]; then
        SCAN_ERROR="no answer from the local powerline adapter on ${PLC_INTERFACE}"
        # Dernière ligne de plcstat, si elle explique l'échec
        out="$(grep -v '^[[:space:]]*$' <<< "${out}" | tail -n 1)"
        [[ -n "${out}" ]] && SCAN_ERROR+=": ${out}"
        return 1
    fi
    return 0
}

# Rôle d'une prise : « local » (celle reliée au NAS) ou « remote »
kind_of() {
    if [[ "$1" == "${LOCAL_MAC}" ]]; then echo "local"; else echo "remote"; fi
}

# Firmware connu d'une prise (vide si inconnu)
firmware_of() {
    local firmware="${S_FIRMWARE[$1]:--}"
    [[ "${firmware}" == "-" ]] || echo "${firmware}"
}

# Débit : « 087 » -> 87 ; toute autre valeur -> vide
rate() {
    [[ "$1" =~ ^[0-9]+$ ]] && echo $(( 10#$1 ))
}

##################################################################
# Découverte automatique Home Assistant
# Identifiants et topics de découverte basés sur l'adresse MAC :
# ils ne changent pas si le nom affiché est modifié.
##################################################################
declare -A ANNOUNCED_KIND=() ANNOUNCED_FIRMWARE=()
LAST_DISCOVERY=0

# publish_discovery <mac>
publish_discovery() {
    local mac="$1" uid="plc_${1//:/}" base="${MQTT_TOPIC}/${ID[$1]}"
    local model="Prise CPL" firmware device direction label failed=0
    [[ "${S_CHIPSET[${mac}]:--}" != "-" ]] && model="Prise CPL (${S_CHIPSET[${mac}]})"
    firmware="$(firmware_of "${mac}")"

    device="$(jq -nc --arg id "${uid}" --arg name "CPL ${NAME[${mac}]}" \
        --arg model "${model}" --arg manufacturer "${PLC_MANUFACTURER}" --arg firmware "${firmware}" \
        '{identifiers: [$id], name: $name, model: $model}
         + (if $manufacturer != "" then {manufacturer: $manufacturer} else {} end)
         + (if $firmware != "" then {sw_version: $firmware} else {} end)')"

    publish "${HA_DISCOVERY_PREFIX}/binary_sensor/${uid}/presence/config" "$(jq -nc \
        --arg uid "${uid}_presence" --arg base "${base}" \
        --argjson dev "${device}" --argjson exp "${EXPIRE_AFTER}" \
        '{name: null, unique_id: $uid, device_class: "connectivity",
          state_topic: ($base + "/present"), expire_after: $exp, device: $dev}')" -r || failed=1

    for direction in tx rx; do
        if [[ "${mac}" == "${LOCAL_MAC}" ]]; then
            # Prise locale : pas de débit mesurable, capteur supprimé
            publish "${HA_DISCOVERY_PREFIX}/sensor/${uid}/${direction}/config" "" -r || failed=1
        else
            label="Débit émis"
            [[ "${direction}" == "rx" ]] && label="Débit reçu"
            publish "${HA_DISCOVERY_PREFIX}/sensor/${uid}/${direction}/config" "$(jq -nc \
                --arg name "${label}" --arg uid "${uid}_${direction}" \
                --arg topic "${base}/${direction}" \
                --argjson dev "${device}" --argjson exp "${EXPIRE_AFTER}" \
                '{name: $name, unique_id: $uid, state_topic: $topic,
                  unit_of_measurement: "Mbit/s", device_class: "data_rate",
                  state_class: "measurement", expire_after: $exp, device: $dev}')" -r || failed=1
        fi
    done
    # Ce qui a été annoncé : rôle et firmware
    if (( failed == 0 )); then
        ANNOUNCED_KIND["${mac}"]="$(kind_of "${mac}")"
        ANNOUNCED_FIRMWARE["${mac}"]="${firmware}"
    fi
    return "${failed}"
}

# Nouvelle annonce nécessaire : jamais annoncée, rôle changé (prise
# locale remplacée), ou firmware devenu connu ou modifié
needs_discovery() {
    local mac="$1" firmware
    firmware="$(firmware_of "${mac}")"
    [[ -z "${ANNOUNCED_KIND[${mac}]:-}" ]] && return 0
    [[ "${ANNOUNCED_KIND[${mac}]}" != "$(kind_of "${mac}")" ]] && return 0
    [[ -n "${firmware}" && "${firmware}" != "${ANNOUNCED_FIRMWARE[${mac}]}" ]] && return 0
    return 1
}

##################################################################
# Un cycle de lecture et de publication
##################################################################
declare -A PREVIOUS=() UNKNOWN_LOGGED=()

run_once() {
    local now mac base state tx rx present=0 failed=0
    now="$(date +%s)"

    if ! scan; then
        report_error "${SCAN_ERROR}"
        return 1
    fi

    # Prises détectées mais absentes de PLC_DEVICES : signalées une fois
    for mac in "${!S_ROLE[@]}"; do
        if [[ -z "${NAME[${mac}]:-}" && -z "${UNKNOWN_LOGGED[${mac}]:-}" ]]; then
            log "Adapter ${mac} (${S_ROLE[${mac}]}, ${S_CHIPSET[${mac}]}, firmware ${S_FIRMWARE[${mac}]}) is not in PLC_DEVICES"
            UNKNOWN_LOGGED["${mac}"]=1
        fi
    done

    # Republication périodique de toute la découverte
    if (( now - LAST_DISCOVERY >= DISCOVERY_REFRESH )); then
        ANNOUNCED_KIND=()
        ANNOUNCED_FIRMWARE=()
        LAST_DISCOVERY="${now}"
    fi

    for mac in "${!NAME[@]}"; do
        base="${MQTT_TOPIC}/${ID[${mac}]}"
        tx=""
        rx=""

        if [[ "${HA_DISCOVERY}" == "true" ]] && needs_discovery "${mac}"; then
            publish_discovery "${mac}" || failed=1
        fi

        if [[ -n "${S_ROLE[${mac}]:-}" ]]; then
            state="ON"
            present=$(( present + 1 ))
            publish "${base}/present" "ON" || failed=1
            if [[ "${mac}" != "${LOCAL_MAC}" ]]; then
                tx="$(rate "${S_TX[${mac}]}")"
                rx="$(rate "${S_RX[${mac}]}")"
                if [[ -n "${tx}" ]]; then
                    publish "${base}/tx" "${tx}" || failed=1
                fi
                if [[ -n "${rx}" ]]; then
                    publish "${base}/rx" "${rx}" || failed=1
                fi
            fi
        else
            state="OFF"
            publish "${base}/present" "OFF" || failed=1
            if [[ "${mac}" != "${LOCAL_MAC}" ]]; then
                publish "${base}/tx" "0" || failed=1
                publish "${base}/rx" "0" || failed=1
            fi
        fi

        # Journal uniquement lors d'un changement d'état
        if [[ "${PREVIOUS[${mac}]:-}" != "${state}" ]]; then
            if [[ "${state}" == "ON" && "${mac}" == "${LOCAL_MAC}" ]]; then
                log "${NAME[${mac}]} (${mac}) present, local adapter"
            elif [[ "${state}" == "ON" ]]; then
                log "${NAME[${mac}]} (${mac}) present, TX ${tx:-?} Mbit/s, RX ${rx:-?} Mbit/s"
            elif [[ -n "${PREVIOUS[${mac}]:-}" ]]; then
                log "${NAME[${mac}]} (${mac}) lost"
            else
                log "${NAME[${mac}]} (${mac}) not found"
            fi
            PREVIOUS["${mac}"]="${state}"
        fi
    done

    publish "${MQTT_TOPIC}/connected" "${present}" || failed=1
    publish "${MQTT_TOPIC}/status" "ok" || failed=1
    publish "${MQTT_TOPIC}/error" "" || failed=1
    publish "${MQTT_TOPIC}/last_run" "$(date -Iseconds)" || failed=1

    if (( failed == 0 )); then
        echo "${now}" > "${HEARTBEAT}"
    fi
    return "${failed}"
}

##################################################################
# Boucle principale (arrêt immédiat sur « docker stop »)
##################################################################
trap 'log "Stopping plc2mqtt"; exit 0' TERM INT

if (( ${#NAME[@]} == 0 )); then
    log "Warning: PLC_DEVICES is empty, adapters are only listed in this log"
fi
log "Starting plc2mqtt: interface ${PLC_INTERFACE}, ${#NAME[@]} adapters, every ${INTERVAL} s"
log "Sending to ${MQTT_HOST}:${MQTT_PORT} as clientID ${MQTT_ID}, topic ${MQTT_TOPIC}, options ${MQTT_OPTIONS}"
while true; do
    run_once
    sleep "${INTERVAL}" &
    wait $!
done
