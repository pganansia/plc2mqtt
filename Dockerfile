# syntax=docker/dockerfile:1

##################################################################
# Étape 1 : compilation de plcstat (open-plc-utils, Qualcomm)
# Le projet ne publie pas de versions : il est épinglé sur un commit,
# dont l'identifiant garantit le contenu exact des sources.
##################################################################
FROM alpine:3.24.4 AS build

ARG OPEN_PLC_UTILS_COMMIT=5e0295719d70058221273ac0e780fcd82e28ea0f

# hadolint ignore=DL3018
RUN apk add --no-cache build-base git

WORKDIR /src
RUN git init -q \
    && git fetch -q --depth 1 https://github.com/qca/open-plc-utils.git "${OPEN_PLC_UTILS_COMMIT}" \
    && git checkout -q FETCH_HEAD \
    && make -C plc plcstat \
    && strip plc/plcstat

##################################################################
# Étape 2 : image finale
##################################################################
FROM alpine:3.24.4

ENV TZ=Europe/Paris

# Les labels de version et de date sont ajoutés par docker/metadata-action
LABEL org.opencontainers.image.authors="Pierre Ganansia" \
      org.opencontainers.image.title="plc2mqtt" \
      org.opencontainers.image.description="HomePlug AV powerline adapters status through MQTT for Home Assistant" \
      org.opencontainers.image.url="https://github.com/pganansia/plc2mqtt" \
      org.opencontainers.image.source="https://github.com/pganansia/plc2mqtt" \
      org.opencontainers.image.licenses="Apache-2.0"

# Mise à jour des paquets de l'image de base : intègre les correctifs de
# sécurité publiés par Alpine depuis la création de l'étiquette alpine:3.24.x
# hadolint ignore=DL3017,DL3018
RUN apk upgrade --no-cache \
    && apk add --no-cache bash jq mosquitto-clients tzdata vim

COPY --from=build /src/plc/plcstat /usr/local/bin/plcstat
COPY --chmod=755 plc2mqtt.sh /app/plc2mqtt.sh
COPY --chmod=755 entrypoint.sh /entrypoint.sh

# Le conteneur est sain tant que les cycles de publication réussissent
HEALTHCHECK --interval=2m --timeout=10s CMD ["/app/plc2mqtt.sh", "--healthcheck"]

ENTRYPOINT ["/entrypoint.sh"]
