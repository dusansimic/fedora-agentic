#!/usr/bin/env bash
# VM acceptance test. Runs on the host against the VM from `mise run vm:up`.
# Real VPN keys and T3 Code are tested by hand.
# The last checks change the VM: they push signed images to the test registry,
# stage an update and reboot once. After them the VM runs a derived image, not the
# first one. The test users (erin, bob, carol, dave) are removed at the start and at
# the end, so `mise run vm:test` can run twice in a row. Helper images on the host
# are removed when the script ends. Needs cosign and podman (run with mise).
# shellcheck disable=SC2329,SC2016
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
scripts/ports.sh >/dev/null
# shellcheck source=/dev/null
. .state/ports.env

image_name="${IMAGE_NAME:-fedora-agentic}"
vm_dir="$root/.state/vm"
logdir="$vm_dir/test-logs"
state="$vm_dir/test-state"
mkdir -p "$logdir" "$state"
rm -f "${logdir:?}"/*.log "${state:?}"/*
expect_ref="10.0.2.2:${REGISTRY_PORT}/${image_name}:"
helper_unsigned="localhost/fa-vmtest:unsigned"
helper_marker="localhost/fa-vmtest:marker"

ssh_base=(-p "$VM_SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
	-o LogLevel=ERROR -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15)

# vm USER CMD... : run a command as USER over ssh (alice, the admin, uses the admin key).
vm() {
	local user="$1" key="$vm_dir/id_user"
	shift
	[[ "$user" == alice ]] && key="$vm_dir/id_admin"
	ssh "${ssh_base[@]}" -i "$key" "$user@127.0.0.1" "$@"
}
admin() { vm alice "$@"; }

cleanup_users() {
	local u
	for u in erin bob carol dave; do
		admin "sudo agentic-user remove $u" >/dev/null 2>&1 || true
	done
}
cleanup() {
	podman rmi -f "$helper_unsigned" "$helper_marker" >/dev/null 2>&1 || true
	cleanup_users
}

results=()
failed=0
# check "name" function : run the function, capture output in a log, record result.
check() {
	local name="$1" fn="$2" log rc
	log="$logdir/$(printf '%s' "$name" | tr -c 'A-Za-z0-9' '_').log"
	echo "==> $name"
	# set -e: every failed line in a check fails the check, not only the last one.
	(
		set -e
		"$fn"
	) >"$log" 2>&1
	rc=$?
	if ((rc == 0)); then
		results+=("PASS|$name")
	else
		results+=("FAIL|$name")
		failed=1
		echo "---- FAIL: $name (log $log)"
		tail -n 25 "$log"
		echo "----"
	fi
}

t_start=$SECONDS
admin true || {
	echo "cannot ssh into the VM. Run: mise run vm:up" >&2
	exit 2
}
trap cleanup EXIT
cleanup_users
pubkey="$(<"$vm_dir/id_user.pub")"

boot_id() { admin 'cat /proc/sys/kernel/random/boot_id'; }
bootc_json() { admin 'sudo bootc status --format json'; }
# booted_ref: the image reference of the booted deployment, as the VM sees it.
booted_ref() { bootc_json | jq -r '.status.booted.image.image.image'; }

# wait_running: wait until systemd has finished the start and print the state.
wait_running() {
	local out
	out="$(admin 'timeout 300 systemctl is-system-running --wait' || true)"
	echo "system state: $out"
	[[ "$out" == running ]] || {
		admin 'systemctl --failed --no-legend' || true
		return 1
	}
}

# build_derived IMAGE MARKER: a tiny image on top of the local image under test.
build_derived() {
	local base ctx="$vm_dir/test-build"
	base="localhost/${image_name}:$(booted_ref | sed 's/.*://')"
	podman image exists "$base" || {
		echo "local image $base not found"
		return 1
	}
	mkdir -p "$ctx"
	printf 'FROM %s\nRUN mkdir -p /usr/lib/fedora-agentic && echo %s > /usr/lib/fedora-agentic/vmtest-marker\n' \
		"$base" "$2" | podman build -q --pull=never -t "$1" -f - "$ctx" >/dev/null
}

t_image() {
	local ref
	ref="$(admin 'rpm-ostree status --json' | jq -r '.deployments[] | select(.booted) | ."container-image-reference"')"
	echo "booted: $ref"
	[[ "$ref" == *"$expect_ref"* ]]
}

# The first-boot unit stages the same image as verified (signature containerPolicy).
t_firstboot_sig() {
	local i sig
	for i in $(seq 1 30); do
		sig="$(bootc_json | jq -r '[.status.booted, .status.staged] | map(select(. != null) | .image.image.signature) | join(" ")')"
		echo "try $i: signatures booted/staged: $sig"
		[[ " $sig " == *" containerPolicy "* ]] && break
		sleep 5
	done
	[[ " $sig " == *" containerPolicy "* ]]
	[[ "$(admin 'systemctl show -p Result --value fedora-agentic-enforce-signature.service')" == success ]]
}

t_running() {
	wait_running
}

t_versions() {
	admin 'set -e; tmux -V; mise --version; tailscale version | head -n1; netbird version; docker --version; virsh --version; toolbox --version'
}

t_services() {
	local s out
	for s in sshd firewalld tailscaled netbird docker.socket; do
		out="$(admin "systemctl is-active $s")" || {
			echo "$s: $out"
			return 1
		}
		echo "$s: $out"
	done
	grep -qx enabled < <(admin 'systemctl is-enabled docker.service')
	grep -qx enabled < <(admin 'systemctl is-enabled fwupd-refresh.timer')
	grep -qx active < <(admin 'systemctl is-active fwupd-refresh.timer')
	local zone
	zone="$(admin 'sudo firewall-cmd --zone=trusted --list-interfaces')"
	echo "trusted: $zone"
	[[ " $zone " == *" tailscale0 "* && " $zone " == *" wt0 "* ]]
}

t_create_users() {
	set -e
	admin "sudo agentic-user add erin --key '$pubkey' --docker --virt"
	admin "sudo agentic-user add bob --key '$pubkey' --shell zsh"
	admin "sudo agentic-user add carol --key '$pubkey' --shell fish"
}

tools_cmd='claude --version && codex --version && node -v && gh --version && glab --version && fj version && tea --version'
t_tools_for() {
	local u="$1"
	vm "$u" "$tools_cmd"
}
t_tools_erin() { t_tools_for erin; }
t_tools_bob() {
	[[ "$(vm bob 'echo $SHELL')" == /usr/bin/zsh ]] && t_tools_for bob
}
t_tools_carol() {
	[[ "$(vm carol 'echo $SHELL')" == /usr/bin/fish ]] && t_tools_for carol
}

t_docker_erin() {
	grep -q 'Hello from Docker' < <(vm erin 'docker run --rm docker.io/library/hello-world')
}
t_docker_bob() {
	local out
	out="$(vm bob 'docker ps 2>&1' || true)"
	echo "$out"
	[[ "$out" == *"permission denied"* ]]
}

t_bootstrap() {
	set -e
	vm erin 'mise run agentic:bootstrap'
	vm erin 'test -e ~/.local/state/fedora-agentic/bootstrapped'
}

t_python() {
	set -e
	vm erin 'mkdir -p ~/proj && cd ~/proj && (mise use python@3.14 || mise use python@latest)'
	vm erin 'cd ~/proj && python -V'
}

t_set_shell() {
	set -e
	admin 'sudo agentic-user set-shell bob fish'
	[[ "$(vm bob 'echo $SHELL')" == /usr/bin/fish ]]
	[[ "$(vm bob 'echo $fish_pid')" =~ ^[0-9]+$ ]]
}

t_toolbox() {
	set -e
	vm erin 'toolbox create -y'
	grep -q '^NAME=' < <(vm erin 'toolbox run cat /etc/os-release')
}

t_tmux() {
	set -e
	vm erin 'tmux new-session -d -s keep "sleep 3000"'
	sleep 3
	grep -q '^keep:' < <(vm erin 'tmux ls')
	[[ "$(vm erin 'loginctl show-user erin -p Linger')" == Linger=yes ]]
	vm erin 'tmux kill-session -t keep'
}

t_virt() {
	set -e
	local img=cirros-0.6.2-x86_64-disk.img
	vm erin 'docker run -d --name keep docker.io/library/alpine sleep 600'
	vm erin 'virsh -c qemu:///system net-info default | grep -q "Active:.*yes" || virsh -c qemu:///system net-start default'
	vm erin "mkdir -p ~/virt && cd ~/virt && curl -fsSL -o disk.img https://download.cirros-cloud.net/0.6.2/$img && chmod 666 disk.img"
	# The disk must be readable by the qemu user: put a copy in the libvirt image dir.
	admin "sudo install -m 0644 -o qemu -g qemu /var/home/erin/virt/disk.img /var/lib/libvirt/images/cirros-test.img"
	vm erin 'virt-install --connect qemu:///system --name cirros-test --memory 256 --vcpus 1 --import --disk path=/var/lib/libvirt/images/cirros-test.img --osinfo detect=on,require=off --network network=default --graphics none --noautoconsole'
	local i state="" leases=""
	for i in $(seq 1 60); do
		state="$(vm erin 'virsh -c qemu:///system domstate cirros-test')"
		leases="$(vm erin 'virsh -c qemu:///system net-dhcp-leases default' | grep -c ipv4 || true)"
		echo "try $i: state=$state leases=$leases"
		[[ "$state" == running && "$leases" -ge 1 ]] && break
		sleep 5
	done
	[[ "$state" == running ]]
	[[ "$leases" -ge 1 ]] || echo "WARNING: no DHCP lease seen"
	grep -q Up < <(vm erin 'docker ps --filter name=keep --format "{{.Status}}"')
	vm erin 'virsh -c qemu:///system destroy cirros-test; virsh -c qemu:///system undefine cirros-test --nvram || virsh -c qemu:///system undefine cirros-test'
	vm erin 'docker rm -f keep'
	admin 'sudo rm -f /var/lib/libvirt/images/cirros-test.img'
}

t_docker_bind() {
	set -e
	vm erin 'docker run -d --name pb -p 18080:80 docker.io/library/nginx:alpine'
	local out
	out="$(vm erin 'docker port pb')"
	echo "$out"
	vm erin 'docker rm -f pb' >/dev/null
	[[ "$out" == *127.0.0.1:18080* && "$out" != *0.0.0.0* ]]
}

t_admin() {
	set -e
	admin "sudo agentic-user add dave --key '$pubkey' --admin"
	grep -qx wheel < <(vm dave 'id -nG' | tr ' ' '\n')
	vm dave 'sudo -n true'
}

t_upgrade() {
	admin 'sudo bootc upgrade --check'
}

# T1: sshd can read authorized_keys, SELinux enforces, no denials.
t_selinux() {
	local lbl rc=0 out
	lbl="$(admin 'ls -Z /var/home/alice/.ssh/authorized_keys')"
	echo "$lbl"
	[[ "$lbl" == *ssh_home_t* ]]
	[[ "$(admin getenforce)" == Enforcing ]]
	out="$(admin 'sudo ausearch -m avc,user_avc -ts boot 2>&1')" || rc=$?
	echo "ausearch rc=$rc: $out"
	((rc == 1)) && [[ "$out" == *"no matches"* ]]
}

# D9: root file system is ext4.
t_ext4() {
	[[ "$(admin 'findmnt -no FSTYPE /sysroot')" == ext4 ]]
}

# D10: swap partition active, zswap on, no zram.
t_swap() {
	local sw
	sw="$(admin 'swapon --noheadings --bytes --show=NAME,TYPE,SIZE')"
	echo "swap: $sw"
	[[ "$(awk '$2 == "partition" && $3 >= 16000000000' <<<"$sw" | wc -l)" -ge 1 ]]
	[[ "$(admin 'cat /sys/module/zswap/parameters/enabled')" == Y ]]
	[[ "$(admin 'ls /sys/block | grep -c zram || true')" == 0 ]]
	[[ "$sw" != *zram* ]]
}

# D8: tailscaled runs and does not update itself.
t_tailscale() {
	local prefs
	[[ "$(admin 'systemctl is-active tailscaled')" == active ]]
	prefs="$(admin 'sudo tailscale debug prefs')"
	grep -E '"Apply": false' <<<"$prefs"
}

# T5: no Kickstart copy in /root, and the fake VPN value is nowhere on the disk
# except in the secrets directory (0700, files 0600). The patterns go through
# stdin, because sudo logs the command line to the journal.
t_secrets() {
	local marker value b64 b64n out rc=0 dir=/etc/fedora-agentic/secrets
	marker="$(<"$vm_dir/vpn-marker")"
	value="$(<"$vm_dir/vpn-value")"
	b64="$(printf '%s' "$value" | base64 -w0)"
	b64n="$(printf '%s\n' "$value" | base64 -w0)"
	out="$(admin 'sudo find /root /var/roothome -maxdepth 1 -name "*ks.cfg"')"
	echo "kickstart copies: [$out]"
	[[ -z "$out" ]]
	out="$(printf '%s\n' "$marker" "$b64" "$b64n" |
		admin 'sudo grep -rlF -D skip --exclude-dir=secrets -f - /sysroot /boot')" || rc=$?
	echo "grep rc=$rc: [$out]"
	((rc == 1))
	[[ "$(admin "sudo stat -c '%a %U' $dir")" == "700 root" ]]
	[[ "$(admin "sudo stat -c '%a %U' $dir/netbird.management-url")" == "600 root" ]]
	[[ "$(admin "sudo cat $dir/netbird.management-url")" == "$value" ]]
	[[ "$(admin 'systemctl show -p Result --value fedora-agentic-vpn-join.service')" == success ]]
}

# T6: the second disk still has its data and its file system.
t_datadisk() {
	[[ "$(admin 'sudo blkid -o value -s TYPE /dev/vdb')" == ext4 ]]
	local got
	got="$(admin 'sudo mkdir -p /run/vdb-test && sudo mount -o ro,noload /dev/vdb /run/vdb-test && sudo cat /run/vdb-test/marker.txt; sudo umount /run/vdb-test')"
	echo "marker: $got"
	[[ "$got" == "$(<"$vm_dir/data-src/marker.txt")" ]]
}

# General: podman load works as a normal user and as root (policy has all transports).
t_podman_load() {
	set -e
	local img=docker.io/library/hello-world tar=/tmp/fa-load-test.tar
	vm erin "podman pull -q $img >/dev/null && podman save -o $tar $img && podman rmi -f $img >/dev/null"
	vm erin "podman load -i $tar"
	vm erin "podman image exists $img && podman rmi -f $img >/dev/null"
	admin "sudo podman load -i $tar"
	admin "sudo podman image exists $img && sudo podman rmi -f $img >/dev/null; sudo rm -f $tar"
}

# T3: a signed image is accepted, an unsigned image in the same repository is refused.
t_switch_signed() {
	local ref out
	ref="$(booted_ref)"
	out="$(admin "sudo bootc switch --enforce-container-sigpolicy '$ref' 2>&1")" || {
		echo "$out"
		return 1
	}
	echo "$out"
	bootc_json | jq -e '[.status.booted, .status.staged] | map(select(. != null) | .image.image.signature) | any(. == "containerPolicy")'
}

t_switch_unsigned() {
	set -e
	local ref staged_before staged_after out rc=0
	ref="$(booted_ref)"
	staged_before="$(bootc_json | jq -r '.status.staged.image.imageDigest // "none"')"
	build_derived "$helper_unsigned" "unsigned-$RANDOM"
	scripts/vm.sh push-unsigned "$helper_unsigned" unsigned-test
	out="$(admin "sudo bootc switch --enforce-container-sigpolicy '${ref%:*}:unsigned-test' 2>&1")" || rc=$?
	echo "rc=$rc: $out"
	((rc != 0))
	# The reason must be the signature, not a network or syntax error.
	grep -Eqi 'signature' <<<"$out"
	staged_after="$(bootc_json | jq -r '.status.staged.image.imageDigest // "none"')"
	[[ "$staged_before" == "$staged_after" ]]
}

# T2: a new signed image under the same tag is staged, and the host does not reboot.
t_update_stage() {
	set -e
	local marker digest before staged
	marker="vmtest-$(date +%s)-$RANDOM"
	build_derived "$helper_marker" "$marker"
	digest="$(scripts/vm.sh push-signed "$helper_marker" "$(booted_ref | sed 's/.*://')" | tail -n1 | awk '{print $2}')"
	echo "pushed $digest"
	before="$(boot_id)"
	vm erin "echo $marker > ~/persist-marker"
	admin 'sudo systemctl start bootc-fetch-apply-updates.service'
	staged="$(bootc_json | jq -r '.status.staged.image.imageDigest // empty')"
	echo "staged: $staged"
	[[ "$staged" == "$digest" ]]
	[[ "$(boot_id)" == "$before" ]]
	printf '%s' "$marker" >"$state/marker"
	printf '%s' "$digest" >"$state/digest"
	printf '%s' "$before" >"$state/boot_id"
}

# T2, second part: after one reboot the new image runs, with its signature record.
t_update_reboot() {
	set -e
	local old marker digest i now=""
	old="$(<"$state/boot_id")"
	marker="$(<"$state/marker")"
	digest="$(<"$state/digest")"
	timeout 30 ssh "${ssh_base[@]}" -i "$vm_dir/id_admin" alice@127.0.0.1 'sudo systemctl reboot' || true
	for i in $(seq 1 60); do
		now="$(boot_id 2>/dev/null || true)"
		[[ -n "$now" && "$now" != "$old" ]] && break
		sleep 5
	done
	[[ -n "$now" && "$now" != "$old" ]]
	echo "new boot after about $((i * 5)) s"
	wait_running
	[[ "$(admin 'cat /usr/lib/fedora-agentic/vmtest-marker')" == "$marker" ]]
	local st
	st="$(bootc_json)"
	[[ "$(jq -r '.status.booted.image.imageDigest' <<<"$st")" == "$digest" ]]
	[[ "$(jq -r '.status.booted.image.image.signature' <<<"$st")" == containerPolicy ]]
	[[ "$(vm erin 'cat ~/persist-marker')" == "$marker" ]]
	vm erin 'test -e ~/.local/state/fedora-agentic/bootstrapped'
}

check "1 booted image is ours" t_image
check "1b first-boot unit staged a verified image" t_firstboot_sig
check "1c system running (no failed units)" t_running
check "2 tool versions" t_versions
check "3 services + firewalld trusted zone" t_services
check "4a create users erin/bob/carol" t_create_users
check "4b non-interactive tools: erin (bash)" t_tools_erin
check "4c non-interactive tools: bob (zsh)" t_tools_bob
check "4d non-interactive tools: carol (fish)" t_tools_carol
check "5a docker run: erin (docker group)" t_docker_erin
check "5b docker denied: bob" t_docker_bob
check "6a agentic:bootstrap: erin" t_bootstrap
check "6b mise python in project: erin" t_python
check "7 set-shell bob fish" t_set_shell
check "8 toolbox create + run: erin" t_toolbox
check "9 tmux survives disconnect + linger" t_tmux
check "10 libvirt VM + docker container: erin" t_virt
check "10b docker -p binds 127.0.0.1 by default" t_docker_bind
check "10c --admin user has passwordless sudo, group wheel" t_admin
check "11 bootc upgrade --check" t_upgrade
check "T1 authorized_keys ssh_home_t, enforcing, no AVC" t_selinux
check "D9 root file system is ext4" t_ext4
check "D10 swap partition, zswap Y, no zram" t_swap
check "D8 tailscaled active, self-update off" t_tailscale
check "T5 no Kickstart copy, VPN value not leaked, secrets 0700/0600" t_secrets
check "T6 second disk keeps its data" t_datadisk
check "podman load works (user and root)" t_podman_load
check "T3 bootc switch accepts the signed image" t_switch_signed
check "T3 bootc switch refuses an unsigned image" t_switch_unsigned
check "T2 new signed image is staged, no reboot" t_update_stage
check "T2 reboot: new image, containerPolicy, system running, data kept" t_update_reboot

cleanup_users
echo
echo "RESULT"
printf '%-6s %s\n' STATUS CHECK
for r in "${results[@]}"; do
	printf '%-6s %s\n' "${r%%|*}" "${r#*|}"
done
echo "Logs: $logdir  Time: $((SECONDS - t_start)) s"
exit "$failed"
