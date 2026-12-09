#!/usr/bin/env bash
# P2 checks. Runs inside the image as root. Each smoke.d script is standalone.
set -euo pipefail

user=smoke
id "$user" >/dev/null 2>&1 || useradd -m -s /bin/bash "$user"

# Same value that sshd SetEnv gives for non-interactive ssh.
benv="$(sed -n 's/^SetEnv BASH_ENV=//p' /etc/ssh/sshd_config.d/51-fedora-agentic-mise.conf)"
[[ -n "$benv" ]] || {
	echo "FAIL: no BASH_ENV in sshd drop-in" >&2
	exit 1
}

# The smoke runner has no flags for the network. MISE_OFFLINE makes mise fail
# instead of download, and a missing tool then shows as an error.
cmds=(
	"claude --version"
	"codex --version"
	"node -v"
	"uv --version"
	"gh --version"
	"glab --version"
	"fj version"
	"tea --version"
)
# "a && b" works in bash, zsh and fish. "set -e" does not (fish: erase).
script=""
for c in "${cmds[@]}"; do script+="${script:+ && }$c"; done

as_user() {
	runuser -u "$user" -- env -i HOME="/home/$user" USER="$user" LOGNAME="$user" \
		PATH=/usr/local/bin:/usr/bin:/usr/sbin MISE_OFFLINE=1 MISE_YES=0 "$@"
}

run_shell() {
	local label="$1"
	shift
	echo "--- $label"
	local out
	out="$(as_user "$@" 2>&1)" || {
		echo "$out" >&2
		echo "FAIL: $label" >&2
		exit 1
	}
	echo "$out"
}

run_shell "bash -lc" bash -lc "$script"
run_shell "bash -c (BASH_ENV)" env BASH_ENV="$benv" bash -c "$script"
run_shell "zsh -c" zsh -c "$script"
run_shell "fish -c" fish -c "$script"

# Installs live in /usr/share/mise. Nothing was installed into the user home.
[[ -d /usr/share/mise/installs/claude ]]
[[ ! -e "/home/$user/.local/share/mise/installs" ]] || [[ -z "$(ls -A "/home/$user/.local/share/mise/installs")" ]]

echo "mise smoke OK"
