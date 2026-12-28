#!/usr/bin/env bash
# Script modes, SELinux rule and the per-user socket of the screen daemon (see 37-screens.sh).
set -euo pipefail

chmod 0755 /usr/bin/agentic-screen \
	/usr/libexec/fedora-agentic/desktop-mcp \
	/usr/libexec/fedora-agentic/wait-button

systemctl --global enable fedora-agentic-screend.socket

# SELinux: let "ssh -L" reach the VNC sockets. -n: the build has no running policy.
semodule -n -i /usr/share/selinux/packages/fedora-agentic-screens.cil

# The TigerVNC system units (xvnc.socket, vncserver@) open VNC on the network.
if [[ -n "$(find /etc/systemd/system -iname '*vnc*')" ]]; then
	echo "A TigerVNC system unit is enabled" >&2
	exit 1
fi
