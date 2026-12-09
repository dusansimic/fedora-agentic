#!/usr/bin/env bash
# D8 extra RPMs. dnf5 skips packages that the base already has.
set -euo pipefail

dnf5 -y install \
	git git-lfs fish zsh toolbox \
	gcc gcc-c++ make pkgconf-pkg-config \
	distrobox man-db

for shell in /usr/bin/fish /usr/bin/zsh; do
	grep -qx "$shell" /etc/shells || echo "$shell" >>/etc/shells
done
