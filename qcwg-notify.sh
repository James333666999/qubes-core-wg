#!/bin/bash
# qcwg-notify.sh - run in dom0 (OPTIONAL). Pops up a notification when a Qubes
# Core WG gateway reports that its tunnel went down, and again when it is back.
#
#   qcwg-notify.sh sys-wg-a [sys-wg-b ...]     watch these gateways (leave it running)
#   qcwg-notify.sh --test                      show a sample popup and exit
#
# How it works: the gateway's watchdog writes the fixed lines "QCWG-STATE down"
# and "QCWG-STATE up" on its console ('qvpn watch'). Xen keeps a log of every
# qube's console in /var/log/xen/console/guest-NAME.log. This script follows
# those logs and reacts to exactly those two lines, nothing else. It never runs,
# parses or displays anything else the qube wrote: the popup text is fixed and
# the only variable in it is the qube name you typed here, checked below.
# The gateway needs no network and no qrexec for this, so the alert still gets
# out when the tunnel is dead.
#
# If it says "cannot read", the console logs are root-only on your dom0: run it
# with sudo, or give your user read access to them.
# To start it with your session, put a .desktop file in ~/.config/autostart.
set -u
DIR=${QCWG_CONSOLE_DIR:-/var/log/xen/console}
NOTIFY=${QCWG_NOTIFY:-notify-send}
MAXPERMIN=10 # per qube; a misbehaving qube cannot flood the screen

popup() { # down|up NAME  (fixed texts; NAME is already validated)
	if [ "$1" = down ]; then
		"$NOTIFY" -u critical -a "Qubes Core WG" "WireGuard DOWN: $2" \
			"The tunnel in $2 has failed. The kill switch is holding (nothing leaks), but there is no network through it until it recovers."
	else
		"$NOTIFY" -u normal -a "Qubes Core WG" "WireGuard back: $2" \
			"The tunnel in $2 is up again."
	fi
}

valid_qube() {
	[[ $1 =~ ^[A-Za-z][A-Za-z0-9_-]{0,30}$ ]]
}

follow() { # NAME
	local name=$1 f line s last= t0=$SECONDS n=0
	f=$DIR/guest-$name.log
	# -n 0: start from now, old lines in the log are history. -F: survive rotation
	# and a log that does not exist until the qube first starts.
	tail -n 0 -F -- "$f" 2> /dev/null | while IFS= read -r -n 64 line; do
		line=${line//$'\r'/}
		case $line in
		'QCWG-STATE up') s=up ;;
		'QCWG-STATE down') s=down ;;
		*) continue ;;
		esac
		[ "$s" = "$last" ] && continue
		last=$s
		if [ $((SECONDS - t0)) -ge 60 ]; then t0=$SECONDS; n=0; fi
		n=$((n + 1))
		[ "$n" -le "$MAXPERMIN" ] || continue
		popup "$s" "$name"
	done
}

if [ "${1:-}" = --test ]; then
	popup down test-gateway
	exit 0
fi
if [ $# -lt 1 ]; then
	echo "usage: ${0##*/} QUBE [QUBE...]   |   ${0##*/} --test" >&2
	exit 2
fi
for n in "$@"; do
	valid_qube "$n" || { echo "${0##*/}: '$n' is not a qube name" >&2; exit 2; }
done
for n in "$@"; do
	[ -r "$DIR/guest-$n.log" ] || echo "${0##*/}: cannot read $DIR/guest-$n.log yet (not started, or run with sudo)" >&2
done
trap 'trap - INT TERM; kill 0' INT TERM
for n in "$@"; do
	follow "$n" &
done
echo "watching: $*"
wait
