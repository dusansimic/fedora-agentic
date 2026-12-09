#!/usr/bin/env bash
# Local VM acceptance environment: test registry + Fedora CoreOS VM (QEMU/KVM).
# Usage: scripts/vm.sh registry|up|ssh|down [ARGS]
#   registry [TAG]   start registry:2 on 127.0.0.1:$REGISTRY_PORT, push the image
#   up [TAG]         boot a FCOS VM that autorebases to the image from the registry
#   ssh [CMD...]     ssh into the VM as core
#   down [--purge]   stop VM and registry; --purge removes overlay and VM state
# Ports come from .state/ports.env. Everything large goes under .state/.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

die() {
	echo "vm: $*" >&2
	exit 1
}

log() {
	echo "[$(date +%H:%M:%S)] $*"
}

[[ -r .state/ports.env ]] || scripts/ports.sh >/dev/null
# shellcheck source=/dev/null
. .state/ports.env

name="$(basename "$root" | tr '[:upper:]_ ' '[:lower:]--')"
image_name="${IMAGE_NAME:-fedora-agentic}"
default_tag="${LOCAL_TAG:-$name}"
vm_dir="$root/.state/vm"
cache_dir="$root/.state/fcos"
registry_name="fa-registry-$name"
pidfile="$vm_dir/qemu.pid"
ssh_key="$vm_dir/id_core"

# 2 cores stay free: at most nproc-2 vCPUs, and the qemu process is pinned.
cpus=$(($(nproc) - 2))
((cpus > 6)) && cpus=6
((cpus >= 1)) || cpus=1
pin="0-$(($(nproc) - 3))"

ssh_opts=(-i "$ssh_key" -p "$VM_SSH_PORT" -o StrictHostKeyChecking=no
	-o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o IdentitiesOnly=yes
	-o BatchMode=yes -o ConnectTimeout=10)

vm_ssh() {
	# shellcheck disable=SC2029
	ssh "${ssh_opts[@]}" core@127.0.0.1 "$@"
}

cmd_registry() {
	local tag="${1:-$default_tag}"
	podman image exists "localhost/${image_name}:${tag}" ||
		die "local image localhost/${image_name}:${tag} not found (mise run build $tag)"
	mkdir -p "$vm_dir/registry"
	if podman container exists "$registry_name"; then
		podman start "$registry_name" >/dev/null
	else
		podman run -d --name "$registry_name" \
			-p "127.0.0.1:${REGISTRY_PORT}:5000" \
			-v "$vm_dir/registry:/var/lib/registry:Z" \
			docker.io/library/registry:2 >/dev/null
	fi
	log "registry $registry_name on 127.0.0.1:${REGISTRY_PORT}"
	local i
	for i in $(seq 1 30); do
		curl -fsS "http://127.0.0.1:${REGISTRY_PORT}/v2/" >/dev/null 2>&1 && break
		sleep 1
		((i < 30)) || die "registry did not start"
	done
	log "pushing localhost/${image_name}:${tag}"
	podman push --tls-verify=false "localhost/${image_name}:${tag}" \
		"127.0.0.1:${REGISTRY_PORT}/${image_name}:${tag}"
	log "pushed 127.0.0.1:${REGISTRY_PORT}/${image_name}:${tag}"
}

fetch_base() {
	mkdir -p "$cache_dir"
	local base
	base="$(find "$cache_dir" -maxdepth 1 -name '*.qcow2' | sort | tail -n1)"
	if [[ -n "$base" ]]; then
		echo "$base"
		return
	fi
	log "downloading Fedora CoreOS stable (qemu qcow2)" >&2
	podman run --rm -v "$cache_dir:/data:Z" -w /data \
		quay.io/coreos/coreos-installer:release \
		download -s stable -p qemu -f qcow2.xz --decompress -C /data >&2
	base="$(find "$cache_dir" -maxdepth 1 -name '*.qcow2' | sort | tail -n1)"
	[[ -n "$base" ]] || die "FCOS download failed"
	echo "$base"
}

booted_ref() {
	vm_ssh 'rpm-ostree status --json 2>/dev/null' 2>/dev/null |
		jq -r '.deployments[] | select(.booted) | ."container-image-reference" // ""' 2>/dev/null || true
}

cmd_up() {
	local tag="${1:-$default_tag}"
	if [[ -s "$pidfile" ]] && kill -0 "$(<"$pidfile")" 2>/dev/null; then
		die "VM already running (pid $(<"$pidfile")). Run vm:down first."
	fi
	curl -fsS "http://127.0.0.1:${REGISTRY_PORT}/v2/${image_name}/tags/list" >/dev/null 2>&1 ||
		die "registry has no ${image_name} (mise run vm:registry)"
	local base
	base="$(fetch_base)"
	mkdir -p "$vm_dir"
	[[ -e "$vm_dir/overlay.qcow2" ]] && rm -f "$vm_dir/overlay.qcow2"
	qemu-img create -q -f qcow2 -b "$base" -F qcow2 "$vm_dir/overlay.qcow2" 60G

	# Throwaway keys: core (admin ssh) and one for the test users.
	local k
	for k in id_core id_user; do
		[[ -e "$vm_dir/$k" ]] || ssh-keygen -q -t ed25519 -N '' -C "vm-$k" -f "$vm_dir/$k"
	done

	local ref="10.0.2.2:${REGISTRY_PORT}/${image_name}:${tag}"
	log "rendering ignition for $ref"
	local ign
	ign="$(IMAGE_REF="$ref" SIGNED=0 SSH_KEY_FILE="$vm_dir/id_core.pub" BUTANE_HOSTNAME=agentic-vm \
		scripts/render-butane.sh)"
	cp "$ign" "$vm_dir/config.ign"

	: >"$vm_dir/console.log"
	rm -f "$pidfile"
	log "starting VM: $cpus vCPUs, 8 GiB, pinned to cpus $pin, ssh on 127.0.0.1:$VM_SSH_PORT"
	taskset -c "$pin" qemu-kvm -name "$name" -machine q35,accel=kvm -cpu host \
		-smp "$cpus" -m 8192 \
		-drive "if=virtio,file=$vm_dir/overlay.qcow2,format=qcow2" \
		-netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${VM_SSH_PORT}-:22" \
		-device virtio-net-pci,netdev=n0 \
		-fw_cfg "name=opt/com.coreos/config,file=$vm_dir/config.ign" \
		-display none -serial "file:$vm_dir/console.log" -monitor none \
		-daemonize -pidfile "$pidfile"

	local start=$SECONDS deadline=$((SECONDS + 1500)) cur last=""
	while ((SECONDS < deadline)); do
		if ! { [[ -s "$pidfile" ]] && kill -0 "$(<"$pidfile")" 2>/dev/null; }; then
			die "qemu exited (see $vm_dir/console.log)"
		fi
		cur="$(booted_ref)"
		if [[ "$cur" == *"$ref" ]]; then
			log "VM ready after $((SECONDS - start)) s: booted $cur"
			return 0
		fi
		if [[ "$cur" != "$last" ]]; then
			log "waiting for autorebase (booted: ${cur:-<ssh not up>})"
			last="$cur"
		elif ((SECONDS % 60 < 10)); then
			log "still waiting ($((SECONDS - start)) s)"
		fi
		sleep 10
	done
	die "timeout waiting for autorebase (see $vm_dir/console.log)"
}

cmd_ssh() {
	[[ -r "$ssh_key" ]] || die "no VM key: run vm:up"
	exec ssh "${ssh_opts[@]}" -o BatchMode=no core@127.0.0.1 "$@"
}

cmd_down() {
	local purge=0
	[[ "${1:-}" == --purge ]] && purge=1
	if [[ -s "$pidfile" ]] && kill -0 "$(<"$pidfile")" 2>/dev/null; then
		kill "$(<"$pidfile")" || true
		log "VM stopped"
	fi
	rm -f "$pidfile"
	if podman container exists "$registry_name"; then
		podman rm -f "$registry_name" >/dev/null
		log "registry stopped"
	fi
	if ((purge)); then
		# Registry data is owned by a subuid: remove it from inside the user namespace.
		[[ -d "$vm_dir" ]] && podman unshare rm -rf "$vm_dir"
		log "purged $vm_dir (cached FCOS base kept in $cache_dir)"
	fi
}

sub="${1:-}"
shift || true
case "$sub" in
	registry) cmd_registry "$@" ;;
	up) cmd_up "$@" ;;
	ssh) cmd_ssh "$@" ;;
	down) cmd_down "$@" ;;
	*) die "usage: vm.sh registry|up|ssh|down" ;;
esac
