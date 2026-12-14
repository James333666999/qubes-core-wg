#!/bin/bash
# Tests for qcwg-notify.sh (the optional dom0 popup script) with a fake console
# log directory and a fake notify-send, plus the gateway side: 'qvpn testalert'.
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
pids=()
cleanup() { for p in "${pids[@]}"; do kill -- -"$p" 2> /dev/null; done; rm -rf "$T"; }
trap cleanup EXIT
mkdir -p "$T/logs" "$T/bin"
export T
cat > "$T/bin/notify-send" << 'X'
#!/bin/sh
printf '%s|%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "$5" "$6" >> "$T/popups"
X
chmod +x "$T/bin/notify-send"
export QCWG_CONSOLE_DIR=$T/logs QCWG_NOTIFY=$T/bin/notify-send
N=$HERE/qcwg-notify.sh

n_ok=0; n_bad=0
check() { d=$1; shift; if "$@" > /dev/null 2>&1; then echo "ok   $d"; n_ok=$((n_ok + 1)); else echo "FAIL $d"; n_bad=$((n_bad + 1)); fi; }
popups() { cat "$T/popups" 2> /dev/null | wc -l; }
settle() { sleep 1.2; }
# wait up to 10 s until the popup file has at least $1 lines (then 0.5 s more, to catch extras)
waitn() { i=0; while [ "$(popups)" -lt "$1" ] && [ $i -lt 50 ]; do sleep 0.2; i=$((i + 1)); done; sleep 0.5; }
start() { : > "$T/popups"; setsid "$N" "$@" > "$T/out" 2>&1 & pids+=($!); sleep 1; }
stop() { for p in "${pids[@]}"; do kill -- -"$p" 2> /dev/null; done; pids=(); sleep 0.3; }

echo "== arguments"
"$N" > "$T/o" 2>&1; rc=$?
check "no arguments: usage, exit 2" bash -c "[ $rc = 2 ] && grep -q usage '$T/o'"
for bad in 'sys;rm -rf x' '../x' 'a b' '$(id)' '-x' '' 'a/b' 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' '1abc'; do
	: > "$T/popups"
	timeout 3 "$N" ok-name "$bad" > "$T/o" 2>&1; rc=$?
	check "bad qube name '$bad' refused before anything starts" bash -c "[ $rc = 2 ] && [ ! -s '$T/popups' ]"
done
: > "$T/popups"
"$N" --test > /dev/null 2>&1
check "--test shows a sample popup" grep -q 'critical|-a|Qubes Core WG|WireGuard DOWN: test-gateway' "$T/popups"

echo "== following console logs"
echo "[    0.000000] old history QCWG-STATE down" > "$T/logs/guest-sys-wg-a.log"
printf 'QCWG-STATE down\n' >> "$T/logs/guest-sys-wg-a.log"
start sys-wg-a sys-wg-b
settle
check "lines already in the log at start are history: no popup" test "$(popups)" = 0
printf '\nQCWG-STATE down\r\n' >> "$T/logs/guest-sys-wg-a.log"; settle
check "down: one critical popup naming the qube" bash -c "[ \$(wc -l < '$T/popups') = 1 ] && grep -q 'critical|-a|Qubes Core WG|WireGuard DOWN: sys-wg-a|' '$T/popups'"
printf 'QCWG-STATE down\n' >> "$T/logs/guest-sys-wg-a.log"; settle
check "the same state again: no second popup" test "$(popups)" = 1
printf 'QCWG-STATE up\n' >> "$T/logs/guest-sys-wg-a.log"; settle
check "up: a normal popup" bash -c "[ \$(wc -l < '$T/popups') = 2 ] && tail -n 1 '$T/popups' | grep -q 'normal|-a|Qubes Core WG|WireGuard back: sys-wg-a|'"
: > "$T/popups"
printf 'qvpn: tunnel DOWN (x) QCWG-STATE down\nQCWG-STATE down now\nxQCWG-STATE down\n QCWG-STATE down\nqcwg-state down\nQCWG-STATE DOWN\nQCWG-STATE down;id\n\033[2JQCWG-STATE down\n' >> "$T/logs/guest-sys-wg-a.log"; settle
check "near misses, other text and escape codes: ignored" test "$(popups)" = 0
printf 'QCWG-STATE down\n' >> "$T/logs/guest-sys-wg-b.log"; waitn 1
check "the log does not have to exist at start; the second qube is named in its own popup" grep -q 'WireGuard DOWN: sys-wg-b|' "$T/popups"
: > "$T/popups"
head -c 300000 /dev/zero | tr '\0' 'A' >> "$T/logs/guest-sys-wg-a.log"
printf '\nQCWG-STATE down\n' >> "$T/logs/guest-sys-wg-a.log"; waitn 1
check "a 300 KB line without newline does no harm and the next real line still counts" bash -c "[ \$(wc -l < '$T/popups') = 1 ] && grep -q 'DOWN: sys-wg-a' '$T/popups'"
: > "$T/popups"
for i in $(seq 1 30); do printf 'QCWG-STATE up\nQCWG-STATE down\n' >> "$T/logs/guest-sys-wg-b.log"; done; settle; settle
check "a flapping qube cannot flood: at most 10 popups a minute" bash -c "[ \$(wc -l < '$T/popups') -le 10 ] && [ \$(wc -l < '$T/popups') -ge 5 ]"
stop

echo "== log rotation"
rm -f "$T/logs/guest-sys-wg-a.log"
start sys-wg-a
printf 'QCWG-STATE down\n' > "$T/logs/guest-sys-wg-a.log"; waitn 1
check "a log created or replaced after start is picked up" grep -q 'DOWN: sys-wg-a' "$T/popups"
stop

echo "== gateway side: qvpn testalert"
mkdir -p "$T/run"
: > "$T/console"
QVPN_STATE=$T/run QVPN_CONSOLE=$T/console QVPN_PATH=$T/bin:/usr/bin:/bin QVPN_CMDLINE=/dev/null "$HERE/qvpn" testalert > "$T/o" 2>&1
check "testalert writes down then up, in that order, nothing else" bash -c "[ \"\$(grep -v '^\$' '$T/console' | tr '\n' ' ')\" = 'QCWG-STATE down QCWG-STATE up ' ]"

echo
echo "$n_ok passed, $n_bad failed"
[ "$n_bad" -eq 0 ]
