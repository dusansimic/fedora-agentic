#!/usr/bin/env bash
# D8 extra RPMs. dnf5 skips packages that the base already has.
set -euo pipefail

dnf5 -y install \
	git git-lfs fish zsh toolbox \
	gcc gcc-c++ make pkgconf-pkg-config \
	distrobox man-db

# CLI tools for agents and scripts
dnf5 -y install \
	which ripgrep fd-find patch xxd yq sqlite zip wget2-wget tree bc \
	poppler-utils htop vim-enhanced ImageMagick

# Container image builds without Docker
dnf5 -y install buildah

for shell in /usr/bin/fish /usr/bin/zsh; do
	grep -qx "$shell" /etc/shells || echo "$shell" >>/etc/shells
done
