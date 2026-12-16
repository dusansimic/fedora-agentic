#!/usr/bin/env bash
# Tailscale RPM from the official repo (D8). dnf checks the signatures.
set -euo pipefail

dnf5 -y --enable-repo=tailscale-stable install tailscale
# Fedora has an older tailscale package. Make sure the Tailscale repo won.
from="$(dnf5 repoquery --installed --qf '%{from_repo}\n' tailscale)"
if [[ "$from" != tailscale-stable ]]; then
	echo "tailscale came from '$from', not tailscale-stable" >&2
	exit 1
fi
