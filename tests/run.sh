#!/bin/sh
# Runs every test. Needs root (network namespaces), nft (or ./nftb), unshare,
# python3, and a C compiler for the helpers (run 'make' first, or use 'make test').
cd "$(dirname "$0")/.." || exit 1
fail=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

echo "== qvif against a fake xenstore"
python3 tests/test_qvif.py || fail=1

echo "== qvpn flow (real nft ruleset, stubbed ifconfig/route/wg)"
sh tests/make-fake-vpn.sh "$T/vpn.tar" || fail=1
sh tests/test_qvpn.sh "$T/vpn.tar" > "$T/flow.out" 2>&1
grep -E '^(ok|FAIL)' "$T/flow.out"
grep -q '^FAIL' "$T/flow.out" && fail=1
grep -q '^ok' "$T/flow.out" || fail=1

echo "== kill switch without /dev/stdin"
sh tests/test_nodev.sh || fail=1

echo "== input hardening (configs, archives, conntrack, qvif-up/down, build.sh hash gate)"
sh tests/test_hardening.sh > "$T/hard.out" 2>&1
grep -E '^(FAIL|skip|[0-9]+ passed)' "$T/hard.out"
grep -q '^FAIL' "$T/hard.out" && fail=1
grep -q ' 0 failed' "$T/hard.out" || fail=1

echo "== qcwg-new.sh (dom0 script, fake qvm-* tools)"
bash tests/test_newqubes.sh > "$T/newq.out" 2>&1
grep -E '^(FAIL|[0-9]+ passed)' "$T/newq.out"
grep -q '^FAIL' "$T/newq.out" && fail=1
grep -q ' 0 failed' "$T/newq.out" || fail=1

echo "== tunnel watchdog (stubbed wg/ping/ifconfig/route)"
sh tests/test_watch.sh > "$T/watch.out" 2>&1
grep -E '^(FAIL|[0-9]+ passed)' "$T/watch.out"
grep -q '^FAIL' "$T/watch.out" && fail=1
grep -q ' 0 failed' "$T/watch.out" || fail=1

echo "== qcwg-notify.sh (dom0 popup script, fake log directory and notify-send)"
timeout 300 bash tests/test_notify.sh > "$T/notify.out" 2>&1
grep -E '^(FAIL|[0-9]+ passed)' "$T/notify.out"
grep -q '^FAIL' "$T/notify.out" && fail=1
grep -q ' 0 failed' "$T/notify.out" || fail=1

[ "$fail" -eq 0 ] && echo "ALL TESTS PASSED" || echo "TESTS FAILED"
exit $fail
