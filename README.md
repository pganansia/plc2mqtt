# plc2mqtt

Alpine-based docker to push the status of HomePlug AV powerline adapters to a
MQTT server, with Home Assistant MQTT discovery.

For each adapter, the container publishes whether it is present on the
powerline network and its average transmit and receive rates. Home Assistant
automatically creates one device per adapter, with a connectivity sensor and
two data rate sensors.

It also compares the adapters found on the powerline network with the list of
known adapters: a new adapter, or a known adapter that disappeared, shows up in
Home Assistant with its MAC address.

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
    PLC_DEVICES (Default '' -> adapters only listed in the log and the 'Prises inconnues' sensor)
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

The MQTT credentials are written at startup into the `mosquitto_pub` options
file, readable by root only, so that they do not appear in the process list.
For this reason, `MQTT_USER` and `MQTT_PASS` must not contain spaces.

For compatibility with earlier scripts, `IFACE`, `PLUGS`, `DISCOVERY_PREFIX`
and `MQTT_PASSWORD` are accepted as aliases of `PLC_INTERFACE`, `PLC_DEVICES`,
`HA_DISCOVERY_PREFIX` and `MQTT_PASS`.

## Getting started

1. Start the container with an empty `PLC_DEVICES` (as in the example below):
   no adapter device is created in Home Assistant. Every adapter detected is
   written to the log with its chipset and firmware, and listed in the
   `Prises inconnues` sensor of the `Réseau CPL` device:

       docker logs plc2mqtt
       ... Adapter 30:D3:2D:A2:32:F6 (REM, QCA7420, firmware MAC-QCA7420-...) is not in PLC_DEVICES

2. Give a name to each adapter in `PLC_DEVICES`, separated by commas:

       - PLC_DEVICES=30:D3:2D:A2:32:F6=Office,30:D3:2D:A2:33:63=Bedroom

   With the `- KEY=value` notation, the value is everything after `=`: do
   not add quotes, they would become part of the value.

3. Recreate the container (`docker compose up -d`): one device per adapter
   appears in Home Assistant.

An adapter added later to the powerline network is reported in the
`Prises inconnues` sensor (see [Home Assistant](#home-assistant)) and in the
log: add it to `PLC_DEVICES` the same way.

## MQTT topics

Adapters are identified by their name, in lower case, with any character other
than a letter or a digit replaced by `_`: `Living room` becomes `living_room`.
All topics are published under `MQTT_TOPIC` (default `plc2mqtt`):

    <adapter>/present  'ON' or 'OFF'
    <adapter>/tx       average transmit rate (Mbit/s), '0' when absent
    <adapter>/rx       average receive rate (Mbit/s), '0' when absent
    connected          number of listed adapters present
    network            JSON summary of the powerline network (see below)
    status             'ok' or 'error'
    error              error message ('' when the last cycle succeeded)
    last_run           date of the last cycle

The `network` topic compares the adapters answering `plcstat` with
`PLC_DEVICES`:

    {
      "detected": 6,              adapters found on the powerline network
      "expected": 7,              adapters listed in PLC_DEVICES
      "adapters": [ ... ],        every adapter found (see below)
      "unknown": [ ... ],         adapters found but not listed in PLC_DEVICES
      "missing": [               adapters listed in PLC_DEVICES but not found
        {"mac": "30:D3:2D:00:00:07", "name": "Office"}
      ]
    }

Each adapter found is described as:

    {
      "mac": "30:D3:2D:A2:32:F6",
      "name": "Office",            null when not listed in PLC_DEVICES
      "role": "remote",            'local' for the adapter connected to the host
      "coordinator": false,        true for the central coordinator (CCO)
      "bridged_mac": "00:06:78:3D:93:9C",  last device seen behind the adapter
      "tx": 299, "rx": 175,        Mbit/s, null for the local adapter
      "chipset": "QCA7420", "firmware": "MAC-QCA7420-1.3.0.2134-..."
    }

`bridged_mac` helps to locate a new adapter: it is the MAC address of the
device plugged behind it.

## Home Assistant

With `HA_DISCOVERY=true`, one device named `CPL <name>` is created per adapter,
with:

- a connectivity binary sensor;
- `Débit émis` and `Débit reçu` data rate sensors (Mbit/s), except for the
  local adapter.

A `Réseau CPL` device is also created, with three sensors whose `adapters`
attribute lists the adapters concerned:

- `Prises détectées`: number of adapters found (`detected`), with the expected
  number as `expected` attribute;
- `Prises inconnues`: number of adapters found but not listed in
  `PLC_DEVICES` (`unknown`): add them to `PLC_DEVICES` to track them;
- `Prises absentes`: number of listed adapters not found (`missing`).

The unique IDs are based on the MAC address (`plc_<MAC>_presence`,
`plc_<MAC>_tx`, `plc_<MAC>_rx`): renaming an adapter in `PLC_DEVICES` keeps its
entities. The chipset and the firmware version of each adapter are shown in the
device information.

The sensors become `unavailable` when no status has been received for 3
intervals, for instance when the local adapter does not answer or when the
container is stopped.

## Removing an adapter

The discovery messages are retained by the MQTT broker (`MQTT_OPTIONS=-r`):
when an adapter is removed from `PLC_DEVICES`, its entities remain in Home
Assistant, `unavailable`, and come back after each restart of Home Assistant
even if they are deleted there. To remove them, clear the retained messages of
the adapter, for instance from the Mosquitto container, with an account allowed
to publish (`<MAC>` is the MAC address without `:`, `<name>` the topic name of
the adapter):

    mosquitto_sub -h 127.0.0.1 -u <user> -P <password> --retained-only -W 3 -F '%t' \
      -t 'homeassistant/+/+/+/config' -t 'plc2mqtt/#' 2>/dev/null \
      | grep -E 'plc_<MAC>|plc2mqtt/<name>/' \
      | while read -r t; do mosquitto_pub -h 127.0.0.1 -u <user> -P <password> -r -n -t "$t"; done

Home Assistant deletes the entities as soon as it receives the empty discovery
messages. Renaming an adapter does not need this: its entities are kept (see
above).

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
      - PLC_INTERFACE=eth0
      - PLC_MANUFACTURER=
      # 'MAC=Name,MAC=Name', empty for the first start (see Getting started)
      - PLC_DEVICES=
      - INTERVAL=60
      - MQTT_HOST=${MQTT_HOST}
      - MQTT_USER=${MQTT_USER}
      - MQTT_PASS=${MQTT_PASS}
      - MQTT_ID=plc2mqtt
      - MQTT_TOPIC=plc2mqtt
      - MQTT_OPTIONS=-r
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