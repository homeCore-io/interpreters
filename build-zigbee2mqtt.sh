#!/usr/bin/env bash
# build-zigbee2mqtt.sh: package one Zigbee2MQTT release as a homeCore engine.
#
#   build-zigbee2mqtt.sh --version 2.14.4 [--arch x86_64] [--out dist]
#
# An engine is a program a plugin starts beside itself on its runtime; this one
# is what the Zigbee plugin runs when homeCore runs Zigbee2MQTT itself. Takes
# the `zigbee2mqtt` package from npm (built: it ships dist/), installs what it
# depends on without running any package's install script, keeps the serial
# port addon's prebuilt binary for this CPU only, proves the result starts,
# and writes
#
#   <out>/zigbee2mqtt-<version>-linux-<arch>.tar.zst   one top directory, zigbee2mqtt/
#   <out>/zigbee2mqtt-<version>-linux-<arch>.meta      version, abi (the series), arch, upstream, sha256, size
#
# The plugin runs zigbee2mqtt/index.js on the Node its own package names, so
# build with a Node of that major. Nothing in the archive depends on where it
# is unpacked.
set -euo pipefail
VERSION=""
ARCH="x86_64"
OUT="dist"
die() { echo "build-zigbee2mqtt: $*" >&2; exit 1; }
note() { echo "build-zigbee2mqtt: $*"; }
while [ $# -gt 0 ]; do
    case "$1" in
        --version)  VERSION="${2:?}"; shift 2 ;;
        --arch)     ARCH="${2:?}"; shift 2 ;;
        --out)      OUT="${2:?}"; shift 2 ;;
        -h|--help)  sed -n '2,19p' "$0"; exit 0 ;;
        *) die "unknown argument $1" ;;
    esac
done
[ -n "$VERSION" ] || die "--version is required, e.g. 2.14.4"
[[ "$VERSION" =~ ^([0-9]+)\.[0-9]+\.[0-9]+$ ]] || die "--version must be a release like 2.14.4, not $VERSION"
SERIES="${BASH_REMATCH[1]}"
case "$ARCH" in
    x86_64)  PREBUILT=linux-x64 ;;
    aarch64) PREBUILT=linux-arm64 ;;
    *) die "--arch must be x86_64 or aarch64" ;;
esac
for tool in node npm tar zstd sha256sum; do
    command -v "$tool" >/dev/null || die "$tool is required"
done

mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
Z="$WORK/root/zigbee2mqtt"
mkdir -p "$Z"

# npm checks the tarball against the registry's integrity hash as it packs.
note "fetching zigbee2mqtt@$VERSION from npm"
( cd "$WORK" && npm pack "zigbee2mqtt@$VERSION" --silent >/dev/null ) || die "npm has no zigbee2mqtt@$VERSION"
tar -xzf "$WORK/zigbee2mqtt-$VERSION.tgz" -C "$Z" --strip-components=1
[ -f "$Z/index.js" ] || die "the package has no index.js"
# Without its build hash Zigbee2MQTT compiles itself at first start, which
# needs TypeScript and a writable program folder: neither is in a runtime.
[ -f "$Z/dist/.hash" ] || die "the package carries no built dist/ (dist/.hash is missing)"

# No install scripts: nothing downloaded runs here, and the one native addon
# (the serial port's) ships its binaries prebuilt.
note "installing its dependencies (no install scripts)"
( cd "$Z" && npm install --omit=dev --ignore-scripts --no-audit --no-fund --loglevel=error >/dev/null ) \
    || die "npm could not install zigbee2mqtt@$VERSION's dependencies"

# Keep this CPU's prebuilt binaries; a native addon without one cannot load.
kept=0
while IFS= read -r dir; do
    for p in "$dir"/*; do
        [ "$(basename "$p")" = "$PREBUILT" ] && { kept=$((kept + 1)); continue; }
        rm -rf "$p"
    done
done < <(find "$Z/node_modules" -type d -name prebuilds)
natives="$(find "$Z" -name '*.node' | wc -l)"
[ "$kept" -ge 1 ] && [ "$natives" -ge 1 ] || die "no prebuilt native addon for $PREBUILT was found; the serial port addon's layout has changed"
# An addon with no prebuilt binary stays unbuilt: nothing is compiled here.
# unix-dgram (syslog to a unix socket, optional to winston-syslog) is the one
# known; Zigbee2MQTT runs without it. The start check below catches one that
# matters.
unbuilt="$(find "$Z/node_modules" -name binding.gyp -not -path '*/@serialport/bindings-cpp/*' -printf '%h\n' | xargs -r -n1 basename | sort -u | tr '\n' ' ')"
[ -z "$unbuilt" ] || note "left unbuilt (optional native addons): $unbuilt"
note "kept $natives prebuilt addon file(s) for $PREBUILT"

# Prove it starts on this CPU: with no adapter to reach it must load every
# module, read its settings from the environment, try the adapter, say so and
# exit. That is as far as a build machine can take it.
if [ "$(uname -m)" = "$ARCH" ]; then
    note "checking that it starts"
    data="$WORK/data"; mkdir -p "$data"
    printf 'mqtt:\n  server: mqtt://127.0.0.1:1\nserial:\n  port: tcp://127.0.0.1:1\n  adapter: ember\nadvanced:\n  log_output:\n    - console\n' > "$data/configuration.yaml"
    set +e
    log="$(cd "$Z" && ZIGBEE2MQTT_DATA="$data" Z2M_ONBOARD_NO_SERVER=1 Z2M_ONBOARD_NO_FAILURE_PAGE=1 \
        ZIGBEE2MQTT_CONFIG_FRONTEND_PORT=1 timeout 120 node index.js 2>&1)"
    code=$?
    set -e
    echo "$log" | grep -q "Starting Zigbee2MQTT version $VERSION" || { echo "$log" | tail -30; die "it did not start as version $VERSION"; }
    echo "$log" | grep -q "Failed to start zigbee-herdsman" || { echo "$log" | tail -30; die "it did not get as far as trying the adapter"; }
    [ "$code" -ne 0 ] && [ "$code" -ne 124 ] || { echo "$log" | tail -30; die "with no adapter it should exit with an error, not code $code"; }
    node -e 'require(process.argv[1] + "/node_modules/@serialport/bindings-cpp")' "$Z" || die "the serial port addon does not load"
    note "it starts, loads its serial port addon, and stops cleanly without an adapter"
else
    note "not checked: this machine is $(uname -m), the build is for $ARCH"
fi

FILE="zigbee2mqtt-${VERSION}-linux-${ARCH}.tar.zst"
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='2000-01-01 00:00Z' \
    -C "$WORK/root" -cf - zigbee2mqtt | zstd -19 -T0 -q -f -o "$OUT/$FILE"
sha256="$(sha256sum "$OUT/$FILE" | cut -d' ' -f1)"
size="$(stat -c %s "$OUT/$FILE")"
{
    echo "version=$VERSION"
    echo "abi=$SERIES"
    echo "arch=$ARCH"
    echo "upstream=$VERSION"
    echo "file=$FILE"
    echo "sha256=$sha256"
    echo "size=$size"
} > "$OUT/zigbee2mqtt-${VERSION}-linux-${ARCH}.meta"
note "wrote $OUT/$FILE ($(( size / 1024 / 1024 )) MB, sha256 $sha256)"
