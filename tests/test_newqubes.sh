#!/bin/bash
# Tests qcwg-new.sh (a dom0 script) with fake qvm-* tools and a fake "work" qube.
# The real mkvpn.sh does the packing. Needs bash, tar, shred, base64. No root.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/qcwg-new.sh
F=$(mktemp -d)
trap 'rm -rf "$F"' EXIT
n_ok=0; n_bad=0
ok() { echo "ok   $1"; n_ok=$((n_ok + 1)); }
bad() { echo "FAIL $1"; n_bad=$((n_bad + 1)); }
check() { local d=$1; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

mkdir -p "$F/bin" "$F/q" "$F/work/qubes-core-wg" "$F/kernels" "$F/tmp"
cp "$ROOT/mkvpn.sh" "$F/work/qubes-core-wg/mkvpn.sh"
for k in qcwg qcwg-6.18.57 qcwg-6.18.63; do
	mkdir "$F/kernels/$k"; : > "$F/kernels/$k/vmlinuz"; : > "$F/kernels/$k/initramfs"; : > "$F/kernels/$k/modules.img"
done
mkdir "$F/kernels/6.18.63-1.fc41"; : > "$F/kernels/6.18.63-1.fc41/vmlinuz"   # stock folder: not offered, incomplete

# ---- fake dom0 tools -------------------------------------------------------
cat > "$F/bin/qvm-check" << 'EOS'
#!/bin/sh
run=; while [ "${1#-}" != "$1" ]; do [ "$1" = --running ] && run=1; shift; done
[ -d "$FAKE/q/$1" ] || exit 1
[ -z "$run" ] || [ "$(cat "$FAKE/q/$1/state" 2> /dev/null)" = running ]
EOS
cat > "$F/bin/qvm-create" << 'EOS'
#!/bin/sh
echo "qvm-create $*" >> "$FAKE/calls"
for a; do N=$a; done
[ ! -d "$FAKE/q/$N" ] || { echo "exists" >&2; exit 1; }
mkdir "$FAKE/q/$N"; echo halted > "$FAKE/q/$N/state"; echo StandaloneVM > "$FAKE/q/$N/klass"
echo False > "$FAKE/q/$N/provides_network"
k=1; [ -f "$FAKE/ipn" ] && k=$(cat "$FAKE/ipn"); k=$((k + 1)); echo $k > "$FAKE/ipn"
echo "10.137.0.$k" > "$FAKE/q/$N/ip"
for a; do case $a in kernel=*) echo "${a#kernel=}" > "$FAKE/q/$N/kernel" ;; esac; done
EOS
cat > "$F/bin/qvm-prefs" << 'EOS'
#!/bin/sh
d=$FAKE/q/$1
[ -d "$d" ] || { echo "no such qube" >&2; exit 1; }
if [ $# -eq 2 ]; then
	case $2 in
	visible_gateway) [ -s "$d/netvm" ] && echo 10.137.0.72 ;;
	*) cat "$d/$2" 2> /dev/null ;;
	esac
	exit 0
fi
echo "qvm-prefs $*" >> "$FAKE/calls"
printf '%s\n' "$3" > "$d/$2"
EOS
cat > "$F/bin/qvm-features" << 'EOS'
#!/bin/sh
echo "qvm-features $*" >> "$FAKE/calls"
echo "$3 $2" >> "$FAKE/q/$1/features"
EOS
cat > "$F/bin/qvm-volume" << 'EOS'
#!/bin/sh
echo "qvm-volume $*" >> "$FAKE/calls"
op=$1; vol=${2%%:*}
case $op in
import)
	[ "$#" -eq 3 ] || { echo "unexpected options: $*" >&2; exit 1; }
	[ "$FAKE_IMPORT_FAIL" != "$vol" ] || { echo "Data import failed" >&2; exit 1; }
	[ "$(cat "$FAKE/q/$vol/state")" = halted ] || { echo "qube is running" >&2; exit 1; }
	cp "$3" "$FAKE/q/$vol/private.img"; wc -c < "$3" | tr -d ' ' > "$FAKE/q/$vol/private.size" ;;
resize) echo "$3" > "$FAKE/q/$vol/private.size" ;;
esac
EOS
cat > "$F/bin/qvm-kill" << 'EOS'
#!/bin/sh
echo "qvm-kill $*" >> "$FAKE/calls"; echo halted > "$FAKE/q/$1/state"
EOS
cat > "$F/bin/qvm-start" << 'EOS'
#!/bin/sh
echo "qvm-start $*" >> "$FAKE/calls"; echo running > "$FAKE/q/$1/state"
EOS
# qvm-run -p VM CMD  -> runs CMD in the fake work qube (stdin passes through)
cat > "$F/bin/qvm-run" << 'EOS'
#!/bin/sh
[ "$1" = -p ] || exit 2
[ "$2" = work ] || exit 3
shift 2
HOME=$FAKE/work exec sh -c "$1"
EOS
chmod +x "$F"/bin/*
export FAKE=$F FAKE_IMPORT_FAIL= PATH="$F/bin:$PATH" QCWG_KERNELS=$F/kernels TMPDIR=$F/tmp

# a fake already-existing upstream qube and an ordinary AppVM
for q in mirage-fw work-app; do mkdir "$F/q/$q"; echo halted > "$F/q/$q/state"; echo 10.137.0.72 > "$F/q/$q/ip"; done
echo AppVM > "$F/q/work-app/klass"; echo False > "$F/q/work-app/provides_network"
echo StandaloneVM > "$F/q/mirage-fw/klass"

# ---- fake configs in the work qube ---------------------------------------
key() { head -c 32 /dev/urandom | base64; }
mk() { # mk FILE ENDPOINT [nodns]
	mkdir -p "$(dirname "$1")"
	{
		printf '[Interface]\nPrivateKey = %s\nAddress = 10.2.0.2/32\n' "$(key)"
		[ "$3" = nodns ] || printf 'DNS = 10.2.0.1\n'
		printf '[Peer]\nPublicKey = %s\nAllowedIPs = 0.0.0.0/0\nEndpoint = %s:51820\n' "$(key)" "$2"
	} > "$1"
}
W=$F/work
mk "$W/vpn-a/a1.conf" 192.0.2.1; mk "$W/vpn-a/a2.conf" 192.0.2.2
mk "$W/vpn-b/se1.conf" 192.0.2.3; mk "$W/vpn-b/se2.conf" 192.0.2.4; mk "$W/vpn-b/ch1.conf" 192.0.2.5
mk "$W/extra/x.conf" 192.0.2.6
mk "$W/vpn-bad/b1.conf" 192.0.2.7 nodns
mkdir "$W/vpn-empty"

run() { # run ANSWER... : one argument per line typed; output in $F/out, status in $F/rc
	: > "$F/calls"
	{ [ $# -eq 0 ] || printf '%s\n' "$@"; } | bash "$SCRIPT" > "$F/out" 2>&1
	echo $? > "$F/rc"
}
rc() { [ "$(cat "$F/rc")" = "$1" ]; }
called() { grep -q -- "$1" "$F/calls"; }
no_calls() { ! grep -q -- "$1" "$F/calls"; }
nofiles() { [ -z "$(find "$F/tmp" -mindepth 1 2> /dev/null)" ] && [ -z "$(ls -A "$W"/.qcwg-* 2> /dev/null)" ]; }
noesc() { ! grep -q "$(printf '\033')" "$F/out"; }
tl() { tar -tf "$F/q/$1/private.img" 2> /dev/null; }
reset() { rm -rf "$F"/q/sys-wg-*; echo 1 > "$F/ipn"; }

# ---- 1. two new qubes, own configs, defaults accepted ------------------------
# answers: count, kernel, upstream, | name, files, boot config | name, files, boot config | go, start
reset
run 2 '' '' '' '' '' '' '~/vpn-b/se*.conf ~/extra/x.conf' x y n
check "run 1 exits 0" rc 0
check "offered the qcwg kernels, not the stock folder" sh -c "grep -q 'qcwg qcwg-6.18.57 qcwg-6.18.63' $F/out && ! grep -q 6.18.63-1.fc41 $F/out"
check "sys-wg-a created on the newest, qcwg-6.18.63" called 'qvm-create -C StandaloneVM -l gray --property virt_mode=pvh --property kernel=qcwg-6.18.63 sys-wg-a'
check "sys-wg-b created" called 'qvm-create .* sys-wg-b'
check "no-default-kernelopts set on both" sh -c "[ \$(grep -c 'no-default-kernelopts 1' $F/calls) = 2 ]"
check "memory 256, maxmem 0, netvm mirage-fw, provides_network" sh -c "grep -q 'qvm-prefs sys-wg-a memory 256' $F/calls && grep -q 'qvm-prefs sys-wg-a maxmem 0' $F/calls && grep -q 'qvm-prefs sys-wg-a netvm mirage-fw' $F/calls && grep -q 'qvm-prefs sys-wg-a provides_network True' $F/calls"
check "kernelopts of a: its own IP and the gateway" grep -qx 'console=hvc0 rdinit=/sbin/init qip=10.137.0.2 qgw=10.137.0.72' "$F/q/sys-wg-a/kernelopts"
check "kernelopts of b: a different IP" grep -qx 'console=hvc0 rdinit=/sbin/init qip=10.137.0.3 qgw=10.137.0.72' "$F/q/sys-wg-b/kernelopts"
check "a holds exactly its own two configs" sh -c "[ \$(tar -tf $F/q/sys-wg-a/private.img | grep -c '\.conf\$') = 2 ] && tar -tf $F/q/sys-wg-a/private.img | grep -q 'wg/a1.conf' && ! tar -tf $F/q/sys-wg-a/private.img | grep -q se1"
check "b holds the pattern and the extra file only" sh -c "T=\$(tar -tf $F/q/sys-wg-b/private.img); echo \"\$T\" | grep -q wg/se1.conf && echo \"\$T\" | grep -q wg/se2.conf && echo \"\$T\" | grep -q wg/x.conf && ! echo \"\$T\" | grep -q -e ch1 -e a1"
check "b boots config x" sh -c "tar -xOf $F/q/sys-wg-b/private.img wg/default | grep -qx x"
check "import used no --size / --no-resize" sh -c "grep 'qvm-volume import' $F/calls | grep -qv -e '--size' -e '--no-resize'"
check "volume grown to 16 MiB after the import" sh -c "awk '/qvm-volume import sys-wg-a:private/{i=NR} /qvm-volume resize sys-wg-a:private 16777216/{r=NR} END{exit !(i&&r&&i<r)}' $F/calls && [ \$(cat $F/q/sys-wg-a/private.size) = 16777216 ]"
check "nothing started when asked not to" no_calls 'qvm-start'
check "no packed tar left in work, no temp left in dom0" nofiles

# ---- 2. start the first one when asked --------------------------------------
reset
run 1 '' '' '' '' '' y y
check "run 2 exits 0" rc 0
check "first qube started on request" called 'qvm-start sys-wg-a'

# ---- 3. update an existing gateway; refuse a non-gateway --------------------
echo running > "$F/q/sys-wg-a/state"; : > "$F/q/sys-wg-a/features"; echo qcwg-6.18.57 > "$F/q/sys-wg-a/kernel"
echo True > "$F/q/sys-wg-a/provides_network"
run 1 '' '' work-app sys-wg-a y '' '' y n
check "run 3 exits 0" rc 0
check "a plain AppVM is refused as a gateway" grep -q 'work-app exists but is not a gateway' "$F/out"
check "running gateway is killed, nothing new is created" sh -c "grep -q 'qvm-kill sys-wg-a' $F/calls && ! grep -q qvm-create $F/calls"
check "update moves the qube to the chosen kernel" grep -qx qcwg-6.18.63 "$F/q/sys-wg-a/kernel"
check "update sets the missing feature" grep -q 'no-default-kernelopts' "$F/q/sys-wg-a/features"
check "update re-imported the configs" sh -c "tar -tf $F/q/sys-wg-a/private.img | grep -q a1.conf"

# ---- 4. bad input: nothing is created ---------------------------------------
reset
run 1 '' '' '' '~/vpn-bad' '' y
check "config without DNS stops the run" rc 1
check "...with the reason shown" grep -q 'no IPv4 DNS line' "$F/out"
check "...nothing created" no_calls 'qvm-create'
check "...nothing left behind" nofiles

run 1 '' '' '' '~/nope' '' y
check "missing folder stops the run" rc 1
check "...nothing created" no_calls 'qvm-create'

run 1 '' '' '' '~/vpn-empty' '' y
check "folder without .conf files stops the run" rc 1
check "...nothing created" no_calls 'qvm-create'

run 1 '' '' '' '~/vpn-a' nosuchconfig y
check "unknown boot config name stops the run" rc 1
check "...nothing created" no_calls 'qvm-create'

run 1 '' '' '' '~/vpn-a' '' n
check "answering no at the end creates nothing" rc 0
check "...says so" grep -q 'Nothing was created' "$F/out"
check "...and removes the packed tar" nofiles

# ---- 5. questions are validated ---------------------------------------------
run 0 x 27 1 nope-kernel '' nosuchnet '' Sys_A sys-wg-a '~/vpn-a' '' n
check "bad count is re-asked" grep -q 'a number from 1 to 26' "$F/out"
check "bad kernel folder is re-asked" grep -q 'must hold vmlinuz' "$F/out"
check "bad upstream is re-asked" grep -q 'no qube called nosuchnet' "$F/out"
check "bad name is re-asked" grep -q 'lowercase letters' "$F/out"
run 2 '' '' '' '~/vpn-a' '' sys-wg-a
check "a name used twice is refused" grep -q 'already used above' "$F/out"
run
check "end of input is fatal, not a loop" rc 1

# ---- 6. hostile input -------------------------------------------------------
rm -f "$F/pwned"
run 1 '' '' '' "'; touch $F/pwned; '" '' y
check "shell metacharacters in the file spec do nothing" sh -c "[ ! -e $F/pwned ]"
check "...and the run stops" rc 1

mkdir -p "$F/evilrepo"
printf '#!/bin/sh\nprintf "\\033[31mboom\\033]0;title\\007\\n"\nexit 1\n' > "$F/evilrepo/mkvpn.sh"
QCWG_REPO=$F/evilrepo run 1 '' '' '' '~/vpn-a' ''
check "terminal escape codes from work are stripped" noesc
check "...but the text is still shown" grep -q boom "$F/out"

# ---- 7. a failing import --------------------------------------------------------
reset
FAKE_IMPORT_FAIL=sys-wg-a run 1 '' '' '' '~/vpn-a' '' y
check "failed import stops with an error" rc 1
check "...and still removes the packed tar from work and dom0" nofiles

echo
echo "$n_ok passed, $n_bad failed"
[ "$n_bad" -eq 0 ]
