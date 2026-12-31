#!/usr/bin/env bash
# VM acceptance test. Runs on the host against the VM from `mise run vm:up` or `vm:iso`.
# Real VPN keys and T3 Code are tested by hand.
# The last checks change the VM: they push signed images to the test registry,
# stage an update and reboot once. After them the VM runs a derived image, not the
# first one. The test users (erin, bob, carol, dave) are removed at the start and at
# the end, and the cleanup checks remove their Docker data, so `mise run vm:test`
# can run twice in a row. Helper images on the host are removed when the script
# ends. Needs cosign and podman (run with mise).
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

# The host name that the ISO test typed on the install screen (vm.sh iso-up).
t_hostname() {
	local got
	got="$(admin 'hostnamectl --static')"
	echo "hostname: $got"
	[[ "$got" == "$(<"$vm_dir/expected-hostname")" ]]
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

tools_cmd='claude --version && codex --version && node -v && gh --version && fj version'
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
	# --input-logs: without it, ausearch reads the empty stdin of ssh and finds nothing.
	out="$(admin 'sudo ausearch --input-logs -m avc,user_avc -ts boot 2>&1')" || rc=$?
	echo "ausearch rc=$rc: $out"
	if ((rc == 1)); then
		[[ "$out" == *"no matches"* ]]
		return
	fi
	((rc == 0)) || return 1
	# A system service calls chcon at each boot and gets this harmless denial.
	out="$(grep -E '^type=(USER_)?AVC' <<<"$out" | grep -vE 'denied  \{ mac_admin \} .* comm="chcon"' || true)"
	echo "denials: [$out]"
	[[ -z "$out" ]]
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
	out="$(admin 'sudo find /root /var/roothome -maxdepth 1 -name "*ks.cfg"')"
	echo "kickstart copies: [$out]"
	[[ -z "$out" ]]
	# An install without VPN values (vm.sh iso-up) writes no secrets directory.
	if [[ ! -f "$vm_dir/vpn-value" ]]; then
		echo "no VPN values: $dir must not exist"
		admin "sudo test ! -e $dir"
		return
	fi
	marker="$(<"$vm_dir/vpn-marker")"
	value="$(<"$vm_dir/vpn-value")"
	b64="$(printf '%s' "$value" | base64 -w0)"
	b64n="$(printf '%s\n' "$value" | base64 -w0)"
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

# --- Agent screens ---------------------------------------------------------
# One agent session is a user unit that holds a desktop-mcp server (tests/lib/mcp-client.py).
# screen_lib goes in front of each remote script.
screen_lib='set -euo pipefail
dir=$XDG_RUNTIME_DIR/agentic-screens
# session NAME KEY: start a session, if it does not run.
session() {
	systemctl --user is-active --quiet "vmtest-$1" ||
		systemd-run --user --quiet --collect --unit="vmtest-$1" -E "CLAUDE_CODE_SESSION_ID=$2" \
			/usr/bin/python3 "$HOME/mcp-client.py" hold "$XDG_RUNTIME_DIR/vmtest-$1.sock"
}
session_end() { systemctl --user stop "vmtest-$1"; }
# mcp NAME TOOL [ARGUMENTS]
mcp() { python3 "$HOME/mcp-client.py" call "$XDG_RUNTIME_DIR/vmtest-$1.sock" "${@:2}"; }
# screen_of NAME: the display number. The first call of a session creates the screen.
screen_of() {
	local info
	info="$(mcp "$1" screen_info)"
	sed -n "s/^Private screen: DISPLAY=:\([0-9]*\) .*/\1/p" <<<"$info" | grep .
}
# wait_window NAME TITLE
wait_window() {
	local i
	for i in $(seq 1 100); do
		if grep -q -- "$2" <<<"$(mcp "$1" windows)"; then return 0; fi
		sleep 0.2
	done
	mcp "$1" windows
	return 1
}
# listed N: the daemon still has screen N.
listed() { grep -q "^$1[[:space:]]" <<<"$(agentic-screen list)"; }
# connect SOCKET
connect() { python3 -c "import socket, sys; socket.socket(socket.AF_UNIX).connect(sys.argv[1])" "$1"; }'

# remote USER [LINE...]: run screen_lib, the LINEs and stdin as a bash script of USER.
# bash -s also works for a user with another login shell.
remote() {
	local user="$1"
	shift
	{
		printf '%s\n' "$screen_lib" "$@"
		cat
	} | vm "$user" bash -s
}
mcp_client() { vm "$1" 'cat >mcp-client.py' <tests/lib/mcp-client.py; }
# erin_screen: "N UID" of the first session of erin.
erin_screen() {
	remote erin <<'EOF'
session s1 vmtest-erin-1
n="$(screen_of s1)"
echo "$n $(id -u)"
EOF
}

t_screen_two() {
	mcp_client erin
	remote erin <<'EOF'
session s1 vmtest-erin-1
session s2 vmtest-erin-2
n1="$(screen_of s1)"
n2="$(screen_of s2)"
echo "screens: $n1 $n2"
[[ "$n1" != "$n2" ]]
mcp s1 launch '{"command": "xterm -T vmtest-one -e sleep 3000"}'
wait_window s1 vmtest-one
other="$(mcp s2 windows)"
echo "windows of the second screen: $other"
[[ "$other" != *vmtest-one* ]]
grep '^image: png' <<<"$(mcp s1 screenshot)"
mcp s1 click '{"x": 5, "y": 5}'
# The shell of a session gets the display of that session.
[[ "$(CLAUDE_CODE_SESSION_ID=vmtest-erin-2 bash -c 'echo "${DISPLAY-unset}"')" == ":$n2" ]]
EOF
}

t_screen_users() {
	local info n uid
	info="$(erin_screen)"
	read -r n uid <<<"$info"
	mcp_client bob
	# The same commands work for erin, so a failure for bob is not a missing file.
	remote erin <<'EOF'
n="$(screen_of s1)"
DISPLAY=":$n" XAUTHORITY="$dir/xauth" xdpyinfo >/dev/null
connect "$dir/$n.vnc"
connect "$dir/ctl.sock"
EOF
	remote bob "n=$n other=/run/user/$uid/agentic-screens" <<'EOF'
session b1 vmtest-bob-1
mine="$(screen_of b1)"
echo "screens: erin $n, bob $mine"
[[ "$mine" != "$n" ]]
DISPLAY=":$mine" XAUTHORITY="$dir/xauth" xdpyinfo >/dev/null
if out="$(DISPLAY=":$n" XAUTHORITY="$dir/xauth" xdpyinfo 2>&1)"; then
	echo "bob opened the display of erin"
	exit 1
fi
echo "$out"
grep -q 'Authorization required' <<<"$out"
for f in "$other/$n.vnc" "$other/ctl.sock"; do
	if out="$(connect "$f" 2>&1)"; then
		echo "bob opened $f"
		exit 1
	fi
	grep PermissionError <<<"$out"
done
if cat "$other/xauth" >/dev/null 2>&1; then
	echo "bob can read the cookies of erin"
	exit 1
fi
session_end b1
EOF
}

t_screen_vnc() {
	local info n uid banner="" pid i
	info="$(erin_screen)"
	read -r n uid <<<"$info"
	ssh "${ssh_base[@]}" -i "$vm_dir/id_user" -o ExitOnForwardFailure=yes -N \
		-L "127.0.0.1:$VNC_PORT:/run/user/$uid/agentic-screens/$n.vnc" erin@127.0.0.1 &
	pid=$!
	# The check runs in a subshell. Expand now: the variable is gone when the trap runs.
	# shellcheck disable=SC2064
	trap "kill $pid 2>/dev/null || true" EXIT
	for i in $(seq 1 50); do
		banner="$(timeout 5 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1" && head -c 11 <&3' _ "$VNC_PORT" 2>/dev/null || true)"
		[[ -n "$banner" ]] && break
		sleep 0.2
	done
	echo "try $i: banner: $banner"
	[[ "$banner" == "RFB 003.008" ]]
}

# Sandbox proof: each renderer has a seccomp filter (mode 2) and its own PID namespace
# (NSpid shows two or more PIDs). All of the browser stays in the slice of the screen,
# so that the memory limit applies to it.
t_screen_chromium() {
	remote erin <<'EOF'
session s1 vmtest-erin-1
n="$(screen_of s1)"
# Chromium can move itself to its own systemd scope. That needs a running user bus.
systemctl --user start dbus.service
echo '<title>vmtest-page</title>' >~/vmtest.html
mcp s1 open_url "{\"url\": \"file://$HOME/vmtest.html\"}"
wait_window s1 vmtest-page
sleep 5
renderers="$(pgrep -u "$USER" -f -- '--type=renderer')"
for p in $renderers; do
	echo "renderer $p:"
	grep -E '^(Seccomp|NSpid):' "/proc/$p/status"
	grep -qx $'Seccomp:\t2' "/proc/$p/status"
	[[ "$(awk '/^NSpid:/ { print NF - 1 }' "/proc/$p/status")" -ge 2 ]]
done
if pgrep -u "$USER" -af -- '--no-sandbox|--disable-setuid-sandbox|--disable-seccomp'; then
	echo "Chromium runs with its sandbox off"
	exit 1
fi
pgrep -u "$USER" -f -- "--user-data-dir=$HOME/.cache/agentic-screens/$n/chromium" >/dev/null
for p in $(pgrep -u "$USER" -f chromium); do
	cgroup="$(cat "/proc/$p/cgroup" 2>/dev/null)" || continue # it ended just now
	if [[ "$cgroup" != *"/agentic-screen-$n.slice/"* ]]; then
		echo "process $p is not in the slice of screen $n: $cgroup"
		exit 1
	fi
done
EOF
}

t_screen_back() {
	remote erin <<'EOF'
session s1 vmtest-erin-1
n="$(screen_of s1)"
grep -q vmtest-one <<<"$(mcp s1 windows)"
session_end s1
for i in $(seq 1 50); do
	[[ -e "$dir/by-key/vmtest-erin-1.$n" ]] && break
	sleep 0.2
done
[[ -e "$dir/by-key/vmtest-erin-1.$n" && ! -e "$dir/by-key/vmtest-erin-1" ]]
# While the screen waits, shell commands of the session do not use it.
[[ "$(CLAUDE_CODE_SESSION_ID=vmtest-erin-1 bash -c 'echo "${DISPLAY-unset}"')" == unset ]]
sleep 3
listed "$n"
DISPLAY=":$n" XAUTHORITY="$dir/xauth" xdpyinfo >/dev/null
session s1 vmtest-erin-1
back="$(screen_of s1)"
echo "screen before: $n, after: $back"
[[ "$back" == "$n" ]]
grep -q vmtest-one <<<"$(mcp s1 windows)"
[[ -e "$dir/by-key/vmtest-erin-1" && ! -e "$dir/by-key/vmtest-erin-1.$n" ]]
EOF
}

t_screen_expires() {
	remote erin <<'EOF'
session_end s1
session_end s2
mkdir -p ~/.config/systemd/user/fedora-agentic-screend.service.d
printf '[Service]\nEnvironment=AGENTIC_SCREEN_KEEP=5\n' \
	>~/.config/systemd/user/fedora-agentic-screend.service.d/vmtest.conf
systemctl --user daemon-reload
systemctl --user restart fedora-agentic-screend.service # this removes all screens of erin
session s3 vmtest-erin-3
n="$(screen_of s3)"
mcp s3 open_url '{"url": "about:blank"}'
sleep 3
profile=$HOME/.cache/agentic-screens/$n
[[ -S "$dir/$n.vnc" && -f "$dir/$n.auth" && -d "$profile/chromium" ]]
session_end s3
sleep 1
listed "$n"
for i in $(seq 1 60); do
	listed "$n" || break
	sleep 0.5
done
if listed "$n"; then
	echo "screen $n is still there"
	exit 1
fi
for f in "$dir/$n.vnc" "$dir/$n.auth" "$dir"/by-key/vmtest-erin-3* "$profile" "/tmp/.X11-unix/X$n" "/tmp/.X$n-lock"; do
	if [[ -e "$f" ]]; then
		echo "left over: $f"
		exit 1
	fi
done
if systemctl --user is-active --quiet "agentic-screen-$n.slice"; then
	echo "the slice of screen $n is active"
	exit 1
fi
if pgrep -u "$USER" -af 'Xvnc|openbox|chromium'; then
	echo "screen processes are left"
	exit 1
fi
EOF
}

t_screen_units() {
	local out u
	out="$(admin 'systemctl --failed --no-legend')"
	echo "system: [$out]"
	[[ -z "$out" ]]
	for u in erin bob; do
		out="$(vm "$u" 'systemctl --user --failed --no-legend')"
		echo "$u: [$out]"
		[[ -z "$out" ]]
	done
}

# Ends the sessions of the tests and restores the daemon. Runs also after a failed check.
screen_cleanup() {
	local u
	for u in erin bob; do
		remote "$u" >/dev/null 2>&1 <<'EOF' || true
systemctl --user stop 'vmtest-*' || true
rm -rf ~/.config/systemd/user/fedora-agentic-screend.service.d ~/mcp-client.py ~/vmtest.html
systemctl --user daemon-reload
systemctl --user try-restart fedora-agentic-screend.service
EOF
	done
}

# --- Automatic cleanup -----------------------------------------------------
# The test data of erin has names that start with fa-clean.
t_clean_timer() {
	set -e
	[[ "$(vm erin 'systemctl --user is-active fedora-agentic-cleanup.timer')" == active ]]
	# ConditionUser=!root: the user manager of root starts neither unit.
	admin bash -s <<'EOF'
set -euo pipefail
sudo systemctl start user@0.service
trap 'sudo systemctl stop user@0.service' EXIT
for unit in fedora-agentic-cleanup.timer fedora-agentic-cleanup.service; do
	sudo XDG_RUNTIME_DIR=/run/user/0 systemctl --user start "$unit"
	out="$(sudo XDG_RUNTIME_DIR=/run/user/0 systemctl --user show \
		-p ActiveState -p ConditionResult -p ConditionTimestampMonotonic "$unit")"
	echo "root $unit: $out"
	grep -qx ActiveState=inactive <<<"$out"
	grep -qx ConditionResult=no <<<"$out"
	# The condition was checked: "no" is also the value of a unit that never started.
	grep -qx 'ConditionTimestampMonotonic=[1-9][0-9]*' <<<"$out"
done
EOF
}

# Make the data, start the service of erin, then check each item.
t_clean_data() {
	vm erin bash -s <<'EOF'
set -euo pipefail
state=$HOME/.local/state/fedora-agentic
alpine=docker.io/library/alpine
hello=docker.io/library/hello-world
# No timer run while the data is made.
systemctl --user stop fedora-agentic-cleanup.timer
trap 'systemctl --user start fedora-agentic-cleanup.timer' EXIT
mkdir -p ~/fa-clean/ctx
cd ~/fa-clean
now="$(date +%s)"
old=$((now - 30 * 86400))
run="$now-$RANDOM"
# build NAME TIME [OPTIONS]: an image with its own content and this creation time.
# Without -t the image has no tag. Prints the image ID.
build() {
	local name="$1" time="$2"
	shift 2
	printf 'FROM %s\nRUN echo %s-%s >/marker\nRUN echo done >/done\n' "$alpine" "$name" "$run" |
		podman build -q --timestamp "$time" "$@" -f - ctx
}
podman pull -q "$alpine" >/dev/null

untagged_old="$(build old "$old")"
untagged_new="$(build new "$now")"
[[ "$(podman image inspect -f '{{.Created.Unix}}' "$untagged_old")" == "$old" ]]

build tagged "$old" -t localhost/fa-clean:tagged >/dev/null
# The layer below the tag is an old image without a tag.
layer="$(podman image inspect -f '{{.Parent}}' localhost/fa-clean:tagged)"
[[ -n "$layer" ]]
[[ "$(podman image inspect -f '{{len .RepoTags}}' "$layer")" == 0 ]]

podman pull -q "$hello" >/dev/null
digest="$(podman image inspect -f '{{.Digest}}' "$hello")"
podman rmi "$hello" >/dev/null
podman pull -q "$hello@$digest" >/dev/null
by_digest="$(podman image inspect -f '{{.Id}}' "$hello@$digest")"
[[ "$(podman image inspect -f '{{len .RepoTags}}' "$by_digest")" == 0 ]]
# Older than the limit of 7 days, or "stays" proves nothing.
(($(podman image inspect -f '{{.Created.Unix}}' "$by_digest") < now - 8 * 86400))

# A leftover build container that uses an old image without a tag.
used="$(build used "$old")"
buildah from --name fa-clean-buildah "$used" >/dev/null

podman volume create fa-clean-vol >/dev/null
podman run --rm -v fa-clean-vol:/v "$alpine" sh -c 'echo keep >/v/file'

docker volume create fa-clean-vol >/dev/null
docker run --name fa-clean-ctr -v fa-clean-vol:/v "$alpine" sh -c 'echo keep >/v/file'

# Build cache of RUN --mount=type=cache: one old folder and one new folder.
cache=/var/tmp/buildah-cache-$(id -u)
cache_build() {
	printf 'FROM %s\nRUN --mount=type=cache,id=%s,target=/c echo %s >/c/%s\n' "$alpine" "$1" "$run" "$1" |
		podman build -q -f - ctx >/dev/null
}
cache_build fa-clean-old
[[ -n "$(podman unshare find "$cache" -name fa-clean-old -type f)" ]]
# Last: to list a folder makes its access time new, and then the folder stays.
podman unshare find "$cache" -exec touch -h -d '30 days ago' {} +
cache_build fa-clean-new

# toolbox reads stdin, and stdin is this script.
toolbox create -y fa-clean-box </dev/null
toolbox run -c fa-clean-box true </dev/null
podman stop fa-clean-box >/dev/null
box_image="$(podman inspect -f '{{.Image}}' fa-clean-box)"

# "run --auto" does nothing if the last run is newer than 24 hours.
rm -f "$state/cleanup.json"
rc=0
systemctl --user start fedora-agentic-cleanup.service || rc=$?
journalctl --user -u fedora-agentic-cleanup.service -b -o cat --no-pager || true
echo "start: rc=$rc"
((rc == 0))
[[ "$(systemctl --user show -p Result --value fedora-agentic-cleanup.service)" == success ]]
test -s "$state/cleanup.json"

echo "old image without a tag: deleted"
if podman image exists "$untagged_old"; then exit 1; fi
echo "new image without a tag: stays"
podman image exists "$untagged_new"
echo "old tagged image and its layers: stay"
podman image exists "$layer"
podman run --rm localhost/fa-clean:tagged cat /marker /done
echo "image pulled by digest: stays"
podman image exists "$by_digest"
echo "leftover buildah container and its image: stay"
podman image exists "$used"
podman container exists --external fa-clean-buildah
echo "build cache: the old folder is deleted, the new one stays"
[[ "$(podman unshare find "$cache" -name 'fa-clean-*' -type f -printf '%f\n')" == fa-clean-new ]]
echo "Podman volume: stays"
[[ "$(podman run --rm -v fa-clean-vol:/v "$alpine" cat /v/file)" == keep ]]
echo "stopped Docker container and its volume: stay"
[[ "$(docker inspect -f '{{.State.Status}}' fa-clean-ctr)" == exited ]]
[[ "$(docker run --rm -v fa-clean-vol:/v "$alpine" cat /v/file)" == keep ]]
echo "stopped toolbox and its image: stay, the toolbox starts again"
podman container exists fa-clean-box
podman image exists "$box_image"
out="$(toolbox run -c fa-clean-box cat /etc/os-release </dev/null)"
grep -q '^NAME=' <<<"$out"
# The podman load check uses this image later.
podman rmi -f "$by_digest" >/dev/null
EOF
}

# The Docker data is not in the home of erin, so it does not go away with erin.
# Runs also after a failed check.
clean_docker_cleanup() {
	vm erin 'docker rm -f fa-clean-ctr; docker volume rm -f fa-clean-vol' >/dev/null 2>&1 || true
}

t_clean_limits() {
	set -e
	local out
	out="$(vm erin 'docker buildx inspect default')"
	echo "$out"
	# Docker reads 30GB as 30 GiB.
	grep -Eq '^ *Reserved Space: +5GiB$' <<<"$out"
	grep -Eq '^ *Max Used Space: +30GiB$' <<<"$out"
	grep -Eq '^ *Min Free Space: +50GiB$' <<<"$out"
	out="$(admin 'systemd-analyze cat-config systemd/journald.conf')"
	[[ "$(grep '^SystemMaxUse=' <<<"$out" | tail -n1)" == SystemMaxUse=1G ]]
	out="$(admin 'systemd-analyze cat-config systemd/coredump.conf')"
	[[ "$(grep '^MaxUse=' <<<"$out" | tail -n1)" == MaxUse=1G ]]
	# journald itself reports the limit that it uses.
	out="$(admin 'sudo journalctl -b -u systemd-journald -o cat --no-pager')"
	out="$(grep '^System Journal' <<<"$out" | tail -n1)"
	echo "$out"
	grep -Eq 'max 1(\.0)?G,' <<<"$out"
}

# A hand-made warning file: interactive bash and fish show it, other shells do not.
t_clean_message() {
	vm erin bash -s <<'EOF'
set -euo pipefail
file=$HOME/.local/state/fedora-agentic/disk-warning
text='vmtest: the disk is almost full'
mkdir -p "${file%/*}"
echo "$text" >"$file"
trap 'rm -f "$file"' EXIT
for shell in bash fish; do
	out="$($shell -lic true </dev/null)"
	echo "$shell interactive: $out"
	grep -qF "$text" <<<"$out"
	out="$($shell -lc true </dev/null)"
	echo "$shell not interactive: $out"
	[[ "$out" != *"$text"* ]]
done
EOF
}

check "1 booted image is ours" t_image
check "1b first-boot unit staged a verified image" t_firstboot_sig
check "1c system running (no failed units)" t_running
[[ ! -f "$vm_dir/expected-hostname" ]] || check "1d hostname is the typed one" t_hostname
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
check "S1 two sessions of erin: two screens, separate windows" t_screen_two
check "S2 bob: own screen, no access to the screen of erin" t_screen_users
check "S3 ssh -L reaches the VNC socket" t_screen_vnc
check "S4 Chromium opens with its sandbox on" t_screen_chromium
check "S5 closed session keeps its screen and takes it back" t_screen_back
check "S6 AGENTIC_SCREEN_KEEP: the screen and its files go away" t_screen_expires
check "S7 no failed units after the screen checks" t_screen_units
screen_cleanup
clean_docker_cleanup # what an interrupted run left
check "C1 cleanup timer: active for erin, not for root" t_clean_timer
check "C2 cleanup service of erin deletes and keeps the right data" t_clean_data
clean_docker_cleanup
check "C3 limits: Docker build cache, journal, core dumps" t_clean_limits
check "C4 disk warning at login: bash and fish" t_clean_message
check "C5 no failed units after the cleanup checks" t_screen_units
# T1 reads all AVC denials since boot, so it also covers the screen and cleanup checks above.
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
