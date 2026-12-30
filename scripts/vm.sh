#!/usr/bin/env bash
# Local VM acceptance environment: signed test registry + Fedora VM (QEMU/KVM).
# Usage: scripts/vm.sh COMMAND [ARGS]
#   registry [TAG] [--channel C]  start registry:2 on 127.0.0.1:$REGISTRY_PORT, push and sign the image
#   up [TAG] [--channel C]        install the image with Anaconda in a VM, boot it, wait for SSH
#   refuse [TAG] [--channel C]    install an UNSIGNED image: the installer must refuse it (own disk files)
#   iso-up [TAG] [--channel C]    like up, but with the installer ISO: use its install window
#   iso-keys [TAG] [--channel C]  install an ISO with FAKE VPN keys through the text screen,
#                                 test the failing join (own disk files)
#   iso-fallback [TAG] [--channel C]
#                                 start the ISO without a display driver: the text screen must
#                                 open (no install, own disk files)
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

# Real VPN keys of the caller must never get into a test VM.
unset NETBIRD_SETUPKEY NETBIRD_MANAGEMENT_URL TAILSCALE_AUTHKEY TAILSCALE_ARGS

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

ssh_forward=",hostfwd=tcp:127.0.0.1:${VM_SSH_PORT}-:22"

# qemu_common LOGFILE: set the array qemu_args (disks, UEFI, network). The serial port goes to a file.
# disk.qcow2 is the install target, data.img is the data disk. An ISO install also has
# an empty decoy disk in front: then the target is vdc, not the first disk.
qemu_common() {
	local disks=(-drive "if=virtio,file=$qdir/disk.qcow2,format=qcow2"
		-drive "if=virtio,file=$qdir/data.img,format=raw")
	if [[ -f "$qdir/decoy.qcow2" ]]; then
		disks=(-drive "if=virtio,file=$qdir/decoy.qcow2,format=qcow2"
			"${disks[@]:2}" "${disks[@]:0:2}")
	fi
	# shellcheck disable=SC2054
	qemu_args=(-name "$name" -machine q35,accel=kvm -cpu host -smp "$cpus" -m 8192
		-drive if=pflash,format=raw,readonly=on,file=/usr/share/edk2/ovmf/OVMF_CODE.fd
		-drive "if=pflash,format=raw,file=$qdir/vars.fd"
		"${disks[@]}"
		-netdev "user,id=n0$ssh_forward"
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

check_vm_prereqs() {
	local f
	for f in /usr/share/edk2/ovmf/OVMF_CODE.fd /usr/share/edk2/ovmf/OVMF_VARS.fd; do
		[[ -r "$f" ]] || die "missing $f (install edk2-ovmf)"
	done
	registry_up || die "registry is not running (mise run vm:registry)"
	[[ -s "$cosign_pub" ]] || die "no test cosign key (mise run vm:registry)"
}

check_install_prereqs() {
	check_vm_prereqs
	fetch_installer
}

# The image must be in the test registry before an install starts.
need_registry_tag() {
	registry_up || die "registry is not running (mise run vm:registry $tag --channel $channel)"
	curl -fsS "http://127.0.0.1:${REGISTRY_PORT}/v2/${image_name}/tags/list" |
		jq -e --arg t "$tag" '.tags // [] | index($t)' >/dev/null ||
		die "registry has no ${image_name}:${tag} (mise run vm:registry $tag --channel $channel)"
}

# new_disks WORKDIR: empty target disk, data disk, UEFI variables and SSH keys.
new_disks() {
	local wd="$1" k
	qdir="$wd"
	mkdir -p "$wd"
	rm -f "${wd:?}"/{disk.qcow2,decoy.qcow2,vars.fd,expected-hostname}
	cp /usr/share/edk2/ovmf/OVMF_VARS.fd "$wd/vars.fd"
	qemu-img create -q -f qcow2 "$wd/disk.qcow2" 60G
	make_data_disk
	# Throwaway SSH keys: alice (admin) and one for the test users.
	for k in id_admin id_user; do
		[[ -e "$vm_dir/$k" ]] || ssh-keygen -q -t ed25519 -N '' -C "vm-$k" -f "$vm_dir/$k"
	done
}

data_unchanged() {
	[[ "$(sha256sum "$1/data.img" | cut -d' ' -f1)" == "$(<"$1/data.sha256")" ]]
}

strip_log() {
	sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1b(B//g' "$1" | grep -av '^\s*$'
}

# run_install WORKDIR TAG: Kickstart install of fedora-agentic:TAG from the test registry
# into fresh disks in WORKDIR. The Kickstart settings are always the same (SIGNED=1).
# The log goes to WORKDIR/install.log. Return 0 when the install ended well. Otherwise
# return 1 and set install_reason.
install_reason=""

# finish_install PID LOG: wait until the installer VM powers off. Anaconda stops with a
# traceback and waits when an error happens, so the log is watched. EXTRA_STOP (a grep -E
# pattern) also stops the run.
finish_install() {
	local qpid="$1" ilog="$2" start=$SECONDS rc=0
	install_reason=""
	while kill -0 "$qpid" 2>/dev/null; do
		if grep -aq 'Traceback (most recent call last)' "$ilog"; then
			install_reason="the installer failed"
			break
		fi
		if [[ -n "${EXTRA_STOP:-}" ]] && grep -aqE "$EXTRA_STOP" "$ilog"; then
			install_reason="the installer reported an error"
			break
		fi
		if ((SECONDS - start > 600)); then
			install_reason="the install took more than 10 minutes"
			break
		fi
		sleep 3
	done
	if [[ -n "$install_reason" ]]; then
		kill "$qpid" 2>/dev/null || true
		wait "$qpid" 2>/dev/null || true
		return 1
	fi
	wait "$qpid" || rc=$?
	if ((rc != 0)); then
		install_reason="install failed (qemu exit $rc)"
		return 1
	fi
	log "install finished after $((SECONDS - start)) s"
}

run_install() {
	local wd="$1" itag="$2" hdir="$1/http"
	install_reason=""
	rm -rf "${hdir:?}"
	mkdir -p "$hdir"
	rm -f "${wd:?}"/{install.log,http.log}
	new_disks "$wd"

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
	local rc=0
	finish_install $! "$wd/install.log" || rc=1
	stop_http
	rm -f "${ks:?}"
	((rc == 0)) || return 1

	# T6: the second disk must be unchanged before the first boot.
	if ! data_unchanged "$wd"; then
		install_reason="the data disk changed during the install"
		return 1
	fi
	log "data disk unchanged"
}

# boot_installed: boot the installed disks in $qdir in the background and wait for SSH.
boot_installed() {
	log "booting from disk, ssh on 127.0.0.1:$VM_SSH_PORT"
	: >"$qdir/console.log"
	qemu_common console.log
	taskset -c "$pin" qemu-kvm "${qemu_args[@]}" -daemonize -pidfile "$pidfile"
	local start=$SECONDS
	while ((SECONDS - start < 300)); do
		vm_alive || die "qemu exited (see $qdir/console.log)"
		if ssh "${ssh_opts[@]}" "$admin_user@127.0.0.1" true 2>/dev/null; then
			log "VM ready after $((SECONDS - start)) s: ssh as $admin_user works"
			return 0
		fi
		sleep 5
	done
	die "no ssh after 300 s (see $qdir/console.log)"
}

cmd_up() {
	parse_args "$@"
	vm_alive && die "VM already running (pid $(<"$pidfile")). Run vm:down first."
	need_registry_tag
	check_install_prereqs
	rm -f "${vm_dir:?}/console.log" "${vm_dir:?}/qemu.pid"
	trap stop_http EXIT
	if ! run_install "$vm_dir" "$tag"; then
		echo "---- install log tail ($vm_dir/install.log)" >&2
		strip_log "$vm_dir/install.log" | tail -n 40 >&2
		die "$install_reason"
	fi
	trap - EXIT
	boot_installed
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

# --- Installer ISO ----------------------------------------------------------
# The real ISO boots through the UEFI firmware, so the test covers its boot image.
# The install window (gui.py) writes "fa-ask: gui ..." to /dev/kmsg when its state
# changes. The text screen (ask.sh) writes "fa-ask: NAME" before each question. The test
# waits for these lines on the serial port, then types with the QEMU monitor.
# ignore_loglevel shows them although grub uses "quiet". The serial port is the only
# console, so no kernel message can get onto the text screen (virtual console 8).
iso_cmdline="console=ttyS0 ignore_loglevel"
iso_pid=""

# build_test_iso WORKDIR TAG [ARGS]: WORKDIR/test.iso from fedora-agentic:TAG in the
# test registry, through scripts/iso.sh. ARGS are more kernel arguments. VPN values come
# only from the caller.
build_test_iso() (
	local wd="$1" itag="$2" args="${3:-}"
	# Values of the caller must not change the test ISO.
	unset DISK INSTALL_HOSTNAME ADMIN_USER SWAP_SIZE SSH_KEYS PASSWORD_HASH
	export IMAGE_REF="10.0.2.2:${REGISTRY_PORT}/${image_name}:${itag}"
	export SIGNED=1 COSIGN_PUB="$cosign_pub" SIGNED_IDENTITY="$registry_local"
	export SSH_KEY_FILE="$vm_dir/id_admin.pub" END_ACTION=poweroff
	export EXTRA_CMDLINE="$iso_cmdline${args:+ $args}" ISO_OUT="$wd/test.iso" ISO_SKIP_CHECK=1
	usage_channel="$channel" scripts/iso.sh
)

# start_iso LOGFILE ISO: start the ISO on the disks in $qdir, with a monitor socket.
# The socket path has a limit of 108 bytes, so it is relative to the work directory.
start_iso() {
	: >"$qdir/$1"
	rm -f "${qdir:?}/mon.sock"
	qemu_common "$1"
	# The install window needs a DRM device. virtio-vga gives one, also with no display.
	(cd "$qdir" && exec taskset -c "$pin" qemu-kvm "${qemu_args[@]}" -vga virtio \
		-monitor unix:mon.sock,server=on,wait=off \
		-drive "file=$2,media=cdrom,readonly=on,if=none,id=cd0" -device ide-cd,drive=cd0,bootindex=1 \
		-no-reboot) &
	iso_pid=$!
}

stop_iso() {
	if [[ -n "$iso_pid" ]]; then
		kill "$iso_pid" 2>/dev/null || true
		wait "$iso_pid" 2>/dev/null || true
		iso_pid=""
	fi
}

# monitor COMMAND...: run QEMU monitor commands and print the answers.
monitor() {
	(
		cd "$qdir" && python3 -I - "$@" <<'PY'
import socket, sys, time

s = socket.socket(socket.AF_UNIX)
s.settimeout(60)
s.connect("mon.sock")


def answer():
    data = b""
    while not data.endswith(b"(qemu) "):
        chunk = s.recv(4096)
        if not chunk:
            sys.exit("the QEMU monitor closed the connection")
        data += chunk
    return data.decode(errors="replace").replace("\r", "")


answer()
for command in sys.argv[1:]:
    s.sendall(command.encode() + b"\n")
    print(answer())
    if command.startswith("sendkey "):
        # The key is released after 100 ms. The next one must come later.
        time.sleep(0.15)
PY
	)
}

# send_keys KEY...: press keys, for example "esc", "spc", "down" or "ctrl-ret".
send_keys() {
	local key keys=()
	for key in "$@"; do
		keys+=("sendkey $key")
	done
	monitor "${keys[@]}" >/dev/null
	log "keys: $*"
}

# type_line TEXT: type TEXT and Enter on the VM keyboard. TEXT: a-z, 0-9 and "-".
type_line() {
	local text="$1" i c keys=()
	for ((i = 0; i < ${#text}; i++)); do
		c="${text:i:1}"
		[[ "$c" != - ]] || c=minus
		keys+=("sendkey $c")
	done
	monitor "${keys[@]}" "sendkey ret" >/dev/null
	log "typed: ${text:-(only Enter)}"
}

iso_fail() {
	monitor "screendump screen-fail.ppm" >/dev/null 2>&1 || true
	echo "---- serial log tail ($iso_log)" >&2
	strip_log "$iso_log" | tail -n 40 >&2
	die "$1 (screen, if the VM still ran: $qdir/screen-fail.ppm)"
}

iso_log=""
# marker_count REGEX: the number of "fa-ask: REGEX" lines on the serial port. REGEX must
# end at a space or at the end of the line, so more words can follow it.
marker_count() {
	grep -acE "fa-ask: ($1)([[:space:]]|\$)" "$iso_log" || true
}

# has_marker REGEX N SECONDS: wait up to SECONDS for the Nth line.
has_marker() {
	local start=$SECONDS
	while (($(marker_count "$1") < $2)); do
		((SECONDS - start < $3)) || return 1
		sleep 1
	done
}

# wait_marker REGEX N: like has_marker, but the Nth line must come.
wait_marker() {
	local start=$SECONDS
	while ! has_marker "$1" "$2" 1; do
		kill -0 "$iso_pid" 2>/dev/null || iso_fail "qemu exited while waiting for 'fa-ask: $1' ($2)"
		! grep -aq 'Traceback (most recent call last)' "$iso_log" || iso_fail "the installer failed"
		((SECONDS - start < 300)) || iso_fail "no 'fa-ask: $1' ($2) after 300 s"
	done
	log "serial: fa-ask: $1 ($2), after $((SECONDS - start)) s"
}

# enter_until REGEX N: press Enter until the Nth line comes. A key that is typed right
# after a start can get lost (seen once), so send Enter up to 3 times.
enter_until() {
	local i
	for i in 1 2 3; do
		type_line ""
		! has_marker "$1" "$2" 10 || return 0
		log "no 'fa-ask: $1' ($2) after Enter (try $i)"
	done
	iso_fail "the screen ignores the keyboard"
}

# Text screen. The first answer is an empty host name: the screen must ask again.
# Only then type real text.
empty_hostname() {
	wait_marker hostname 1
	enter_until hostname 2
}

# The window must open. A marker of the text screen here means that it did not.
wait_window() {
	wait_marker "gui ready|hostname" 1
	(($(marker_count "gui ready") > 0)) || iso_fail "the text screen opened, not the window"
}

# gui_pick DISK KEY...: press the keys until the window selects DISK (up to 3 times).
gui_pick() {
	local disk="$1" i
	shift
	# The focus leaves the hostname only after the name check. No marker shows this.
	sleep 2
	for i in 1 2 3; do
		send_keys "$@"
		! has_marker "gui disk=$disk" 1 5 || return 0
		log "disk $disk is not selected (try $i)"
	done
	iso_fail "cannot select the disk $disk in the window"
}

# gui_confirm HOST DISK: press Ctrl+Enter and wait for the dialog. Return 0 only if it
# shows exactly HOST and DISK.
gui_confirm() {
	local n line
	n="$(marker_count "gui confirm")"
	send_keys ctrl-ret
	wait_marker "gui confirm" $((n + 1))
	line="$(grep -a 'fa-ask: gui confirm ' "$iso_log" | tail -n 1 | tr -d '\r')"
	log "serial: fa-ask:${line##*fa-ask:}"
	[[ "$line" == *"fa-ask: gui confirm host=$1 disk=$2" ]]
}

# gui_new_hostname NAME: close the dialog and replace the hostname. Alt+H gives the
# focus to the hostname and selects its text. The disk stays selected.
gui_new_hostname() {
	send_keys esc
	# The dialog closes with an animation.
	sleep 2
	send_keys alt-h
	type_line "$1"
}

# screenshot NAME: save the screen as $qdir/NAME.png.
screenshot() {
	# The frame buffer is updated a moment after the text is written.
	sleep 1
	monitor "screendump $1.ppm" >/dev/null
	python3 -I - "$qdir/$1.ppm" "$qdir/$1.png" <<'PY'
import re, struct, sys, zlib

data = open(sys.argv[1], "rb").read()
head = re.match(rb"P6\s+(\d+)\s+(\d+)\s+255\s", data)
width, height = int(head[1]), int(head[2])
pixels = data[head.end() :]
rows = b"".join(b"\0" + pixels[y * width * 3 : (y + 1) * width * 3] for y in range(height))


def chunk(kind, body):
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))


with open(sys.argv[2], "wb") as out:
    out.write(b"\x89PNG\r\n\x1a\n")
    out.write(chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)))
    out.write(chunk(b"IDAT", zlib.compress(rows, 9)))
    out.write(chunk(b"IEND", b""))
PY
	rm -f "${qdir:?}/$1.ppm"
	log "screenshot: $qdir/$1.png"
}

# assert_unwritten WHEN: QEMU has counted no write to any disk (3 with a decoy, else 2).
assert_unwritten() {
	local stats count=2
	[[ ! -f "$qdir/decoy.qcow2" ]] || count=3
	stats="$(monitor 'info blockstats' | grep -a '^virtio[0-9]*:')"
	if [[ "$(grep -c ' wr_bytes=0 .* wr_operations=0 ' <<<"$stats")" != "$count" ]]; then
		echo "$stats" >&2
		iso_fail "FAIL: a disk was written $1"
	fi
	log "OK: no write to any of the $count disks $1: $(grep -o '^virtio[0-9]*\|wr_bytes=[0-9]*' <<<"$stats" | tr '\n' ' ')"
}

disk_sums() {
	(cd "$qdir" && sha256sum decoy.qcow2 data.img disk.qcow2)
}

cmd_iso_up() {
	parse_args "$@"
	vm_alive && die "VM already running (pid $(<"$pidfile")). Run vm:down first."
	need_registry_tag
	check_vm_prereqs
	trap stop_iso EXIT

	rm -f "${vm_dir:?}"/{console.log,install.log,again.log,qemu.pid,vpn-marker,vpn-value,screen-*.png,screen-*.ppm}
	new_disks "$vm_dir"
	qemu-img create -q -f qcow2 "$vm_dir/decoy.qcow2" 60G
	local iso="$vm_dir/test.iso" before start=$SECONDS
	log "building the ISO"
	build_test_iso "$vm_dir" "$tag"
	log "ISO built after $((SECONDS - start)) s ($(du -h "$iso" | cut -f1))"
	before="$(disk_sums)"

	# --- Install through the window. The answers before "back" select the decoy disk:
	# they must not count.
	local host=iso-vm-7
	iso_log="$vm_dir/install.log"
	log "starting the ISO with UEFI firmware: $cpus vCPUs, 8 GiB, cpus $pin (log: $iso_log)"
	start=$SECONDS
	start_iso install.log "$iso"
	wait_window
	# An empty host name must give an error. Only then type real text.
	enter_until "gui host-error" 1
	type_line wrong-name
	# The focus is on the first usable disk: the decoy.
	gui_pick vda spc
	screenshot screen-disks
	assert_unwritten "before the dialog"
	gui_confirm wrong-name vda || iso_fail "FAIL: the dialog does not show wrong-name and vda"
	gui_new_hostname "$host"
	# The data disk is too small. Down can skip its row or stop there.
	gui_pick vdc down spc
	if ! gui_confirm "$host" vdc; then
		log "the dialog is wrong: type the hostname again"
		gui_new_hostname "$host"
		sleep 2
		gui_confirm "$host" vdc || iso_fail "FAIL: the dialog does not show $host and vdc"
	fi
	screenshot screen-confirm
	assert_unwritten "before the word erase"
	[[ "$(disk_sums)" == "$before" ]] || die "FAIL: a disk file changed before the word erase"
	type_line erase
	wait_marker "done disk=vdc" 1
	finish_install "$iso_pid" "$iso_log" || iso_fail "$install_reason"
	iso_pid=""
	log "ISO boot and install took $((SECONDS - start)) s"

	local after
	after="$(disk_sums)"
	[[ "$(grep -v ' disk.qcow2$' <<<"$after")" == "$(grep -v ' disk.qcow2$' <<<"$before")" ]] ||
		die "FAIL: the install changed the decoy disk or the data disk"
	[[ "$after" != "$before" ]] || die "FAIL: the target disk did not change"
	log "OK: decoy (vda) and data disk (vdb) unchanged, only vdc was written"

	# --- Start the ISO again on the installed system and type nothing.
	# A copy of the UEFI variables: this start must not change the boot entries.
	cp "$vm_dir/vars.fd" "$vm_dir/vars.installed"
	iso_log="$vm_dir/again.log"
	log "starting the ISO again, no input"
	before="$after"
	start_iso again.log "$iso"
	wait_window
	sleep 60
	[[ "$(grep -ac 'fa-ask: ' "$iso_log")" == 1 ]] || iso_fail "FAIL: the screen went on without input"
	assert_unwritten "60 s after the window opened"
	screenshot screen-again
	stop_iso
	mv -f "$vm_dir/vars.installed" "$vm_dir/vars.fd"
	[[ "$(disk_sums)" == "$before" ]] || die "FAIL: a disk changed during the second start of the ISO"
	log "OK: all 3 disks unchanged after the second start of the ISO"

	rm -f "${iso:?}" "${iso:?}.sha256" "${vm_dir:?}/mon.sock"
	trap - EXIT
	printf '%s\n' "$host" >"$vm_dir/expected-hostname"
	boot_installed
}

# --- ISO with FAKE VPN keys. Both servers are a closed port of this host, so no key
# can reach a real service. Own work directory, removed at the end.
keys_dir="$vm_dir/iso-keys"
cleanup_iso_keys() {
	stop_iso
	if vm_alive; then
		kill "$(<"$pidfile")" || true
	fi
	rm -f "${pidfile:?}"
	if [[ -n "${KEEP_ISO_KEYS:-}" ]]; then
		log "KEEP_ISO_KEYS: $keys_dir is kept"
	else
		rm -rf "${keys_dir:?}"
	fi
}

# The command is for the VM: it must expand there, or here before ssh.
# shellcheck disable=SC2029
kssh() {
	ssh "${ssh_opts[@]}" "$admin_user@127.0.0.1" "$@"
}

join_unit=fedora-agentic-vpn-join.service
join_motd=/run/motd.d/50-fedora-agentic-vpn-join.motd
join_issue=/run/issue.d/50-fedora-agentic-vpn-join.issue
# join_value PROPERTY: one property of the join unit in the VM.
join_value() {
	kssh "systemctl show -p $1 --value $join_unit"
}

join_state() {
	kssh "systemctl show -p ActiveState -p SubState -p NRestarts -p Result $join_unit" | tr '\n' ' '
}

secrets_dir=/etc/fedora-agentic/secrets
# check_secrets NAME VALUE ...: owner, mode and content of the key files. Only a
# checksum of each value is compared, so no key goes into a command.
check_secrets() {
	local got want
	got="$(kssh "sudo stat -c '%a %U' $secrets_dir")"
	[[ "$got" == "700 root" ]] || die "FAIL: $secrets_dir is $got"
	while (($#)); do
		got="$(kssh "sudo stat -c '%a %U' $secrets_dir/$1")"
		[[ "$got" == "600 root" ]] || die "FAIL: $1 is '$got'"
		want="$(printf '%s' "$2" | sha256sum)"
		[[ "$(kssh "sudo cat $secrets_dir/$1 | sha256sum")" == "$want" ]] || die "FAIL: wrong value in $1"
		shift 2
	done
	log "OK: $secrets_dir is 700 root, the 4 files are 600 root with the exact values"
}

# check_no_leak KEY...: a key is only in the secrets directory. The patterns go through
# stdin, because sudo writes its command line to the journal.
# shellcheck disable=SC2016
check_no_leak() {
	local k patterns="" out rc=0 start=$SECONDS
	for k in "$@"; do
		patterns+="$k"$'\n'"$(printf '%s' "$k" | base64 -w0)"$'\n'
	done
	patterns="${patterns%$'\n'}"
	# Positive control: the same patterns do find the key files.
	printf '%s\n' "$patterns" | kssh "sudo grep -rqiF -f - $secrets_dir" ||
		die "FAIL: the leak search does not find the keys in $secrets_dir"
	out="$(printf '%s\n' "$patterns" |
		kssh 'sudo grep -rliF -D skip --exclude-dir=secrets -f - /sysroot /boot /run /tmp /var/log')" || rc=$?
	((rc == 1)) || die "FAIL: key found on disk (grep rc=$rc): $out"
	log "OK: no key on disk outside the secrets directory (/sysroot /boot /run /tmp /var/log, $((SECONDS - start)) s)"
	rc=0
	out="$(printf '%s\n' "$patterns" | kssh 'p="$(cat)"
		sudo journalctl --no-pager -o export >/dev/shm/fa-journal.$$ || exit 3
		echo "journal: $(stat -c %s /dev/shm/fa-journal.$$) bytes"
		grep -aciF -f <(printf "%s\n" "$p") /dev/shm/fa-journal.$$
		rc=$?
		rm -f /dev/shm/fa-journal.$$
		exit $rc')" || rc=$?
	((rc == 1)) || die "FAIL: key found in the journal (grep rc=$rc): $out"
	log "OK: no key in the journal (${out//$'\n'/, matching lines: })"
}

cmd_iso_keys() {
	parse_args "$@"
	vm_alive && die "VM already running (pid $(<"$pidfile")). Run vm:down first."
	need_registry_tag
	check_vm_prereqs
	# Offset 4 of the port range is not used by any service.
	local closed=$((BASE_PORT + 4))
	! (exec 3<>"/dev/tcp/127.0.0.1/$closed") 2>/dev/null || die "port $closed must be closed, but something listens"
	trap cleanup_iso_keys EXIT
	rm -rf "${keys_dir:?}"
	new_disks "$keys_dir"

	local url="http://10.0.2.2:$closed" nb_key ts_key hex start
	hex="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
	nb_key="FA4E0000-${hex:0:4}-4${hex:4:3}-8${hex:7:3}-${hex:10:12}"
	ts_key="tskey-auth-kFAKE${hex:0:12}-${hex:12:20}"
	log "building the ISO with FAKE keys, both servers $url (closed)"
	(
		export NETBIRD_SETUPKEY="$nb_key" NETBIRD_MANAGEMENT_URL="$url"
		export TAILSCALE_AUTHKEY="$ts_key" TAILSCALE_ARGS="--login-server=$url"
		# fa.text: this install uses the text screen.
		build_test_iso "$keys_dir" "$tag" fa.text
	)

	iso_log="$keys_dir/install.log"
	start=$SECONDS
	log "installing from the ISO (log: $iso_log)"
	start_iso install.log "$keys_dir/test.iso"
	empty_hostname
	(($(marker_count "gui ready") == 0)) || iso_fail "FAIL: the window opened with fa.text"
	type_line iso-keys
	wait_marker disk 1
	type_line 1
	wait_marker confirm 1
	type_line erase
	finish_install "$iso_pid" "$iso_log" || iso_fail "$install_reason"
	iso_pid=""
	data_unchanged "$keys_dir" || die "FAIL: the data disk changed"
	log "ISO boot and install took $((SECONDS - start)) s, data disk unchanged"
	rm -f "${keys_dir:?}/test.iso"
	boot_installed
	local booted=$SECONDS
	[[ "$(kssh hostnamectl --static)" == iso-keys ]] || die "FAIL: the hostname is not the typed one"

	local secrets=(tailscale.authkey "$ts_key" tailscale.args "--login-server=$url"
		netbird.setupkey "$nb_key" netbird.management-url "$url")
	check_secrets "${secrets[@]}"

	# --- The service retries, with the real delays.
	log "join state: $(join_state)"
	local restarts=0 state=""
	while :; do
		restarts="$(join_value NRestarts)"
		state="$(join_value ActiveState)/$(join_value SubState)"
		((restarts >= 1)) && break
		[[ "$state" != failed/* ]] || die "FAIL: the join gave up after one attempt"
		((SECONDS - booted < 600)) || die "FAIL: no retry after 600 s (state $state)"
		sleep 5
	done
	log "OK: retry after $((SECONDS - booted)) s: $(join_state)"
	[[ "$state" == activating/* ]] || die "FAIL: unexpected state $state"
	log "OK: ssh login works during the retries: $(kssh id -un)"
	kssh "test ! -e $join_motd && test ! -e $join_issue" || die "FAIL: a failure notice before the last attempt"
	log "OK: no failure notice between the attempts"
	log "first attempt, from the journal:"
	kssh "sudo journalctl -b -u $join_unit --no-pager -o short-monotonic" | grep -E 'vpn-join|Start|Fail|retry' | head -n 16

	# --- Short delays, then all 5 attempts.
	# vpn-join limits each "up" command with "timeout 120". A wrapper in PATH makes
	# that limit short. Everything else is the real service, commands and keys.
	log "setting short delays and a 15 s limit per command"
	kssh 'sudo mkdir -p /run/fa-test/bin /run/systemd/system/fedora-agentic-vpn-join.service.d &&
		printf "%s\n" "#!/bin/sh" "shift" "exec /usr/bin/timeout 15 \"\$@\"" |
			sudo tee /run/fa-test/bin/timeout >/dev/null &&
		sudo chmod 755 /run/fa-test/bin/timeout && sudo chcon -t bin_t /run/fa-test/bin/timeout &&
		printf "%s\n" "[Service]" "RestartSec=1s" "RestartMaxDelaySec=8s" \
			"Environment=PATH=/run/fa-test/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin" |
			sudo tee /run/systemd/system/fedora-agentic-vpn-join.service.d/test.conf >/dev/null'
	# A stop during an attempt counts as a failure and writes the notice. Remove it,
	# and count the journal lines only from here, so all results come from the new attempts.
	kssh "sudo systemctl daemon-reload && sudo systemctl stop $join_unit && sudo systemctl reset-failed $join_unit"
	sleep 3
	kssh "sudo rm -f $join_motd $join_issue"
	local cursor
	cursor="$(kssh 'sudo journalctl -n0 --show-cursor' | sed -n 's/^-- cursor: //p')"
	[[ -n "$cursor" ]] || die "no journal cursor"
	start=$SECONDS
	kssh "sudo systemctl restart --no-block $join_unit"
	while :; do
		state="$(join_value ActiveState)"
		[[ "$state" == failed ]] && break
		[[ "$state" != active ]] || die "FAIL: the join succeeded"
		((SECONDS - start < 420)) || die "FAIL: not failed after 420 s: $(join_state)"
		sleep 3
	done
	log "final state after $((SECONDS - start)) s: $(join_state)"
	# Longer than the longest delay: a 6th attempt would show now.
	sleep 30
	[[ "$(join_value ActiveState) $(join_value NRestarts)" == "failed 4" ]] ||
		die "FAIL: wanted state failed with 4 restarts: $(join_state)"
	local attempts
	attempts="$(kssh "sudo journalctl -u $join_unit --after-cursor='$cursor' --no-pager -o cat" |
		grep -o 'attempt [0-9]* of [0-9]* failed' | tr '\n' ';')"
	[[ "$attempts" == "attempt 1 of 5 failed;attempt 2 of 5 failed;attempt 3 of 5 failed;attempt 4 of 5 failed;attempt 5 of 5 failed;" ]] ||
		die "FAIL: attempts: $attempts"
	log "OK: exactly 5 attempts, then failed, no 6th after 30 s: $attempts"

	local errors
	errors="$(kssh "sudo journalctl _SYSTEMD_UNIT=fedora-agentic-vpn-join-failed.service -p err --after-cursor='$cursor' --no-pager -o cat")"
	[[ "$(grep -c . <<<"$errors")" == 1 && "$errors" == *"did not join"* ]] ||
		die "FAIL: wanted one error line, got: $errors"
	log "OK: one error line of priority err: $errors"

	# pam_motd shows the notice only for a login shell with a terminal.
	local login
	login="$(printf 'exit\n' | kssh -tt 2>/dev/null | tr -d '\r')"
	[[ "$login" == *"*** ERROR: Tailscale and NetBird did not join. ***"* ]] ||
		die "FAIL: no notice at SSH login: $login"
	log "OK: notice at SSH login:"
	grep -A4 'ERROR:' <<<"$login"
	kssh 'ls -lZ /run/motd.d /run/issue.d'

	# New login prompts on the console (kmscon) and the serial port (agetty) read the
	# issue file now. So the AVC check below covers both readers.
	kssh 'sudo systemctl restart kmsconvt@tty1.service serial-getty@ttyS0.service'
	sleep 8
	grep -aqF '*** ERROR: Tailscale and NetBird did not join. ***' "$keys_dir/console.log" ||
		die "FAIL: no notice at the serial console"
	log "OK: notice at the serial login prompt"

	[[ "$(kssh getenforce)" == Enforcing ]] || die "FAIL: SELinux is not enforcing"
	local avc rc=0
	# --input-logs: without it, ausearch reads the empty stdin of ssh.
	avc="$(kssh 'sudo ausearch --input-logs -m avc,user_avc -ts boot 2>&1')" || rc=$?
	if ((rc != 1)); then
		((rc == 0)) || die "FAIL: ausearch rc=$rc: $avc"
		# The same harmless chcon denial as in tests/vm-acceptance.sh (T1).
		avc="$(grep -E '^type=(USER_)?AVC' <<<"$avc" | grep -vE 'denied  \{ mac_admin \} .* comm="chcon"' || true)"
		[[ -z "$avc" ]] || die "FAIL: AVC denials: $avc"
	fi
	log "OK: SELinux enforcing, no AVC denials"

	check_secrets "${secrets[@]}"
	check_no_leak "$nb_key" "$ts_key"
	log "OK: iso-keys passed"
}

# --- ISO without a display driver: the window cannot open. No install.
fallback_dir="$vm_dir/iso-fallback"
# nomodeset stops the GPU driver. With UEFI, simpledrm still makes a DRM device from the
# firmware frame buffer, so it must be off too. Then no driver draws the text screen in
# this VM: the screenshot can show an old picture.
no_display="nomodeset initcall_blacklist=simpledrm_platform_driver_init"
cleanup_iso_fallback() {
	stop_iso
	# The screenshots stay after the work directory is gone.
	cp "$fallback_dir"/screen-* "$vm_dir/" 2>/dev/null || true
	rm -rf "${fallback_dir:?}"
}

cmd_iso_fallback() {
	parse_args "$@"
	vm_alive && die "VM already running (pid $(<"$pidfile")). Run vm:down first."
	check_vm_prereqs
	trap cleanup_iso_fallback EXIT
	# No SSH port, so this test can run at the same time as vm:iso.
	ssh_forward=""
	rm -rf "${fallback_dir:?}"
	rm -f "${vm_dir:?}"/{screen-fallback.png,screen-fail.ppm}
	new_disks "$fallback_dir"
	log "building the ISO with: $no_display"
	build_test_iso "$fallback_dir" "$tag" "$no_display"

	iso_log="$fallback_dir/install.log"
	local start=$SECONDS
	log "starting the ISO (log: $iso_log)"
	start_iso install.log "$fallback_dir/test.iso"
	wait_marker "gui ready|hostname" 1
	(($(marker_count "gui ready") == 0)) || iso_fail "FAIL: the window opened without a display driver"
	# The text screen reads the keyboard.
	empty_hostname
	assert_unwritten "with the text screen open"
	screenshot screen-fallback
	log "OK: iso-fallback passed, the text screen opened ($((SECONDS - start)) s)"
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
	iso-up) cmd_iso_up "$@" ;;
	iso-keys) cmd_iso_keys "$@" ;;
	iso-fallback) cmd_iso_fallback "$@" ;;
	ssh) cmd_ssh "$@" ;;
	push-signed) cmd_push_signed "$@" ;;
	push-unsigned) cmd_push_unsigned "$@" ;;
	down) cmd_down "$@" ;;
	*) die "usage: vm.sh registry|up|refuse|iso-up|iso-keys|iso-fallback|ssh|push-signed|push-unsigned|down" ;;
esac
