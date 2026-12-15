#!/usr/bin/env bash
# Local VM acceptance environment: signed test registry + Fedora VM (QEMU/KVM).
# Usage: scripts/vm.sh COMMAND [ARGS]
#   registry [TAG] [--channel C]  start registry:2 on 127.0.0.1:$REGISTRY_PORT, push and sign the image
#   up [TAG] [--channel C]        install the image with Anaconda in a VM, boot it, wait for SSH
#   refuse [TAG] [--channel C]    install an UNSIGNED image: the installer must refuse it (own disk files)
#   ssh [CMD...]                  ssh into the VM as alice
#   push-signed IMAGE TAG         push a local IMAGE to the test registry as fedora-agentic:TAG, sign it
#   push-unsigned IMAGE TAG       the same, without the signature
#   down [--purge]                stop VM, web server and registry; --purge removes the VM state
# The last line printed by push-* is "digest sha256:...".
# C is stable or latest. The default TAG is $LOCAL_TAG (latest: $LOCAL_TAG-latest).
# Ports come from .state/ports.env. Everything large goes under .state/.
# The installer files stay in .state/installer/VERSION, also after --purge.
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

# Always refresh: the file is cheap to write and new ports may be added.
scripts/ports.sh >/dev/null
# shellcheck source=/dev/null
. .state/ports.env

name="$(basename "$root" | tr '[:upper:]_ ' '[:lower:]--')"
image_name="${IMAGE_NAME:-fedora-agentic}"
vm_dir="$root/.state/vm"
registry_name="fa-registry-$name"
pidfile="$vm_dir/qemu.pid"
httppid="$vm_dir/http.pid"
ssh_key="$vm_dir/id_admin"
cosign_key="$vm_dir/cosign.key"
cosign_pub="$vm_dir/cosign.pub"
admin_user=alice
registry_local="127.0.0.1:${REGISTRY_PORT}/${image_name}"

# 2 cores stay free: at most nproc-2 vCPUs, and the qemu process is pinned.
cpus=$(($(nproc) - 2))
((cpus > 6)) && cpus=6
((cpus >= 1)) || cpus=1
pin="0-$(($(nproc) - 3))"

ssh_opts=(-i "$ssh_key" -p "$VM_SSH_PORT" -o StrictHostKeyChecking=no
	-o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o IdentitiesOnly=yes
	-o BatchMode=yes -o ConnectTimeout=10)

# parse_args "$@": set tag and channel. Extra words are an error.
tag="" channel=stable
parse_args() {
	while (($#)); do
		case "$1" in
			--channel)
				[[ -n "${2:-}" ]] || die "--channel needs a value"
				channel="$2"
				shift 2
				;;
			--channel=*)
				channel="${1#*=}"
				shift
				;;
			-*) die "unknown option: $1" ;;
			*)
				[[ -z "$tag" ]] || die "too many arguments: $1"
				tag="$1"
				shift
				;;
		esac
	done
	scripts/channel.sh "$channel" >/dev/null || die "bad channel: $channel (use stable or latest)"
	if [[ -z "$tag" ]]; then
		tag="${LOCAL_TAG:-$name}"
		[[ "$channel" == stable ]] || tag="$tag-$channel"
	fi
}

vm_alive() {
	[[ -s "$pidfile" ]] && kill -0 "$(<"$pidfile")" 2>/dev/null
}

registry_up() {
	curl -fsS "http://127.0.0.1:${REGISTRY_PORT}/v2/" >/dev/null 2>&1
}

start_registry() {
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
	for _ in $(seq 1 30); do
		registry_up && return 0
		sleep 1
	done
	die "registry did not start"
}

# Throwaway cosign key pair for the test registry.
ensure_cosign_key() {
	[[ -s "$cosign_key" && -s "$cosign_pub" ]] && return 0
	command -v cosign >/dev/null || die "cosign not found (run through mise)"
	mkdir -p "$vm_dir"
	(cd "$vm_dir" && COSIGN_PASSWORD='' cosign generate-key-pair >/dev/null)
	log "created throwaway cosign key in $vm_dir"
}

# push_image IMAGE TAG SIGN(0|1): push to the test registry, sign by digest, print the digest.
push_image() {
	local image="$1" ptag="$2" sign="$3" df digest
	registry_up || die "registry is not running (mise run vm:registry)"
	podman image exists "$image" || die "local image $image not found"
	df="$(mktemp "$vm_dir/digest.XXXXXX")"
	podman push --tls-verify=false --digestfile "$df" "$image" "${registry_local}:${ptag}" >&2
	digest="$(<"$df")"
	rm -f "${df:?}"
	[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || die "bad digest from podman push: $digest"
	if ((sign)); then
		ensure_cosign_key
		COSIGN_PASSWORD='' cosign sign -y --new-bundle-format=false --use-signing-config=false \
			--tlog-upload=false --allow-insecure-registry --key "$cosign_key" \
			"${registry_local}@${digest}" >&2
		log "signed ${registry_local}:${ptag}" >&2
	else
		log "pushed UNSIGNED ${registry_local}:${ptag}" >&2
	fi
	echo "digest $digest"
}

cmd_push_signed() {
	(($# == 2)) || die "usage: vm.sh push-signed IMAGE TAG"
	push_image "$1" "$2" 1
}

cmd_push_unsigned() {
	(($# == 2)) || die "usage: vm.sh push-unsigned IMAGE TAG"
	push_image "$1" "$2" 0
}

cmd_registry() {
	parse_args "$@"
	podman image exists "localhost/${image_name}:${tag}" ||
		die "local image localhost/${image_name}:${tag} not found (mise run build $tag --channel $channel)"
	ensure_cosign_key
	start_registry
	log "pushing localhost/${image_name}:${tag}"
	push_image "localhost/${image_name}:${tag}" "$tag" 1 >/dev/null
	log "ready: ${registry_local}:${tag} (signed)"
}

# --- Installer files (Fedora release tree)
installer_version="$(scripts/channel.sh stable)"
inst_dir="$root/.state/installer/$installer_version"
inst_url="https://dl.fedoraproject.org/pub/fedora/linux/releases/${installer_version}/Everything/x86_64/os"
inst_files=(images/pxeboot/vmlinuz images/pxeboot/initrd.img images/install.img)

# download URL DEST: resume in a loop, because the server often closes the connection.
download() {
	local url="$1" dest="$2" rc=0
	for _ in $(seq 1 100); do
		rc=0
		curl -fL -sS -C - --connect-timeout 20 -o "$dest" "$url" || rc=$?
		((rc == 0)) && return 0
		# 33: the file is already complete. The checksum decides.
		((rc == 33)) && return 0
		sleep 2
	done
	return "$rc"
}

fetch_installer() {
	mkdir -p "$inst_dir/images/pxeboot"
	[[ -s "$inst_dir/.treeinfo" ]] || download "$inst_url/.treeinfo" "$inst_dir/.treeinfo" ||
		die "cannot download .treeinfo"
	local f want got
	for f in "${inst_files[@]}"; do
		want="$(awk -v f="$f" '$1 == f && $2 == "=" { sub(/^sha256:/, "", $3); print $3 }' "$inst_dir/.treeinfo")"
		[[ "$want" =~ ^[0-9a-f]{64}$ ]] || die "no checksum for $f in .treeinfo"
		if [[ -f "$inst_dir/$f" ]] && [[ "$(sha256sum "$inst_dir/$f" | cut -d' ' -f1)" == "$want" ]]; then
			continue
		fi
		log "downloading $f"
		download "$inst_url/$f" "$inst_dir/$f" || die "download failed: $f"
		got="$(sha256sum "$inst_dir/$f" | cut -d' ' -f1)"
		if [[ "$got" != "$want" ]]; then
			rm -f "${inst_dir:?}/${f:?}"
			die "checksum mismatch for $f (removed). Try again"
		fi
	done
	log "installer files OK ($inst_dir)"
}

stop_http() {
	if [[ -s "$httppid" ]]; then
		kill "$(<"$httppid")" 2>/dev/null || true
		rm -f "${httppid:?}"
	fi
}

# qdir is the directory with the disks of the VM that is used now.
qdir="$vm_dir"

# qemu_common LOGFILE: set the array qemu_args (disks, UEFI, network). The serial port goes to a file.
qemu_common() {
	# shellcheck disable=SC2054
	qemu_args=(-name "$name" -machine q35,accel=kvm -cpu host -smp "$cpus" -m 8192
		-drive if=pflash,format=raw,readonly=on,file=/usr/share/edk2/ovmf/OVMF_CODE.fd
		-drive "if=pflash,format=raw,file=$qdir/vars.fd"
		-drive "if=virtio,file=$qdir/disk.qcow2,format=qcow2"
		-drive "if=virtio,file=$qdir/data.img,format=raw"
		-netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${VM_SSH_PORT}-:22"
		-device virtio-net-pci,netdev=n0
		-display none -monitor none -serial "file:$qdir/$1")
}

# Second disk with data. The install must not change it (ignoredisk).
make_data_disk() {
	local d="$qdir/data-src"
	rm -rf "${d:?}"
	mkdir -p "$d"
	echo "keep me: $(date +%s)" >"$d/marker.txt"
	rm -f "${qdir:?}/data.img"
	truncate -s 1G "$qdir/data.img"
	mkfs.ext4 -q -F -d "$d" "$qdir/data.img"
	sha256sum "$qdir/data.img" | cut -d' ' -f1 >"$qdir/data.sha256"
}

check_install_prereqs() {
	local f
	for f in /usr/share/edk2/ovmf/OVMF_CODE.fd /usr/share/edk2/ovmf/OVMF_VARS.fd; do
		[[ -r "$f" ]] || die "missing $f (install edk2-ovmf)"
	done
	registry_up || die "registry is not running (mise run vm:registry)"
	[[ -s "$cosign_pub" ]] || die "no test cosign key (mise run vm:registry)"
	fetch_installer
}

strip_log() {
	sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1b(B//g' "$1" | grep -av '^\s*$'
}

# run_install WORKDIR TAG: Kickstart install of fedora-agentic:TAG from the test registry
# into fresh disks in WORKDIR. The Kickstart settings are always the same (SIGNED=1).
# The log goes to WORKDIR/install.log. Return 0 when the install ended well. Otherwise
# return 1 and set install_reason. Anaconda stops with a traceback and waits when an error
# happens, so the log is watched. EXTRA_STOP (a grep -E pattern) also stops the run.
install_reason=""
run_install() {
	local wd="$1" itag="$2" hdir="$1/http"
	install_reason=""
	qdir="$wd"
	mkdir -p "$wd"
	rm -rf "${hdir:?}"
	mkdir -p "$hdir"
	rm -f "${wd:?}"/{disk.qcow2,vars.fd,install.log,http.log}
	cp /usr/share/edk2/ovmf/OVMF_VARS.fd "$wd/vars.fd"
	qemu-img create -q -f qcow2 "$wd/disk.qcow2" 60G
	make_data_disk
	local data_sha
	data_sha="$(<"$wd/data.sha256")"

	# Throwaway SSH keys: alice (admin) and one for the test users.
	local k
	for k in id_admin id_user; do
		[[ -e "$vm_dir/$k" ]] || ssh-keygen -q -t ed25519 -N '' -C "vm-$k" -f "$vm_dir/$k"
	done

	# A fake VPN value with a unique marker. Without a key file, vpn-join does nothing,
	# so the unit stays healthy. The test looks for this marker where the Kickstart
	# file could be left.
	local marker value
	marker="fa-marker-$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
	value="https://${marker}.invalid"
	printf '%s' "$marker" >"$wd/vpn-marker"
	printf '%s' "$value" >"$wd/vpn-value"

	local ref="10.0.2.2:${REGISTRY_PORT}/${image_name}:${itag}"
	log "rendering Kickstart for $ref"
	local ks
	ks="$(IMAGE_REF="$ref" SIGNED=1 COSIGN_PUB="$cosign_pub" SIGNED_IDENTITY="$registry_local" \
		DISK=vda ADMIN_USER="$admin_user" SSH_KEY_FILE="$vm_dir/id_admin.pub" \
		INSTALL_HOSTNAME=agentic-vm END_ACTION=poweroff NETBIRD_MANAGEMENT_URL="$value" \
		OUT_DIR="$hdir" scripts/render-kickstart.sh)"
	ln -s "$inst_dir/images" "$hdir/images"

	python3 -I -m http.server --bind 127.0.0.1 --directory "$hdir" "$HTTP_PORT" \
		>"$wd/http.log" 2>&1 &
	echo $! >"$httppid"
	sleep 1
	kill -0 "$(<"$httppid")" 2>/dev/null || die "web server did not start (port $HTTP_PORT). See $wd/http.log"

	local url="http://10.0.2.2:${HTTP_PORT}"
	: >"$wd/install.log"
	log "installing: $cpus vCPUs, 8 GiB, cpus $pin, limit 10 min (log: $wd/install.log)"
	qemu_common install.log
	taskset -c "$pin" qemu-kvm "${qemu_args[@]}" \
		-kernel "$inst_dir/images/pxeboot/vmlinuz" -initrd "$inst_dir/images/pxeboot/initrd.img" \
		-no-reboot \
		-append "inst.ks=$url/${ks##*/} inst.stage2=$url/ inst.text console=ttyS0" &
	local qpid=$! start=$SECONDS
	while kill -0 "$qpid" 2>/dev/null; do
		if grep -aq 'Traceback (most recent call last)' "$wd/install.log"; then
			install_reason="the installer failed"
			break
		fi
		if [[ -n "${EXTRA_STOP:-}" ]] && grep -aqE "$EXTRA_STOP" "$wd/install.log"; then
			install_reason="the installer reported an error"
			break
		fi
		if ((SECONDS - start > 600)); then
			install_reason="the install took more than 10 minutes"
			break
		fi
		sleep 3
	done
	local rc=0
	if [[ -n "$install_reason" ]]; then
		kill "$qpid" 2>/dev/null || true
		wait "$qpid" 2>/dev/null || true
		rc=1
	else
		wait "$qpid" || rc=$?
		((rc == 0)) || install_reason="install failed (qemu exit $rc)"
	fi
	stop_http
	rm -f "${ks:?}"
	((rc == 0)) || return 1
	log "install finished after $((SECONDS - start)) s"

	# T6: the second disk must be unchanged before the first boot.
	if [[ "$(sha256sum "$wd/data.img" | cut -d' ' -f1)" != "$data_sha" ]]; then
		install_reason="the data disk changed during the install"
		return 1
	fi
	log "data disk unchanged"
}

cmd_up() {
	parse_args "$@"
	vm_alive && die "VM already running (pid $(<"$pidfile")). Run vm:down first."
	registry_up || die "registry is not running (mise run vm:registry $tag --channel $channel)"
	curl -fsS "http://127.0.0.1:${REGISTRY_PORT}/v2/${image_name}/tags/list" |
		jq -e --arg t "$tag" '.tags // [] | index($t)' >/dev/null ||
		die "registry has no ${image_name}:${tag} (mise run vm:registry $tag --channel $channel)"
	check_install_prereqs
	rm -f "${vm_dir:?}/console.log" "${vm_dir:?}/qemu.pid"
	trap stop_http EXIT
	if ! run_install "$vm_dir" "$tag"; then
		echo "---- install log tail ($vm_dir/install.log)" >&2
		strip_log "$vm_dir/install.log" | tail -n 40 >&2
		die "$install_reason"
	fi
	trap - EXIT

	log "booting from disk, ssh on 127.0.0.1:$VM_SSH_PORT"
	: >"$vm_dir/console.log"
	qemu_common console.log
	taskset -c "$pin" qemu-kvm "${qemu_args[@]}" -daemonize -pidfile "$pidfile"
	local start=$SECONDS
	while ((SECONDS - start < 300)); do
		vm_alive || die "qemu exited (see $vm_dir/console.log)"
		if ssh "${ssh_opts[@]}" "$admin_user@127.0.0.1" true 2>/dev/null; then
			log "VM ready after $((SECONDS - start)) s: ssh as $admin_user works"
			return 0
		fi
		sleep 5
	done
	die "no ssh after 300 s (see $vm_dir/console.log)"
}

# The installer must refuse an unsigned image. Own disk files in .state/vm/refuse,
# so a finished vm:up stays untouched. Success: the install fails AND the log shows
# the signature error of containers-image for our image. Anaconda prints it in its
# fatal error screen, which ends with the prompt below. The terminal wraps long
# lines, so the log is joined into one line before it is matched.
refuse_dir="$vm_dir/refuse"
refuse_image="localhost/fa-refuse:test"
refuse_stop='Press ENTER to exit'
refuse_sig='OpenImage: A signature was required, but no signature exists'
cleanup_refuse() {
	stop_http
	podman rmi -f "$refuse_image" >/dev/null 2>&1 || true
	rm -rf "${refuse_dir:?}"
}

cmd_refuse() {
	parse_args "$@"
	vm_alive && die "VM already running (pid $(<"$pidfile")). Run vm:down first."
	registry_up || die "registry is not running (mise run vm:registry $tag --channel $channel)"
	local base="localhost/${image_name}:${tag}"
	podman image exists "$base" || die "local image $base not found (mise run build $tag --channel $channel)"
	check_install_prereqs
	trap cleanup_refuse EXIT
	mkdir -p "$refuse_dir/ctx"
	# A new marker gives a new digest. The image has no signature in the registry.
	printf 'FROM %s\nRUN mkdir -p /usr/lib/fedora-agentic && echo %s > /usr/lib/fedora-agentic/refuse-marker\n' \
		"$base" "refuse-$(date +%s)-$RANDOM" | podman build -q --pull=never -t "$refuse_image" -f - "$refuse_dir/ctx" >/dev/null
	push_image "$refuse_image" refuse-test 0 >/dev/null
	local rc=0
	EXTRA_STOP="$refuse_stop" run_install "$refuse_dir" refuse-test || rc=$?
	if ((rc == 0)); then
		die "FAIL: the installer accepted an unsigned image"
	fi
	local flat
	flat="$(strip_log "$refuse_dir/install.log" | tr '\n' ' ' | tr -s ' ')"
	if [[ "$flat" != *"--image=10.0.2.2:${REGISTRY_PORT}/${image_name}:refuse-test "*"$refuse_sig"* ]]; then
		echo "---- install log tail ($refuse_dir/install.log)" >&2
		strip_log "$refuse_dir/install.log" | tail -n 40 >&2
		die "FAIL: the install failed for another reason: $install_reason"
	fi
	log "OK: the installer refused the unsigned image: $refuse_sig"
}

cmd_ssh() {
	[[ -r "$ssh_key" ]] || die "no VM key: run vm:up"
	exec ssh "${ssh_opts[@]}" -o BatchMode=no "$admin_user@127.0.0.1" "$@"
}

cmd_down() {
	local purge=0
	[[ "${1:-}" == --purge ]] && purge=1
	if vm_alive; then
		kill "$(<"$pidfile")" || true
		log "VM stopped"
	fi
	rm -f "${pidfile:?}"
	stop_http
	if podman container exists "$registry_name"; then
		podman rm -f "$registry_name" >/dev/null
		log "registry stopped"
	fi
	if ((purge)); then
		# Registry data is owned by a subuid: remove it from inside the user namespace.
		[[ -d "$vm_dir" ]] && podman unshare rm -rf "${vm_dir:?}"
		log "purged $vm_dir (installer cache kept in $root/.state/installer)"
	fi
	return 0
}

sub="${1:-}"
shift || true
case "$sub" in
	registry) cmd_registry "$@" ;;
	up) cmd_up "$@" ;;
	refuse) cmd_refuse "$@" ;;
	ssh) cmd_ssh "$@" ;;
	push-signed) cmd_push_signed "$@" ;;
	push-unsigned) cmd_push_unsigned "$@" ;;
	down) cmd_down "$@" ;;
	*) die "usage: vm.sh registry|up|refuse|ssh|push-signed|push-unsigned|down" ;;
esac
