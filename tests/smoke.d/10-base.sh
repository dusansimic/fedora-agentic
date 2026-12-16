#!/usr/bin/env bash
# P1 checks. Runs inside the image. Each smoke.d script is standalone.
set -euo pipefail

# The toolbox ELF interpreter is /run/host/usr/lib64/ld-linux-x86-64.so.2.
# On a real host, tmpfiles.d/toolbox.conf creates /run/host -> /. Emulate it.
[[ -e /run/host ]] || ln -s / /run/host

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

ver tmux tmux -V
ver tailscale tailscale version
ver netbird netbird version
ver git git --version
ver fish fish --version
ver zsh zsh --version
ver toolbox toolbox --version
ver distrobox distrobox --version

grep -qx /usr/bin/fish /etc/shells
grep -qx /usr/bin/zsh /etc/shells

for unit in tailscaled netbird netavark-firewalld-reload; do
	state="$(systemctl is-enabled "$unit")"
	echo "$unit: $state"
	[[ "$state" == enabled ]]
done

for cmd in which rg fd patch xxd yq sqlite3 zip wget tree bc pdftotext htop vim magick buildah; do
	command -v "$cmd" >/dev/null || {
		echo "FAIL: command missing: $cmd" >&2
		exit 1
	}
done

state="$(systemctl is-enabled fwupd-refresh.timer)"
echo "fwupd-refresh.timer: $state"
[[ "$state" == enabled ]]

# The Tailscale repo file is in the image and disabled.
[[ -f /etc/yum.repos.d/tailscale.repo ]]
grep -qx 'enabled=0' /etc/yum.repos.d/tailscale.repo

# is-enabled exits non-zero for a disabled unit: do not let set -e stop here.
state="$(systemctl is-enabled avahi-daemon.service 2>&1 || true)"
echo "avahi-daemon: $state"
[[ "$state" == disabled || "$state" == masked ]]

target="$(systemctl get-default)"
echo "default target: $target"
[[ "$target" == multi-user.target ]]

state="$(systemctl is-enabled firewalld.service)"
echo "firewalld: $state"
[[ "$state" == enabled ]]

# mdns must not be in the public zone.
services="$(firewall-offline-cmd --zone=public --list-services)"
echo "public zone services: $services"
if grep -qw mdns <<<"$services"; then
	echo "FAIL: mdns is open in zone public" >&2
	exit 1
fi

# zswap is on, and no zram generator configuration exists.
[[ -f /usr/lib/tmpfiles.d/fedora-agentic-zswap.conf ]]
grep -q 'zswap/parameters/enabled.* Y$' /usr/lib/tmpfiles.d/fedora-agentic-zswap.conf
for f in /etc/systemd/zram-generator.conf /usr/lib/systemd/zram-generator.conf; do
	if [[ -e "$f" ]]; then
		echo "FAIL: $f exists" >&2
		exit 1
	fi
done

dropin=/usr/lib/systemd/system/tailscaled.service.d/10-no-self-update.conf
[[ -f "$dropin" ]]
grep -q -- '--auto-update=false' "$dropin"

echo "base smoke OK"
