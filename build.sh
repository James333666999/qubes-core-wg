#!/bin/sh
# build.sh - make initramfs.gz for the Tiny Core + Qubes-kernel VPN gateway.
# Run in the qube that has /lib/modules from the Qubes kernel (your 'work'
# qube), from this folder:
#     sh fetch-wg.sh                  # once: collects the 'wg' tool into ./wgb
#     sh build.sh ~/rootfs64.gz       # path of Tiny Core's rootfs64.gz
# Needs: cpio, gzip. Output: ./initramfs.gz (rootfs64.gz + a small overlay).
# The image contains no keys; VPN configs come separately (see mkvpn.sh).
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOTFS=${1:-rootfs64.gz}
OUT=${OUT:-initramfs.gz}
MODROOT=${MODROOT:-/lib/modules}

TC17_ROOTFS_SHA256=4eff7d1c521a77f00da07c56dd80d2c9ca4d667bf0919bcb7f05f86bf663a6ae
EXPECT_SHA256=${ROOTFS_SHA256:-$TC17_ROOTFS_SHA256}

command -v cpio > /dev/null || { echo "build: cpio is not installed (sudo apt install cpio)"; exit 1; }
command -v sha256sum > /dev/null || { echo "build: sha256sum is not installed"; exit 1; }
[ -s "$ROOTFS" ] || { echo "build: cannot find $ROOTFS (pass its path as the argument)"; exit 1; }
printf '%s\n' "$EXPECT_SHA256" | grep -Eq '^[0-9a-fA-F]{64}$' || {
	echo "build: invalid ROOTFS_SHA256 '$EXPECT_SHA256' (expected 64 hex digits)"
	exit 1
}
ACTUAL_SHA256=$(sha256sum "$ROOTFS" | awk '{print tolower($1)}')
EXPECT_LOWER=$(printf '%s' "$EXPECT_SHA256" | tr 'A-F' 'a-f')
if [ "$ACTUAL_SHA256" != "$EXPECT_LOWER" ]; then
	echo "build: SHA-256 mismatch for $ROOTFS"
	echo "  expected: $EXPECT_LOWER"
	echo "  actual  : $ACTUAL_SHA256"
	echo "  (set ROOTFS_SHA256=<sha256> only after verifying a newer Tiny Core rootfs64.gz release)"
	exit 1
fi
echo "build: verified $ROOTFS (sha256 $ACTUAL_SHA256)"
for f in qvif qlink qvpn qvif-up qvif-down qinit.sh inittab nft-wrapper wg-wrapper qnat.nft nftb/ld.so nftb/bin/nft; do
	[ -s "$HERE/$f" ] || { echo "build: $HERE/$f missing (qvif/qlink: run 'make'; nftb/: run 'sh fetch-nft.sh')"; exit 1; }
done
if [ ! -s "$HERE/wgb/bin/wg" ]; then
	echo "build: ./wgb is missing - run 'sh fetch-wg.sh' first (once, in this qube)"
	exit 1
fi

# Kernel version: must equal the kernel dir you copied vmlinuz/modules.img from.
if [ -z "$KV" ]; then
	KV=$(uname -r)
	[ -f "$MODROOT/$KV/kernel/drivers/block/xen-blkfront.ko" ] ||
		KV=$(ls "$MODROOT" | grep qubes | sort -V | tail -n 1)
fi
BLK="$MODROOT/$KV/kernel/drivers/block/xen-blkfront.ko"
[ -f "$BLK" ] || { echo "build: $BLK not found (set KV=... to the Qubes kernel version)"; exit 1; }
echo "build: kernel modules for $KV"

# We boot with rdinit=/sbin/init (busybox init) and our own inittab.
if ! zcat "$ROOTFS" | cpio -it 2>/dev/null | grep -Eq '^(\./)?sbin/init$'; then
	echo "build: ERROR: sbin/init not found in $ROOTFS - not a valid Tiny Core rootfs64.gz"
	exit 1
fi

W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/lib/modules/$KV/kernel/drivers/block" "$W/usr/local/sbin" "$W/etc" "$W/opt"
cp "$BLK" "$W/lib/modules/$KV/kernel/drivers/block/"
cp "$HERE/qvif" "$HERE/qlink" "$HERE/qvpn" "$HERE/qvif-up" "$HERE/qvif-down" "$W/usr/local/sbin/"
cp "$HERE/nft-wrapper" "$W/usr/local/sbin/nft"
cp "$HERE/wg-wrapper" "$W/usr/local/sbin/wg"
cp "$HERE/qinit.sh" "$HERE/inittab" "$HERE/qnat.nft" "$W/etc/"
cp -a "$HERE/nftb" "$W/opt/nftb"
cp -a "$HERE/wgb" "$W/opt/wgb"
chmod 755 "$W/usr/local/sbin/"* "$W/etc/qinit.sh" "$W/opt/nftb/ld.so" "$W/opt/nftb/bin/nft" "$W/opt/wgb/ld.so" "$W/opt/wgb/bin/wg"
chmod 644 "$W/etc/inittab" "$W/etc/qnat.nft"
# The overlay's top-level entry ('.') is applied to the image's own root directory.
# mktemp makes $W mode 700, which would lock every non-root user out of the system.
chmod 755 "$W"

(cd "$W" && find . | cpio -o -H newc -R 0:0 --quiet | gzip -9) > ov2.gz
# Xen's domain builder gunzips any initrd that starts with gzip magic and then keeps
# only the FIRST gzip member (the rest is silently dropped). Whether our overlay
# survived used to depend on luck with the sizes (it stops being luck as soon as the
# overlay is bigger than Tiny Core's rootfs). So the file starts with a tiny
# UNCOMPRESSED cpio archive: Xen then hands the whole file to Linux untouched, and Linux
# reads the gzip members that follow, as it does for an early-microcode initrd.
H=$(mktemp -d)
mkdir "$H/.qcwg"
(cd "$H" && echo .qcwg | cpio -o -H newc -R 0:0 --quiet) > ov-hdr.cpio ||
	{ echo "build: cpio failed while making the header archive"; rm -rf "$H" ov-hdr.cpio; exit 1; }
rm -rf "$H"
cat ov-hdr.cpio "$ROOTFS" ov2.gz > "$OUT"
rm -f ov-hdr.cpio
[ "$(head -c 2 "$OUT" | od -An -tx1 | tr -d ' \n')" != 1f8b ] || { echo "build: $OUT starts with gzip magic - Xen would drop the overlay"; exit 1; }
ls -l "$ROOTFS" ov2.gz "$OUT"
echo "build: done -> $OUT (kernel $KV)"
