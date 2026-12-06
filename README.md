# plc2mqtt

Alpine-based docker to push the status of HomePlug AV powerline adapters to a
MQTT server, with Home Assistant MQTT discovery.

For each adapter, the container publishes whether it is present on the
powerline network and its average transmit and receive rates. Home Assistant
automatically creates one device per adapter, with a connectivity sensor and
two data rate sensors.

## How it works

The container runs `plcstat -t` from Qualcomm
[open-plc-utils](https://github.com/qca/open-plc-utils), which queries the
adapters with raw Ethernet frames (HomePlug AV management messages) sent on the
host network interface connected to the local adapter. It works with adapters
based on Qualcomm Atheros chipsets (INT6x00, AR7x00, QCA7x00).

The rates are those reported by the adapters, from the point of view of each
remote adapter. The local adapter (the one connected to the host) has no rate:
only its presence is published.

open-plc-utils does not publish releases: it is built from a pinned commit
(`OPEN_PLC_UTILS_COMMIT` build argument in the Dockerfile).

## Requirements

- `network_mode: host`, to send Ethernet frames on the host interface (the MQTT
  broker running on the same host is then reachable on `127.0.0.1`);
- the `NET_RAW` capability, to open a raw Ethernet socket. No other capability
  is needed: the recommended compose file below drops all the others and makes
  the container read-only.

## Environment Variables

    PLC_INTERFACE (Required -> host network interface connected to the local adapter, for instance 'eth0')
    PLC_DEVICES (Default '' -> adapters only listed in the log)
                Format: 'MAC=Name,MAC=Name', for instance '30:D3:2D:00:00:01=Office,30:D3:2D:00:00:02=Bedroom'
                (';' is also accepted as separator)
    PLC_MANUFACTURER (Default '' -> manufacturer shown in Home Assistant)
    INTERVAL (Default '60' -> status read and published every 60 seconds)
    MQTT_HOST (Default 'localhost')
    MQTT_PORT (Default '1883')
    MQTT_ID (Default 'plc2mqtt')
    MQTT_TOPIC (Default 'plc2mqtt')
    MQTT_OPTIONS (Default '-r')
    MQTT_USER (Default '' -> no authentication)
    MQTT_PASS (Default '')
    HA_DISCOVERY (Default 'true')
    HA_DISCOVERY_PREFIX (Default 'homeassistant')
    DISCOVERY_REFRESH (Default '3600' -> discovery messages published again every hour)
    TZ (Default 'Europe/Paris')

To find the MAC addresses, start the container with an empty `PLC_DEVICES`:
every adapter detected is written to the log with its chipset and firmware.

The MQTT credentials are written at startup into the `mosquitto_pub` options
file, readable by root only, so that they do not appear in the process list.
For this reason, `MQTT_USER` and `MQTT_PASS` must not contain spaces.

For compatibility with earlier scripts, `IFACE`, `PLUGS`, `DISCOVERY_PREFIX`
and `MQTT_PASSWORD` are accepted as aliases of `PLC_INTERFACE`, `PLC_DEVICES`,
`HA_DISCOVERY_PREFIX` and `MQTT_PASS`.

## MQTT topics

Adapters are identified by their name, in lower case, with any character other
than a letter or a digit replaced by `_`: `Living room` becomes `living_room`.
All topics are published under `MQTT_TOPIC` (default `plc2mqtt`):

    <adapter>/present  'ON' or 'OFF'
    <adapter>/tx       average transmit rate (Mbit/s), '0' when absent
    <adapter>/rx       average receive rate (Mbit/s), '0' when absent
    connected          number of listed adapters present
    status             'ok' or 'error'
    error              error message ('' when the last cycle succeeded)
    last_run           date of the last cycle

## Home Assistant

With `HA_DISCOVERY=true`, one device named `CPL <name>` is created per adapter,
with:

- a connectivity binary sensor;
- `Débit émis` and `Débit reçu` data rate sensors (Mbit/s), except for the
  local adapter.

The unique IDs are based on the MAC address (`plc_<MAC>_presence`,
`plc_<MAC>_tx`, `plc_<MAC>_rx`): renaming an adapter in `PLC_DEVICES` keeps its
entities. The chipset and the firmware version of each adapter are shown in the
device information.

The sensors become `unavailable` when no status has been received for 3
intervals, for instance when the local adapter does not answer or when the
container is stopped.

## Health check

The container is healthy while the publishing cycles succeed. Status changes
(adapter found or lost) and unlisted adapters are written to the container log
(`docker logs plc2mqtt`).

## Examples

#### docker-compose.yml

```
services:
  plc2mqtt:
    image: pganansia/plc2mqtt:latest
    container_name: plc2mqtt
    hostname: plc2mqtt
    network_mode: host
    cap_drop:
      - ALL
    cap_add:
      - NET_RAW
    security_opt:
      - no-new-privileges:true
    read_only: true
    tmpfs:
      - /run
    environment:
      PLC_INTERFACE: eth0
      PLC_MANUFACTURER: ""
      PLC_DEVICES: >-
        00:11:22:33:44:01=Living room,
        00:11:22:33:44:02=Office,
        00:11:22:33:44:03=Bedroom
      INTERVAL: "60"
      MQTT_HOST: ${MQTT_HOST}
      MQTT_USER: ${MQTT_USER}
      MQTT_PASS: ${MQTT_PASS}
      MQTT_ID: plc2mqtt
      MQTT_TOPIC: plc2mqtt
      MQTT_OPTIONS: "-r"
    restart: unless-stopped
```

with a `.env` file next to `docker-compose.yml`:

```
MQTT_HOST=127.0.0.1
MQTT_USER=user_mqtt
MQTT_PASS=password_mqtt
```

## Releasing a new version

1. Merge the changes into `main` (the `CI` workflow must succeed).
2. Create a GitHub release with a tag in the `vX.Y.Z` format (for instance `v1.0.0`).
3. The `Release` workflow builds the image for `linux/amd64`, `linux/arm64` and
   `linux/arm/v7`, pushes it to Docker Hub and GitHub Container Registry with
   the tags `X.Y.Z`, `X.Y` and `latest`, and signs it.
