#!/bin/bash
# Installs the SyncCast virtual output device (build/driver/SyncCast.driver, built by
# scripts/build-driver.sh) into /Library/Audio/Plug-Ins/HAL and restarts Core Audio so it loads.
#
#   sudo scripts/install-driver.sh [--yes] [--no-restart] [--dry-run]
#
#   --yes         do not ask before restarting Core Audio
#   --no-restart  install only; the device appears after the next Core Audio restart or reboot
#   --dry-run     check everything and print what would be done; changes nothing (no sudo needed)
#
# What it does to the system:
#   * copies the bundle to /Library/Audio/Plug-Ins/HAL/SyncCast.driver (a fresh copy, never an
#     in-place overwrite), owned by root:wheel, not writable by others, with every extended
#     attribute removed — in particular com.apple.quarantine, which iCloud-synced folders add and
#     which would make macOS refuse an un-notarized plug-in;
#   * restarts Core Audio (`killall coreaudiod`; launchd starts it again on demand). All audio on
#     the Mac stops for a moment; apps that are playing may glitch or need to be restarted.
# Undo with: sudo scripts/uninstall-driver.sh
set -euo pipefail
PATH=/usr/bin:/bin:/usr/sbin:/sbin   # system tools only (a user PATH may shadow xattr & co.)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/build/driver/SyncCast.driver"
HAL=/Library/Audio/Plug-Ins/HAL
DEST="$HAL/SyncCast.driver"
BUNDLE_ID="app.synccast.VirtualOutput"
YES=0; RESTART=1; DRY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --yes) YES=1 ;;
        --no-restart) RESTART=0 ;;
        --dry-run) DRY=1 ;;
        -h|--help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
    esac
    shift
done

say()  { printf '\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf '\033[1;31merror: %s\033[0m\n' "$*" >&2; exit 1; }
# Runs a command that changes the system, or only prints it in a dry run.
run()  { printf '    + %s\n' "$*"; if [ "$DRY" = 0 ]; then "$@"; fi; }
# NOTE (pipefail): never pipe into a reader that exits early (`grep -q`, `awk … exit`, `head`):
# the writer then dies of SIGPIPE and the whole pipeline counts as failed.
quarantined() { [ -n "$(find "$1" -exec xattr -p com.apple.quarantine {} \; 2>/dev/null)" ]; }
device_present() { system_profiler SPAudioDataType 2>/dev/null | grep -E '^ +SyncCast:$' >/dev/null; }
cdhash() { codesign -dvvv "$1" 2>&1 | awk -F= '/^CDHash=/ && !n++ {print $2}'; }

# ---- Preconditions -------------------------------------------------------------------------------
say "Checking"
[ "$(uname -s)" = Darwin ] || die "this is for macOS"
major="$(sw_vers -productVersion | cut -d. -f1)"
[ "$major" -ge 14 ] || die "macOS 14 or later is required (this is $(sw_vers -productVersion))"
if [ "$major" -ge 26 ]; then
    info "note: macOS $(sw_vers -productVersion) — this driver was prepared on macOS 15. Some reports say macOS 26"
    info "      loads only Developer-ID-signed audio plug-ins or asks for approval; if the device does not"
    info "      appear, check System Settings → General → Login Items & Extensions, then uninstall."
fi
[ -d "$SRC" ] || die "no built driver at $SRC — build it first, as yourself (not with sudo): scripts/build-driver.sh"
[ -f "$SRC/Contents/MacOS/SyncCast" ] && [ -f "$SRC/Contents/Info.plist" ] || die "$SRC is incomplete — rebuild with scripts/build-driver.sh"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SRC/Contents/Info.plist" 2>/dev/null)" = "$BUNDLE_ID" ] \
    || die "$SRC is not the SyncCast driver (bundle id mismatch)"
codesign --verify "$SRC" 2>/dev/null || die "$SRC has no valid code signature — rebuild with scripts/build-driver.sh"
authority="$(codesign -dvv "$SRC" 2>&1 | awk -F= '/^Authority=/ && !n++ {print $2}')"
info "built driver: $SRC (signed: ${authority:-ad-hoc})"
if [ "$DRY" = 0 ] && [ "$(id -u)" != 0 ]; then
    die "run it with sudo:  sudo $0   (or try --dry-run first)"
fi
[ "$DRY" = 1 ] && info "dry run: nothing will be changed"

NEW_HASH="$(cdhash "$SRC")"
OLD_HASH=""
[ -d "$DEST" ] && OLD_HASH="$(cdhash "$DEST" || true)"
NEED_COPY=1
if [ -n "$OLD_HASH" ] && [ "$OLD_HASH" = "$NEW_HASH" ] && ! quarantined "$DEST" \
   && [ "$(stat -f %Su:%Sg "$DEST")" = "root:wheel" ] && codesign --verify --strict "$DEST" 2>/dev/null; then
    NEED_COPY=0
    info "the same build is already installed at $DEST"
elif [ -d "$DEST" ]; then
    info "a different (or damaged) copy is installed at $DEST; it will be replaced"
fi

# ---- Install -------------------------------------------------------------------------------------
if [ "$NEED_COPY" = 1 ]; then
    say "Installing $DEST"
    STAGE="$(mktemp -d /private/tmp/synccast-driver-install.XXXXXX)"
    trap 'rm -rf "$STAGE"' EXIT
    # Fresh copy without extended attributes (no quarantine, no File Provider flags).
    run ditto --noextattr --noqtn "$SRC" "$STAGE/SyncCast.driver"
    run xattr -cr "$STAGE/SyncCast.driver"
    run chown -R root:wheel "$STAGE/SyncCast.driver"
    run chmod -R u=rwX,go=rX "$STAGE/SyncCast.driver"
    if [ "$DRY" = 0 ]; then
        quarantined "$STAGE/SyncCast.driver" && die "could not remove com.apple.quarantine from the staged copy; not installing"
        codesign --verify --strict "$STAGE/SyncCast.driver" || die "the staged copy does not verify; not installing"
    fi
    run mkdir -p "$HAL"
    # Replace by rename (same volume): the loader never sees a half-written bundle, and the new
    # files are new vnodes (overwriting a code-signed file in place can get it killed at load).
    if [ -d "$DEST" ]; then
        run mv "$DEST" "$STAGE/previous.driver"
    fi
    if ! run mv "$STAGE/SyncCast.driver" "$DEST"; then
        [ -d "$STAGE/previous.driver" ] && mv "$STAGE/previous.driver" "$DEST"
        die "could not move the driver into place; the previous state was restored"
    fi
    if [ "$DRY" = 0 ]; then
        quarantined "$DEST" && die "$DEST carries com.apple.quarantine after install — remove it: sudo xattr -dr com.apple.quarantine '$DEST'"
        codesign --verify --strict "$DEST" || die "the installed copy does not verify"
        info "installed: $(stat -f '%Su:%Sg %Sp' "$DEST"), no quarantine, signature valid"
    fi
fi

# ---- Restart Core Audio ----------------------------------------------------------------------------
restart_coreaudio() {
    # `launchctl kickstart -k system/com.apple.audio.coreaudiod` is refused while System Integrity
    # Protection is on ("Operation not permitted while System Integrity Protection is engaged"),
    # so stop the daemon and let launchd start it again on demand (it is a MachServices job).
    local old new i
    old="$(pgrep -x coreaudiod || true)"
    run killall coreaudiod || true
    [ "$DRY" = 1 ] && return 0
    for i in $(seq 1 50); do
        if [ -n "$old" ] && kill -0 "$old" 2>/dev/null; then sleep 0.1; else break; fi
    done
    if [ -n "$old" ] && kill -0 "$old" 2>/dev/null; then
        info "coreaudiod did not exit on SIGTERM; sending SIGKILL"
        killall -9 coreaudiod || true
        sleep 0.5
    fi
    for i in $(seq 1 100); do
        new="$(pgrep -x coreaudiod || true)"
        [ -n "$new" ] && [ "$new" != "$old" ] && break
        # Any Core Audio client request starts it; ask for the device list once in a while.
        [ $((i % 20)) = 0 ] && system_profiler SPAudioDataType >/dev/null 2>&1 || true
        sleep 0.1
    done
    if [ -n "${new:-}" ] && [ "$new" != "$old" ]; then
        info "coreaudiod restarted (pid ${old:-none} → $new)"
    else
        info "coreaudiod has not come back yet; it starts on the next audio request (or log out and in / reboot)"
    fi
}

if [ "$RESTART" = 0 ]; then
    say "Not restarting Core Audio (--no-restart): the device appears after the next restart of Core Audio or a reboot"
    exit 0
fi
if [ "$NEED_COPY" = 0 ] && device_present; then
    say "Nothing to do: this build is installed and the SyncCast device is present"
    exit 0
fi

say "Restarting Core Audio"
info "All audio on this Mac stops for a moment; apps that are playing may glitch or need a restart."
if pgrep -xq SyncCast || pgrep -fq "SyncCast Satellite.app/"; then
    info "SyncCast or SyncCast Satellite is running — quitting it first is recommended."
fi
if [ "$DRY" = 0 ] && [ "$YES" = 0 ] && [ -t 0 ]; then
    printf '    Press Return to restart Core Audio now, or Ctrl-C to stop here (the driver stays installed\n    and loads at the next restart or reboot): '
    read -r _
fi
restart_coreaudio

[ "$DRY" = 1 ] && { say "Dry run finished"; exit 0; }
say "Waiting for the device"
for i in $(seq 1 30); do
    device_present && break
    sleep 0.5
done
if device_present; then
    info "the output device \"SyncCast\" is present (System Settings → Sound → Output)."
    info "It is silent on its own: audio sent to it plays only through a running SyncCast."
    info "Check it with:  swift build --scratch-path .build-driver --product driver-probe && .build-driver/debug/driver-probe status"
else
    info "the SyncCast device did not appear. The driver is installed but Core Audio did not load it."
    info "Look for the reason with:"
    info "  /usr/bin/log show --last 5m --predicate 'process == \"coreaudiod\" OR process BEGINSWITH \"Core Audio Driver\" OR process == \"syspolicyd\" OR process == \"kernel\"' | grep -i -E 'synccast|driver|signature'"
    info "Remove it again with:  sudo scripts/uninstall-driver.sh"
    exit 1
fi
