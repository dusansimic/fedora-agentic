#!/usr/bin/env bash
# P2: mise from COPR, system-wide tools in /usr/share/mise (see /etc/mise/config.toml).
set -euo pipefail

dnf5 -y copr enable jdxcode/mise
dnf5 -y install mise
dnf5 -y copr disable jdxcode/mise

# /etc/zshenv is owned by the zsh package. Append one line, once.
line='[ -r /usr/lib/fedora-agentic/zshenv.zsh ] && . /usr/lib/fedora-agentic/zshenv.zsh'
touch /etc/zshenv
grep -qxF "$line" /etc/zshenv || printf '\n%s\n' "$line" >>/etc/zshenv

# Token only raises GitHub API rate limits. It is not stored in the image.
if [[ -n "${GITHUB_TOKEN:-}" ]]; then
	export MISE_GITHUB_TOKEN="$GITHUB_TOKEN"
fi

export MISE_YES=1
# /root is not usable in the build (and sigstore needs a cache dir for the
# attestation checks). Use a throwaway HOME. It is removed below.
export HOME=/var/tmp/mise-home
mkdir -p "$HOME"
unset XDG_CACHE_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_CONFIG_HOME
mise install --system
mise reshim --system
mise ls

# Installs must live under /usr/share/mise. The throwaway HOME is removed.
[[ -d /usr/share/mise/installs && -d /usr/share/mise/shims ]]
for tool in claude codex node uv gh glab fj tea; do
	[[ -e /usr/share/mise/shims/$tool ]] || {
		echo "missing shim: $tool" >&2
		exit 1
	}
done

rm -rf "$HOME" /root/.cache/mise /root/.local/share/mise /root/.local/state/mise
chmod -R a+rX /usr/share/mise
