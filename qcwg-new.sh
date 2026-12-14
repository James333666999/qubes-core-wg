#!/bin/bash
# qcwg-new.sh - create Qubes Core WG gateway qubes, each with its own VPN configs.
#
# Runs in dom0. It asks how many gateways you want, what to call them and which
# WireGuard .conf files each one gets, then creates the qubes, loads the configs
# and sets the kernel options (qip=, qgw=). Nothing is started unless you say so.
#
#   qvm-run -p work 'cat ~/qubes-core-wg/qcwg-new.sh' > ~/qcwg-new.sh
#   less ~/qcwg-new.sh                    # it runs in dom0: read it first
#   bash ~/qcwg-new.sh
#
# Needs, in the "work" qube: ~/qubes-core-wg/mkvpn.sh and your .conf files.
# Needs, in dom0: a kernel folder made for this repo (see the README, step 1),
# e.g. /var/lib/qubes/vm-kernels/qcwg-6.18.63 with vmlinuz, initramfs, modules.img.
#
# Config files for a qube are given as a folder in work (all its *.conf), or as
# files / patterns, e.g.   ~/vpn-a      or      ~/vpn/proton-CH*.conf ~/vpn/se.conf
# (no spaces in file names). The default is ~/vpn-NAME, with NAME without "sys-wg-".
#
# A qube that already exists is updated instead (configs re-imported, kernel
# options set), but only if it looks like a gateway: StandaloneVM that provides
# network. Re-running the script after a failure picks up where it stopped.
#
# Settings through the environment (all optional):
#   QCWG_WORK=work        the qube that holds mkvpn.sh and the .conf files
#   QCWG_REPO=PATH        mkvpn.sh's folder inside that qube (default ~/qubes-core-wg)
#   QCWG_KERNELS=DIR      dom0 kernel folders (default /var/lib/qubes/vm-kernels)
#   QCWG_LABEL=gray       label of new qubes
#   QCWG_MEMORY=256       MiB for each gateway (128 boots, 64 does not)
#
# Private keys: the configs are packed in work into ~/.qcwg-NAME.tar, copied to a
# private temp folder in dom0 and shredded on both sides as soon as they are imported
# (also if the script stops early). Your original .conf files stay where they are:
# shred them yourself when you are done.

set -u
umask 077

WORK=${QCWG_WORK:-work}
REPO=${QCWG_REPO:-}
KDIR=${QCWG_KERNELS:-/var/lib/qubes/vm-kernels}
LABEL=${QCWG_LABEL:-gray}
MEM=${QCWG_MEMORY:-256}
VOLSIZE=16777216
LETTERS=abcdefghijklmnopqrstuvwxyz

TMP=
PEND=" "          # qubes whose packed tar still sits in work

die() { echo "qcwg-new: $*" >&2; exit 1; }
warn() { echo "  ! $*" >&2; }

# qvm-run output goes to a terminal in dom0: drop everything but plain text.
clean() { LC_ALL=C tr -cd '\11\12\40-\176'; }

# quote one argument for the shell in the other qube
shq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

isv4() {
	local IFS=. o
	[[ ${1:-} =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
	for o in $1; do [ "$o" -le 255 ] || return 1; done
}

# ask VAR "question" [default]   (end of input is fatal, so nothing can loop forever)
ask() {
	local a
	if [ -n "${3:-}" ]; then printf '%s [%s]: ' "$2" "$3"; else printf '%s: ' "$2"; fi
	IFS= read -r a || { echo; die "no more input"; }
	[ -n "$a" ] || a=${3:-}
	printf -v "$1" '%s' "$a"
}

is_yes() { case ${1:-} in y | Y | yes | YES | Yes) return 0 ;; *) return 1 ;; esac; }

wipe_work() { # shred a packed tar in work
	qvm-run -p "$WORK" "f=\"\$HOME/.qcwg-$1.tar\"; [ ! -e \"\$f\" ] || shred -u \"\$f\"" > /dev/null 2>&1 && PEND=${PEND// $1 / }
}

cleanup() {
	local n
	if [ -n "$TMP" ] && [ -d "$TMP" ]; then
		find "$TMP" -type f -exec shred -u {} + 2> /dev/null
		rm -rf "$TMP"
	fi
	for n in $PEND; do
		wipe_work "$n" || echo "qcwg-new: could not remove ~/.qcwg-$n.tar in $WORK (it holds private keys): shred it by hand" >&2
	done
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

for c in qvm-create qvm-prefs qvm-features qvm-volume qvm-run qvm-check qvm-kill shred; do
	command -v "$c" > /dev/null 2>&1 || die "$c not found: this script is for dom0"
done
TMP=$(mktemp -d) || die "cannot make a temp folder"

# ---- the work-side helper: collects one qube's .conf files and packs them ----
# Sent to "sh -s" in work on stdin; arguments: NAME DEFAULT SPEC REPO
cat > "$TMP/pack.sh" << 'EOS'
set -e
umask 077
NAME=$1; DEF=$2; SPEC=$3
REPO=${4:-$HOME/qubes-core-wg}
[ -f "$REPO/mkvpn.sh" ] || { echo "no $REPO/mkvpn.sh in this qube (git clone / update qubes-core-wg there)"; exit 1; }
T=$(mktemp -d)
wipe() { [ -d "$T" ] && { find "$T" -type f -exec shred -u {} + 2> /dev/null; rm -rf "$T"; }; }
trap wipe EXIT
mkdir "$T/c"
set -f
EXP=
for w in $SPEC; do
	case $w in
	"~") w=$HOME ;;
	"~/"*) w=$HOME/${w#"~/"} ;;
	esac
	EXP="$EXP $w"
done
set +f
add() {
	case $1 in *.conf) ;; *) echo "not a .conf file: $1"; exit 1 ;; esac
	b=${1##*/}
	[ ! -e "$T/c/$b" ] || { echo "two files are named $b"; exit 1; }
	cp -- "$1" "$T/c/$b"
}
n=0
for f in $EXP; do
	if [ -d "$f" ]; then
		for g in "$f"/*.conf; do
			[ -f "$g" ] || continue
			add "$g"; n=$((n + 1))
		done
	elif [ -f "$f" ]; then
		add "$f"; n=$((n + 1))
	else
		echo "not found: $f"; exit 1
	fi
done
[ "$n" -gt 0 ] || { echo "no .conf files found in: $SPEC"; exit 1; }
OUT=$HOME/.qcwg-$NAME.tar
if [ -n "$DEF" ]; then set -- -D "$DEF"; else set --; fi
rm -f "$OUT"
if ! msg=$(sh "$REPO/mkvpn.sh" -d "$T/c" -o "$OUT" -q "$NAME" "$@" 2>&1 < /dev/null); then
	printf '%s\n' "$msg"
	rm -f "$OUT"
	exit 1
fi
printf '%s\n' "$msg" | grep '^Packed' || true
echo "SIZE $(wc -c < "$OUT" | tr -d ' ')"
EOS

# ---- questions ----
echo "Qubes Core WG: new gateway qubes, each with its own VPN configs."
echo

while :; do
	ask COUNT "How many new WG qubes?"
	[[ $COUNT =~ ^[0-9]+$ ]] && [ "$COUNT" -ge 1 ] && [ "$COUNT" -le 26 ] && break
	echo "  a number from 1 to 26, please"
done

kernels=()
for d in "$KDIR"/qcwg*/; do
	d=${d%/}
	[ -f "$d/vmlinuz" ] && [ -f "$d/initramfs" ] && [ -f "$d/modules.img" ] && kernels+=("${d##*/}")
done
if [ ${#kernels[@]} -gt 0 ]; then
	mapfile -t kernels < <(printf '%s\n' "${kernels[@]}" | sort -V)
	kdef=${kernels[${#kernels[@]} - 1]}
	echo "Kernel folders for this project in $KDIR: ${kernels[*]}"
else
	kdef=
	echo "No qcwg* kernel folder with vmlinuz, initramfs and modules.img in $KDIR yet (README, step 1)."
fi
while :; do
	ask KERNEL "Kernel folder to use" "$kdef"
	[[ $KERNEL =~ ^[A-Za-z0-9._-]+$ ]] && [ -f "$KDIR/$KERNEL/vmlinuz" ] && [ -f "$KDIR/$KERNEL/initramfs" ] && [ -f "$KDIR/$KERNEL/modules.img" ] && break
	echo "  $KDIR/$KERNEL must hold vmlinuz, initramfs and modules.img"
done

while :; do
	ask NETVM "Upstream qube (firewall/netvm) for the gateways" "mirage-fw"
	[[ $NETVM =~ ^[A-Za-z][A-Za-z0-9_-]{0,30}$ ]] && qvm-check --quiet "$NETVM" 2> /dev/null && break
	echo "  no qube called $NETVM"
done

NAMES=(); SPECS=(); DEFS=(); OLD=()
i=0
while [ "$i" -lt "$COUNT" ]; do
	n=$((i + 1))
	echo
	echo "--- qube $n of $COUNT ---"
	while :; do
		ask NAME "Name" "sys-wg-${LETTERS:$i:1}"
		if ! [[ $NAME =~ ^[a-z][a-z0-9_-]{0,30}$ ]]; then
			echo "  lowercase letters, digits, - and _; start with a letter"; continue
		fi
		dup=
		for x in "${NAMES[@]:-}"; do [ "$x" = "$NAME" ] && dup=1; done
		[ -z "$dup" ] || { echo "  already used above"; continue; }
		if qvm-check --quiet "$NAME" 2> /dev/null; then
			k=$(qvm-prefs "$NAME" klass 2> /dev/null)
			p=$(qvm-prefs "$NAME" provides_network 2> /dev/null)
			if [ "$k" != StandaloneVM ] || [ "$p" != True ]; then
				echo "  $NAME exists but is not a gateway (StandaloneVM that provides network): pick another name"
				continue
			fi
			ask ans "  $NAME exists. Update it (re-import configs, set kernel options)? y/N"
			is_yes "$ans" || continue
			old=1
		else
			old=0
		fi
		break
	done
	base=${NAME#sys-wg-}
	while :; do
		ask SPEC "Config files for $NAME (folder, or files/patterns in $WORK)" "~/vpn-$base"
		[ -n "$SPEC" ] && break
	done
	ask DEF "Config used at boot (a config name; Enter = the first one)" ""
	[[ -z $DEF || $DEF =~ ^[a-z0-9_-]+$ ]] || { echo "  (not a valid config name, using the first one)"; DEF=; }
	NAMES+=("$NAME"); SPECS+=("$SPEC"); DEFS+=("$DEF"); OLD+=("$old")
	i=$((i + 1))
done

# ---- pack everything first: nothing is created if a config is bad ----
echo
echo "Packing the configs in $WORK ..."
PACKED=()
i=0
while [ "$i" -lt "$COUNT" ]; do
	n=${NAMES[$i]}
	out=$(
		set -o pipefail
		qvm-run -p "$WORK" "sh -s -- $(shq "$n") $(shq "${DEFS[$i]}") $(shq "${SPECS[$i]}") $(shq "$REPO")" < "$TMP/pack.sh" 2>&1 | clean
	)
	rc=$?
	PEND="$PEND$n "
	size=$(printf '%s\n' "$out" | sed -n 's/^SIZE \([0-9][0-9]*\)$/\1/p' | tail -n 1)
	if [ "$rc" -ne 0 ] || ! [[ $size =~ ^[1-9][0-9]{0,7}$ ]] || [ "$size" -lt 512 ] || [ "$size" -gt "$VOLSIZE" ]; then
		echo "  $n: FAILED"
		printf '%s\n' "$out" | sed 's/^/    /'
		die "nothing was created. Fix the problem above and run the script again."
	fi
	printf '  %s: %s\n' "$n" "$(printf '%s\n' "$out" | grep '^Packed' | sed 's/^Packed //; s/ into [^:]*:/:/')"
	PACKED+=("$size")
	i=$((i + 1))
done

echo
echo "About to do this (kernel $KERNEL, upstream $NETVM, ${MEM} MiB each):"
i=0
while [ "$i" -lt "$COUNT" ]; do
	if [ "${OLD[$i]}" = 1 ]; then act="update (killed first if running)"; else act="create"; fi
	printf '  %-14s %s\n' "${NAMES[$i]}" "$act"
	i=$((i + 1))
done
ask ans "Go ahead? y/N"
is_yes "$ans" || { echo "Nothing was created."; exit 0; }

# ---- create / update ----
FIRST=
RESULT=()
i=0
while [ "$i" -lt "$COUNT" ]; do
	n=${NAMES[$i]}
	echo
	echo "== $n"
	if [ "${OLD[$i]}" = 1 ]; then
		if qvm-check --quiet --running "$n" 2> /dev/null; then
			qvm-kill "$n" || die "could not stop $n"
		fi
	else
		qvm-create -C StandaloneVM -l "$LABEL" --property virt_mode=pvh --property "kernel=$KERNEL" "$n" || die "qvm-create failed for $n"
	fi
	qvm-prefs "$n" kernel "$KERNEL" || die "could not set the kernel of $n"
	qvm-features "$n" no-default-kernelopts 1 || die "could not set no-default-kernelopts on $n"
	qvm-prefs "$n" maxmem 0 || die "could not set maxmem on $n"
	qvm-prefs "$n" memory "$MEM" || die "could not set memory on $n"
	qvm-prefs "$n" netvm "$NETVM" || die "could not set netvm on $n"
	qvm-prefs "$n" provides_network True || die "could not set provides_network on $n"

	(set -o pipefail; qvm-run -p "$WORK" "cat \"\$HOME/.qcwg-$n.tar\"" | head -c "$((${PACKED[$i]} + 1))" > "$TMP/$n.tar") || [ -s "$TMP/$n.tar" ] || die "could not read the packed configs of $n from $WORK"
	got=$(wc -c < "$TMP/$n.tar" | tr -d ' ')
	[ "$got" = "${PACKED[$i]}" ] || die "the packed configs of $n arrived as $got bytes, expected ${PACKED[$i]}"
	qvm-volume import "$n:private" "$TMP/$n.tar" || die "import into $n failed (volume untouched?)"
	shred -u "$TMP/$n.tar"
	wipe_work "$n" || warn "could not remove ~/.qcwg-$n.tar in $WORK: shred it by hand"
	qvm-volume resize "$n:private" "$VOLSIZE" || warn "could not grow the volume to 16 MiB (harmless: Qubes only shows '120% full')"

	ip=$(qvm-prefs "$n" ip)
	gw=$(qvm-prefs "$n" visible_gateway)
	isv4 "$ip" || die "$n has no usable IP address ('$ip')"
	isv4 "$gw" || die "$n has no usable gateway address ('$gw'): is $NETVM running and its netvm?"
	qvm-prefs "$n" kernelopts "console=hvc0 rdinit=/sbin/init qip=$ip qgw=$gw" || die "could not set the kernel options of $n"
	RESULT+=("$n $ip $gw")
	[ -n "$FIRST" ] || FIRST=$n
	echo "  ready: qip=$ip qgw=$gw"
	i=$((i + 1))
done

echo
echo "Done."
printf '  %-14s %-16s %s\n' qube "qip=" "qgw="
for r in "${RESULT[@]}"; do
	# shellcheck disable=SC2086
	printf '  %-14s %-16s %s\n' $r
done
echo
echo "Next: start ONE first and look at it:   qvm-start $FIRST ; sudo xl console $FIRST"
echo "      on its console type qvpn: you want a recent handshake and 'killsw : loaded'"
echo "      (leave the console with Ctrl+]). Then start the others."
echo "Use one:   qvm-prefs SOMEQUBE netvm $FIRST"
echo
echo "In $WORK your original .conf files still hold private keys: shred them when you are done."

ask ans "Start $FIRST now? y/N"
if is_yes "$ans"; then qvm-start "$FIRST" || warn "could not start $FIRST"; fi
exit 0
