#!/usr/bin/env bash
# Configure one Meshtastic node for the crew (Phase 0 settings from plan.md), then verify.
#
#   tools/configure-node.sh --port /dev/cu.usbmodem101 --crew-file INVITE --layout crew-only \
#       --ble-pin-file PINFILE [--owner FSTA --short FSTA] [--check-only]
#   tools/configure-node.sh redact-info < raw-info.txt > safe-info.txt
#
# Idempotent: it reads the node first and writes nothing when everything already matches.
# The node never receives the crew key: the channel PSK and name come from
# `meshctl channel-psk` / `meshctl channel-name` (spec section 2). A file holding a raw
# 64-hex crew key instead of an invite link uses the Python reference for the same value.
# Expected to change once the crew PSK design and the Phase 0 spike results settle.
#
# Layouts (see docs/hardware.md). lora.channel_num is always pinned to the US LongFast slot so we
# share a frequency with public nodes and relay each other's packets.
#   crew-only  the only layout the app supports: index 0 = crew channel (derived PSK, position
#              precision 32), nothing else; nothing the node sends on its own is readable by strangers
#   secondary  test only, not supported by the app: index 0 = public default LongFast (PSK AQ==,
#              position precision 0), index 1 = crew channel (derived PSK, position precision 32)
#   primary    test only, not supported by the app: index 0 = crew channel (precision 32),
#              index 1 = public "LongFast" (AQ==, precision 0); direct packets on channel 0 are
#              re-routed by the firmware (step 5)
#
# US region only. Transmit power stays at the firmware default. Secrets (PSK, PIN) are passed
# to the meshtastic CLI as arguments (visible in `ps` while it runs) and never printed.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENV="${MESHTASTIC_VENV:-$HOME/.venvs/meshtastic}"
MESHTASTIC="$VENV/bin/meshtastic"
PY="$VENV/bin/python"
REF_PY="$ROOT/tools/ref_python/.venv/bin/python"
MESHCTL="${MESHCTL:-}"

# US LongFast: djb2("LongFast") % 104 slots + 1 = 20 (906.875 MHz), per RadioInterface.cpp v2.7.26.
US_LONGFAST_SLOT=20
BROADCAST_SECS=600
SMART_MIN_DISTANCE_M=25
GPS_UPDATE_SECS=120
# Battery and device metrics on channel 0, which is the crew channel in layout crew-only.
DEVICE_TELEMETRY_SECS=1800

die() { echo "configure-node: $*" >&2; exit 1; }

redact_info() {
    # Makes `meshtastic --info` output safe to commit. Secrets: channel PSKs other than the public
    # default, the BLE PIN, the node private key, admin keys, channel URLs (they embed PSKs).
    # Privacy: other people's nodes are dropped (only a count stays), every coordinate is blanked,
    # and public keys are shortened so the secret scanner has nothing to flag.
    "$PY" -c '
import json, re, sys
t = sys.stdin.read()
m = re.search(r"\"myNodeNum\":\s*(\d+)", t)
me = m.group(1) if m else None
start = t.find("Nodes in mesh: ")
if start >= 0:
    body = start + len("Nodes in mesh: ")
    nodes, end = json.JSONDecoder().raw_decode(t, body)
    mine = {k: v for k, v in nodes.items() if str(v.get("num")) == me}
    others = len(nodes) - len(mine)
    t = t[:body] + json.dumps(mine, indent=2) + "\n(%d other nodes heard, removed for privacy)" % others + t[end:]
def keep_len(m):
    v = m.group(2)
    return m.group(1) + ("\"\"" if v in ("\"\"", "") else "\"<redacted %d chars>\"" % len(v.strip("\"")))
t = re.sub(r"(\"(?:privateKey|private_key)\"\s*:\s*)(\"[^\"]*\")", keep_len, t)
t = re.sub(r"(\"(?:publicKey|public_key)\"\s*:\s*)(\"[^\"]*\")", lambda m: m.group(1) + ("\"\"" if m.group(2) == "\"\"" else "\"<public key, %d chars>\"" % len(m.group(2).strip("\""))), t)
t = re.sub(r"(\"(?:fixedPin|fixed_pin)\"\s*:\s*)(\d+)", lambda m: m.group(1) + "\"<redacted pin>\"", t)
t = re.sub(r"(\"adminKey\"\s*:\s*\[)([^\]]*)(\])", lambda m: m.group(1) + ("" if not m.group(2).strip() else "\"<redacted>\"") + m.group(3), t)
t = re.sub(r"(\"psk\"\s*:\s*)(\"[^\"]*\")", lambda m: m.group(0) if m.group(2) in ("\"AQ==\"", "\"\"") else m.group(1) + "\"<redacted psk>\"", t)
t = re.sub(r"(\"(?:latitudeI|longitudeI|latitude|longitude|altitude|fixedLat|fixedLon)\"\s*:\s*)(-?[0-9.eE+-]+)", lambda m: m.group(1) + "\"<redacted>\"", t)
t = re.sub(r"(https?://meshtastic\.org/e/)\S*", r"\1<redacted channel URL>", t)
sys.stdout.write(t)
'
}

if [ "${1:-}" = "redact-info" ]; then
    [ -x "$PY" ] || die "meshtastic venv not found at $VENV"
    redact_info
    exit 0
fi

PORT="" CREW_FILE="" LAYOUT="" OWNER="" SHORT="" PIN_FILE="" CHECK_ONLY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --port) PORT="$2"; shift 2 ;;
        --crew-file) CREW_FILE="$2"; shift 2 ;;
        --layout) LAYOUT="$2"; shift 2 ;;
        --owner) OWNER="$2"; shift 2 ;;
        --short) SHORT="$2"; shift 2 ;;
        --ble-pin-file) PIN_FILE="$2"; shift 2 ;;
        --check-only) CHECK_ONLY=1; shift ;;
        -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[ -n "$PORT" ] || die "--port is required"
[ -n "$CREW_FILE" ] || die "--crew-file is required (path, or - for stdin)"
case "$LAYOUT" in crew-only|secondary|primary) ;; *) die "--layout must be crew-only, secondary or primary" ;; esac
[ -x "$MESHTASTIC" ] || die "meshtastic CLI not found at $MESHTASTIC (set MESHTASTIC_VENV)"
[ -e "$PORT" ] || die "no such port: $PORT"

# Read the crew file once (it may be stdin).
if [ "$CREW_FILE" = "-" ]; then CREW="$(cat)"; else CREW="$(cat "$CREW_FILE")"; fi
CREW="$(printf '%s' "$CREW" | tr -d '[:space:]')"

if [[ "$CREW" =~ ^[0-9A-Fa-f]{64}$ ]]; then
    [ -x "$REF_PY" ] || die "Python reference venv not found at $REF_PY"
    derive() {
        PYTHONPATH="$ROOT/tools/ref_python" "$REF_PY" -c '
import base64, sys
from festy_mesh.crew import CrewKey
k = CrewKey(bytes.fromhex(sys.stdin.read().strip()))
print("base64:" + base64.b64encode(k.channel_psk).decode() if sys.argv[1] == "psk" else k.channel_name)
' "$1" <<<"$CREW"
    }
    PSK="$(derive psk)"; NAME="$(derive name)"
elif [[ "$CREW" == festymesh://* ]]; then
    if [ -z "$MESHCTL" ]; then
        MESHCTL="$ROOT/.build-hw/debug/meshctl"
        [ -x "$MESHCTL" ] || swift build --product meshctl --scratch-path "$ROOT/.build-hw" >&2
    fi
    [ -x "$MESHCTL" ] || die "meshctl not found at $MESHCTL"
    PSK="$("$MESHCTL" channel-psk --crew-file - <<<"$CREW")"
    NAME="$("$MESHCTL" channel-name --crew-file - <<<"$CREW")"
else
    die "crew file must hold a festymesh:// invite or a 64-hex crew key"
fi
unset CREW
[[ "$PSK" == base64:* ]] || die "unexpected channel-psk output"
[[ "$NAME" =~ ^fm[0-9a-f]{8}$ ]] || die "unexpected channel name"

# Same rule as NodeConfig: the firmware stores the PIN as a number and shows it with std::to_string,
# so a leading zero would pair as five digits; 123456 is the firmware default.
[ -n "$PIN_FILE" ] || die "--ble-pin-file is required (6 digits, 100000 to 999999, not 123456)"
PIN="$(tr -d '[:space:]' < "$PIN_FILE")"
[[ "$PIN" =~ ^[1-9][0-9]{5}$ ]] || die "BLE PIN must be 6 digits from 100000 to 999999"
[ "$PIN" != "123456" ] || die "BLE PIN must not be the firmware default 123456"

# PUBLIC_INDEX -1 means the node has no public channel.
case "$LAYOUT" in
    crew-only) CREW_INDEX=0 PUBLIC_INDEX=-1 ;;
    secondary) CREW_INDEX=1 PUBLIC_INDEX=0 ;;
    primary) CREW_INDEX=0 PUBLIC_INDEX=1 ;;
esac

# Compares the node with the wanted state over the API. Prints one line per setting (no secrets)
# and exits 0 only if everything matches.
verify() {
    WANT_PSK="$PSK" WANT_PIN="$PIN" "$PY" - "$PORT" "$NAME" "$CREW_INDEX" "$PUBLIC_INDEX" "$US_LONGFAST_SLOT" \
        "$BROADCAST_SECS" "$SMART_MIN_DISTANCE_M" "$GPS_UPDATE_SECS" "$DEVICE_TELEMETRY_SECS" "$OWNER" "$SHORT" <<'PYEOF'
import base64, os, sys
import meshtastic.serial_interface
from meshtastic.protobuf import channel_pb2, config_pb2

port, name, crew_i, pub_i, slot, bsecs, dist, gps_secs, tele_secs, owner, short = sys.argv[1:12]
crew_i, pub_i, slot, bsecs, dist, gps_secs, tele_secs = map(int, (crew_i, pub_i, slot, bsecs, dist, gps_secs, tele_secs))
want_psk = base64.b64decode(os.environ["WANT_PSK"][len("base64:"):])
want_pin = os.environ.get("WANT_PIN", "")

iface = meshtastic.serial_interface.SerialInterface(devPath=port, noNodes=False)
try:
    node = iface.localNode
    lc, mc = node.localConfig, node.moduleConfig
    me = iface.getMyNodeInfo() or {}
    user = me.get("user", {})
    Role = config_pb2.Config.DeviceConfig.Role
    Rebroadcast = config_pb2.Config.DeviceConfig.RebroadcastMode
    Region = config_pb2.Config.LoRaConfig.RegionCode
    Preset = config_pb2.Config.LoRaConfig.ModemPreset
    GpsMode = config_pb2.Config.PositionConfig.GpsMode
    BtMode = config_pb2.Config.BluetoothConfig.PairingMode

    def ch(i):
        return node.channels[i] if node.channels and i < len(node.channels) else None

    crew = ch(crew_i)
    pub = ch(pub_i) if pub_i >= 0 else None
    last_used = max(crew_i, pub_i)
    want_crew_role = channel_pb2.Channel.Role.PRIMARY if crew_i == 0 else channel_pb2.Channel.Role.SECONDARY
    want_pub_role = channel_pb2.Channel.Role.PRIMARY if pub_i == 0 else channel_pb2.Channel.Role.SECONDARY
    extra = [c.index for c in (node.channels or []) if c.index > last_used and c.role != channel_pb2.Channel.Role.DISABLED]

    checks = [
        ("device.role", Role.Name(lc.device.role), "CLIENT"),
        ("device.rebroadcast_mode", Rebroadcast.Name(lc.device.rebroadcast_mode), "ALL"),
        ("lora.region", Region.Name(lc.lora.region), "US"),
        ("lora.use_preset", lc.lora.use_preset, True),
        ("lora.modem_preset", Preset.Name(lc.lora.modem_preset), "LONG_FAST"),
        ("lora.hop_limit", lc.lora.hop_limit, 3),
        ("lora.channel_num", lc.lora.channel_num, slot),
        ("lora.tx_power (firmware default, not set by us)", lc.lora.tx_power, lc.lora.tx_power),
        ("position.gps_mode", GpsMode.Name(lc.position.gps_mode), "ENABLED"),
        ("position.position_broadcast_secs", lc.position.position_broadcast_secs, bsecs),
        ("position.position_broadcast_smart_enabled", lc.position.position_broadcast_smart_enabled, True),
        ("position.broadcast_smart_minimum_distance", lc.position.broadcast_smart_minimum_distance, dist),
        ("position.gps_update_interval", lc.position.gps_update_interval, gps_secs),
        ("telemetry.environment_measurement_enabled", mc.telemetry.environment_measurement_enabled, False),
        ("telemetry.environment_screen_enabled", mc.telemetry.environment_screen_enabled, False),
        ("telemetry.device_telemetry_enabled", mc.telemetry.device_telemetry_enabled, True),
        ("telemetry.device_update_interval", mc.telemetry.device_update_interval, tele_secs),
        ("bluetooth.enabled", lc.bluetooth.enabled, True),
        ("bluetooth.mode", BtMode.Name(lc.bluetooth.mode), "FIXED_PIN"),
        ("bluetooth.fixed_pin matches PIN file", str(lc.bluetooth.fixed_pin) == want_pin, True),
        (f"channel {crew_i} (crew) role", channel_pb2.Channel.Role.Name(crew.role) if crew else None, channel_pb2.Channel.Role.Name(want_crew_role)),
        (f"channel {crew_i} (crew) name", crew.settings.name if crew else None, name),
        (f"channel {crew_i} (crew) psk is the derived channel PSK", crew is not None and crew.settings.psk == want_psk, True),
        (f"channel {crew_i} (crew) position_precision", crew.settings.module_settings.position_precision if crew else None, 32),
    ]
    if pub_i >= 0:
        checks += [
            (f"channel {pub_i} (public) role", channel_pb2.Channel.Role.Name(pub.role) if pub else None, channel_pb2.Channel.Role.Name(want_pub_role)),
            (f"channel {pub_i} (public) name", pub.settings.name if pub else None, "" if pub_i == 0 else "LongFast"),
            (f"channel {pub_i} (public) psk is the public default AQ==", pub is not None and pub.settings.psk == b"\x01", True),
            (f"channel {pub_i} (public) position_precision", pub.settings.module_settings.position_precision if pub else None, 0),
        ]
    checks.append((f"channels above index {last_used} enabled", extra, []))
    if owner:
        checks.append(("owner long name", user.get("longName"), owner))
    if short:
        checks.append(("owner short name", user.get("shortName"), short))
    bad = 0
    print(f"node {user.get('id')} ({user.get('longName')}/{user.get('shortName')}) firmware "
          f"{(iface.metadata.firmware_version if iface.metadata else '?')}")
    for label, got, want in checks:
        ok = got == want
        bad += not ok
        print(f"  {'ok  ' if ok else 'DIFF'} {label}: {got!r}" + ("" if ok else f" (want {want!r})"))
    sys.exit(1 if bad else 0)
finally:
    iface.close()
PYEOF
}

wait_for_node() {
    # A config commit reboots the node a few seconds later; probing too early talks to the old
    # session and the next write then fails mid-reboot. Wait for the port to drop (up to 20 s;
    # channel writes may not reboot), then until the API answers again.
    for _ in $(seq 1 40); do [ -e "$PORT" ] || break; sleep 0.5; done
    for _ in $(seq 1 30); do
        if [ -e "$PORT" ] && "$MESHTASTIC" --port "$PORT" --timeout 10 --info >/dev/null 2>&1; then return 0; fi
        sleep 2
    done
    die "node did not come back on $PORT"
}

cli() {
    # $1 names the step for the error message; output is dropped because it can echo secrets.
    local step="$1"; shift
    "$MESHTASTIC" --port "$PORT" --timeout 30 "$@" >/dev/null 2>&1 || die "meshtastic failed while writing $step"
}

echo "configure-node: $PORT, layout $LAYOUT, crew channel $NAME at index $CREW_INDEX"
if verify; then echo "configure-node: already configured, nothing written"; exit 0; fi
if [ "$CHECK_ONLY" = "1" ]; then exit 1; fi

# Channels go first: at boot the firmware raises position_broadcast_secs to at least 3600 and saves
# it when the first channel with a non-zero position precision is the public default channel
# (NodeDB.cpp, v2.7.26), so the 600 s interval only survives once the crew channel carries positions.
echo "configure-node: writing channels (layout $LAYOUT)"
case "$LAYOUT" in
    crew-only)
        cli "channel 0 (crew)" --ch-index 0 --ch-set name "$NAME" --ch-set psk "$PSK" \
            --ch-set module_settings.position_precision 32 ;;
    secondary)
        cli "channel 0 (public)" --ch-index 0 --ch-set name "" --ch-set psk default \
            --ch-set module_settings.position_precision 0
        cli "channel 1 (crew)" --ch-index 1 --ch-set name "$NAME" --ch-set psk "$PSK" \
            --ch-set module_settings.position_precision 32 ;;
    primary)
        cli "channel 0 (crew)" --ch-index 0 --ch-set name "$NAME" --ch-set psk "$PSK" \
            --ch-set module_settings.position_precision 32
        cli "channel 1 (public)" --ch-index 1 --ch-set name LongFast --ch-set psk default \
            --ch-set module_settings.position_precision 0 ;;
esac
wait_for_node

# Any channel past the layout's last one is removed. --ch-del shifts later channels up, so delete
# from the highest index down.
LAST_USED=$(( CREW_INDEX > PUBLIC_INDEX ? CREW_INDEX : PUBLIC_INDEX ))
extra="$("$PY" - "$PORT" "$LAST_USED" <<'PYEOF'
import sys
import meshtastic.serial_interface
from meshtastic.protobuf import channel_pb2
iface = meshtastic.serial_interface.SerialInterface(devPath=sys.argv[1], noNodes=True)
try:
    print(" ".join(str(c.index) for c in reversed(iface.localNode.channels or [])
                   if c.index > int(sys.argv[2]) and c.role != channel_pb2.Channel.Role.DISABLED))
finally:
    iface.close()
PYEOF
)"
for i in $extra; do
    echo "configure-node: removing channel $i"
    cli "removal of channel $i" --ch-index "$i" --ch-del
    wait_for_node
done

echo "configure-node: writing device, lora, position, telemetry and bluetooth config (one transaction)"
set_args=(
    --set device.role CLIENT --set device.rebroadcast_mode ALL
    --set lora.region US --set lora.use_preset true --set lora.modem_preset LONG_FAST
    --set lora.hop_limit 3 --set lora.channel_num "$US_LONGFAST_SLOT"
    --set position.gps_mode ENABLED --set position.gps_update_interval "$GPS_UPDATE_SECS"
    --set position.position_broadcast_secs "$BROADCAST_SECS"
    --set position.position_broadcast_smart_enabled true
    --set position.broadcast_smart_minimum_distance "$SMART_MIN_DISTANCE_M"
    --set telemetry.environment_measurement_enabled false --set telemetry.environment_screen_enabled false
    --set telemetry.device_telemetry_enabled true --set telemetry.device_update_interval "$DEVICE_TELEMETRY_SECS"
    --set bluetooth.enabled true --set bluetooth.mode FIXED_PIN --set bluetooth.fixed_pin "$PIN"
)
cli "config transaction" "${set_args[@]}"
wait_for_node

if [ -n "$OWNER" ] || [ -n "$SHORT" ]; then
    owner_args=()
    if [ -n "$OWNER" ]; then owner_args+=(--set-owner "$OWNER"); fi
    if [ -n "$SHORT" ]; then owner_args+=(--set-owner-short "$SHORT"); fi
    cli "owner" "${owner_args[@]}"
    wait_for_node
fi

echo "configure-node: verifying"
if verify; then echo "configure-node: done"; else die "verification failed (see DIFF lines)"; fi
