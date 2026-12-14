#!/bin/sh
# Tests for the input hardening: the config grammar (qvpn and mkvpn.sh), the config
# archive check, conntrack flushing, the qvif-up/down arguments, and the build.sh
# rootfs hash gate. Needs root (network namespaces), nft, python3, and ./qlink (make).
# Everything runs against GNU tar/mawk; busybox's tar and awk are NOT exercised here.
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/run" "$T/sys/net" "$T/c"
export TLOG=$T/calls.log T
: > "$TLOG"

if [ -x "$HERE/nftb/bin/nft" ]; then
	cp "$HERE/nft-wrapper" "$T/bin/nft"; export NFTB=$HERE/nftb
else
	ln -s "$(command -v nft)" "$T/bin/nft"
fi
for s in ifconfig modprobe ping; do
	printf '#!/bin/sh\necho "%s $*" >> $TLOG\n' "$s" > "$T/bin/$s"
done
cat > "$T/bin/route" << 'EOF'
#!/bin/sh
if [ "$1" = "-n" ]; then
	echo "Kernel IP routing table"
	echo "Destination     Gateway         Genmask         Flags Metric Ref    Use Iface"
	echo "0.0.0.0         10.137.0.72     0.0.0.0         UG    0      0        0 eth0"
else echo "route $*" >> $TLOG; fi
EOF
cat > "$T/bin/qlink" << 'EOF'
#!/bin/sh
echo "qlink $*" >> $TLOG
case $1 in add) mkdir -p "$T/sys/net/$2" ;; del) rmdir "$T/sys/net/$2" 2> /dev/null ;; esac
exit 0
EOF
cat > "$T/bin/wg" << 'EOF'
#!/bin/sh
case "$1 $2" in
"setconf wg0") cp "$3" "$TLOG.setconf" ;;
"show wg0") case $3 in peers) echo PEERKEY= ;; latest-handshakes) printf 'PEERKEY=\t%s\n' "$(date +%s)" ;; esac ;;
esac
EOF
chmod +x "$T"/bin/*

export PATH=$T/bin:$HERE:/usr/bin:/bin
export QVPN_PATH=$T/bin:/usr/bin:/bin QVPN_STATE=$T/run QVPN_SYSNET=$T/sys/net QVPN_RESOLV=$T/resolv.conf
export QVPN_CMDLINE=$T/cmdline
echo "console=hvc0 rdinit=/sbin/init qip=10.137.0.81 qgw=10.137.0.72" > "$T/cmdline"
echo 10.137.0.72 > "$T/run/qgw"
q=$HERE/qvpn
mt() { python3 -I "$HERE/tests/mktar.py" "$@"; }

n_ok=0; n_bad=0
check() { d=$1; shift; if "$@" > /dev/null 2>&1; then echo "ok   $d"; n_ok=$((n_ok + 1)); else echo "FAIL $d"; n_bad=$((n_bad + 1)); fi; }
# qv TAR args...: run qvpn against an archive, with a fresh extraction folder
qvl() { tar=$1; shift; rm -rf "$T/run/vpn"; QVPN_ROOT=$T/run/vpn QVPN_DEV=$tar "$q" "$@"; }
qv() { tar=$1; shift; qvl "$tar" list > /dev/null 2>&1; QVPN_ROOT=$T/run/vpn QVPN_DEV=$tar "$q" "$@"; }

key() { head -c 32 /dev/urandom | base64; }
K1=$(key); K2=$(key); K3=$(key)
base() {
	printf '[Interface]\nPrivateKey = %s\nAddress = 10.2.0.2/32\nDNS = 10.2.0.1\n[Peer]\nPublicKey = %s\nAllowedIPs = 0.0.0.0/0\nEndpoint = 192.0.2.10:51820\n' "$K1" "$K2"
}

echo "== config archive check (qvpn)"
base > "$T/c/a.conf"
mt "$T/good.tar" dir:wg file:wg/a.conf:"$T/c/a.conf" text:wg/default:a
qvl "$T/good.tar" list > "$T/o" 2>&1
check "a normal archive is accepted and its config listed" grep -qw a "$T/o"
mt "$T/goodpad.tar" dir:wg file:wg/a.conf:"$T/c/a.conf" text:wg/default:a pad:16777216
qvl "$T/goodpad.tar" list > "$T/o" 2>&1
check "good archive padded to a 16 MiB volume: accepted" grep -qw a "$T/o"

mkdir -p "$T/outside"
for spec in \
	"symlink to /etc/passwd|sym:wg/b.conf:/etc/passwd" \
	"symlink then a file through it|sym:wg/x:$T/outside file:wg/x/pwn.conf:$T/c/a.conf" \
	"hard link|hard:wg/b.conf:wg/a.conf" \
	"path traversal|text:../escape:x" \
	"absolute path|text:$T/outside/abs.conf:x" \
	"extra directory|dir:wg/sub text:wg/sub/b.conf:x" \
	"upper-case name|text:wg/A.conf:x" \
	"character device|chr:wg/b.conf" \
	"file over 64 KiB|big:wg/b.conf:70000"; do
	desc=${spec%%|*}; members=${spec#*|}
	# shellcheck disable=SC2086
	mt "$T/bad.tar" dir:wg file:wg/a.conf:"$T/c/a.conf" $members
	rm -f "$T/outside/pwn.conf" "$T/outside/abs.conf" "$T/escape"
	qvl "$T/bad.tar" list > "$T/o" 2>&1
	check "refused: $desc" grep -q 'refusing invalid' "$T/o"
	check "  ...nothing extracted or created outside" sh -c "[ ! -e '$T/run/vpn/wg/a.conf' ] && [ -z \"\$(ls -A '$T/outside')\" ] && [ ! -e '$T/escape' ] && [ ! -e '$T/run/escape' ]"
done
mt "$T/sp.tar" dir:wg file:wg/a.conf:"$T/c/a.conf" "text:wg/a b.conf:x"
qvl "$T/sp.tar" list > "$T/o" 2>&1
check "refused: a file name with a space" grep -q 'refusing invalid' "$T/o"
head -c 16777216 /dev/zero > "$T/zero.img"
qvl "$T/zero.img" list > "$T/o" 2>&1
check "refused: a volume of zeros (no archive)" grep -q 'refusing invalid' "$T/o"
mt "$T/onlydir.tar" dir:wg
qvl "$T/onlydir.tar" list > "$T/o" 2>&1
check "refused: an archive with no config" grep -q 'refusing invalid' "$T/o"

echo "== config grammar (qvpn parse, mkvpn.sh): same verdict in both"
# conf_case DESC accept|reject SED-EXPR [qvpn-only]
conf_case() {
	desc=$1; want=$2; expr=$3; only=${4:-}
	base | sed "$expr" > "$T/c/t.conf"
	mt "$T/t.tar" dir:wg file:wg/t.conf:"$T/c/t.conf"
	qv "$T/t.tar" parse t > "$T/o" 2>&1; qrc=$?
	rm -rf "$T/m"; mkdir "$T/m"; cp "$T/c/t.conf" "$T/m/t.conf"
	sh "$HERE/mkvpn.sh" -d "$T/m" -o "$T/m.tar" -q x > "$T/mo" 2>&1; mrc=$?
	if [ "$want" = accept ]; then
		check "accepted by qvpn: $desc" [ $qrc -eq 0 ]
		[ -n "$only" ] || check "accepted by mkvpn.sh: $desc" [ $mrc -eq 0 ]
	else
		check "rejected by qvpn: $desc" [ $qrc -ne 0 ]
		[ -n "$only" ] || check "rejected by mkvpn.sh: $desc" [ $mrc -ne 0 ]
	fi
}
conf_case "plain config" accept 's/^$//'
conf_case "CRLF line endings" accept 's/$/\r/'
conf_case "Proton-style comments" accept '1i\
# Bouncing = 1\
# NetShield = 0
s/^DNS = \(.*\)$/DNS = \1 # trailing comment/'
conf_case "IPv6 entries beside IPv4" accept 's/^Address = .*/Address = 10.2.0.2\/32, fd00::2\/128/;s/^DNS = .*/DNS = 10.2.0.1, 2606:4700::1111/;s/^AllowedIPs = .*/AllowedIPs = 0.0.0.0\/0, ::\/0/'
conf_case "MTU, keepalive, listen port, PostUp (stripped later)" accept '/^AllowedIPs/a\
PersistentKeepalive = 25
/^Address/a\
MTU = 1280\
ListenPort = 51820\
PostUp = echo hi'
conf_case "lower-case keys, tabs" accept 's/^PrivateKey = /privatekey\t=\t/'
conf_case "DNS carries nft syntax" reject 's/^DNS = .*/DNS = 10.2.0.1;oifname"eth0"accept/'
conf_case "DNS tries to close the chain" reject 's/^DNS = .*/DNS = 10.2.0.1}/'
conf_case "DNS octet over 255" reject 's/^DNS = .*/DNS = 10.2.0.300/'
conf_case "DNS is loopback" reject 's/^DNS = .*/DNS = 127.0.0.1/'
conf_case "DNS equals the endpoint" reject 's/^DNS = .*/DNS = 192.0.2.10/'
conf_case "DNS equals the uplink gateway" reject 's/^DNS = .*/DNS = 10.137.0.72/' qvpn-only
conf_case "endpoint with trailing nft syntax" reject 's/^Endpoint = .*/Endpoint = 192.0.2.10:51820;drop/'
conf_case "endpoint port 0" reject 's/^Endpoint = .*/Endpoint = 192.0.2.10:0/'
conf_case "endpoint port 70000" reject 's/^Endpoint = .*/Endpoint = 192.0.2.10:70000/'
conf_case "endpoint 0.0.0.0" reject 's/^Endpoint = .*/Endpoint = 0.0.0.0:51820/'
conf_case "endpoint is the uplink gateway" reject 's/^Endpoint = .*/Endpoint = 10.137.0.72:51820/' qvpn-only
conf_case "address prefix 33" reject 's/^Address = .*/Address = 10.2.0.2\/33/'
conf_case "MTU 100" reject '/^Address/a\
MTU = 100'
conf_case "unknown [Interface] key" reject '/^Address/a\
Foo = bar'
conf_case "unknown [Peer] key" reject '/^AllowedIPs/a\
Foo = bar'
conf_case "unknown section" reject '$a\
[Extra]'
conf_case "second peer" reject '$a\
[Peer]\
PublicKey = '"$K3"'\
AllowedIPs = 10.9.0.0/24\
Endpoint = 192.0.2.99:51820'
conf_case "duplicate PrivateKey" reject '/^PrivateKey/p'
conf_case "private key too short" reject 's/^PrivateKey = .*/PrivateKey = AAAA/'
conf_case "line without =" reject '$a\
garbage'
conf_case "only IPv6 AllowedIPs" reject 's/^AllowedIPs = .*/AllowedIPs = ::\/0/'

echo "== wg setconf never sees wg-quick keys"
base | sed '/^Address/a\
MTU = 1280\
PostUp = touch /tmp/pwned\
SaveConfig = true' > "$T/c/p.conf"
base | sed 's/^Endpoint = .*/Endpoint = 192.0.2.20:51820/' > "$T/c/q.conf"
mt "$T/p.tar" dir:wg file:wg/p.conf:"$T/c/p.conf" file:wg/q.conf:"$T/c/q.conf" text:wg/default:p
rm -rf "$T/run/vpn"; rm -f "$TLOG.setconf"; : > "$TLOG"
QVPN_ROOT=$T/run/vpn QVPN_DEV=$T/p.tar unshare -n sh -c "'$q' closed && '$q' boot && cp '$TLOG' '$T/log-boot' && cp '$TLOG.setconf' '$T/setconf-boot' && '$q' use q" > "$T/o" 2>&1
check "boot with such a config reaches wg setconf" [ -s "$T/setconf-boot" ]
check "setconf input has no PostUp / SaveConfig / Address / DNS / MTU" sh -c "! grep -i -E '^(postup|saveconfig|address|dns|mtu)' '$T/setconf-boot'"
check "setconf input keeps the keys and the peer" sh -c "grep -q '^PrivateKey' '$T/setconf-boot' && grep -q '^PublicKey' '$T/setconf-boot' && grep -q '^Endpoint = 192.0.2.10:51820' '$T/setconf-boot'"
check "the temporary wg config is removed" sh -c "[ ! -e '$T/run/qvpn.wg' ]"
check "boot flushes conntrack after wg0 is configured and before the default routes" awk '
	/^ifconfig wg0/ { up = NR }
	/^qlink flush-ct/ && up { fl = NR }
	/^route add -net 0.0.0.0 / && fl && !rt { rt = NR }
	END { exit !(up && fl && rt && up < fl && fl < rt) }' "$T/log-boot"

echo "== switching with 'qvpn use' (same netns as above)"
check "the switch recreates wg0 (del, then a second add)" awk '
	/^qlink add wg0/ { a++ }
	/^qlink del wg0/ && a == 1 { d = NR }
	/^qlink add wg0/ && a == 2 { e = NR }
	END { exit !(d && e && d < e) }' "$TLOG"
check "the switch flushes conntrack again" sh -c "[ \$(grep -c '^qlink flush-ct' '$TLOG') -gt \$(grep -c '^qlink flush-ct' '$T/log-boot') ]"
check "the second config is the one handed to wg" grep -q '^Endpoint = 192.0.2.20:51820' "$TLOG.setconf"
check "the switch routes the new endpoint out of the uplink" grep -q '^route add -host 192.0.2.20 gw 10.137.0.72 dev eth0' "$TLOG"

echo "== the ruleset never contains config text it did not validate"
base | sed 's/^DNS = .*/DNS = 10.2.0.1;oifname"eth0"accept/' > "$T/c/i.conf"
mt "$T/i.tar" dir:wg file:wg/i.conf:"$T/c/i.conf"
qv "$T/i.tar" ruleset i > "$T/o" 2>&1; rc=$?
check "an injecting config makes 'qvpn ruleset' fail" [ $rc -ne 0 ]
check "...and no ruleset is printed" sh -c "! grep -q '^table inet qvpn' '$T/o'"
qv "$T/good.tar" ruleset a > "$T/o" 2>&1
check "ruleset for a good config has the endpoint rule" grep -q 'ip daddr 192.0.2.10 udp dport 51820 accept' "$T/o"

echo "== conntrack flush (qlink flush-ct)"
if [ -x "$HERE/qlink" ]; then
	cat > "$T/ct.py" << 'EOF'
import fcntl, socket, struct, subprocess, sys, time
# bring lo up, make conntrack track UDP, create flows, flush, count
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
ifr = struct.pack("16sH14s", b"lo", 0, b"")
fl = struct.unpack("16sH14s", fcntl.ioctl(s, 0x8913, ifr))[1]
fcntl.ioctl(s, 0x8914, struct.pack("16sH14s", b"lo", fl | 1, b""))
subprocess.run(["nft", "add", "table", "ip", "t"], check=True)
subprocess.run(["nft", "add", "chain", "ip", "t", "c", "{ type filter hook output priority 0 ; }"], check=True)
subprocess.run(["nft", "add", "rule", "ip", "t", "c", "ct", "state", "new", "accept"], check=True)
for i in range(5):
    c = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    c.sendto(b"x", ("127.0.0.1", 40000 + i))
def count():
    try:
        return len(open("/proc/net/nf_conntrack").read().splitlines())
    except OSError:
        return -1
before = count()
if before < 1:
    print("SKIP: no conntrack entries (kernel without nf_conntrack?)"); sys.exit(77)
r = subprocess.run([sys.argv[1], "flush-ct"])
time.sleep(0.2)
after = count()
print("before", before, "after", after, "rc", r.returncode)
sys.exit(0 if r.returncode == 0 and after == 0 else 1)
EOF
	unshare -n python3 -I "$T/ct.py" "$HERE/qlink" > "$T/o" 2>&1; rc=$?
	if [ $rc -eq 77 ]; then echo "skip conntrack flush: $(cat "$T/o")"; else check "flush-ct empties the conntrack table" [ $rc -eq 0 ]; sed 's/^/     /' "$T/o"; fi
else
	echo "skip conntrack flush: no ./qlink (run make)"
fi

echo "== qvif-up / qvif-down arguments"
mkdir -p "$T/sys/net/vif7.0"
# hostile names that EXIST under the fake /sys, so only the name check can refuse them
mkdir -p "$T/sys/net/vif7.0; reboot" "$T/sys/etc"
echo 10.137.0.81 > "$T/run/qvgw"
unshare -n sh -c "
	QVPN_ROOT=$T/run/vpn QVPN_DEV=$T/good.tar '$q' closed > /dev/null 2>&1
	: > '$TLOG'
	sh '$HERE/qvif-up' 'vif7.0; reboot' 10.137.0.20 > '$T/o1' 2>&1; echo \$? > '$T/rc1'
	sh '$HERE/qvif-up' ../etc 10.137.0.20 > '$T/o2' 2>&1; echo \$? > '$T/rc2'
	sh '$HERE/qvif-up' vif7.0 '10.137.0.20;drop' > '$T/o3' 2>&1; echo \$? > '$T/rc3'
	sh '$HERE/qvif-up' vif7.0 010.137.0.20 > '$T/o4' 2>&1; echo \$? > '$T/rc4'
	cp '$TLOG' '$T/log-bad'
	: > '$TLOG'
	sh '$HERE/qvif-up' vif7.0 10.137.0.20 > '$T/o5' 2>&1; echo \$? > '$T/rc5'
	nft list set inet qvpn allowed > '$T/set1' 2>&1
	sh '$HERE/qvif-down' 'vif7.0 x' 10.137.0.20 > '$T/o6' 2>&1; echo \$? > '$T/rc6'
	sh '$HERE/qvif-down' vif7.0 10.137.0.20 > '$T/o7' 2>&1; echo \$? > '$T/rc7'
	nft list set inet qvpn allowed > '$T/set2' 2>&1
"
check "qvif-up refuses a vif name with shell syntax" [ "$(cat "$T/rc1")" = 1 ]
check "qvif-up refuses a vif name with a path" [ "$(cat "$T/rc2")" = 1 ]
check "qvif-up refuses a client address with nft syntax" [ "$(cat "$T/rc3")" = 1 ]
check "qvif-up refuses a client address with a leading zero" [ "$(cat "$T/rc4")" = 1 ]
check "...and none of those added a route" sh -c "! grep -q 'route add' '$T/log-bad'"
check "qvif-up accepts a valid vif and address" [ "$(cat "$T/rc5")" = 0 ]
check "...adds the host route" grep -q 'route add -host 10.137.0.20 dev vif7.0' "$TLOG"
check "...and the (vif . address) pair to the allow-set" grep -q '"vif7.0" . 10.137.0.20' "$T/set1"
check "qvif-down refuses a vif name with a space" [ "$(cat "$T/rc6")" = 1 ]
check "qvif-down removes the pair" sh -c "! grep -q '10.137.0.20' '$T/set2'"

echo "== build.sh rootfs hash gate"
mkdir -p "$T/b"
printf '#!/bin/sh\nexit 0\n' > "$T/b/cpio"; chmod +x "$T/b/cpio"
echo "not a real rootfs" > "$T/b/rootfs64.gz"
GOOD=$(sha256sum "$T/b/rootfs64.gz" | awk '{print $1}')
(cd "$HERE" && PATH=$T/b:$PATH OUT=$T/b/out sh build.sh "$T/b/rootfs64.gz" > "$T/o" 2>&1); rc=$?
check "a rootfs that is not the pinned one is refused" sh -c "[ $rc -ne 0 ] && grep -q 'SHA-256 mismatch' '$T/o'"
(cd "$HERE" && PATH=$T/b:$PATH OUT=$T/b/out ROOTFS_SHA256=zzzz sh build.sh "$T/b/rootfs64.gz" > "$T/o" 2>&1); rc=$?
check "a malformed ROOTFS_SHA256 is refused" sh -c "[ $rc -ne 0 ] && grep -q 'invalid ROOTFS_SHA256' '$T/o'"
(cd "$HERE" && PATH=$T/b:$PATH OUT=$T/b/out ROOTFS_SHA256=$GOOD sh build.sh "$T/b/rootfs64.gz" > "$T/o" 2>&1)
check "the matching override passes the hash gate" grep -q "build: verified .* (sha256 $GOOD)" "$T/o"
UP=$(printf '%s' "$GOOD" | tr 'a-f' 'A-F')
(cd "$HERE" && PATH=$T/b:$PATH OUT=$T/b/out ROOTFS_SHA256=$UP sh build.sh "$T/b/rootfs64.gz" > "$T/o" 2>&1)
check "upper-case hex in the override is accepted" grep -q "build: verified" "$T/o"

echo
echo "$n_ok passed, $n_bad failed"
[ "$n_bad" -eq 0 ]
