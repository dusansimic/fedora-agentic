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

echo "base smoke OK"
