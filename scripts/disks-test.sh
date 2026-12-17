#!/bin/sh
# Runs the Disks window in a headless WayStep against a fake UDisks and
# checks what it does: the volumes it lists, mounting one by opening it,
# a mount that fails, a polkit prompt that is dismissed (no alert, and the
# windows answer while it waits), unmounting a busy volume then a free
# one, unlocking an encrypted volume with a wrong then the right
# passphrase and mounting it, ejecting the drive (unmounting and locking
# first) and powering it off (its volumes leave the window).
#
# Usage: scripts/disks-test.sh
#
# Nothing here reaches the real UDisks or polkit, so no real disk is ever
# mounted, unlocked, unmounted or ejected. The test runs in a user and
# mount namespace (unshare) where /run/dbus is empty, so the real system
# bus cannot be reached, and the system and session bus are one private
# dbus-daemon, on which scripts/fake-udisks.py is org.freedesktop.UDisks2.
# Needs unshare (util-linux), dbus-run-session, Python 3 with PyGObject,
# WayStep built beside this tree (../waystep/zig-out) and the file manager
# built (zig build). Captures go to .amp/in/artifacts/disks-*.png.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WS=$(cd "$ROOT/../waystep" && pwd)
ART=$ROOT/.amp/in/artifacts
CTL=$WS/zig-out/bin/waystepctl
FM=$ROOT/zig-out/bin/waystep-file-manager

case "${1:-}" in
"")
	for f in "$WS/zig-out/bin/waystep" "$CTL" "$FM"; do
		[ -x "$f" ] || { echo "missing $f; run zig build" >&2; exit 2; }
	done
	mkdir -p "$ART"
	TMP=$(mktemp -d "$ROOT/.amp/in/disks-test.XXXXXX")
	# The runtime directory is short, for the sockets' names.
	RUN=$(mktemp -d /tmp/fm-disks.XXXXXX)
	trap 'rm -rf "${TMP:?}" "${RUN:?}"' EXIT
	# Volumes mount in the home folder, where the Disks window shows them.
	mkdir -p "$TMP/home/Volumes"
	: >"$TMP/udisks.log"
	DT_TMP="$TMP" DT_RUN="$RUN" unshare -Urm sh "$0" --ns || true
	cp "$TMP/udisks.log" "$ART/disks-udisks.log" 2>/dev/null || true
	if [ ! -f "$TMP/result" ]; then
		cat "$TMP/setup.log" 2>/dev/null >&2 || true
		tail -n 30 "$TMP/waystep.log" 2>/dev/null >&2 || true
		echo "the test stopped before its checks finished" >&2
		exit 2
	fi
	cat "$TMP/result"
	grep -q '^FAIL' "$TMP/result" && exit 1
	exit 0
	;;
--ns)
	# ---- in the namespace: hide the real system bus ----
	TMP=${DT_TMP:?}
	exec 2>"$TMP/setup.log"
	[ -d /run/dbus ] && mount -t tmpfs none /run/dbus
	exec dbus-run-session -- sh "$0" --bus
	;;
--bus)
	# ---- on the private bus ----
	TMP=${DT_TMP:?}
	export DBUS_SYSTEM_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS"
	# Refuse to go on unless nothing real can be reached.
	[ ! -e /run/dbus/system_bus_socket ] || { echo "the real system bus is visible" >&2; exit 2; }
	python3 -I "$ROOT/scripts/fake-udisks.py" "$DBUS_SESSION_BUS_ADDRESS" "$TMP/udisks.log" "$TMP/home/Volumes" &
	FAKE=$!
	trap 'kill "$FAKE" 2>/dev/null' EXIT
	i=0
	while [ $i -lt 50 ] && ! grep -q '^ready' "$TMP/udisks.log"; do sleep 0.1; i=$((i + 1)); done
	grep -q '^ready' "$TMP/udisks.log" || { echo "the fake UDisks did not start" >&2; exit 2; }
	unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_DATA_HOME
	export XDG_CONFIG_DIRS=/nonexistent XDG_RUNTIME_DIR="${DT_RUN:?}"
	export WAYSTEP_PKGDATADIR="$WS/zig-out/share/waystep" WAYSTEP_PKGCONFDIR="$WS/zig-out/etc/waystep"
	env -u DISPLAY -u WAYLAND_DISPLAY HOME="$TMP/home" timeout 150 "$WS/zig-out/bin/waystep" \
		--headless 1024x768 --system-fontconfig --no-xwayland \
		-s "exec sh '$0' --inner" >"$TMP/waystep.log" 2>&1 || true
	exit 0
	;;
--inner) ;;
*)
	echo "usage: $0" >&2
	exit 2
	;;
esac

# ---- inside waystep ----
TMP=${DT_TMP:?}
OUT=$TMP/out
LOG=$TMP/udisks.log
: >"$OUT"
FM_PID=
trap '[ -n "$FM_PID" ] && kill "$FM_PID" 2>/dev/null; cp "$TMP/fm.log" "$ART/disks-fm.log" 2>/dev/null; "$CTL" quit >/dev/null 2>&1 || true; mv "$OUT" "$TMP/result"' EXIT

check() { # check NAME EXPECTED ACTUAL
	if [ "$2" = "$3" ]; then
		echo "ok   $1" >>"$OUT"
	else
		printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3" >>"$OUT"
	fi
}
ctl() { "$CTL" "$@" >/dev/null; }
# count FILE PATTERN: lines of FILE matching PATTERN.
count() { grep -c -- "$2" "$1" || true; }
# await FILE PATTERN [N] [SECONDS]: waits up to SECONDS (5) for N (1)
# lines of FILE to match PATTERN.
await() {
	i=0
	while [ $i -lt $((${4:-5} * 10)) ] && [ "$(count "$1" "$2")" -lt "${3:-1}" ]; do sleep 0.1; i=$((i + 1)); done
}
type() { for k in $(echo "$1" | sed 's/./& /g'); do ctl key "$k"; done; }
capture() { sleep "${2:-0.5}"; ctl capture "$ART/disks-$1.png"; }
# select NAME-START: brings the Disks window forward and selects the
# volume whose name starts so, typing it.
select_volume() {
	"$FM" --disks
	sleep 1.2
	type "$1"
	sleep 0.3
}
# menu DOWNS [NAME]: the selected volume's menu, its DOWNS-th enabled
# entry highlighted (1 is Open) and chosen, captured first as
# disks-menu-NAME.png when NAME is given.
menu() {
	ctl key F10
	sleep 0.3
	n=0
	while [ $n -lt "$1" ]; do ctl key Down; n=$((n + 1)); done
	[ -n "${2:-}" ] && capture "menu-$2" 0.3
	ctl key Return
}

sleep 0.5
"$FM" --disks >"$TMP/fm.log" 2>&1 &
FM_PID=$!
capture list 2

# Opening a volume mounts it, then opens its folder.
select_volume st
ctl key Return
await "$LOG" '^reply Mount sdb1'
check "opening STICK mounts it" "reply Mount sdb1 ok" "$(grep '^reply Mount sdb1' "$LOG")"
capture mounted 1

# A file system that cannot be mounted.
select_volume b
ctl key Return
await "$LOG" '^reply Mount sdb3'
capture mount-failed 1
check "a failed mount is answered" 1 "$(count "$LOG" "^reply Mount sdb3 org.freedesktop.UDisks2.Error.Failed")"
ctl key Return

# polkit asks for the internal disk; the windows answer while it waits,
# and dismissing the prompt is not an error.
select_volume d
ctl key Return
await "$LOG" '^call Mount nvme0n1p2'
sleep 0.3
ctl key F10
capture waiting 0.4
ctl key Escape
await "$LOG" '^reply Mount nvme0n1p2'
capture dismissed 1
check "a dismissed prompt is answered" 1 "$(count "$LOG" "^reply Mount nvme0n1p2 org.freedesktop.UDisks2.Error.NotAuthorizedDismissed")"

# Unmount: busy the first time, then done.
select_volume st
menu 3 volume
await "$LOG" '^reply Unmount sdb1'
capture busy 1
check "a busy volume is reported" 1 "$(count "$LOG" "^reply Unmount sdb1 org.freedesktop.UDisks2.Error.DeviceBusy")"
ctl key Return
select_volume st
menu 3
await "$LOG" '^reply Unmount sdb1 ok'
check "unmounting STICK" 1 "$(count "$LOG" "^reply Unmount sdb1 ok")"
capture unmounted 1

# Unlock: a wrong passphrase, then the right one, then the volume mounts.
select_volume 8
ctl key Return
capture unlock 1
type wrong
ctl key Return
await "$LOG" '^reply Unlock sdb2'
capture unlock-wrong 1
type secret
ctl key Return
await "$LOG" '^reply Mount dm_2d0'
check "a wrong passphrase is tried" 1 "$(count "$LOG" "^call Unlock sdb2 .*passphrase=wrong$")"
check "the right passphrase unlocks" 1 "$(count "$LOG" "^reply Unlock sdb2 ok")"
check "the unlocked volume is mounted" 1 "$(count "$LOG" "^reply Mount dm_2d0 ok")"
"$FM" --disks
capture unlocked 1.2

# Eject: the unlocked volume is unmounted and locked first.
select_volume se
menu 4 encrypted
await "$LOG" '^reply Eject'
check "eject unmounts, locks, then ejects" "Unmount dm_2d0,Lock sdb2,Eject Fake_USB," \
	"$(sed -n '/^call Unmount dm_2d0/,$s/^call \([A-Za-z]*\) \([^ ]*\) .*/\1 \2/p' "$LOG" | tr '\n' ',')"
check "the drive is ejected" 1 "$(count "$LOG" "^reply Eject Fake_USB ok")"

# Power Off: the drive's volumes leave the window.
# Get Info is disabled for a volume not mounted, so Power Off is fourth.
select_volume st
menu 4 unmounted
await "$LOG" '^reply PowerOff'
check "the drive is powered off" 1 "$(count "$LOG" "^reply PowerOff Fake_USB ok")"
"$FM" --disks
capture powered-off 1.2

# Every call lets polkit ask, through the session's agent.
check "every call allows interaction" "$(count "$LOG" '^call')" "$(count "$LOG" '^call .* interactive=1 no_user_interaction=False')"
if kill -0 "$FM_PID" 2>/dev/null; then
	echo "ok   the file manager still runs" >>"$OUT"
else
	echo "FAIL the file manager exited" >>"$OUT"
fi
