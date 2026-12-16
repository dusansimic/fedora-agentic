#!/usr/bin/env bash
# P3 checks. Runs inside the image as root, without systemd.
set -euo pipefail

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

name=testuser
key="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl smoke@test"

agentic-user add "$name" --key "$key" --shell fish --docker

[[ "$(getent passwd "$name" | cut -d: -f7)" == /usr/bin/fish ]] || fail "shell is not fish"
home="$(getent passwd "$name" | cut -d: -f6)"
[[ "$(readlink -f "$home")" == "/var/home/$name" ]] || fail "home is $home"
grep -qx docker < <(id -nG "$name" | tr ' ' '\n') || fail "not in group docker"
grep -q "^${name}:" /etc/subuid || fail "no subuid"
grep -q "^${name}:" /etc/subgid || fail "no subgid"
[[ "$(stat -c %a "$home/.ssh")" == 700 ]] || fail ".ssh mode"
[[ "$(stat -c %a "$home/.ssh/authorized_keys")" == 600 ]] || fail "authorized_keys mode"
[[ "$(stat -c %U "$home/.ssh/authorized_keys")" == "$name" ]] || fail "authorized_keys owner"
grep -qxF "$key" "$home/.ssh/authorized_keys" || fail "key missing"
[[ -e "/var/lib/systemd/linger/$name" ]] || fail "no linger"

# Bad input must fail.
if agentic-user add 'Bad Name' 2>/dev/null; then fail "bad name accepted"; fi
if agentic-user add other --shell csh 2>/dev/null; then fail "bad shell accepted"; fi

grep -q "^${name} .*fish.*docker" < <(agentic-user list | tee /dev/stderr) || fail "list"

agentic-user set-shell "$name" zsh
[[ "$(getent passwd "$name" | cut -d: -f7)" == /usr/bin/zsh ]] || fail "set-shell"

# User side. A user bus is missing here: the script must tolerate it.
run_as() {
	setpriv --reuid "$name" --regid "$(id -g "$name")" --init-groups \
		env -i HOME="$home" USER="$name" PATH=/usr/share/mise/shims:/usr/local/bin:/usr/bin:/usr/sbin:/bin \
		"$@"
}

# --admin uses group wheel (passwordless rule in /etc/sudoers.d/fedora-agentic-wheel).
agentic-user add "$name" --admin
grep -qx wheel < <(id -nG "$name" | tr ' ' '\n') || fail "--admin did not add group wheel"
run_as sudo -n true || fail "admin user cannot use sudo without a password"
# Re-adding without --shell keeps the shell (set to zsh above).
[[ "$(getent passwd "$name" | cut -d: -f7)" == /usr/bin/zsh ]] || fail "re-add reset the shell"

# Key validation: embedded newline, unknown type and extra lines are refused.
if agentic-user add "$name" --key "$key"$'\n'"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEVIL evil@test" 2>/dev/null; then
	fail "key with newline accepted"
fi
grep -q evil "$home/.ssh/authorized_keys" && fail "evil key was written"
if agentic-user add "$name" --key "ssh-dss AAAAB3NzaC1kc3M= old" 2>/dev/null; then fail "ssh-dss accepted"; fi
if agentic-user add "$name" --key "command=\"id\" $key" 2>/dev/null; then fail "key options accepted"; fi

# Symlink attack: the user links authorized_keys to /etc/shadow. Root must refuse.
shadow_sum="$(sha256sum /etc/shadow)"
shadow_stat="$(stat -c '%a %U %G' /etc/shadow)"
rm -f "$home/.ssh/authorized_keys"
setpriv --reuid "$name" --regid "$(id -g "$name")" --init-groups ln -s /etc/shadow "$home/.ssh/authorized_keys"
if agentic-user add "$name" --key "$key" 2>/dev/null; then fail "symlinked authorized_keys accepted"; fi
[[ "$(sha256sum /etc/shadow)" == "$shadow_sum" ]] || fail "/etc/shadow changed"
[[ "$(stat -c '%a %U %G' /etc/shadow)" == "$shadow_stat" ]] || fail "/etc/shadow mode or owner changed"
# Same with a symlinked .ssh directory.
rm -f "$home/.ssh/authorized_keys"
mv "$home/.ssh" "$home/.ssh.real"
setpriv --reuid "$name" --regid "$(id -g "$name")" --init-groups ln -s /etc "$home/.ssh"
if agentic-user add "$name" --key "$key" 2>/dev/null; then fail "symlinked .ssh accepted"; fi
[[ "$(sha256sum /etc/shadow)" == "$shadow_sum" ]] || fail "/etc/shadow changed (.ssh link)"
[[ ! -e /etc/authorized_keys ]] || fail "key file written into /etc"
rm -f "$home/.ssh"
mv "$home/.ssh.real" "$home/.ssh"
agentic-user add "$name" --key "$key"
[[ "$(stat -c %a "$home/.ssh/authorized_keys")" == 600 ]] || fail "authorized_keys mode after recovery"

grep -q agentic:bootstrap < <(run_as mise tasks) || fail "task not listed"
grep -q rootless-docker < <(run_as mise run agentic:bootstrap -- --help) || fail "task args"
run_as mise run agentic:bootstrap
[[ -e "$home/.local/state/fedora-agentic/bootstrapped" ]] || fail "no marker"
[[ -e "$home/.config/mise/config.toml" ]] || fail "no user mise config"

# Root must be refused.
if /usr/libexec/fedora-agentic/user-bootstrap 2>/dev/null; then fail "root allowed"; fi

agentic-user remove "$name"
if id "$name" >/dev/null 2>&1; then fail "user still exists"; fi
[[ ! -e "/var/lib/systemd/linger/$name" ]] || fail "linger left"
[[ ! -e "$home" ]] || fail "home left"

echo "users smoke OK"
