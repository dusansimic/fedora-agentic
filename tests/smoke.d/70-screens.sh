#!/usr/bin/env bash
# Agent screen checks. Runs inside the image as root, without systemd.
# The daemon, its units and the Chromium sandbox run in tests/vm-acceptance.sh.
# shellcheck disable=SC2016
set -euo pipefail

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

logs=/tmp/screen-logs
show_logs() {
	local rc=$? f
	((rc == 0)) && return
	for f in "$logs"/*.log; do
		[[ -f "$f" ]] || continue
		echo "--- $f" >&2
		tail -n 20 "$f" >&2
	done
}
trap show_logs EXIT

# Packages, commands and files.
rpm -q tigervnc-x11-server openbox xterm xdotool xprop xwininfo xdpyinfo xmodmap xorg-x11-xauth \
	mesa-dri-drivers libglvnd-gles libglvnd-egl chromium \
	dejavu-sans-fonts dejavu-sans-mono-fonts google-noto-color-emoji-fonts
for cmd in Xvnc openbox xterm xdotool xprop xwininfo xdpyinfo xmodmap xauth import chromium-browser; do
	command -v "$cmd" >/dev/null || fail "command missing: $cmd"
done
for f in /usr/bin/agentic-screen /usr/libexec/fedora-agentic/desktop-mcp /usr/libexec/fedora-agentic/wait-button; do
	[[ -x "$f" ]] || fail "not executable: $f"
done
[[ -s /usr/share/licenses/fedora-agentic/t3os-LICENSE ]] || fail "t3os license is missing"

grep -qx fedora-agentic-screens < <(semodule -l) || fail "the SELinux rule for the VNC sockets is missing"

# Agent and browser configuration.
python3 -m json.tool /etc/claude-code/managed-settings.d/50-fedora-agentic.json >/dev/null
python3 -c 'import tomllib; tomllib.load(open("/etc/codex/config.toml", "rb"))'
[[ -s /etc/claude-code/CLAUDE.md ]] || fail "no agent instructions"
grep -q '/usr/lib/fedora-agentic/chromium-screen.conf' < <(tail -n1 /etc/chromium/chromium.conf) ||
	fail "chromium.conf does not source chromium-screen.conf at its end"

# Two users. The commands get no stdin, because bash reads this script from it.
useradd -m -s /bin/bash smokea
useradd -m -s /bin/bash smokeb
uid_a="$(id -u smokea)"
for u in smokea smokeb; do
	install -d -m 0700 -o "$u" -g "$u" "/run/user/$(id -u "$u")"
done
install -d -m 1777 /tmp/.X11-unix "$logs"
as_user() {
	local u="$1"
	shift
	runuser -u "$u" -- env -i HOME="/home/$u" USER="$u" LOGNAME="$u" LANG=C.UTF-8 \
		PATH=/usr/share/mise/shims:/usr/bin:/usr/sbin MISE_OFFLINE=1 MISE_YES=0 "$@" </dev/null
}
as_a() { as_user smokea XDG_RUNTIME_DIR="/run/user/$uid_a" "$@"; }
as_b() { as_user smokeb XDG_RUNTIME_DIR="/run/user/$(id -u smokeb)" "$@"; }

# Units. "verify" exits 0 for bad keys and values, so any output is a failure.
for unit in fedora-agentic-screend.socket fedora-agentic-screend.service agentic-screen-101.slice; do
	out="$(as_a systemd-analyze --user --man=no verify "$unit" 2>&1)" || fail "verify $unit: $out"
	[[ -z "$out" ]] || fail "verify $unit: $out"
done
[[ -f /usr/lib/systemd/user/agentic-screen-.slice.d/90-limit.conf ]] || fail "no memory limit for screens"
state="$(systemctl --global is-enabled fedora-agentic-screend.socket)"
echo "fedora-agentic-screend.socket (all users): $state"
[[ "$state" == enabled ]]
out="$(
	systemctl list-unit-files --state=enabled --no-legend '*vnc*'
	systemctl --global list-unit-files --state=enabled --no-legend '*vnc*'
	find /etc/systemd -iname '*vnc*'
)"
[[ -z "$out" ]] || fail "a VNC unit is enabled: $out"

# Screen 101 of user A: the daemon code starts it, with processes in place of systemd units.
mkdir "$logs/stub"
printf '#!/bin/sh\nexit 0\n' >"$logs/stub/systemctl" # "the X server unit is active"
chmod 0755 "$logs/stub/systemctl"
cat >"$logs/start.py" <<'PY'
import importlib.util
import os
import subprocess
import sys
from importlib.machinery import SourceFileLoader

sys.dont_write_bytecode = True
loader = SourceFileLoader("screen", "/usr/bin/agentic-screen")
m = importlib.util.module_from_spec(importlib.util.spec_from_loader("screen", loader))
loader.exec_module(m)


def in_screen(n, *argv, **_):
    env = {**os.environ, "DISPLAY": m.display(n), "XAUTHORITY": m.xauth_file()}
    with open(f"/tmp/screen-logs/{argv[0]}.log", "w") as log:
        subprocess.Popen(argv, env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)


m.in_screen = in_screen
m.in_slice = lambda pid, n: True  # no slices here
os.makedirs(m.DIR, mode=0o700, exist_ok=True)
m.Screens().start(101, "smoke-key")
PY
chmod 0644 "$logs/start.py"
chmod 1777 "$logs"
as_a env PATH="$logs/stub:/usr/bin" timeout 30 python3 "$logs/start.py" || fail "screen 101 did not start"

dir="/run/user/$uid_a/agentic-screens"
connect='import socket, sys
s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])
print(s.recv(11).decode())'

# A opens the display and the VNC socket.
as_a env DISPLAY=:101 XAUTHORITY="$dir/xauth" xdpyinfo >/dev/null || fail "A cannot open its display"
out="$(as_a python3 -c "$connect" "$dir/101.vnc")"
[[ "$out" == "RFB 003.008" ]] || fail "VNC socket answered: $out"
[[ "$(stat -c '%a %U' "$dir")" == "700 smokea" ]] || fail "mode of $dir"
[[ "$(stat -c '%a %U' "$dir/101.vnc")" == "600 smokea" ]] || fail "mode of the VNC socket"

# B opens neither.
if out="$(as_b env DISPLAY=:101 xdpyinfo 2>&1)"; then
	fail "B opened the display of A"
fi
grep -q 'Authorization required' <<<"$out" || fail "B: unexpected X error: $out"
if out="$(as_b python3 -c "$connect" "$dir/101.vnc" 2>&1)"; then
	fail "B opened the VNC socket of A"
fi
grep -q PermissionError <<<"$out" || fail "B: unexpected VNC error: $out"

# No TCP listener (state 0A) of user A: no X port and no VNC port.
out="$(awk -v uid="$uid_a" '$4 == "0A" && $8 == uid' /proc/net/tcp /proc/net/tcp6)"
[[ -z "$out" ]] || fail "the screen listens on TCP: $out"
echo "Xvnc: only the owner can use it, and it has no TCP port"

# The shell hook gives a session the display of its key file.
hook=/usr/lib/fedora-agentic/bash_env.sh
show='echo "${DISPLAY-unset} ${XAUTHORITY-unset}"'
out="$(as_a env BASH_ENV="$hook" CLAUDE_CODE_SESSION_ID=smoke-key bash -c "$show && xdpyinfo >/dev/null")"
[[ "$out" == ":101 $dir/xauth" ]] || fail "hook in bash: $out"
out="$(as_a env AGENTIC_AGENT=codex CODEX_THREAD_ID=smoke-key zsh -c "$show")"
[[ "$out" == ":101 $dir/xauth" ]] || fail "hook in zsh: $out"
out="$(as_a env BASH_ENV="$hook" CLAUDE_CODE_SESSION_ID=other-key bash -c "$show")"
[[ "$out" == "unset unset" ]] || fail "hook without a key file: $out"

# A visible Chromium from the shell of that session, with the profile of the screen.
# Its sandbox works in this container, so there is no --no-sandbox. The VM test proves the sandbox.
echo '<title>fa-smoke-page</title>' >"$logs/page.html"
chmod 0644 "$logs/page.html"
as_a env BASH_ENV="$hook" CLAUDE_CODE_SESSION_ID=smoke-key \
	bash -c "setsid -f chromium-browser file://$logs/page.html >$logs/chromium.log 2>&1"
found=""
for _ in $(seq 1 100); do
	if as_a env DISPLAY=:101 XAUTHORITY="$dir/xauth" xdotool search --onlyvisible --name fa-smoke-page >/dev/null; then
		found=1
		break
	fi
	sleep 0.2
done
[[ -n "$found" ]] || fail "no Chromium window on screen 101"
profile=/home/smokea/.cache/agentic-screens/101/chromium
[[ -s "$profile/Local State" || -L "$profile/SingletonLock" ]] || fail "Chromium does not use $profile"
pgrep -u smokea -f -- "--user-data-dir=$profile" >/dev/null || fail "no Chromium process with the screen profile"
echo "Chromium: visible on screen 101 with its profile"

# The agents find the MCP server. The bootstrap task can run two times.
out="$(as_a codex mcp get desktop)"
grep -q /usr/libexec/fedora-agentic/desktop-mcp <<<"$out" || fail "codex: $out"
out="$(as_a mise run agentic:bootstrap 2>&1)" || fail "bootstrap: $out"
grep -q 'MCP server desktop registered' <<<"$out" || fail "first bootstrap: $out"
out="$(as_a mise run agentic:bootstrap 2>&1)" || fail "second bootstrap: $out"
grep -q 'MCP server desktop already registered' <<<"$out" || fail "second bootstrap: $out"
out="$(as_a claude mcp get desktop 2>&1)" || fail "claude: $out"
grep -q /usr/libexec/fedora-agentic/desktop-mcp <<<"$out" || fail "claude: $out"
# "claude mcp get" does not start the server in an untrusted folder, so ask the server itself.
out="$(as_a sh -c 'printf "%s\n" "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}" |
	/usr/bin/python3 /usr/libexec/fedora-agentic/desktop-mcp')"
jq -e '.result.tools | length == 12' <<<"$out" >/dev/null || fail "desktop-mcp tools: $out"

echo "screens smoke OK"
