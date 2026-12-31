#!/usr/bin/env bash
# Automatic cleanup checks. Runs inside the image as root, without systemd.
# The timer, the service and the Podman data run in tests/vm-acceptance.sh.
# The image container is thrown away, so a real cleanup run is safe here.
# shellcheck disable=SC2016
set -euo pipefail

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

[[ -x /usr/bin/agentic-clean ]] || fail "not executable: /usr/bin/agentic-clean"

state="$(systemctl --global is-enabled fedora-agentic-cleanup.timer)"
echo "fedora-agentic-cleanup.timer (all users): $state"
[[ "$state" == enabled ]]

# Limits of the system data. The last value wins.
limit() { systemd-analyze cat-config "systemd/$1" | grep "^$2=" | tail -n1; }
[[ "$(limit journald.conf SystemMaxUse)" == SystemMaxUse=1G ]] || fail "journal limit"
[[ "$(limit coredump.conf MaxUse)" == MaxUse=1G ]] || fail "core dump limit"

# Root is refused. The commands get no stdin, because bash reads this script from it.
for args in status "run --dry-run" run; do
	# shellcheck disable=SC2086
	if agentic-clean $args </dev/null; then fail "root allowed: agentic-clean $args"; fi
done

# A normal user with an empty home.
name=cleanuser
agentic-user add "$name" </dev/null
home="$(getent passwd "$name" | cut -d: -f6)"
runtime="/run/user/$(id -u "$name")"
install -d -m 0700 -o "$name" -g "$name" "$runtime"
run_as() {
	setpriv --reuid "$name" --regid "$(id -g "$name")" --init-groups \
		env -i HOME="$home" USER="$name" LOGNAME="$name" XDG_RUNTIME_DIR="$runtime" \
		PATH=/usr/share/mise/shims:/usr/local/bin:/usr/bin:/usr/sbin:/bin \
		MISE_OFFLINE=1 MISE_YES=0 "$@"
}

# "verify" exits 0 for bad keys and values, so any output is a failure.
for unit in fedora-agentic-cleanup.service fedora-agentic-cleanup.timer; do
	out="$(run_as systemd-analyze --user --man=no verify "$unit" </dev/null 2>&1)" || fail "verify $unit: $out"
	[[ -z "$out" ]] || fail "verify $unit: $out"
done

run_as agentic-clean --help </dev/null >/dev/null || fail "--help"
run_as agentic-clean status </dev/null || fail "status with an empty home"
run_as agentic-clean run --dry-run </dev/null || fail "dry run with an empty home"
[[ ! -e "$home/.local/share/containers" ]] || fail "Podman was started for a user without Podman data"

# A real run: a Rust build folder without a build for 30 days.
run_as bash -s <<'EOF'
set -euo pipefail
target=$HOME/proj/target
mkdir -p "$target"/debug/{build,deps,.fingerprint,incremental,examples}
printf '%s\n' 'Signature: 8a477f597d28d172789f06886806bc55' \
	'# This file is a cache directory tag created by cargo.' >"$target/CACHEDIR.TAG"
echo '{}' >"$target/.rustc_info.json"
: >"$target/debug/.cargo-lock"
for d in build deps .fingerprint incremental examples; do echo data >"$target/debug/$d/file"; done
printf '#!/bin/sh\necho finished\n' >"$target/debug/app"
chmod 0755 "$target/debug/app"
# Last: a new file changes the time of its folder.
find "$HOME/proj" -exec touch -h -d '30 days ago' {} +
EOF
run_as agentic-clean run </dev/null || fail "run"
debug="$home/proj/target/debug"
for d in build deps .fingerprint incremental examples; do
	[[ ! -e "$debug/$d" ]] || fail "old Rust folder is still there: $d"
done
[[ "$(run_as "$debug/app" </dev/null)" == finished ]] || fail "the finished program is gone"
echo "agentic-clean: the old Rust folder is gone, the finished program stays"

# Rootless Docker gets the same build cache limit, but a present file stays.
# The setup tool itself can fail here, because there is no systemd.
docker_config="$home/.config/docker/daemon.json"
run_as /usr/libexec/fedora-agentic/user-bootstrap --rootless-docker </dev/null
[[ "$(jq -cS .builder "$docker_config")" == "$(jq -cS .builder /etc/docker/daemon.json)" ]] ||
	fail "rootless Docker has another build cache limit"
run_as sh -c 'echo "{}" >"$1"' _ "$docker_config" </dev/null
run_as /usr/libexec/fedora-agentic/user-bootstrap --rootless-docker </dev/null
[[ "$(<"$docker_config")" == "{}" ]] || fail "user-bootstrap changed a present daemon.json"

agentic-user remove "$name" </dev/null
echo "cleanup smoke OK"
