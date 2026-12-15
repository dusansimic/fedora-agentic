#!/usr/bin/env bash
# Update checks. Runs inside the image, without systemd.
set -euo pipefail

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

# The effective unit: vendor file plus drop-ins. systemctl show needs systemd,
# so read the files. The last non-empty ExecStart wins; an empty one resets.
unit=/usr/lib/systemd/system/bootc-fetch-apply-updates.service
dropin=$unit.d/10-stage-only.conf
[[ -f "$unit" ]] || fail "$unit is missing"
[[ -f "$dropin" ]] || fail "stage-only drop-in is missing"

exec_start="$(
	cat "$unit" "$unit.d"/*.conf |
		awk -F= '/^ExecStart=/ { v = $0; sub(/^ExecStart=/, "", v); cur = v } END { print cur }'
)"
echo "effective ExecStart: $exec_start"
[[ -n "$exec_start" ]] || fail "no effective ExecStart"
[[ "$exec_start" != *--apply* ]] || fail "ExecStart contains --apply"
[[ "$exec_start" == "/usr/bin/bootc upgrade --quiet" ]] || fail "unexpected ExecStart: $exec_start"
# The drop-in must reset the vendor command first.
grep -qx 'ExecStart=' "$dropin" || fail "drop-in does not reset ExecStart"

[[ "$(systemctl is-enabled bootc-fetch-apply-updates.timer)" == enabled ]] || fail "update timer is not enabled"

# Anaconda saves the Kickstart file with secrets. tmpfiles.d deletes it at boot.
tf=/usr/lib/tmpfiles.d/fedora-agentic-kickstart.conf
[[ -f "$tf" ]] || fail "$tf is missing"
grep -qx 'r! /var/roothome/original-ks.cfg' "$tf" || fail "original-ks.cfg not removed"
grep -qx 'r! /var/roothome/anaconda-ks.cfg' "$tf" || fail "anaconda-ks.cfg not removed"

echo "updates smoke OK"
