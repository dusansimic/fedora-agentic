#!/usr/bin/env bash
# P4 checks. Runs inside the image. Each smoke.d script is standalone.
set -euo pipefail

unit=fedora-agentic-vpn-join.service
script=/usr/libexec/fedora-agentic/vpn-join

[[ -x "$script" ]]
bash -n "$script"

state="$(systemctl is-enabled "$unit")"
echo "$unit: $state"
[[ "$state" == enabled ]]

# systemd-analyze may warn about missing binaries or sockets in a container.
if ! out="$(systemd-analyze verify "/usr/lib/systemd/system/$unit" 2>&1)"; then
	echo "$out" >&2
	exit 1
fi
echo "$out"
file="/usr/lib/systemd/system/$unit"
grep -q '^ConditionPathExistsGlob=|/etc/fedora-agentic/secrets/\*$' "$file"

# 5 attempts in total with a growing delay, then one failure report.
for line in \
	Restart=on-failure \
	RestartSec=30 \
	RestartSteps=3 \
	RestartMaxDelaySec=15min \
	RestartPreventExitStatus=75 \
	StartLimitIntervalSec=infinity \
	StartLimitBurst=5 \
	OnFailure=fedora-agentic-vpn-join-failed.service; do
	grep -qxF "$line" "$file" || {
		echo "$unit: missing line $line" >&2
		exit 1
	}
done

failed_unit=fedora-agentic-vpn-join-failed.service
failed_script=/usr/libexec/fedora-agentic/vpn-join-failed
[[ -x "$failed_script" ]]
bash -n "$failed_script"
grep -qxF "ExecStart=$failed_script" "/usr/lib/systemd/system/$failed_unit"
if ! out="$(systemd-analyze verify "/usr/lib/systemd/system/$failed_unit" 2>&1)"; then
	echo "$out" >&2
	exit 1
fi
echo "$out"

grep -q -- '--auth-key' < <(tailscale up --help 2>&1)
grep -q -- '--setup-key-file' < <(netbird up --help 2>&1)
grep -q -- '--management-url' < <(netbird up --help 2>&1)
grep -q -- '--daemon-addr' < <(netbird up --help 2>&1) || grep -q -- '--daemon-addr' < <(netbird --help 2>&1)

zone="$(firewall-offline-cmd --zone=trusted --list-interfaces)"
echo "trusted interfaces: $zone"
grep -qw tailscale0 <<<"$zone"
grep -qw wt0 <<<"$zone"
[[ "$(firewall-offline-cmd --get-default-zone)" == public ]]

echo "vpn smoke OK"
