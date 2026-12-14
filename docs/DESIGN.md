# Qubes Core WG: design notes

How the gateway works and why it is built this way. Read this if you want to
change it or debug it.

## 1. Why not stock Tiny Core

A Qubes netvm needs the Xen network *backend* (`xen-netback`) so downstream
qubes can attach virtual interfaces. Tiny Core's kernel has the frontend only
(`CONFIG_XEN_NETDEV_BACKEND` is not set). The Qubes kernel that dom0 provides
has `xen-netback` as a module. So the gateway runs Tiny Core's *userland* on
the *Qubes kernel*.

## 2. Boot path

Qubes boots PVH qubes directly from `/var/lib/qubes/vm-kernels/<name>/`:

| file | content here |
|---|---|
| `vmlinuz` | copied unchanged from the Qubes kernel's folder |
| `modules.img` | copied from the same folder (ext4, becomes `xvdd`) |
| `initramfs` | a tiny uncompressed cpio archive, then Tiny Core's `rootfs64.gz`, then our overlay (gzip cpio archives, concatenated; Linux unpacks them all). The uncompressed head matters: Xen's domain builder gunzips any initrd that starts with gzip magic and keeps only its first member, which would silently drop the overlay |

The kernel runs `rdinit=/sbin/init`: BusyBox init with our `/etc/inittab`,
which skips Tiny Core's `tc-config`. Disks: `xvda` root, `xvdb` private,
`xvdc` volatile, `xvdd` modules.

The Qubes kernel builds `xen-blkfront` and `xen-netfront` as modules. Without
`xen-blkfront` no disk, including `modules.img`, is visible. The overlay
therefore carries `xen-blkfront.ko`; `qinit.sh` loads it, mounts `xvdd` on
`/lib/modules`, and `modprobe` does the rest (`xen-netfront`, `xen-netback`,
netfilter, `wireguard`). The module version must equal the booted kernel's.

## 3. Vif hotplug (`qvif`)

On a normal Linux netvm, `xl devd` runs `vif-route-qubes` for each downstream
vif. `xen-netback` keeps the connection pending until the backend node's
`hotplug-status` is `connected`. Tiny Core has neither `xl` nor xenstore tools,
so `qvif` is a small static C daemon that:

1. speaks the xenstore wire protocol over `/dev/xen/xenbus` (or xenfs),
2. watches `backend/vif`, takes `vifDOMID.HANDLE` from each node's path and reads its `ip`,
3. runs `qvif-up vifDOMID.HANDLE IP...`, then writes `hotplug-status`
   `connected` (or `error`), and tears down on removal.

`qvif-up` follows the Qubes point-to-point scheme: the vif gets the gateway
address as a /32, `proxy_arp` is enabled, each client IP gets a host route, and
`(vif . client IP)` is added to the kill switch's `allowed` set. That set also
serves as anti-spoofing: a qube can only send from its own address.

`tests/test_qvif.py` runs `qvif` against a fake xenstore server speaking the
real wire protocol (including events interleaved with replies).

## 4. Addressing and NAT

The uplink is point-to-point as well (`qip` /32, host route to `qgw`, default
via `qgw`). mirage-firewall only accepts the source address it assigned, so
downstream traffic is masqueraded; it also does not answer pings addressed to
itself. Qubes' virtual DNS addresses (10.139.1.1, .2) are DNATed to the VPN's
DNS. TCP MSS is clamped to the route MTU.

## 5. Kill switch (`qvpn`)

One table, `inet qvpn`, all base chains `policy drop`:

- `input`: loopback, established/related, ping from vifs.
- `output`: loopback, `wg0`, vifs, and **only** UDP to the endpoint IP:port on
  the uplink.
- `forward`: only `(iifname . saddr)` pairs in `allowed`, only out of `wg0`;
  replies only from `wg0`.
- `nat`: masquerade out of `wg0`; DNS redirect.

Order is the safety property: `qinit.sh` loads the closed table first and only
then enables forwarding; `qvpn boot` then brings the tunnel up. A bad config,
a missing module or a failed handshake therefore leaves the gateway closed. A
switch (`qvpn use`) validates the new config first, replaces the table in one
transaction, then refills the `allowed` set from the host routes.

IPv6 is disabled on the gateway, and nothing but IPv4 `allowed` pairs is
forwarded.

## 6. WireGuard without iproute2

BusyBox has `ifconfig` and `route` but cannot create a WireGuard link, so:

- `qlink add wg0 wireguard MTU` creates the link over rtnetlink.
- `wg setconf` gets the config with wg-quick-only keys (`Address`, `DNS`,
  `MTU`, `Table`, `PreUp`, ...) stripped; `Address` and `DNS` are applied by
  `qvpn` itself.
- Routing: a host route for the endpoint via the uplink, and two /1 routes
  (`0.0.0.0/1`, `128.0.0.0/1`) into `wg0` instead of replacing the default.
- The endpoint must be an IPv4 literal (the gateway must not resolve names
  outside the tunnel); `mkvpn.sh` resolves hostnames for you.

## 7. Where configs live

Tiny Core has no qrexec and this console has no copy-paste, so nothing is sent
into the running qube. `mkvpn.sh` packs configs into a tar; dom0 imports it
over the qube's private volume (`qvm-volume import QUBE:private FILE`, then `qvm-volume resize QUBE:private 16777216`); at boot
`qvpn` extracts the tar from `/dev/xvdb` into RAM (`/run/vpn`, mode 700). The
image contains no secrets, nothing is written to disk by the gateway, and
`wg setconf` reads a mode-600 copy in RAM that is deleted at once.

Qubes writes exactly as many bytes as the volume is long, and newer versions fail a
shorter file ("not enough data"; `--size` and `--no-resize` do not change that). So the
import runs with no options, which sizes the volume to the file (about 10 KB), and the
volume is then grown to 16 MiB. That only silences the disk-space widget's "120% full";
the tar stays at offset 0 and `tar` ignores everything after its end marker.

## 8. Bundled binaries

`nft` and `wg` come from your Debian qube together with its `ld-linux` and
libraries (`fetch-nft.sh`, `fetch-wg.sh`) and are run through that loader
(`ld.so --library-path ...`), so they never touch Tiny Core's libc. They are
fetched, not committed: the repo contains no third-party binaries.

## 9. Things that bit us

- `devtmpfs` has no `/dev/stdin`: `nft -f -` and `wg setconf /dev/stdin` fail.
  `qvpn` uses files in RAM, and `qinit.sh` also creates the symlinks.
  (`tests/test_nodev.sh`)
- `nft_exthdr` and `nft_rt` are part of the `nf_tables` core, not separate
  modules; `modprobe` failing on them is normal.
- Qubes 4.3's kernel folder is named like `6.18.57-1.fc41`, the module folder
  inside is `6.18.57-1.qubes.fc41.x86_64`.
- Typed commands only: `qvpn use` accepts a unique part of a name.

## 10. Memory and disk

- The private volume holds only the tar. The gateway reads it (`tar xf /dev/xvdb`) and never
  mounts or writes it, so nothing can fill it.
- No syslog or kernel-log daemon runs and the firewall has no logging rules. Output goes to
  the console: the kernel's fixed-size ring buffer in RAM and the qube's console log in dom0.
- RAM is the real limit. Measured with `free` on a 128 MiB qube with one downstream qube:
  77 MB visible (the kernel takes about 52 MiB before userspace starts), 44 MB used,
  18.7 MB shared (the unpacked image), 11.7 MB available. 64 MiB does not boot. Each downstream
  qube adds a network interface with its own buffers (not measured), and forwarding uses
  buffers while data moves. 256 MiB is recommended; check `free` with all your qubes running.
- The kernel sizes the connection-tracking table from RAM. Check
  `/proc/sys/net/netfilter/nf_conntrack_max` and `nf_conntrack_count` on small qubes.

## 11. Limits and ideas

- IPv4 only. x86_64 only.
- `qip`/`qgw` are kernel options because Tiny Core has no QubesDB; reading
  them from the system would remove that step.
- No qrexec, so no `qvm-copy`, no Qubes updates proxy, no clipboard.
- The image is tied to one kernel version and gets no kernel updates by itself; rebuild after
  each dom0 kernel update (README: "Updating the kernel"). Idea: stamp the kernel version
  into the image and have `qinit.sh` warn on a mismatch instead of failing at the mount.
- Leak-tested on hardware only for `ifconfig wg0 down` (the downstream qube loses all connectivity). DNS and IPv6 leak tests and reboot behaviour are still to do; run them before trusting it.

## 12. Input hardening

Everything that reaches the gateway from outside is checked before it is used. All of it is
covered by `tests/test_hardening.sh`. When it was written it was also run against the code
from before this section: 71 of its 97 checks failed there, so the checks do detect the old behaviour.

**Config grammar.** Values from a `.conf` end up inside the nft ruleset (`DNS`,
`Endpoint`) and in route and interface commands, so they are never pasted in as text. A config is parsed
by a strict allow-list, in two places that share the same rules: `mkvpn.sh` when
packing, and `qvpn` when loading (the volume could have been written by something
else). Sections `[Interface]` and exactly one `[Peer]`; known keys only; every value is
checked as its exact type (32-byte base64 keys, IPv4 CIDRs, MTU 576-9000, ports 1-65535).
IPv6 entries are ignored, as everywhere else. `Endpoint` must be a usable IPv4
address with a port (`mkvpn.sh` resolves names), and neither it nor the DNS address may
be loopback, `0.x`, 224 or above, each other, or one of the gateway's own addresses.
wg-quick keys (`PostUp`, `Table`, ...) are accepted but removed before `wg setconf`;
nothing here ever runs them. Before this, a `DNS` line such as
`10.2.0.1;oifname"eth0"accept` was copied into the ruleset and nft loaded it, so a hostile
config could write its own rules into the kill-switch table.

**Config archive.** `valid_tar` lists the archive (`tar tv`) before anything is
extracted and refuses the whole thing unless it holds only the directory `wg/`, regular
files `wg/default` and `wg/NAME.conf` (`NAME` = `[a-z0-9_-]+`, at most 64 KiB each), and at
least one file. Symlinks, hard links, devices, absolute paths, `..`, subdirectories and
names with spaces fail the check. It relies on `tar tv` printing six fields per
entry, which GNU tar and busybox tar both do, and on listing extra text (`->`, `link
to`) for links, which makes them fail the field count. A volume of zeros fails too.

**Switching.** `qvpn use` runs under a lock (`flock` when busybox has it), loads the
ruleset first, deletes and recreates `wg0` (so no key, port or masquerade state carries
over), and flushes conntrack once the new interface is configured (`qlink flush-ct`).
The kill switch is loaded the whole time; while `wg0` does not exist the forward chain has no
output interface it may use, so nothing leaves.

**Boot order.** Forwarding, IPv6, redirects and source routing are switched off before the network
drivers load; the ruleset is loaded before `eth0` gets an address; only then is
forwarding turned on and the tunnel started. If the ruleset fails to load the uplink is
not configured at all.

**vif hotplug.** `qvif` passes only dotted quads (no leading zeros, `/32` stripped) to the
scripts, which check the vif name and every address again. A backend that closes and
comes back, or one that is re-created without a `hotplug-status`, is set up again.

**Build.** `build.sh` refuses a `rootfs64.gz` whose SHA-256 differs from the pinned
Tiny Core 17.x value (`ROOTFS_SHA256=...` overrides it). To move the pin to a new
release: download it, compare its md5 with the `rootfs64.gz.md5.txt` next to it on the
Tiny Core mirror, then put its `sha256sum` in `build.sh`. `make strict` and `make test`
build with `-Werror`; the default build does not, so a newer compiler cannot break the build.

Not covered by the tests: busybox's own `awk` and `tar` (the tests use mawk and GNU tar),
and real Xen. On the gateway, `qvpn parse NAME` for each config and a boot with a
config that has `PostUp` in it are the quick checks.
