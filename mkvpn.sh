#!/bin/sh
# mkvpn.sh - pack WireGuard configs into vpn.tar for the gateway qube.
#
# Put any number of WireGuard .conf files (ProtonVPN or any other provider) in
# ~/vpn/ and run:
#       sh mkvpn.sh
# Each file becomes a config named after its file name (lowercased), e.g.
# "Proton-CH#12.conf" -> "proton-ch-12". It checks the keys, resolves a
# hostname Endpoint to an IPv4 address (the kill switch needs the literal
# address), and prints the dom0 commands that load the tar into the qube.
#
#   sh mkvpn.sh [-d DIR] [-o FILE] [-q QUBE] [-D DEFAULTNAME]
#       -d DIR      folder with the .conf files        (default ~/vpn)
#       -o FILE     tar to write                       (default ~/vpn.tar)
#       -q QUBE     name of the gateway qube           (default sys-vpn)
#       -D NAME     config used at boot unless the kernel option qwg=NAME
#                   says otherwise                     (default: first one)
set -e
DIR=$HOME/vpn
OUT=$HOME/vpn.tar
QUBE=sys-vpn
DEF=

while getopts d:o:q:D:h o; do
	case $o in
	d) DIR=$OPTARG ;;
	o) OUT=$OPTARG ;;
	q) QUBE=$OPTARG ;;
	D) DEF=$OPTARG ;;
	*) sed -n '2,19p' "$0"; exit 2 ;;
	esac
done

[ -d "$DIR" ] || { echo "mkvpn: put your .conf files in $DIR first (mkdir $DIR)"; exit 1; }
umask 077
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir "$T/wg"

iskey() {
	printf '%s\n' "$1" | awk 'length($0) == 44 && $0 ~ /^[A-Za-z0-9+\/]+[AEIMQUYcgkosw048]=$/ { ok = 1 } END { exit !ok }' &&
		[ "$(printf '%s' "$1" | base64 -d 2>/dev/null | wc -c)" -eq 32 ]
}

usable_v4() {
	printf '%s\n' "$1" | awk -F. '
		NF != 4 { exit 1 }
		{
			for (i = 1; i <= 4; i++) {
				if ($i !~ /^(0|[1-9][0-9]*)$/) exit 1
				if ($i + 0 > 255) exit 1
			}
			a = $1 + 0
			if (a == 0 || a == 127 || a >= 224) exit 1
			exit 0
		}
	'
}

# Validate structure, sections, known keys, CIDRs, MTU, and extract fields cleanly
# (stripping CR, tabs, spaces, and inline # comments).
inspect_conf() {
	awk '
	function trim_all(s) { gsub(/[[:space:]]+/, "", s); return s }
	function is_v4(s,    n, p, i, v) {
		n = split(s, p, ".")
		if (n != 4) return 0
		for (i = 1; i <= 4; i++) {
			if (p[i] !~ /^(0|[1-9][0-9]*)$/) return 0
			v = p[i] + 0
			if (v > 255) return 0
		}
		return 1
	}
	function is_usable_v4(s,    p, a) {
		if (!is_v4(s)) return 0
		split(s, p, ".")
		a = p[1] + 0
		if (a == 0 || a == 127 || a >= 224) return 0
		return 1
	}
	function is_v4_cidr(s, minp, req_usable,    idx, ip, pr) {
		idx = index(s, "/")
		if (idx == 0) {
			return req_usable ? is_usable_v4(s) : is_v4(s)
		}
		ip = substr(s, 1, idx - 1)
		pr = substr(s, idx + 1)
		if (pr !~ /^(0|[1-9][0-9]*)$/) return 0
		if (pr + 0 < minp || pr + 0 > 32) return 0
		return req_usable ? is_usable_v4(ip) : is_v4(ip)
	}
	{
		gsub(/\r/, "")
		sub(/#.*/, "")
		line = $0
		sub(/^[[:space:]]+/, "", line)
		sub(/[[:space:]]+$/, "", line)
		if (line == "") next
		if (line ~ /^\[.*\]$/) {
			sec = tolower(line)
			if (sec == "[interface]") { has_if = 1; next }
			if (sec == "[peer]") { peers++; next }
			err = "unknown section " line
			exit
		}
		eq = index(line, "=")
		if (eq == 0) { err = "malformed line: " line; exit }
		k = tolower(trim_all(substr(line, 1, eq - 1)))
		rawv = substr(line, eq + 1)
		sub(/^[[:space:]]+/, "", rawv)
		sub(/[[:space:]]+$/, "", rawv)
		v = trim_all(rawv)

		if (sec == "[interface]") {
			if (k == "privatekey") { if (priv != "") { err = "duplicate PrivateKey"; exit } priv = v }
			else if (k == "address") {
				m = split(v, arr, ",")
				for (i = 1; i <= m; i++) {
					if (arr[i] == "" || index(arr[i], ":") > 0) continue
					if (!is_v4_cidr(arr[i], 1, 1)) { err = "invalid IPv4 Address '\''" arr[i] "'\''"; exit }
					if (addr == "") addr = arr[i]
				}
			} else if (k == "dns") {
				m = split(v, arr, ",")
				for (i = 1; i <= m; i++) {
					if (arr[i] == "" || index(arr[i], ":") > 0) continue
					if (!is_usable_v4(arr[i])) { err = "invalid IPv4 DNS '\''" arr[i] "'\''"; exit }
					if (dns == "") dns = arr[i]
				}
			} else if (k == "mtu") {
				if (v !~ /^[1-9][0-9]*$/ || v + 0 < 576 || v + 0 > 9000) { err = "invalid MTU '\''" v "'\''"; exit }
				mtu = v
			} else if (k == "listenport") {
				if (v !~ /^[1-9][0-9]*$/ || v + 0 > 65535) { err = "invalid ListenPort '\''" v "'\''"; exit }
			} else if (k ~ /^(fwmark|table|preup|postup|predown|postdown|saveconfig)$/) {
				# stripped by qvpn before wg setconf
			} else {
				err = "unknown [Interface] key '\''" k "'\''"; exit
			}
		} else if (sec == "[peer]") {
			if (k == "publickey") { if (pub != "" && peers == 1) { err = "duplicate PublicKey"; exit } pub = v }
			else if (k == "presharedkey") { psk = v }
			else if (k == "endpoint") { ep = v }
			else if (k == "allowedips") {
				m = split(v, arr, ",")
				for (i = 1; i <= m; i++) {
					if (arr[i] == "" || index(arr[i], ":") > 0) continue
					if (!is_v4_cidr(arr[i], 0, 0)) { err = "invalid IPv4 AllowedIPs '\''" arr[i] "'\''"; exit }
					v4_allowed++
					if (arr[i] == "0.0.0.0/0") full_v4 = 1
					if (arr[i] == "0.0.0.0/1") half0 = 1
					if (arr[i] == "128.0.0.0/1") half1 = 1
				}
			} else if (k == "persistentkeepalive") {
				if (v !~ /^(off|0|[1-9][0-9]*)$/ || (v ~ /^[0-9]+$/ && v + 0 > 65535)) {
					err = "invalid PersistentKeepalive '\''" v "'\''"; exit
				}
			} else {
				err = "unknown [Peer] key '\''" k "'\''"; exit
			}
		} else {
			err = "key outside section: " k; exit
		}
	}
	END {
		if (err != "") { print "ERR|" err; exit }
		if (!has_if) { print "ERR|missing [Interface] section"; exit }
		if (peers != 1) { print "ERR|must have exactly one [Peer] section (found " (peers + 0) ")"; exit }
		if (half0 && half1) full_v4 = 1
		print "OK|" priv "|" pub "|" psk "|" addr "|" dns "|" mtu "|" ep "|" (v4_allowed + 0) "|" (full_v4 + 0)
	}
	' "$1"
}

n=0
bad=0
list=
for f in "$DIR"/*.conf; do
	[ -f "$f" ] || continue
	base=${f##*/}
	base=${base%.conf}
	name=$(printf '%s' "$base" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9_-' '-' | cut -c1-24)
	[ -n "$name" ] || { echo "  $base: empty name, skipped"; continue; }
	if [ -e "$T/wg/$name.conf" ]; then
		echo "  $base: becomes '$name', which is already used - rename one file"
		bad=1
		continue
	fi

	res=$(inspect_conf "$f")
	tag=${res%%|*}
	rest=${res#*|}
	if [ "$tag" != OK ]; then
		echo "  $base: $rest"
		bad=1
		continue
	fi
	# Parse pipe-separated fields safely (even when optional fields like psk/mtu are empty!)
	key=${rest%%|*}; rest=${rest#*|}
	pub=${rest%%|*}; rest=${rest#*|}
	psk=${rest%%|*}; rest=${rest#*|}
	addr=${rest%%|*}; rest=${rest#*|}
	dns=${rest%%|*}; rest=${rest#*|}
	_mtu=${rest%%|*}; rest=${rest#*|}
	ep=${rest%%|*}; rest=${rest#*|}
	v4_allowed=${rest%%|*}; full_v4=${rest#*|}

	iskey "$key" || { echo "  $base: PrivateKey missing or not a valid key"; bad=1; continue; }
	iskey "$pub" || { echo "  $base: PublicKey missing or not a valid key"; bad=1; continue; }
	if [ -n "$psk" ] && ! iskey "$psk"; then
		echo "  $base: PresharedKey is not a valid 32-byte key"; bad=1; continue
	fi
	[ -n "$addr" ] || { echo "  $base: no IPv4 Address"; bad=1; continue; }
	[ -n "$dns" ] || { echo "  $base: no IPv4 DNS line (the gateway only ever uses the VPN's DNS)"; bad=1; continue; }

	case $ep in
	*:*) host=${ep%:*}; port=${ep##*:} ;;
	*) echo "  $base: bad Endpoint '$ep'"; bad=1; continue ;;
	esac
	case $port in
	'' | 0* | *[!0-9]*) echo "  $base: bad Endpoint '$ep'"; bad=1; continue ;;
	esac
	if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
		echo "  $base: Endpoint port out of range in '$ep'"; bad=1; continue
	fi
	case $host in
	'' | *[!A-Za-z0-9.-]*) echo "  $base: invalid Endpoint host '$host'"; bad=1; continue ;;
	esac

	ip=$host
	if ! usable_v4 "$host"; then
		if printf '%s\n' "$host" | awk '/^[0-9.]+$/ { exit 0 } { exit 1 }'; then
			echo "  $base: unusable IPv4 Endpoint '$host'"; bad=1; continue
		fi
		ip=$(getent ahostsv4 "$host" 2>/dev/null | awk 'NR==1{print $1}')
		usable_v4 "$ip" || { echo "  $base: cannot resolve Endpoint host '$host' to a usable IPv4 address"; bad=1; continue; }
		echo "  $base: Endpoint $host -> $ip (re-run mkvpn.sh if the provider changes it)"
	fi
	if [ "$dns" = "$ip" ]; then
		echo "  $base: DNS ($dns) cannot equal Endpoint ($ip) (would route DNS out of the uplink)"
		bad=1
		continue
	fi
	if [ "$v4_allowed" -lt 1 ]; then
		echo "  $base: AllowedIPs has no IPv4 range"
		bad=1
		continue
	fi
	if [ "$full_v4" -ne 1 ]; then
		echo "  $base: WARNING AllowedIPs has no 0.0.0.0/0: the rest of the traffic would be blocked"
	fi

	awk -v ep="$ip:$port" '
		{
			gsub(/\r/, "")
			line = $0
			sub(/#.*/, "", line)
			if (line ~ /^[[:space:]]*[Ee][Nn][Dd][Pp][Oo][Ii][Nn][Tt][[:space:]]*=/) {
				print "Endpoint = " ep
				next
			}
			print $0
		}
	' "$f" > "$T/wg/$name.conf"
	n=$((n + 1))
	list="$list $name"
done

[ "$bad" -eq 0 ] || { echo "mkvpn: fix the problems above and run it again"; exit 1; }
[ "$n" -gt 0 ] || { echo "mkvpn: no .conf files in $DIR"; exit 1; }

[ -n "$DEF" ] || DEF=$(printf '%s\n' $list | head -n 1)
[ -f "$T/wg/$DEF.conf" ] || { echo "mkvpn: default '$DEF' is not one of:$list"; exit 1; }
printf '%s\n' "$DEF" > "$T/wg/default"

chmod 700 "$T/wg"
chmod 600 "$T/wg/"*
rm -f "$OUT"
tar --format=ustar --owner=0 --group=0 --numeric-owner -cf "$OUT" -C "$T" wg
chmod 600 "$OUT"

SRC=$(hostname)
echo
echo "Packed $n config(s) into $OUT:$list   (boot default: $DEF)"
echo
echo "Now in dom0 (the gateway qube must be stopped for the import):"
echo "    qvm-kill $QUBE"
echo "    qvm-run -p $SRC 'cat $OUT' > ~/vpn.tar"
echo "    qvm-volume import $QUBE:private ~/vpn.tar"
echo "    shred -u ~/vpn.tar"
echo "    qvm-volume resize $QUBE:private 16777216"
echo "    qvm-start $QUBE"
echo "(Qubes imports exactly as many bytes as the volume is long, so import first: the"
echo " volume becomes the size of the tar. The resize then grows it to 16 MiB, which only"
echo " silences Qubes' '120% full' warning; the tar stays at the start.)"
echo
echo "Then here:   shred -u $OUT     (it contains your private keys)"
echo "Pick another boot config later with the kernel option qwg=NAME, or switch live"
echo "on the gateway console with:  qvpn use NAME"
