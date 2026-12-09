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
grep -q '^ConditionPathExistsGlob=/etc/fedora-agentic/secrets/\*$' "/usr/lib/systemd/system/$unit"

grep -q -- '--auth-key' < <(tailscale up --help 2>&1)
grep -q -- '--setup-key-file' < <(netbird up --help 2>&1)
grep -q -- '--management-url' < <(netbird up --help 2>&1)
grep -q -- '--daemon-addr' < <(netbird up --help 2>&1) || grep -q -- '--daemon-addr' < <(netbird --help 2>&1)

zone="$(firewall-offline-cmd --zone=trusted --list-interfaces)"
echo "trusted interfaces: $zone"
grep -qw tailscale0 <<<"$zone"
grep -qw wt0 <<<"$zone"
[[ "$(firewall-offline-cmd --get-default-zone)" == FedoraServer ]]

echo "vpn smoke OK"
