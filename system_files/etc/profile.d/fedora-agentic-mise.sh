# shellcheck shell=sh disable=SC1091
# fedora-agentic: mise PATH for login and interactive shells.
# Sourced by sh, bash and zsh (through /etc/profile). Keep it POSIX sh.
[ -r /usr/lib/fedora-agentic/bash_env.sh ] && . /usr/lib/fedora-agentic/bash_env.sh

case "$-" in
	*i*)
		# Full activation only for interactive bash. zsh uses /etc/zshenv.
		if [ -n "${BASH_VERSION:-}" ] && [ -z "${__fedora_agentic_mise_active:-}" ] &&
			command -v mise >/dev/null 2>&1; then
			__fedora_agentic_mise_active=1
			eval "$(mise activate bash)"
		fi
		if [ ! -e "${XDG_STATE_HOME:-$HOME/.local/state}/fedora-agentic/bootstrapped" ] &&
			[ -x /usr/libexec/fedora-agentic/user-bootstrap ] && [ "$(id -u)" -ne 0 ]; then
			echo "fedora-agentic: run 'mise run agentic:bootstrap' to set up this account."
		fi
		# agentic-clean writes one line here when the disk stays full.
		__fedora_agentic_warning="${XDG_STATE_HOME:-$HOME/.local/state}/fedora-agentic/disk-warning"
		if [ -f "$__fedora_agentic_warning" ] && [ -r "$__fedora_agentic_warning" ] &&
			[ -s "$__fedora_agentic_warning" ] && [ "$(id -u)" -ne 0 ]; then
			cat "$__fedora_agentic_warning"
		fi
		unset __fedora_agentic_warning
		;;
esac
