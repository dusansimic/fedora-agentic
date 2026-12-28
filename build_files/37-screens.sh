#!/usr/bin/env bash
# X packages for the private screens of agent sessions (agentic-screen).
set -euo pipefail

# tigervnc-x11-server has /usr/bin/Xvnc. libglvnd-gles is only a weak
# dependency of Chromium, but Chromium needs it.
dnf5 -y install --setopt=install_weak_deps=False \
	tigervnc-x11-server openbox xterm xdotool \
	xprop xwininfo xdpyinfo xmodmap xorg-x11-xauth \
	mesa-dri-drivers libglvnd-gles libglvnd-egl \
	chromium dejavu-sans-fonts dejavu-sans-mono-fonts google-noto-color-emoji-fonts

# chromium-browser sources this file. Our line must be at the end, because
# the lines above it reset CHROMIUM_FLAGS.
conf=/etc/chromium/chromium.conf
line='if [ -r /usr/lib/fedora-agentic/chromium-screen.conf ]; then . /usr/lib/fedora-agentic/chromium-screen.conf; fi'
[[ -f "$conf" ]] || {
	echo "$conf not found" >&2
	exit 1
}
grep -qxF "$line" "$conf" || printf '%s\n' "$line" >>"$conf"
