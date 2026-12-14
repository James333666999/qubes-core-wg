# Tunnel watchdog

WireGuard says nothing when a tunnel dies. Behind a kill switch a dead tunnel looks
like "the internet is broken", with nothing on screen to tell you why. `qvpn watch`
checks the tunnel every 30 seconds, repairs what it can, and tells you.

**Status: tested against stubs only (`tests/test_watch.sh`), never on hardware.** The
cause of the random failures it was written for is not known yet; see
"Finding the cause" below. Treat the repairs as a best guess and the log as the
useful part.

## Keepalive is already on

`qvpn` sets `persistent-keepalive 25` on the peer after every `wg setconf`. That
keeps NAT and firewall mappings open on the way to the server. It does not notice a
tunnel that has died and it does not repair one, so it is not enough on its own.

## What it checks

Every 30 s, while a config is active:

1. **Handshake age** (`wg show wg0 latest-handshakes`). With keepalive on, a working
   tunnel re-handshakes about every two minutes. WireGuard stops using a session
   180 s after its handshake, so older than that means nothing can get through.
2. **A probe**: two pings through the tunnel to the VPN's DNS address (change it with
   `qprobe=`, for example a public address, to test the whole path).

Verdicts:

| situation | verdict |
|---|---|
| probe answered | healthy |
| probe silent, handshake older than 180 s (or never) | **down** |
| probe silent, handshake fresh, but it *was* answered earlier on this tunnel, 3 checks in a row (about 90 s), and no real traffic is arriving | **down** |
| probe silent, handshake fresh, and it has never been answered on this tunnel | healthy (some servers ignore ping; only the handshake can be judged) |
| `wg0` missing although a config is current | **down** |

Bytes arriving (more than 1000 since the previous check) always count as proof of
life, so a busy tunnel is never restarted because of a lost ping.

## What it does when the tunnel is down

1. Logs the numbers, plus the uplink facts (`carrier`, and whether the gateway's ARP
   entry is complete: ping to the gateway is blocked by the kill switch, ARP is not).
2. Writes `QCWG-STATE down` to the console (see "Popup" below).
3. Tries to recover, backing off between attempts (30 s, 60 s, 2 min, 4 min, then every
   5 min for as long as it takes):
   - attempt 1: bring the same config up again. `wg0` is recreated, so it gets new
     keys, a new source port and fresh conntrack, which defeats a stale NAT mapping
     upstream;
   - attempt 2: first put back the uplink address and routes if they are gone, then as
     above;
   - attempt 3 and later: the same, and with `qfail=next` also the **next config** in
     `qvpn list` order, wrapping round. This changes your exit server and possibly
     country, which is why it is opt-in.
4. When the probe is answered again: logs `RECOVERED`, writes `QCWG-STATE up`.

**It never opens the kill switch.** Every repair goes through the same `activate()`
that loads the ruleset before `wg0` exists. While it works, downstream qubes simply have
no network, as they would anyway.

A recovery attempt flushes conntrack, so connections that were open through the tunnel
are dropped. That is deliberate and only happens after the tunnel was already dead.

## Commands

    qvpn status        now also shows 'watch  : up (checked 12s ago)'
    qvpn health        one check right now: OK / DOWN / UNCLEAR, with the numbers
    qvpn log [N]       the watchdog's events (RAM only: gone at reboot), default 40
    qvpn pause         the watchdog keeps watching but does nothing
    qvpn resume
    qvpn testalert     sends a fake 'down' then 'up' to the console (tries the popup)

`ifconfig wg0 down` by hand is respected: the watchdog logs it once and leaves the
tunnel alone until `wg0` is up again. `qvpn use NAME` and the watchdog take the same
lock, so they never switch the tunnel at the same moment (`qvpn use` waits).

## Kernel options

| option | meaning |
|---|---|
| `qwatch=off` | no watchdog |
| `qprobe=A.B.C.D` | ping this address through the tunnel instead of the VPN's DNS (an invalid value, or the endpoint's own address, is ignored) |
| `qfail=next` | rotate to the next config from the third failed attempt |

Example: `qvm-prefs sys-wg-a kernelopts 'console=hvc0 rdinit=/sbin/init qip=... qgw=... qwg=... qfail=next'`.
The kernel options are read at boot, so restart the gateway after changing them.

## Popup

The gateway has no qrexec, so it cannot ask dom0 for a notification. What it can do is
write to its own console, and Xen's console daemon already keeps a log of every qube's
console in dom0 (`/var/log/xen/console/guest-NAME.log`; `sudo xl console NAME` shows the
same stream live). The watchdog writes exactly these two lines there, on each change:

    QCWG-STATE down
    QCWG-STATE up

`qcwg-notify.sh` is an optional dom0 script that follows those logs and calls
`notify-send`:

    qcwg-notify.sh sys-wg-a sys-wg-b       # leave it running
    qcwg-notify.sh --test                  # a sample popup

This works with a dead tunnel because it does not use the network at all.

What you are trusting: the script is about 80 lines of bash; read it before running it
in dom0. The console log is written by the gateway, so it is untrusted input: the script
reacts only to those two exact lines (reading at most 64 characters at a time), never runs
or displays anything else from the log, takes the qube name only from the command line
(restricted to letters, digits, `-` and `_`), and shows at most 10 popups a minute per qube.
A compromised gateway could therefore make popups appear, nothing more.

Try the chain end to end without breaking anything: run the script in dom0, then type
`qvpn testalert` on the gateway console.

Not verified on a real dom0: that the log files are readable by your user (if not, it
says "cannot read": use `sudo`), and that `notify-send` is present.

## Finding the cause

The watchdog treats symptoms. Knowing why the tunnels die decides whether this is
enough. At the next failure, before touching anything, capture on the gateway console:

    qvpn status
    qvpn log 100
    date

and in dom0 `date`. What to look for:

- **handshake old, gateway ARP `INCOMPLETE` or `none`**: the upstream firewall qube
  stopped answering. Restarting `mirage-fw` is the fix, not anything in the gateway.
- **handshake old, ARP fine, recovery attempt 1 works**: a stale mapping upstream or a
  stuck session; the watchdog already handles that.
- **recovery never works but another config does**: that server, or its config, is the
  problem. `qfail=next` helps; so does regenerating the config.
- **the gateway's `date` differs from dom0's**: a clock that is behind makes the
  server reject new handshakes (it remembers the newest timestamp it has seen from
  your key), which looks exactly like this.
- **the same config used in two places at once** (two gateways, or a gateway and a
  phone): the two fight over the server's session and each breaks the other at random.
  Give every gateway its own config.

## Limits

- Detection takes about 90 s (probe silent) to 3 minutes (no probe answers).
- It cannot repair anything upstream of the gateway, or a revoked config; it logs and
  keeps retrying every 5 minutes.
- A server that ignores ping, with a data path that dies while the handshake stays
  fresh, is not detected (only the handshake can be judged).
- DNS failing while the tunnel passes pings is not detected; `qprobe=` set to a public
  address detects a broken path, not a broken resolver.
- The busybox `flock`, `awk` and `ifconfig` of Tiny Core were not exercised, only their
  GNU/mawk/stub equivalents. `flock` is needed to keep it from colliding with
  `qvpn use`; without it the log says so.
