#!/usr/bin/env bash
# Final cleanup. Modeled on ublue-os/ucore ucore/cleanup.sh.
# build.sh always runs this script last.
set -euo pipefail

find /boot/ -maxdepth 1 -mindepth 1 -exec rm -fr {} \; || true
find /tmp/* -maxdepth 0 -type d \! -name rpms -exec rm -fr {} \; 2>/dev/null || true
find /var/* -maxdepth 0 -type d \! -name cache -exec rm -fr {} \;
find /var/cache/* -maxdepth 0 -type d \! -name libdnf5 \! -name rpm-ostree -exec rm -fr {} \; 2>/dev/null || true

# Note: uCore also resets /etc/containers/policy.json here. We do not.
# The signing step (40-signing.sh) owns that file.

# Remove build-time runtime files without following symlinks or entering mounts.
clean_runtime_dir() {
	local entry
	for entry in "$1"/* "$1"/.[!.]* "$1"/..?*; do
		[[ -e "$entry" || -L "$entry" ]] || continue
		mountpoint -q -- "$entry" && continue
		if [[ -d "$entry" && ! -L "$entry" ]]; then
			clean_runtime_dir "$entry"
			rmdir --ignore-fail-on-non-empty -- "$entry"
		else
			rm -f -- "$entry"
		fi
	done
}
clean_runtime_dir /run

mkdir -p /var/tmp
chmod 1777 /var/tmp
