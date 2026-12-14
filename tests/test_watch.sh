#!/bin/sh
# Tests for the tunnel watchdog (qvpn watch / health / log / pause / resume).
# No root needed: nft, ifconfig, route, ping, wg, qlink and sleep are stubs that
# model a tunnel whose health the test flips (see $T/path). The watchdog's
# between-cycle sleep calls a per-cycle hook, so one run can play a whole story.
#   usage: sh tests/test_watch.sh        (GNU tar, flock and mawk/dash style sh)
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
export TLOG=$T/calls.log T
sh "$HERE/tests/make-fake-vpn.sh" "$T/vpn.tar" || exit 1

cat > "$T/bin/nft" << 'EOF'
#!/bin/sh
exit 0
EOF
cat > "$T/bin/ifconfig" << 'EOF'
#!/bin/sh
echo "ifconfig $*" >> $TLOG
[ "$#" -eq 1 ] && [ "$1" = eth0 ] && cat "$T/ifcfg" 2>/dev/null
exit 0
EOF
cat > "$T/bin/route" << 'EOF'
#!/bin/sh
if [ "$1" = "-n" ]; then cat "$T/routes"; else echo "route $*" >> $TLOG; fi
exit 0
EOF
cat > "$T/bin/modprobe" << 'EOF'
#!/bin/sh
exit 0
EOF
# $T/path: ok        probe answered, handshake refreshed
#          icmp-off  probe never answered, but the session is alive (handshake refreshed)
#          dead      nothing comes back
cat > "$T/bin/ping" << 'EOF'
#!/bin/sh
echo "ping $*" >> $TLOG
case $(cat "$T/path") in
ok) date +%s > "$T/hs"; echo $(($(cat "$T/rx") + 100)) > "$T/rx"; exit 0 ;;
icmp-off) date +%s > "$T/hs"; exit 1 ;;
*) exit 1 ;;
esac
EOF
# a recreated wg0 starts with no handshake and zero counters, like the real one
cat > "$T/bin/qlink" << 'EOF'
#!/bin/sh
echo "qlink $*" >> $TLOG
case $1 in
add) echo 0 > "$T/hs"; echo 0 > "$T/rx"; mkdir -p "$T/sys/net/$2"; echo 0x91 > "$T/sys/net/$2/flags" ;;
del) rm -rf "$T/sys/net/$2" ;;
esac
exit 0
EOF
cat > "$T/bin/wg" << 'EOF'
#!/bin/sh
case "$1 $2" in
"setconf wg0") echo "wg setconf" >> $TLOG ;;
"show wg0") case $3 in
	peers) echo PEERKEY= ;;
	latest-handshakes) printf 'PEERKEY=\t%s\n' "$(cat "$T/hs")" ;;
	transfer) printf 'PEERKEY=\t%s\t%s\n' "$(cat "$T/rx")" "$(cat "$T/tx")" ;;
	esac ;;
esac
exit 0
EOF
# only the watchdog's own 30 s wait (QVPN_WATCH_INTERVAL=7 here) counts cycles
cat > "$T/bin/sleep" << 'EOF'
#!/bin/sh
[ "$1" = 7 ] || exit 0
n=$(($(cat "$T/cyc") + 1)); echo $n > "$T/cyc"
[ -f "$T/hook.$n" ] && . "$T/hook.$n"
exit 0
EOF
chmod +x "$T"/bin/*

export PATH=$T/bin:$HERE:/usr/bin:/bin
export QVPN_PATH=$T/bin:/usr/bin:/bin
export QVPN_ROOT=$T/run/vpn QVPN_STATE=$T/run QVPN_DEV=$T/vpn.tar QVPN_SYSNET=$T/sys/net QVPN_RESOLV=$T/resolv.conf
export QVPN_CMDLINE=$T/cmdline QVPN_CONSOLE=$T/console QVPN_ARP=$T/arp
q=$HERE/qvpn
LOG=$T/run/qvpn.log

n_ok=0
n_bad=0
check() {
	d=$1
	shift
	if "$@" > /dev/null 2>&1; then echo "ok   $d"; n_ok=$((n_ok + 1)); else echo "FAIL $d"; n_bad=$((n_bad + 1)); fi
}
has() { grep -q -- "$1" "${2:-$LOG}"; }
hasnt() { ! grep -q -- "$1" "${2:-$LOG}"; }
count() { grep -c -- "$1" "${2:-$LOG}"; }
adds() { grep -c '^qlink add' "$TLOG"; }
now() { date +%s; }
states() { grep -v '^$' "$T/console" | sed 's/^QCWG-STATE //' | tr '\n' ' '; }

# fresh gateway: tunnel up and healthy, watchdog not yet started
reset() {
	rm -rf "$T/run" "$T/sys/net" "$T"/hook.* "$T/console" "$T/cyc"
	mkdir -p "$T/run" "$T/sys/net/eth0"
	: > "$TLOG"
	: > "$T/console"
	echo 1 > "$T/sys/net/eth0/carrier"
	echo 10.137.0.72 > "$T/run/qgw"
	echo 0 > "$T/hs"; echo 0 > "$T/rx"; echo 0 > "$T/tx"; echo 0 > "$T/cyc"
	echo ok > "$T/path"
	printf '          inet addr:10.137.0.81  Mask:255.255.255.255\n' > "$T/ifcfg"
	cat > "$T/routes" << 'EOF'
Kernel IP routing table
Destination     Gateway         Genmask         Flags Metric Ref    Use Iface
0.0.0.0         10.137.0.72     0.0.0.0         UG    0      0        0 eth0
10.137.0.72     0.0.0.0         255.255.255.255 UH    0      0        0 eth0
EOF
	echo "10.137.0.72 0x1 0x2 fe:ff:ff:ff:ff:ff * eth0" > "$T/arp"
	echo "console=hvc0 rdinit=/sbin/init qip=10.137.0.81 qgw=10.137.0.72" > "$T/cmdline"
	"$q" boot > "$T/boot.out" 2>&1
}
hook() { printf '%s\n' "$2" > "$T/hook.$1"; }
runwatch() { QVPN_WATCH_INTERVAL=7 QVPN_WATCH_MAX=$1 "$q" watch > "$T/watch.out" 2>&1; }
stale="echo \$((\$(date +%s) - 500)) > \$T/hs"

echo "== setup"
reset
check "boot works with the stubs (tunnel current: proton-ch-12)" test "$(cat "$T/run/qvpn.cur")" = proton-ch-12
check "init starts the watchdog, respawns it, and never in a tight loop" grep -qx "::respawn:/bin/sh -c '/usr/local/sbin/qvpn watch; sleep 30'" "$HERE/inittab"

echo "== healthy tunnel: nothing to do"
reset
a0=$(adds)
runwatch 3
check "reported healthy once, with the numbers" test "$(count 'tunnel healthy')" = 1
check "no DOWN, no recovery attempt" sh -c "! grep -q -e DOWN -e 'recovery attempt' '$LOG'"
check "the tunnel was not touched" test "$(adds)" = "$a0"
check "popup state: up (once)" test "$(states)" = "up "
check "state file says up" grep -q '^up ' "$T/run/qvpn.watch"
check "status shows the watchdog" sh -c "'$q' status | grep -q '^watch  : up (checked'"

echo "== tunnel dies, two attempts fail, then the network comes back"
reset
a0=$(adds)
hook 1 "echo dead > \$T/path; $stale"
hook 3 "echo ok > \$T/path"
runwatch 5
check "DOWN reported with the handshake age" grep -q 'tunnel DOWN (proton-ch-12): handshake 5[0-9][0-9]s ago' "$LOG"
check "uplink facts logged at that moment" has 'uplink: carrier=1 gateway-arp=ok'
check "attempt 1 and 2 happened, no 3rd" sh -c "grep -q 'recovery attempt 1' '$LOG' && grep -q 'recovery attempt 2' '$LOG' && ! grep -q 'recovery attempt 3' '$LOG'"
check "each attempt recreated wg0" test "$(adds)" = "$((a0 + 2))"
check "attempts say no handshake while it is dead" test "$(count 'no handshake with proton-ch-12')" = 2
check "RECOVERED after 2 attempt(s)" has 'tunnel RECOVERED (proton-ch-12) after 2 recovery attempt(s)'
check "popup states: up down up" test "$(states)" = "up down up "
check "console carries nothing but the fixed state words" sh -c "! grep -v -e '^\$' -e '^QCWG-STATE \(up\|down\)\$' '$T/console'"
check "a healthy uplink is left alone" sh -c "! grep -q 'uplink repaired' '$LOG' && ! grep -q 'ifconfig eth0 10.137.0.81' '$TLOG'"
check "kill switch reloaded on each attempt, never removed" sh -c "! grep -q 'nft delete' '$TLOG'"

echo "== backoff while it stays dead (attempts on cycles 2, 3, 5, 9)"
reset
hook 1 "echo dead > \$T/path; $stale"
runwatch 10
check "exactly 4 attempts in 10 cycles" test "$(count 'recovery attempt [0-9]*:')" = 4
check "DOWN announced once, not every cycle" test "$(count 'tunnel DOWN')" = 1
check "popup states: up down (no repeats)" test "$(states)" = "up down "
check "still down at the end: state file says down" grep -q '^down ' "$T/run/qvpn.watch"

echo "== uplink repaired from attempt 2"
reset
: > "$T/ifcfg"
printf 'Kernel IP routing table\nDestination     Gateway         Genmask         Flags Metric Ref    Use Iface\n' > "$T/routes"
echo "10.137.0.72 0x1 0x0 00:00:00:00:00:00 * eth0" > "$T/arp"
hook 1 "echo dead > \$T/path; $stale"
runwatch 4
check "attempt 1 left the uplink alone" sh -c "n=\$(grep -n 'recovery attempt 1' '$LOG' | cut -d: -f1); m=\$(grep -n 'uplink repaired' '$LOG' | cut -d: -f1); [ \$n -lt \$m ]"
check "address restored" grep -q 'ifconfig eth0 10.137.0.81 netmask 255.255.255.255 up' "$TLOG"
check "gateway host route restored" grep -q 'route add -host 10.137.0.72 dev eth0' "$TLOG"
check "default route restored" grep -q 'route add default gw 10.137.0.72 dev eth0' "$TLOG"
check "repair is logged" has 'uplink repaired: address gateway-route default-route'
check "incomplete gateway ARP shows in the DOWN diagnostics" has 'gateway-arp=INCOMPLETE'
reset
rm -f "$T/arp"
hook 1 "echo dead > \$T/path; $stale"
runwatch 2
check "no ARP entry at all is reported as none" has 'gateway-arp=none'

echo "== qfail=next: from attempt 3 the next config is tried (opt-in)"
reset
hook 1 "echo dead > \$T/path; $stale"
runwatch 6
check "without qfail it keeps the same config" sh -c "grep -q 'recovery attempt 3: bringing the tunnel up again with proton-ch-12' '$LOG' && [ \"\$(cat '$T/run/qvpn.cur')\" = proton-ch-12 ]"
reset
echo "console=hvc0 rdinit=/sbin/init qip=10.137.0.81 qgw=10.137.0.72 qfail=next" > "$T/cmdline"
hook 1 "echo dead > \$T/path; $stale"
runwatch 6
check "attempts 1 and 2 use the same config" sh -c "grep -q 'recovery attempt 1: bringing the tunnel up again with proton-ch-12' '$LOG' && grep -q 'recovery attempt 2: bringing the tunnel up again with proton-ch-12' '$LOG'"
check "attempt 3 rotates to nl-5 (wrapping round)" has 'recovery attempt 3: bringing the tunnel up again with nl-5'
check "and the gateway really is on nl-5 now" test "$(cat "$T/run/qvpn.cur")" = nl-5

echo "== a server that ignores ping: judged by the handshake alone"
reset
echo icmp-off > "$T/path"
a0=$(adds)
runwatch 6
check "no false alarm" sh -c "! grep -q -e DOWN -e 'recovery attempt' -e 'probe silent' '$LOG'"
check "reported healthy, the probe shown as SILENT" grep -q 'tunnel healthy.*SILENT' "$LOG"
check "tunnel untouched" test "$(adds)" = "$a0"

echo "== probe worked, then goes silent while the handshake stays fresh"
reset
hook 1 "echo icmp-off > \$T/path"
runwatch 5
check "warned at 1/3 and 2/3 without acting" sh -c "grep -q 'probe silent (1/3)' '$LOG' && grep -q 'probe silent (2/3)' '$LOG'"
check "declared DOWN on the 3rd, saying why" grep -q 'tunnel DOWN.*probe silent 3 checks in a row' "$LOG"
check "then re-activated" has 'recovery attempt 1'
reset
hook 1 "echo icmp-off > \$T/path"
for c in 1 2 3 4 5; do hook $c "echo \$((\$(cat \$T/rx) + 5000)) > \$T/rx; echo icmp-off > \$T/path"; done
runwatch 6
check "silent probe but real traffic arriving: left alone" sh -c "! grep -q -e DOWN -e 'recovery attempt' -e 'probe silent' '$LOG'"

echo "== wg0 vanished while a config is current"
reset
rm -rf "$T/sys/net/wg0"
a0=$(adds)
runwatch 3
check "reported as DOWN with the reason" has 'tunnel DOWN (proton-ch-12): wg0 does not exist'
check "recreated" test "$(adds)" = "$((a0 + 1))"
check "then RECOVERED" has 'tunnel RECOVERED (proton-ch-12) after 1 recovery attempt(s)'

echo "== hands off: pause, and wg0 brought down by hand"
reset
echo dead > "$T/path"; eval "$stale"
a0=$(adds)
"$q" pause > /dev/null 2>&1
runwatch 3
check "paused: no DOWN, no attempt, nothing touched" sh -c "! grep -q -e DOWN -e 'recovery attempt' '$LOG' && [ \"\$(grep -c '^qlink add' '$TLOG')\" = $a0 ]"
check "paused: state file says paused" grep -q '^paused ' "$T/run/qvpn.watch"
check "paused: status says so" sh -c "'$q' status | grep -q 'PAUSED'"
"$q" resume > /dev/null 2>&1
runwatch 2
check "resumed: acts again" has 'tunnel DOWN'
reset
echo dead > "$T/path"; eval "$stale"
echo 0x90 > "$T/sys/net/wg0/flags"
a0=$(adds)
runwatch 4
check "wg0 down by hand: logged once, not fought" sh -c "[ \"\$(grep -c 'brought down by hand' '$LOG')\" = 1 ] && ! grep -q -e DOWN -e 'recovery attempt' '$LOG'"
check "wg0 down by hand: tunnel untouched" test "$(adds)" = "$a0"
echo 0x91 > "$T/sys/net/wg0/flags"
runwatch 2
check "wg0 up again: watching resumes" has 'tunnel DOWN'

echo "== no tunnel, or watchdog switched off"
reset
"$q" closed > /dev/null 2>&1
runwatch 3
check "closed gateway: idle, no alerts" sh -c "grep -q '^idle ' '$T/run/qvpn.watch' && [ -z \"\$(states)\" ]"
reset
echo "console=hvc0 rdinit=/sbin/init qip=10.137.0.81 qgw=10.137.0.72 qwatch=off" > "$T/cmdline"
echo dead > "$T/path"; eval "$stale"
p0=$(grep -c '^ping' "$TLOG")
runwatch 3
check "qwatch=off: no probes, no action" sh -c "[ \"\$(grep -c '^ping' '$TLOG')\" = $p0 ] && ! grep -q DOWN '$LOG' && grep -q '^off ' '$T/run/qvpn.watch'"
reset
echo "console=hvc0 rdinit=/sbin/init qip=10.137.0.81 qgw=10.137.0.72 qmode=nat" > "$T/cmdline"
runwatch 2
check "qmode=nat: off as well" grep -q '^off ' "$T/run/qvpn.watch"

echo "== a manual switch and the watchdog do not collide"
reset
echo dead > "$T/path"; eval "$stale"
flock "$T/run/qvpn.act" /bin/sleep 3 &
holder=$!
sleep 0.3
runwatch 2
check "lock held: the watchdog skips its cycles" sh -c "! grep -q DOWN '$LOG' 2>/dev/null"
kill $holder 2> /dev/null
wait $holder 2> /dev/null
reset
flock "$T/run/qvpn.act" /bin/sleep 2 &
sleep 0.3
"$q" use nl-5 > "$T/use.out" 2>&1
rc=$?
wait
check "qvpn use waits for a watchdog in the middle of a repair, then switches" sh -c "[ $rc = 0 ] && grep -q 'watchdog is working on the tunnel; waiting' '$T/use.out' && [ \"\$(cat '$T/run/qvpn.cur')\" = nl-5 ]"

echo "== qvpn health"
reset
out=$("$q" health 2>&1); rc=$?
check "health OK when the probe is answered" sh -c "[ $rc = 0 ] && echo '$out' | grep -q '^OK: handshake'"
echo dead > "$T/path"; eval "$stale"
out=$("$q" health 2>&1); rc=$?
check "health DOWN (exit 1) when dead" sh -c "[ $rc = 1 ] && echo '$out' | grep -q '^DOWN: handshake 5'"
echo $(($(now) + 500)) > "$T/hs"
out=$("$q" health 2>&1); rc=$?
check "a clock set back is not read as a dead tunnel (age shown as 0s)" sh -c "[ $rc = 0 ] && echo '$out' | grep -q '^UNCLEAR.*handshake 0s ago'"
"$q" closed > /dev/null 2>&1
out=$("$q" health 2>&1); rc=$?
check "health without a tunnel says so (exit 1)" sh -c "[ $rc = 1 ] && echo '$out' | grep -q 'no tunnel'"

echo "== probe address (qprobe=)"
for spec in "198.51.100.77|198.51.100.77" "bad;x|10.2.0.1" "300.1.1.1|10.2.0.1" "1.2.3|10.2.0.1" "192.0.2.12|10.2.0.1" "1.2.3.4.5|10.2.0.1" "..1.1|10.2.0.1"; do
	want=${spec#*|}
	opt=${spec%%|*}
	reset
	echo "console=hvc0 rdinit=/sbin/init qip=10.137.0.81 qgw=10.137.0.72 qprobe=$opt" > "$T/cmdline"
	runwatch 1
	check "qprobe=$opt probes $want" grep -q "^ping -c 2 -W 3 $want\$" "$TLOG"
done

echo "== the event log"
reset
seq 1 500 | sed 's/^/old line /' > "$LOG"
"$q" pause > /dev/null 2>&1
check "the log is capped" sh -c "[ \$(wc -l < '$LOG') -le 400 ]"
check "newest line kept" sh -c "tail -n 1 '$LOG' | grep -q 'watchdog paused'"
check "qvpn log N prints N lines" sh -c "[ \$('$q' log 5 | wc -l) -eq 5 ]"
check "qvpn log with junk falls back to 40" sh -c "[ \$('$q' log 'x;y' | wc -l) -eq 40 ]"
rm -f "$LOG"
check "qvpn log with no events says so" sh -c "'$q' log | grep -q 'no watchdog events'"
check "the log is not world-readable" sh -c "'$q' resume > /dev/null; [ \"\$(stat -c %a '$LOG')\" = 600 ]"

echo
echo "$n_ok passed, $n_bad failed"
[ "$n_bad" -eq 0 ]
