#!/bin/bash
# Builds the SyncCast virtual output device — a Core Audio HAL plug-in — into
# build/driver/SyncCast.driver, plus the in-process test harness build/driver/driver-harness.
# Installs nothing; installing is scripts/install-driver.sh (run with sudo by the Mac's owner).
#
#   scripts/build-driver.sh [--test] [--seconds N] [--adhoc]
#
#   --test        run the harness against the freshly built bundle (≈ 30 s)
#   --seconds N   real-time IO duration of each harness pass (default 4)
#   --adhoc       sign ad-hoc even when the "SyncCast Dev Signing" identity exists
#
# Besides compiling, it checks the binary: only the factory symbol is exported, only
# CoreFoundation and libSystem are linked (a HAL plug-in must not use the CoreAudio client API),
# and the real-time IO functions call nothing but mach_absolute_time() and the compiler's 128-bit
# division helper (no allocation, locks, logging or other calls on the IO thread).
set -euo pipefail

if [ "$(id -u)" = 0 ]; then
    echo "build-driver.sh: do not run this as root (sudo). Build as yourself; only install-driver.sh needs sudo." >&2
    exit 1
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/Drivers/VirtualOutput"
OUT="$ROOT/build/driver"
KEYCHAIN="$HOME/Library/Keychains/synccast-dev.keychain-db"
IDENTITY="SyncCast Dev Signing"
BUNDLE_ID="app.synccast.VirtualOutput"
RUN_TEST=0
SECONDS_ARG=4
FORCE_ADHOC=0
while [ $# -gt 0 ]; do
    case "$1" in
        --test) RUN_TEST=1 ;;
        --seconds) shift; [ $# -gt 0 ] || { echo "--seconds needs a value" >&2; exit 2; }; SECONDS_ARG="$1" ;;
        --adhoc) FORCE_ADHOC=1 ;;
        -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
    esac
    shift
done

step() { printf '\033[1m==> %s\033[0m\n' "$*"; }
loud() { printf '\033[1;31m%s\033[0m\n' "$*" >&2; }
fail() { loud "$*"; exit 1; }
# True if any file or folder under $1 carries com.apple.quarantine.
# NOTE (pipefail): never pipe into a reader that exits early (`grep -q`, `awk … exit`, `head`):
# the writer then dies of SIGPIPE and the whole pipeline counts as failed.
quarantined() { [ -n "$(find "$1" -exec /usr/bin/xattr -p com.apple.quarantine {} \; 2>/dev/null)" ]; }

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/synccast-driver.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$OUT"

CFLAGS=(-std=c11 -O2 -mmacosx-version-min=14.0 -fvisibility=hidden
        -Wall -Wextra -Wpedantic -Wshadow -Wconversion -Wno-sign-conversion -Werror)
BIN="$STAGE/SyncCast"

# ---- Compile ---------------------------------------------------------------------------------
step "Compiling the plug-in (arm64 + x86_64)"
clang -arch arm64 -arch x86_64 "${CFLAGS[@]}" -bundle -framework CoreFoundation \
    -o "$BIN" "$SRC/src/SyncCastVirtualOutput.c"
lipo -archs "$BIN" | sed 's/^/    architectures: /'

# ---- Check the binary ------------------------------------------------------------------------
step "Checking the binary"
exports="$(nm -gU "$BIN" -arch arm64 | awk '{print $3}' | sort -u | tr '\n' ' ')"
[ "$exports" = "_SyncCast_Create " ] || fail "unexpected exported symbols: $exports"
echo "    exported: _SyncCast_Create only"

libs="$(otool -L -arch arm64 "$BIN" | tail -n +2 | awk '{print $1}')"
while read -r lib; do
    case "$lib" in
        /System/Library/Frameworks/CoreFoundation.framework/*|/usr/lib/libSystem.B.dylib) ;;
        *) fail "unexpected linked library: $lib (a HAL plug-in must not link the CoreAudio client API)" ;;
    esac
done <<< "$libs"
echo "    linked: CoreFoundation, libSystem (no CoreAudio.framework)"

# Calls made by the real-time functions (named SC_IO_*), per architecture.
for arch in arm64 x86_64; do
    report="$(objdump --macho -d --no-show-raw-insn --arch="$arch" "$BIN" | awk -v arch="$arch" '
        /^_[A-Za-z0-9_]+:$/ { fn = substr($0, 1, length($0) - 1); if (fn ~ /^_SC_IO_/) seen[fn] = 1; next }
        fn !~ /^_SC_IO_/ { next }
        {
            op = $2; stub = ""
            if (match($0, /symbol stub for: [_A-Za-z0-9]+/)) stub = substr($0, RSTART + 17, RLENGTH - 17)
            call = (arch == "arm64") ? (op ~ /^(bl|blr|blraa|blraaz|blrab|blrabz|br|braa|braaz)$/) : (op ~ /^call/)
            jump = (arch == "arm64") ? (op == "b") : (op ~ /^jmp/)
            indirect = (arch == "x86_64" && $3 ~ /^\*/)
            if (call || (jump && (stub != "" || indirect))) {
                if (stub == "_mach_absolute_time" || stub == "___udivti3") { calls[fn] = calls[fn] " " stub }
                else { bad = bad sprintf("%s: %s\n", fn, $0) }
            }
        }
        END {
            n = 0; for (f in seen) { n++; printf("    %-7s %-24s calls:%s\n", arch, f, (f in calls) ? calls[f] : " (none)") }
            if (n != 4) printf("BAD: expected 4 SC_IO_ functions, found %d\n", n)
            if (bad != "") printf("BAD:\n%s", bad)
        }')"
    echo "$report" | grep -v '^BAD' || true
    if grep -q '^BAD' <<<"$report"; then echo "$report" | sed -n '/^BAD/,$p' >&2; fail "IO path check failed ($arch)"; fi
done
echo "    IO path: only mach_absolute_time / ___udivti3 (no allocation, locks, logging)"

# ---- Bundle ----------------------------------------------------------------------------------
step "Assembling SyncCast.driver"
B="$STAGE/SyncCast.driver"
mkdir -p "$B/Contents/MacOS"
cp "$BIN" "$B/Contents/MacOS/SyncCast"
cp "$SRC/Info.plist" "$B/Contents/Info.plist"
plutil -lint -s "$B/Contents/Info.plist"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$B/Contents/Info.plist")" = "$BUNDLE_ID" ] || fail "bundle id mismatch"
factory="$(/usr/libexec/PlistBuddy -c 'Print :CFPlugInFactories' "$B/Contents/Info.plist" | awk -F' = ' '/=/{print $2}')"
[ "$factory" = "SyncCast_Create" ] || fail "Info.plist factory function is '$factory'"
/usr/bin/xattr -cr "$B"

if [ "$FORCE_ADHOC" = 0 ] && "$ROOT/scripts/setup-signing.sh" >/dev/null 2>&1 \
    && [[ "$(security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null)" == *"$IDENTITY"* ]]; then
    SIGN_ARGS=(-s "$IDENTITY" --keychain "$KEYCHAIN")
    SIGN_LABEL="$IDENTITY"
else
    SIGN_ARGS=(-s -)
    SIGN_LABEL="ad-hoc"
fi
codesign --force --timestamp=none --identifier "$BUNDLE_ID" "${SIGN_ARGS[@]}" "$B"
codesign --verify --strict "$B"

# build/driver usually sits in an iCloud-synced folder, where File Provider stamps attributes
# (including com.apple.quarantine) onto new bundle folders. A quarantined, un-notarized bundle must
# never be loaded: macOS would assess it and show a Gatekeeper dialog. So: copy without extended
# attributes, strip again, report what is left. install-driver.sh strips the installed copy itself,
# and the harness below runs on a separate copy outside iCloud.
rm -rf "$OUT/SyncCast.driver"
ditto --noextattr --noqtn "$B" "$OUT/SyncCast.driver"
/usr/bin/xattr -cr "$OUT/SyncCast.driver" 2>/dev/null || true
codesign --verify "$OUT/SyncCast.driver" || fail "copied bundle does not verify"
echo "    $OUT/SyncCast.driver (signed: $SIGN_LABEL)"
codesign -dvv "$OUT/SyncCast.driver" 2>&1 | grep -E '^(Identifier|Authority|Signature|TeamIdentifier)=' | sed 's/^/    /'
if quarantined "$OUT/SyncCast.driver"; then
    loud "    note: File Provider re-added com.apple.quarantine to build/driver/SyncCast.driver;"
    loud "    do not load that copy directly. install-driver.sh strips it when installing."
else
    echo "    no com.apple.quarantine on the bundle"
fi

# ---- Harness ---------------------------------------------------------------------------------
step "Building the harness"
clang -std=c11 -O2 -mmacosx-version-min=14.0 -Wall -Wextra -Werror -Wno-unused-parameter -Wno-nonnull \
    -framework CoreFoundation -o "$STAGE/driver-harness" "$SRC/tests/harness.c"
rm -rf "$OUT/driver-harness" "$OUT/driver-harness.dSYM"
ditto --noextattr --noqtn "$STAGE/driver-harness" "$OUT/driver-harness"
echo "    $OUT/driver-harness"

if [ "$RUN_TEST" = 1 ]; then
    step "Running the harness (on a quarantine-free copy outside iCloud)"
    TEST="$STAGE/test"
    mkdir -p "$TEST"
    ditto --noextattr --noqtn "$B" "$TEST/SyncCast.driver"
    ditto --noextattr --noqtn "$STAGE/driver-harness" "$TEST/driver-harness"
    /usr/bin/xattr -cr "$TEST" 2>/dev/null || true
    if quarantined "$TEST"; then
        fail "the test copy still carries com.apple.quarantine; not loading it (it would trigger a Gatekeeper dialog)"
    fi
    since="$(date '+%Y-%m-%d %H:%M:%S')"
    status=0
    "$TEST/driver-harness" "$TEST/SyncCast.driver" --seconds "$SECONDS_ARG" || status=$?
    # Make sure the run caused no Gatekeeper prompt or denial. (A routine first-use scan of new,
    # non-quarantined code — "GK evaluateScanResult: 2" — is normal and silent.)
    gk="$(/usr/bin/log show --start "$since" --style compact --predicate 'process == "syspolicyd"' 2>/dev/null \
          | grep -E 'Prompt shown|Disallowing load|evaluateScanResult: 1' || true)"
    scans="$(/usr/bin/log show --start "$since" --style compact --predicate 'process == "syspolicyd"' 2>/dev/null \
          | grep -c 'evaluateScanResult: 2' || true)"
    if [ -n "$gk" ]; then
        loud "Gatekeeper prompted or denied during the harness run:"; echo "$gk" >&2; status=1
    else
        echo "    syspolicyd: no prompt, no denial (${scans:-0} silent first-use scan(s) of the new binaries)"
    fi
    exit $status
fi
