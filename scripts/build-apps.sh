#!/bin/bash
# Builds SyncCast.app and "SyncCast Satellite.app" into build/ with SwiftPM (no Xcode needed) and
# signs them with the stable dev identity (scripts/setup-signing.sh), so macOS privacy grants
# (system-audio recording, microphone, local network) survive rebuilds.
#
#   scripts/build-apps.sh [--debug | --release] [--synccast-only | --satellite-only] [--out DIR] [--run]
#   scripts/build-apps.sh --promote DIR
#
#   --debug           debug configuration (default)
#   --release         optimized configuration
#   --synccast-only   build and sign only SyncCast.app (leave the Satellite bundle alone)
#   --satellite-only  build and sign only "SyncCast Satellite.app"
#   --out DIR         put the bundles in DIR instead of build/ (e.g. build/next while the apps in
#                     build/ are running: same bundle ids and signature, so the same privacy grants)
#   --run             gracefully quit a running SyncCast, then open the new build
#   --promote DIR     copy the bundles staged in DIR into build/ (refuses while an app runs from build/)
#
# The two apps are built and bundled independently: a failing build of one does not stop the
# other. The summary says which succeeded; the exit status is non-zero if any selected app failed.
#
# Re-running is cheap: SwiftPM builds incrementally, icons are regenerated only when
# Resources/Icons/make-icons.swift changes, and bundles are re-signed only when their inputs change.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG=debug
RUN=0
WANT_SENDER=1
WANT_SATELLITE=1
OUT="$ROOT/build"
PROMOTE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --debug) CONFIG=debug ;;
        --release) CONFIG=release ;;
        --run) RUN=1 ;;
        --synccast-only) WANT_SATELLITE=0 ;;
        --satellite-only) WANT_SENDER=0 ;;
        --out) shift; [ $# -gt 0 ] || { echo "--out needs a directory" >&2; exit 2; }
               case "$1" in /*) OUT="$1" ;; *) OUT="$ROOT/$1" ;; esac ;;
        --promote) shift; [ $# -gt 0 ] || { echo "--promote needs a directory" >&2; exit 2; }
               case "$1" in /*) PROMOTE="$1" ;; *) PROMOTE="$ROOT/$1" ;; esac ;;
        -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
    esac
    shift
done

# ---- Promote staged bundles into build/ --------------------------------------------------------
if [ -n "$PROMOTE" ]; then
    DEST="$ROOT/build"
    status=0
    for name in "SyncCast" "SyncCast Satellite"; do
        src="$PROMOTE/$name.app"
        [ -d "$src" ] || continue
        exe="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$src/Contents/Info.plist")"
        if pgrep -f "$DEST/$name.app/Contents/MacOS/$exe" >/dev/null; then
            echo "    $name.app is running from build/ — quit it first; nothing copied" >&2
            status=1; continue
        fi
        codesign --verify "$src" || { echo "    $src does not verify; nothing copied" >&2; status=1; continue; }
        rm -rf "$DEST/$name.app"
        ditto "$src" "$DEST/$name.app"
        codesign --verify "$DEST/$name.app" && echo "    $name.app promoted from $PROMOTE"
    done
    exit $status
fi

if [ "$RUN" = 1 ] && [ "$OUT" != "$ROOT/build" ]; then
    echo "--run only applies to build/ (it quits the SyncCast running from there)" >&2; exit 2
fi

SCRATCH="$ROOT/.build-app"
STAMPS="$OUT/.stamps"
# Icons are shared by every output directory (generated once).
ICONS="$ROOT/build/.icons"
KEYCHAIN="$HOME/Library/Keychains/synccast-dev.keychain-db"
IDENTITY="SyncCast Dev Signing"

step() { printf '\033[1m==> %s\033[0m\n' "$*"; }
loud() { printf '\033[1;31m%s\033[0m\n' "$*" >&2; }

cd "$ROOT" || exit 1
mkdir -p "$OUT" "$STAMPS" || exit 1

# Per-app outcome: skipped | build failed | bundle failed | ok
SENDER_RESULT=skipped
SATELLITE_RESULT=skipped

# ---- Compile (each app on its own) -----------------------------------------------------------
if [ "$WANT_SENDER" = 1 ]; then
    step "swift build SyncCast ($CONFIG)"
    if swift build --scratch-path "$SCRATCH" -c "$CONFIG" --product SyncCast; then SENDER_RESULT=built
    else SENDER_RESULT="build failed"; loud "SyncCast did not build"; fi
fi
if [ "$WANT_SATELLITE" = 1 ]; then
    step "swift build SyncCastSatellite ($CONFIG)"
    if swift build --scratch-path "$SCRATCH" -c "$CONFIG" --product SyncCastSatellite; then SATELLITE_RESULT=built
    else SATELLITE_RESULT="build failed"; loud "SyncCast Satellite did not build"; fi
fi
BIN="$(swift build --scratch-path "$SCRATCH" -c "$CONFIG" --show-bin-path)" || exit 1

# ---- Icons -----------------------------------------------------------------------------------
GENERATOR="$ROOT/Resources/Icons/make-icons.swift"
if [ ! -f "$ICONS/SyncCast.icns" ] || [ ! -f "$ICONS/Satellite.icns" ] || [ "$GENERATOR" -nt "$ICONS/SyncCast.icns" ]; then
    step "Generating icons"
    ( set -e
      mkdir -p "$ICONS"
      swiftc -O "$GENERATOR" -o "$ICONS/make-icons"
      "$ICONS/make-icons" "$ICONS" >/dev/null
      iconutil -c icns "$ICONS/SyncCast.iconset" -o "$ICONS/SyncCast.icns"
      iconutil -c icns "$ICONS/Satellite.iconset" -o "$ICONS/Satellite.icns" ) || { loud "icon generation failed"; exit 1; }
fi

# ---- Signing identity ------------------------------------------------------------------------
SIGN_ARGS=()
if "$ROOT/scripts/setup-signing.sh" >/dev/null 2>&1 \
    && security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -q "$IDENTITY"; then
    SIGN_ARGS=(-s "$IDENTITY" --keychain "$KEYCHAIN")
    SIGN_LABEL="$IDENTITY"
else
    loud "############################################################################"
    loud "#  WARNING: signing identity '$IDENTITY' is unavailable."
    loud "#  Falling back to AD-HOC signing. macOS will treat every rebuild as a new"
    loud "#  app: system-audio / microphone / local-network permissions will be asked"
    loud "#  for again and grants will not stick. Run scripts/setup-signing.sh."
    loud "############################################################################"
    SIGN_ARGS=(-s -)
    SIGN_LABEL="ad-hoc"
fi

# ---- Bundles ---------------------------------------------------------------------------------
# assemble <bundle name> <executable> <Info.plist> <icns> <bundle id>
assemble() {
    local name="$1" exe="$2" plist="$3" icns="$4" bundle_id="$5"
    local app="$OUT/$name.app"
    local stamp="$STAMPS/$bundle_id"
    local inputs
    inputs="$(cat "$BIN/$exe" "$ROOT/Resources/$plist" "$icns" | shasum -a 256 | cut -d' ' -f1) $SIGN_LABEL"

    if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$inputs" ] && codesign --verify "$app" 2>/dev/null; then
        echo "    $name.app is up to date"
        return
    fi

    # Assemble and sign in a local temp dir, then copy into build/. When the repo lives in an
    # iCloud-synced folder, File Provider stamps a Finder-info "has bundle" flag onto every new
    # .app folder within moments; codesign refuses to sign with it present (and --strict
    # verification reports it), although it is not part of the signature.
    local staged="$STAGE/$name.app"
    mkdir -p "$staged/Contents/MacOS" "$staged/Contents/Resources"
    cp "$BIN/$exe" "$staged/Contents/MacOS/$exe"
    cp "$ROOT/Resources/$plist" "$staged/Contents/Info.plist"
    cp "$icns" "$staged/Contents/Resources/AppIcon.icns"
    printf 'APPL????' > "$staged/Contents/PkgInfo"
    plutil -lint -s "$staged/Contents/Info.plist"
    /usr/bin/xattr -cr "$staged"
    codesign --force --timestamp=none --identifier "$bundle_id" "${SIGN_ARGS[@]}" "$staged"
    codesign --verify --strict "$staged"

    rm -rf "$app"
    ditto "$staged" "$app"
    codesign --verify "$app"
    echo "$inputs" > "$stamp"
    echo "    $name.app assembled and signed ($SIGN_LABEL)"
}

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/synccast-bundles.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

step "Assembling bundles in ${OUT#$ROOT/}/"
# Each bundle in a subshell with `set -e`: a failure ends that bundle only. (The subshell must
# not be an `if` condition — bash ignores `set -e` there.)
if [ "$SENDER_RESULT" = built ]; then
    ( set -e; assemble "SyncCast" "SyncCast" "SyncCast-Info.plist" "$ICONS/SyncCast.icns" "app.synccast.SyncCast" )
    if [ $? = 0 ]; then
        SENDER_RESULT=ok
        codesign -dvv "$OUT/SyncCast.app" 2>&1 | grep -E '^(Identifier|Authority|Signature)=' | sed 's/^/    /'
    else SENDER_RESULT="bundle failed"; loud "SyncCast.app could not be assembled / signed"; fi
fi
if [ "$SATELLITE_RESULT" = built ]; then
    ( set -e; assemble "SyncCast Satellite" "SyncCastSatellite" "Satellite-Info.plist" "$ICONS/Satellite.icns" "app.synccast.Satellite" )
    if [ $? = 0 ]; then
        SATELLITE_RESULT=ok
    else SATELLITE_RESULT="bundle failed"; loud "SyncCast Satellite.app could not be assembled / signed"; fi
fi

step "Summary"
printf '    %-26s %s\n' "SyncCast.app" "$SENDER_RESULT" "SyncCast Satellite.app" "$SATELLITE_RESULT"
FAILED=0
case "$SENDER_RESULT" in ok|skipped) ;; *) FAILED=1 ;; esac
case "$SATELLITE_RESULT" in ok|skipped) ;; *) FAILED=1 ;; esac

# ---- Run -------------------------------------------------------------------------------------
if [ "$RUN" = 1 ] && [ "$SENDER_RESULT" = ok ]; then
    if pgrep -xq SyncCast; then
        step "Quitting the running SyncCast"   # exact name: never matches SyncCastSatellite
        pkill -TERM -x SyncCast || true          # the app handles SIGTERM as a normal Quit
        for _ in $(seq 1 50); do pgrep -xq SyncCast || break; sleep 0.1; done
    fi
    step "Opening ${OUT#$ROOT/}/SyncCast.app"
    open "$OUT/SyncCast.app"
fi

exit $FAILED
