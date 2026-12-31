#!/usr/bin/env bash
# P6 checks. Runs inside the image.
set -euo pipefail

ver() {
	local name="$1"
	shift
	local out
	out="$("$@" 2>&1 | head -n1)"
	[[ -n "$out" ]] || {
		echo "FAIL: no version output for $name" >&2
		exit 1
	}
	echo "$name: $out"
}

ver docker docker --version
ver dockerd dockerd --version
ver compose docker compose version
ver buildx docker buildx version
ver containerd containerd --version
ver virsh virsh --version
ver qemu qemu-system-x86_64 --version
ver virt-install virt-install --version

if rpm -q moby-engine >/dev/null 2>&1; then
	echo "FAIL: moby-engine is installed" >&2
	exit 1
fi

for unit in docker.socket docker.service containerd.service virtqemud.socket virtnetworkd.socket \
	virtstoraged.socket virtnodedevd.socket virtsecretd.socket virtinterfaced.socket; do
	state="$(systemctl is-enabled "$unit")"
	echo "$unit: $state"
	[[ "$state" == enabled ]]
done

state="$(systemctl is-enabled podman.socket 2>&1 || true)"
echo "podman.socket: $state"
[[ "$state" != enabled ]]

python3 -m json.tool /etc/docker/daemon.json >/dev/null
dockerd --validate --config-file /etc/docker/daemon.json
[[ "$(jq -r .ip /etc/docker/daemon.json)" == 127.0.0.1 ]] || {
	echo "FAIL: docker default bind is not 127.0.0.1" >&2
	exit 1
}
# Build cache limit: kept when the disk is full, maximum size, and free space goal.
sizes="$(jq -r '.builder.gc | select(.enabled) |
	"\(.defaultReservedSpace) \(.defaultMaxUsedSpace) \(.defaultMinFreeSpace)"' /etc/docker/daemon.json)"
[[ "$sizes" == "5GB 30GB 50GB" ]] || {
	echo "FAIL: docker build cache limit is wrong: $sizes" >&2
	exit 1
}

getent group docker
getent group libvirt

[[ -s /usr/lib/tmpfiles.d/fedora-agentic-libvirt.conf ]] || {
	echo "FAIL: libvirt tmpfiles missing" >&2; exit 1
}
echo "docker/virt smoke OK"
