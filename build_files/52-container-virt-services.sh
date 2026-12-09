#!/usr/bin/env bash
# P6: Docker and libvirt units.
set -euo pipefail

# uCore disables docker.socket in its post-install script. Enable it again.
systemctl enable docker.socket docker.service containerd.service

# Docker owns /var/run/docker.sock. Keep the system podman socket off.
systemctl disable podman.socket 2>/dev/null || true

systemctl enable \
	virtqemud.socket virtnetworkd.socket virtstoraged.socket \
	virtnodedevd.socket virtsecretd.socket virtinterfaced.socket
