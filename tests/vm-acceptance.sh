#!/usr/bin/env bash
# VM acceptance test (plan P8). Runs on the host against the VM from `mise run vm:up`.
# Real VPN keys and T3 Code are tested by hand.
# shellcheck disable=SC2329,SC2016
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
[[ -r .state/ports.env ]] || scripts/ports.sh >/dev/null
# shellcheck source=/dev/null
. .state/ports.env

vm_dir="$root/.state/vm"
logdir="$vm_dir/test-logs"
mkdir -p "$logdir"
rm -f "$logdir"/*.log
expect_ref="10.0.2.2:${REGISTRY_PORT}/${IMAGE_NAME:-fedora-agentic}:"

ssh_base=(-p "$VM_SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
	-o LogLevel=ERROR -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15)

# vm USER CMD... : run a command as USER over ssh (core uses the core key).
vm() {
	local user="$1" key="$vm_dir/id_user"
	shift
	[[ "$user" == core ]] && key="$vm_dir/id_core"
	ssh "${ssh_base[@]}" -i "$key" "$user@127.0.0.1" "$@"
}
core() { vm core "$@"; }

results=()
failed=0
# check "name" function : run the function, capture output in a log, record result.
check() {
	local name="$1" fn="$2" log rc
	log="$logdir/$(printf '%s' "$name" | tr -c 'A-Za-z0-9' '_').log"
	echo "==> $name"
	("$fn") >"$log" 2>&1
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
core true || {
	echo "cannot ssh into the VM. Run: mise run vm:up" >&2
	exit 2
}
pubkey="$(<"$vm_dir/id_user.pub")"

t_image() {
	local ref
	ref="$(core 'rpm-ostree status --json' | jq -r '.deployments[] | select(.booted) | ."container-image-reference"')"
	echo "booted: $ref"
	[[ "$ref" == *"$expect_ref"* ]]
}

t_versions() {
	core 'set -e; tmux -V; mise --version; tailscale version | head -n1; netbird version; docker --version; virsh --version; toolbox --version'
}

t_services() {
	local s out
	for s in sshd firewalld tailscaled netbird docker.socket; do
		out="$(core "systemctl is-active $s")" || {
			echo "$s: $out"
			return 1
		}
		echo "$s: $out"
	done
	grep -qx enabled < <(core 'systemctl is-enabled docker.service')
	local zone
	zone="$(core 'sudo firewall-cmd --zone=trusted --list-interfaces')"
	echo "trusted: $zone"
	[[ " $zone " == *" tailscale0 "* && " $zone " == *" wt0 "* ]]
}

t_create_users() {
	set -e
	core "sudo agentic-user add alice --key '$pubkey' --docker --virt"
	core "sudo agentic-user add bob --key '$pubkey' --shell zsh"
	core "sudo agentic-user add carol --key '$pubkey' --shell fish"
}

tools_cmd='claude --version && codex --version && node -v && gh --version && glab --version && fj version && tea --version'
t_tools_for() {
	local u="$1"
	vm "$u" "$tools_cmd"
}
t_tools_alice() { t_tools_for alice; }
t_tools_bob() {
	[[ "$(vm bob 'echo $SHELL')" == /usr/bin/zsh ]] && t_tools_for bob
}
t_tools_carol() {
	[[ "$(vm carol 'echo $SHELL')" == /usr/bin/fish ]] && t_tools_for carol
}

t_docker_alice() {
	grep -q 'Hello from Docker' < <(vm alice 'docker run --rm docker.io/library/hello-world')
}
t_docker_bob() {
	local out
	out="$(vm bob 'docker ps 2>&1' || true)"
	echo "$out"
	[[ "$out" == *"permission denied"* ]]
}

t_bootstrap() {
	set -e
	vm alice 'mise run agentic:bootstrap'
	vm alice 'test -e ~/.local/state/fedora-agentic/bootstrapped'
}

t_python() {
	set -e
	vm alice 'mkdir -p ~/proj && cd ~/proj && (mise use python@3.14 || mise use python@latest)'
	vm alice 'cd ~/proj && python -V'
}

t_set_shell() {
	set -e
	core 'sudo agentic-user set-shell bob fish'
	[[ "$(vm bob 'echo $SHELL')" == /usr/bin/fish ]]
	[[ "$(vm bob 'echo $fish_pid')" =~ ^[0-9]+$ ]]
}

t_toolbox() {
	set -e
	vm alice 'toolbox create -y'
	grep -q '^NAME=' < <(vm alice 'toolbox run cat /etc/os-release')
}

t_tmux() {
	set -e
	vm alice 'tmux new-session -d -s keep "sleep 3000"'
	sleep 3
	grep -q '^keep:' < <(vm alice 'tmux ls')
	[[ "$(vm alice 'loginctl show-user alice -p Linger')" == Linger=yes ]]
}

t_virt() {
	set -e
	local img=cirros-0.6.2-x86_64-disk.img
	vm alice 'docker run -d --name keep docker.io/library/alpine sleep 600'
	vm alice 'virsh -c qemu:///system net-info default | grep -q "Active:.*yes" || virsh -c qemu:///system net-start default'
	vm alice "mkdir -p ~/virt && cd ~/virt && curl -fsSL -o disk.img https://download.cirros-cloud.net/0.6.2/$img && chmod 666 disk.img"
	# The disk must be readable by the qemu user: put a copy in the libvirt image dir.
	core "sudo install -m 0644 -o qemu -g qemu /var/home/alice/virt/disk.img /var/lib/libvirt/images/cirros-test.img"
	vm alice 'virt-install --connect qemu:///system --name cirros-test --memory 256 --vcpus 1 --import --disk path=/var/lib/libvirt/images/cirros-test.img --osinfo detect=on,require=off --network network=default --graphics none --noautoconsole'
	local i state="" leases=""
	for i in $(seq 1 60); do
		state="$(vm alice 'virsh -c qemu:///system domstate cirros-test')"
		leases="$(vm alice 'virsh -c qemu:///system net-dhcp-leases default' | grep -c ipv4 || true)"
		echo "try $i: state=$state leases=$leases"
		[[ "$state" == running && "$leases" -ge 1 ]] && break
		sleep 5
	done
	[[ "$state" == running ]]
	[[ "$leases" -ge 1 ]] || echo "WARNING: no DHCP lease seen"
	grep -q Up < <(vm alice 'docker ps --filter name=keep --format "{{.Status}}"')
	vm alice 'virsh -c qemu:///system destroy cirros-test; virsh -c qemu:///system undefine cirros-test --nvram || virsh -c qemu:///system undefine cirros-test'
	vm alice 'docker rm -f keep'
	core 'sudo rm -f /var/lib/libvirt/images/cirros-test.img'
}

t_docker_bind() {
	set -e
	vm alice 'docker run -d --name pb -p 18080:80 docker.io/library/nginx:alpine'
	local out
	out="$(vm alice 'docker port pb')"
	echo "$out"
	vm alice 'docker rm -f pb' >/dev/null
	[[ "$out" == *127.0.0.1:18080* && "$out" != *0.0.0.0* ]]
}

t_admin() {
	set -e
	core "sudo agentic-user add dave --key '$pubkey' --admin"
	grep -qx sudo < <(vm dave 'id -nG' | tr ' ' '\n')
	vm dave 'sudo -n true'
}

t_upgrade() {
	core 'sudo bootc upgrade --check'
}

check "1 booted image is ours" t_image
check "2 tool versions" t_versions
check "3 services + firewalld trusted zone" t_services
check "4a create users alice/bob/carol" t_create_users
check "4b non-interactive tools: alice (bash)" t_tools_alice
check "4c non-interactive tools: bob (zsh)" t_tools_bob
check "4d non-interactive tools: carol (fish)" t_tools_carol
check "5a docker run: alice (docker group)" t_docker_alice
check "5b docker denied: bob" t_docker_bob
check "6a agentic:bootstrap: alice" t_bootstrap
check "6b mise python in project: alice" t_python
check "7 set-shell bob fish" t_set_shell
check "8 toolbox create + run: alice" t_toolbox
check "9 tmux survives disconnect + linger" t_tmux
check "10 libvirt VM + docker container: alice" t_virt
check "10b docker -p binds 127.0.0.1 by default" t_docker_bind
check "10c --admin user has passwordless sudo" t_admin
check "11 bootc upgrade --check" t_upgrade

echo
echo "RESULT"
printf '%-6s %s\n' STATUS CHECK
for r in "${results[@]}"; do
	printf '%-6s %s\n' "${r%%|*}" "${r#*|}"
done
echo "Logs: $logdir  Time: $((SECONDS - t_start)) s"
exit "$failed"
