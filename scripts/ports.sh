#!/usr/bin/env bash
# Derive a base port in 20000-29999 from a hash of $PWD (worktree-safe) and
# write .state/ports.env. Tasks that open ports use BASE_PORT + offset.
# Usage: scripts/ports.sh   (prints the file path)
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
hash="$(printf '%s' "$root" | cksum | cut -d' ' -f1)"
# Step of 10 keeps room for offsets 0-9 inside the range.
base=$((20000 + (hash % 1000) * 10))

mkdir -p "$root/.state"
# A task can read the file while another one starts, so replace it in one step.
tmp="$(mktemp "$root/.state/ports.env.XXXXXX")"
cat >"$tmp" <<EOT
BASE_PORT=$base
REGISTRY_PORT=$base
VM_SSH_PORT=$((base + 1))
HTTP_PORT=$((base + 2))
VNC_PORT=$((base + 3))
EOT
chmod 644 "$tmp"
mv -f -- "$tmp" "$root/.state/ports.env"
echo "$root/.state/ports.env"
