#!/bin/bash
# Removes the SyncCast virtual output device from /Library/Audio/Plug-Ins/HAL and restarts Core
# Audio so it disappears.
#
#   sudo scripts/uninstall-driver.sh [--yes] [--no-restart] [--dry-run]
#
#   --yes         do not ask before restarting Core Audio
#   --no-restart  remove only; the device disappears after the next Core Audio restart or reboot
#   --dry-run     print what would be done; changes nothing (no sudo needed)
#
# What it does to the system: deletes /Library/Audio/Plug-Ins/HAL/SyncCast.driver and restarts
# Core Audio (`killall coreaudiod`; launchd starts it again on demand). If "SyncCast" was the
# selected output, macOS switches to another output by itself. Running it when nothing is
# installed changes nothing.
set -euo pipefail
PATH=/usr/bin:/bin:/usr/sbin:/sbin

DEST=/Library/Audio/Plug-Ins/HAL/SyncCast.driver
YES=0; RESTART=1; DRY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --yes) YES=1 ;;
        --no-restart) RESTART=0 ;;
        --dry-run) DRY=1 ;;
        -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
    esac
    shift
done

say()  { printf '\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf '\033[1;31merror: %s\033[0m\n' "$*" >&2; exit 1; }
run()  { printf '    + %s\n' "$*"; if [ "$DRY" = 0 ]; then "$@"; fi; }
# NOTE (pipefail): never pipe into a reader that exits early (`grep -q`, `awk … exit`, `head`):
# the writer then dies of SIGPIPE and the whole pipeline counts as failed.
device_present() { system_profiler SPAudioDataType 2>/dev/null | grep -E '^ +SyncCast:$' >/dev/null; }
device_is_default_output() {
    system_profiler SPAudioDataType 2>/dev/null \
        | awk '/^        [^ ].*:$/{dev=$0} /Default Output Device: Yes/{print dev}' | grep -E '^ +SyncCast:$' >/dev/null
}

say "Checking"
if [ "$DRY" = 0 ] && [ "$(id -u)" != 0 ]; then
    die "run it with sudo:  sudo $0   (or try --dry-run first)"
fi
[ "$DRY" = 1 ] && info "dry run: nothing will be changed"
if [ ! -e "$DEST" ]; then
    info "$DEST is not installed; nothing to do"
    if device_present; then
        info "(a \"SyncCast\" device is still listed: Core Audio has not been restarted since it was removed;"
        info " it disappears at the next restart of Core Audio or a reboot)"
    fi
    exit 0
fi
[ -d "$DEST" ] && [ -f "$DEST/Contents/Info.plist" ] && \
    [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$DEST/Contents/Info.plist" 2>/dev/null)" = "app.synccast.VirtualOutput" ] \
    || die "$DEST does not look like the SyncCast driver; not touching it"
device_is_default_output && info "\"SyncCast\" is the current output; macOS will switch to another output when it goes away."

say "Removing $DEST"
TRASH="$(mktemp -d /private/tmp/synccast-driver-uninstall.XXXXXX)"
trap 'rm -rf "$TRASH"' EXIT
run mv "$DEST" "$TRASH/SyncCast.driver"
run rm -rf "$TRASH/SyncCast.driver"

restart_coreaudio() {
    # `launchctl kickstart` is refused under System Integrity Protection; stop the daemon and let
    # launchd start it again on demand.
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
        [ $((i % 20)) = 0 ] && system_profiler SPAudioDataType >/dev/null 2>&1 || true
        sleep 0.1
    done
    if [ -n "${new:-}" ] && [ "$new" != "$old" ]; then
        info "coreaudiod restarted (pid ${old:-none} → $new)"
    else
        info "coreaudiod has not come back yet; it starts on the next audio request"
    fi
}

if [ "$RESTART" = 0 ]; then
    say "Not restarting Core Audio (--no-restart): the device disappears after the next restart or a reboot"
    exit 0
fi
say "Restarting Core Audio"
info "All audio on this Mac stops for a moment; apps that are playing may glitch or need a restart."
if [ "$DRY" = 0 ] && [ "$YES" = 0 ] && [ -t 0 ]; then
    printf '    Press Return to restart Core Audio now, or Ctrl-C to stop here (the device goes away at\n    the next restart or reboot): '
    read -r _
fi
restart_coreaudio
[ "$DRY" = 1 ] && { say "Dry run finished"; exit 0; }
for i in $(seq 1 20); do
    device_present || break
    sleep 0.5
done
if device_present; then
    info "a \"SyncCast\" device is still listed; it will be gone after a reboot"
else
    info "the SyncCast device is gone"
fi
