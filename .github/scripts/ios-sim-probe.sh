#!/usr/bin/env bash
set -euo pipefail

SIM_SEARCH_ROOT="${SIM_SEARCH_ROOT:-sim-build}"
PROBE_JAR="${PROBE_JAR:?PROBE_JAR fehlt}"
LAUNCHER_SRC="${LAUNCHER_SRC:?LAUNCHER_SRC fehlt}"
INFO_PLIST_SRC="${INFO_PLIST_SRC:?INFO_PLIST_SRC fehlt}"
LIBFFI_SIM_A="${LIBFFI_SIM_A:?LIBFFI_SIM_A fehlt}"
OUT_DIR="${OUT_DIR:-probe-out}"
IOS_MIN_VERSION="${IOS_MIN_VERSION:-18.2}"
MIN_OS_MAJOR="${IOS_MIN_VERSION%%.*}"
SIM_BUNDLE_ID="${SIM_BUNDLE_ID:-org.openjdk.mobile.probe}"
SIM_UDID="${SIM_UDID:-}"
LAUNCH_TIMEOUT="${LAUNCH_TIMEOUT:-300}"
PROBE_JVM_OPTS="${PROBE_JVM_OPTS:-}"
PROBE_MARKER="${PROBE_MARKER:-=== Probe beendet ===}"
PROBE_DOC_LOG="${PROBE_DOC_LOG:-Documents/probe-stdout.log}"

LIBSIM_A="$OUT_DIR/libsim.a"
APP="$OUT_DIR/Probe.app"
PROBE_LOG="$OUT_DIR/probe.log"

find_one() {
  find "$SIM_SEARCH_ROOT" -type "$1" -name "$2" 2>/dev/null | head -1 || true
}

dump_layout() {
  echo "::group::Artefakt-Inhalt" >&2
  find "$SIM_SEARCH_ROOT" -maxdepth 6 | sed -n '1,80p' >&2
  echo "::endgroup::" >&2
}

if [ ! -d "$SIM_SEARCH_ROOT" ]; then
  echo "::error::Artefakt-Verzeichnis fehlt: $SIM_SEARCH_ROOT" >&2
  exit 1
fi

JVM_A=$(find_one f libjvm.a)
LIBJAVA_A=$(find_one f libjava.a)
LIBZIP_A=$(find_one f libzip.a)
LIBNET_A=$(find_one f libnet.a)
LIBNIO_A=$(find_one f libnio.a)
LIBJIMAGE_A=$(find_one f libjimage.a)
JNI_H=$(find_one f jni.h)
MODULES_SRC=$(find_one d java.base)

MISSING=""
for pair in "libjvm.a:$JVM_A" "libjava.a:$LIBJAVA_A" "libzip.a:$LIBZIP_A" \
            "libnet.a:$LIBNET_A" "libnio.a:$LIBNIO_A" "libjimage.a:$LIBJIMAGE_A" \
            "jni.h:$JNI_H" "java.base:$MODULES_SRC"; do
  if [ -z "${pair#*:}" ]; then
    MISSING="$MISSING ${pair%%:*}"
  fi
done
if [ -n "$MISSING" ]; then
  echo "::error::im Artefakt '$SIM_SEARCH_ROOT' nicht gefunden:$MISSING" >&2
  dump_layout
  exit 1
fi

INCLUDE_DIR=$(dirname "$JNI_H")
echo "Artefakt-Wurzeln: libjvm=$JVM_A headers=$INCLUDE_DIR module=$MODULES_SRC"

for f in "$LIBFFI_SIM_A" "$PROBE_JAR" "$LAUNCHER_SRC" "$INFO_PLIST_SRC"; do
  if [ ! -f "$f" ]; then
    echo "::error::fehlende Datei: $f" >&2
    exit 1
  fi
done
command -v jq >/dev/null 2>&1 || { echo "::error::jq nicht installiert" >&2; exit 1; }

SDK_PATH=$(xcrun --sdk iphonesimulator --show-sdk-path)
SDK_VERSION=$(xcrun --sdk iphonesimulator --show-sdk-version)
SDK_MAJOR="${SDK_VERSION%%.*}"
if [ "$SDK_MAJOR" -lt "$MIN_OS_MAJOR" ]; then
  echo "::error::iPhoneSimulator.sdk $SDK_VERSION ist aelter als iOS $MIN_OS_MAJOR; der Simulator-Build von openjdk/mobile setzt mindestens iOS $MIN_OS_MAJOR voraus" >&2
  exit 1
fi
MIN_OS="$SDK_VERSION"
echo "iPhoneSimulator.sdk: $SDK_PATH ($SDK_VERSION), deployment target: $MIN_OS"

mkdir -p "$OUT_DIR"
rm -rf "$APP"
mkdir -p "$APP/lib/modules"

KEEPER_CPP="$OUT_DIR/symbol_keeper.cpp"
KEEPER_O="$OUT_DIR/symbol_keeper.o"
KEEPER_TXT="$OUT_DIR/keeper-symbols.txt"

nm -gU "$JVM_A" "$LIBJAVA_A" "$LIBZIP_A" "$LIBNET_A" "$LIBNIO_A" "$LIBJIMAGE_A" |
  awk '$2 == "T" && $3 ~ /^_(Java_|JNI_OnLoad_|JIMAGE_|JDK_)/ {print $3}' |
  sed 's/^_//' | sort -u > "$KEEPER_TXT"
if [ ! -s "$KEEPER_TXT" ]; then
  echo "::error::keine JNI- oder JDK-Symbole in den Archiven gefunden; Symbolhalter kann nicht erzeugt werden" >&2
  exit 1
fi

{
  echo '#include <stdio.h>'
  echo
  sed 's/^/extern void* /; s/$/;/' "$KEEPER_TXT"
  echo
  echo '__attribute__((used)) static void* symbol_keeper[] = {'
  sed 's/^/  (void*)\&/; s/$/,/' "$KEEPER_TXT"
  echo '};'
  echo
  echo 'extern "C" void load_functions(void) {'
  echo '  fprintf(stderr, "Symbolhalter: %zu Eintraege\n", sizeof(symbol_keeper) / sizeof(symbol_keeper[0]));'
  echo '}'
} > "$KEEPER_CPP"

xcrun --sdk iphonesimulator clang \
  -target arm64-apple-ios-simulator \
  -mios-simulator-version-min="$MIN_OS" \
  -isysroot "$SDK_PATH" \
  -O2 -c "$KEEPER_CPP" -o "$KEEPER_O"

libtool -static -no_warning_for_no_symbols -o "$LIBSIM_A" \
  "$KEEPER_O" "$JVM_A" "$LIBFFI_SIM_A" \
  "$LIBJAVA_A" "$LIBZIP_A" "$LIBNET_A" "$LIBNIO_A" "$LIBJIMAGE_A"
echo "libsim.a: $(du -h "$LIBSIM_A" | cut -f1), Symbolhalter: $(wc -l < "$KEEPER_TXT" | tr -d ' ') Eintraege"

if [ -d "$INCLUDE_DIR/ios" ]; then
  cp "$INCLUDE_DIR"/ios/*.h "$INCLUDE_DIR"/
fi
INCLUDES="-I$INCLUDE_DIR"
for d in darwin ios macosx; do
  if [ -d "$INCLUDE_DIR/$d" ]; then
    INCLUDES="$INCLUDES -I$INCLUDE_DIR/$d"
  fi
done

xcrun --sdk iphonesimulator clang \
  -target arm64-apple-ios-simulator \
  -mios-simulator-version-min="$MIN_OS" \
  -isysroot "$SDK_PATH" \
  -fobjc-arc -Wall -O1 \
  "$LAUNCHER_SRC" \
  $INCLUDES \
  "$LIBSIM_A" \
  -framework Foundation -lz -lc++ \
  -o "$APP/Probe"
file "$APP/Probe"

cp "$PROBE_JAR" "$APP/HelloWorld.jar"
sed "s/__MIN_OS_VERSION__/$MIN_OS/" "$INFO_PLIST_SRC" > "$APP/Info.plist"
plutil -lint "$APP/Info.plist"
cp -R "$MODULES_SRC" "$APP/lib/modules/java.base"
echo "Boot-Image-Kandidat der VM: <bundle>/lib/modules/java.base (java.home = <bundle>/lib)"
du -sh "$APP"

codesign --force --sign - --timestamp=none "$APP"
codesign -dvv "$APP" 2>&1 | grep -E 'Identifier|Format|TeamIdentifier' || true

if [ -n "$SIM_UDID" ]; then
  UDID="$SIM_UDID"
  RUNTIME_KEY=$(xcrun simctl list devices -j | jq -r --arg u "$UDID" \
    '[.devices | to_entries[] | select(.value | any(.udid == $u))] | .[0].key // empty')
  if [ -z "$RUNTIME_KEY" ]; then
    echo "::error::angegebenes Simulator-Geraet $UDID nicht gefunden" >&2
    exit 1
  fi
else
  CHOICE=$(xcrun simctl list devices available -j | jq -r --argjson need "$SDK_MAJOR" '
    def candidates: .devices | to_entries[]
      | select(.key | startswith("com.apple.CoreSimulator.SimRuntime.iOS-"))
      | ((.key | split("-"))[1] | tonumber) as $maj
      | .value[]
      | select(.isAvailable and (.name | startswith("iPhone")))
      | [$maj, .udid];
    [candidates] | map(select(.[0] >= $need)) | sort_by(.[0]) | last | @tsv')
  if [ -z "$CHOICE" ] || [ "$CHOICE" = "null" ]; then
    echo "::error::kein iOS-Simulator mit Runtime >= $SDK_MAJOR gefunden" >&2
    xcrun simctl list runtimes >&2
    xcrun simctl list devices available >&2
    exit 1
  fi
  IFS=$'\t' read -r RUNTIME_MAJOR UDID <<<"$CHOICE"
  RUNTIME_KEY="iOS-$RUNTIME_MAJOR"
fi
echo "Simulator: udid=$UDID runtime=$RUNTIME_KEY"

xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b
xcrun simctl install "$UDID" "$APP"
xcrun simctl get_app_container "$UDID" "$SIM_BUNDLE_ID" bundle

TIMEOUT_CMD=""
if command -v gtimeout >/dev/null 2>&1; then
  TIMEOUT_CMD="gtimeout $LAUNCH_TIMEOUT"
elif command -v timeout >/dev/null 2>&1; then
  TIMEOUT_CMD="timeout $LAUNCH_TIMEOUT"
else
  echo "::warning::kein timeout-Programm gefunden, Start laeuft ohne Zeitlimit" >&2
fi

if [ -n "$PROBE_JVM_OPTS" ]; then
  export SIMCTL_CHILD_PROBE_JVM_OPTS="$PROBE_JVM_OPTS"
  echo "VM-Optionen der Sonde: $PROBE_JVM_OPTS"
fi

DATA_DIR=$(xcrun simctl get_app_container "$UDID" "$SIM_BUNDLE_ID" data 2>/dev/null || true)

dump_diagnostics() {
  local udid="${UDID:-booted}"
  set +e
  echo "::group::Simulator-Log (Prozess Probe)"
  xcrun simctl spawn "$udid" log show --style compact --last 10m \
    --predicate 'process == "Probe" or processImagePath CONTAINS "Probe"' 2>&1 | tail -n 200
  echo "::endgroup::"
  echo "::group::Crash-Reports auf dem Runner"
  ls -1t "$HOME/Library/Logs/DiagnosticReports" 2>/dev/null | sed -n '1,15p'
  for f in "$HOME"/Library/Logs/DiagnosticReports/Probe-*.ips; do
    [ -e "$f" ] || continue
    echo "--- $f"
    sed -n '1,80p' "$f"
  done
  echo "::endgroup::"
  if [ -n "$DATA_DIR" ] && [ -d "$DATA_DIR" ]; then
    echo "::group::Documents der Sonde"
    ls -l "$DATA_DIR/Documents" 2>/dev/null
    echo "::endgroup::"
    cp "$DATA_DIR"/Documents/hs_err_pid*.log "$OUT_DIR"/ 2>/dev/null
    echo "::group::Crash-Reports und hs_err im Container"
    find "$DATA_DIR/Library/Logs" -maxdepth 3 -type f 2>/dev/null | sed -n '1,20p'
    find "$DATA_DIR" -maxdepth 3 -name 'hs_err_pid*.log' 2>/dev/null | while IFS= read -r f; do
      echo "--- $f"
      sed -n '1,80p' "$f"
    done
    echo "::endgroup::"
  fi
}

set -E
trap 'echo "::error::Sonden-Skript vor dem Erfolgs-Marker abgebrochen" >&2; dump_diagnostics' ERR

echo "Start der Sonde auf dem Simulator (stdout landet im Log)"
set +e
$TIMEOUT_CMD xcrun simctl launch --console-pty --terminate-running-process "$UDID" "$SIM_BUNDLE_ID" \
  2>&1 | tee "$PROBE_LOG"
LAUNCH_RC=${PIPESTATUS[0]}
set -e
echo "simctl launch exit-code: $LAUNCH_RC"

DATA_DIR=$(xcrun simctl get_app_container "$UDID" "$SIM_BUNDLE_ID" data 2>/dev/null || true)
echo "Daten-Container: ${DATA_DIR:-unbekannt}"

MARKER_SOURCE="$PROBE_LOG"
if [ -n "$DATA_DIR" ]; then
  if [ -f "$DATA_DIR/$PROBE_DOC_LOG" ]; then
    echo "::group::Sonden-Stdout aus dem Documents-Ordner"
    cat "$DATA_DIR/$PROBE_DOC_LOG"
    echo "::endgroup::"
    cp "$DATA_DIR/$PROBE_DOC_LOG" "$PROBE_LOG.stdout"
    MARKER_SOURCE="$DATA_DIR/$PROBE_DOC_LOG"
  else
    echo "::warning::keine $PROBE_DOC_LOG im Container: die Sonde hat die stdout-Umleitung nicht erreicht" >&2
  fi
fi

if grep -qF -- "$PROBE_MARKER" "$MARKER_SOURCE" 2>/dev/null; then
  echo "Sonde beendet: Erfolgs-Marker '$PROBE_MARKER' gefunden ($MARKER_SOURCE)"
  exit 0
fi

echo "::error::Sonde lief nicht durch: Erfolgs-Marker '$PROBE_MARKER' fehlt in $MARKER_SOURCE (launch exit=$LAUNCH_RC)"
dump_diagnostics
exit 1
