#!/usr/bin/env bash
# Tests for scripts/install-cleanup.sh in temporary root folders, with a false
# dockerd and systemctl. No network, no root. Nothing outside $tmp changes: the
# script always gets --root, and its PATH has no real systemctl or dockerd.
# Usage: tests/install-cleanup.sh
# shellcheck disable=SC2030,SC2031 # each case sets its variables on purpose
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

r="$tmp/root"    # the root folder of one case
repo="$tmp/repo" # a copy of the repository, for cases that change the sources
rec="$tmp/rec"
failed=0
errors=""

fail() { errors+="    $*"$'\n'; }
report() {
	if [[ -z "$errors" ]]; then
		echo "ok   $1"
	else
		echo "FAIL $1"
		printf '%s' "$errors"
		[[ ! -f "$tmp/out" ]] || sed 's/^/    | /' "$tmp/out"
		failed=1
	fi
	errors=""
}

# --- The only programs that the script can see
tools="$tmp/tools"
bin_docker="$tmp/bin-docker"
bin_systemctl="$tmp/bin-systemctl"
mkdir -p "$tools" "$bin_docker" "$bin_systemctl" "$tmp/work"
for t in bash env cat chmod cp dirname grep jq mkdir mktemp mv realpath rm rmdir sed sha256sum sort stat; do
	path="$(type -P "$t")" || {
		echo "test needs $t" >&2
		exit 1
	}
	ln -s "$path" "$tools/$t"
done

fake() { # fake PATH: write a script from stdin that knows $rec
	{
		printf '#!%s\nrec=%q\n' "$BASH" "$rec"
		cat
	} >"$1"
	chmod +x "$1"
}
fake "$bin_docker/dockerd" <<'FAKE'
[[ "$1 $2" == "--validate --config-file" ]] || exit 64
cat "$3" >"$rec/validated"
if [[ "${FAKE_DOCKERD_RC:-0}" != 0 ]]; then
	echo "false dockerd: bad configuration" >&2
	exit "$FAKE_DOCKERD_RC"
fi
FAKE
# $3 is the unit, or "--quiet" for is-enabled.
fake "$bin_systemctl/systemctl" <<'FAKE'
echo "$*" >>"$rec/systemctl"
case "$2" in
	is-enabled) [[ -e "$rec/enabled" ]] ;;
	enable) : >"$rec/enabled" ;;
	disable)
		[[ ! -e "$FAKE_ROOT/etc/systemd/user/$3" ]] || : >"$rec/unit-there-at-disable"
		rm -f "$rec/enabled"
		;;
esac
FAKE

# --- Helpers
script="$root/scripts/install-cleanup.sh"
docker=0 # 1: the false dockerd is in PATH
rc=0

reset() {
	rm -rf -- "$r" "$rec" "$repo" "$tmp/out"
	mkdir -p "$r/etc" "$r/usr/bin" "$r/usr/local" "$rec"
	echo "host file" >"$r/etc/fstab"
	script="$root/scripts/install-cleanup.sh"
	docker=0
	unset FAKE_DOCKERD_RC
}

# run [ARGS...]: the script on $r. Output goes to $tmp/out, exit code to $rc.
run() {
	local path="$bin_systemctl:$tools"
	((! docker)) || path="$bin_docker:$path"
	rc=0
	PATH="$path" TMPDIR="$tmp/work" FAKE_ROOT="$r" "$BASH" "$script" --root "$r" "$@" >"$tmp/out" 2>&1 || rc=$?
}

ok() { [[ $rc == 0 ]] || fail "exit code $rc, not 0"; }
bad() { [[ $rc != 0 ]] || fail "exit code 0, not an error"; }
says() { grep -qF -- "$1" "$tmp/out" || fail "output lacks: $1"; }
silent() { ! grep -qF -- "$1" "$tmp/out" || fail "output has: $1"; }
exists() { [[ -e "$r$1" ]] || fail "$1 is missing"; }
absent() { [[ ! -e "$r$1" && ! -L "$r$1" ]] || fail "$1 exists"; }
mode() { [[ "$(stat -c %a "$r$1" 2>/dev/null)" == "$2" ]] || fail "$1 does not have mode $2"; }
same() { cmp -s "$1" "$2" || fail "$1 and $2 differ"; }
json() { jq -e "$1" "$r/etc/docker/daemon.json" >/dev/null 2>&1 || fail "daemon.json: not true: $1"; }

# Every path below $r with type, mode, link target and checksum.
snapshot() {
	(
		cd "$r"
		find . -printf '%y %m %p %l\n' | sort
		find . -type f -exec sha256sum {} + | sort -k2
	) >"$1"
}
unchanged() { # unchanged SNAPSHOT
	snapshot "$tmp/now"
	cmp -s "$1" "$tmp/now" || fail "the tree differs:"$'\n'"$(diff "$1" "$tmp/now")"
}

program=/usr/local/bin/agentic-clean
service=/etc/systemd/user/fedora-agentic-cleanup.service
timer=/etc/systemd/user/fedora-agentic-cleanup.timer
journald=/etc/systemd/journald.conf.d/50-fedora-agentic.conf
coredump=/etc/systemd/coredump.conf.d/50-fedora-agentic.conf
daemon=/etc/docker/daemon.json
backup=$daemon.fedora-agentic.bak
state=/var/lib/fedora-agentic-cleanup
all=("$program" "$service" "$timer" "$journald" "$coredump")
builder="$(jq -c .builder "$root/system_files/etc/docker/daemon.json")"

installed() {
	local f
	for f in "${all[@]}"; do exists "$f"; done
}
removed() {
	local f
	for f in "${all[@]}"; do absent "$f"; done
}

# A daemon.json that jq would not write in this form.
old_daemon() {
	mkdir -p "$r/etc/docker"
	printf '{"ip":"127.0.0.1",\n     "log-driver": "journald" }\n' >"$r$daemon"
	chmod 0600 "$r$daemon"
	cp -p "$r$daemon" "$tmp/old.json"
}

# --- Fresh root without Docker
reset
snapshot "$tmp/before"
run
ok
installed
mode $program 755
for f in "$service" "$timer" "$journald" "$coredump"; do mode "$f" 644; done
mode /etc/systemd/journald.conf.d 755
same "$root/system_files/usr/bin/agentic-clean" "$r$program"
same "$root/system_files/usr/lib/systemd/user/fedora-agentic-cleanup.timer" "$r$timer"
same "$root/system_files/usr/lib/systemd/journald.conf.d/50-fedora-agentic.conf" "$r$journald"
same "$root/system_files/usr/lib/systemd/coredump.conf.d/50-fedora-agentic.conf" "$r$coredump"
grep -qx "ExecStart=$program run --auto" "$r$service" || fail "ExecStart is not changed"
sed "s|$program|/usr/bin/agentic-clean|" "$r$service" >"$tmp/service"
same "$root/system_files/usr/lib/systemd/user/fedora-agentic-cleanup.service" "$tmp/service"
absent $daemon
absent /etc/docker
says "Docker not found"
says "systemctl --user daemon-reload && systemctl --user start fedora-agentic-cleanup.timer"
says "sudo systemctl restart systemd-journald"
silent "sudo systemctl restart docker"
[[ ! -e "$rec/systemctl" ]] || fail "systemctl was called with --root"
report "install without Docker"

snapshot "$tmp/installed"
run
ok
says "nothing to change: already installed"
silent "restart"
unchanged "$tmp/installed"
report "a second install changes nothing"

run --uninstall --dry-run
ok
says "would: remove $program"
says "would: remove $timer"
unchanged "$tmp/installed"
report "uninstall dry run changes nothing"

run --uninstall
ok
removed
unchanged "$tmp/before"
[[ ! -e "$rec/systemctl" ]] || fail "systemctl was called with --root"
run --uninstall
ok
says "nothing to remove"
unchanged "$tmp/before"
report "uninstall gives the old tree back; a second uninstall is harmless"

reset
mkdir -p "$r/usr/local/bin" "$r/etc/systemd/user" "$r/var/lib"
snapshot "$tmp/before"
run
ok
run --uninstall
ok
unchanged "$tmp/before"
report "folders that existed before stay"

# --- Dry run
reset
docker=1
old_daemon
snapshot "$tmp/before"
run --dry-run
ok
for f in "${all[@]}"; do says "would: install $f"; done
says "would: create the folder /etc/systemd/journald.conf.d"
says "would: save a backup in $backup"
says "would: add the \"builder\" key"
says "dry run: nothing was changed"
unchanged "$tmp/before"
[[ ! -e "$rec/validated" ]] || fail "dockerd was called in a dry run"
report "install dry run prints the actions and changes nothing"

# --- Merge into a present daemon.json
reset
docker=1
old_daemon
snapshot "$tmp/before"
run
ok
installed
json ".builder == $builder"
json '.ip == "127.0.0.1" and ."log-driver" == "journald" and (keys | length) == 3'
mode $daemon 600
same "$tmp/old.json" "$r$backup"
same "$rec/validated" "$r$daemon"
says "sudo systemctl restart docker"
says "stops all running containers"
snapshot "$tmp/installed"
run
ok
says "nothing to change"
unchanged "$tmp/installed"
run --uninstall
ok
says "restore $daemon"
says "sudo systemctl restart docker"
unchanged "$tmp/before"
report "Docker: merge with backup, same mode; uninstall restores the old bytes"

reset
docker=1
old_daemon
run
jq '.debug = true' "$r$daemon" >"$tmp/edit.json"
cat "$tmp/edit.json" >"$r$daemon"
run --uninstall
ok
json '.debug == true and .ip == "127.0.0.1" and (has("builder") | not)'
mode $daemon 600
same "$tmp/old.json" "$r$backup"
report "Docker: uninstall keeps a later edit and removes only the builder key"

reset
docker=1
old_daemon
run
jq '.builder.gc.defaultMaxUsedSpace = "99GB"' "$r$daemon" >"$tmp/edit.json"
cat "$tmp/edit.json" >"$r$daemon"
run
ok
says "different \"builder\" key"
json '.builder.gc.defaultMaxUsedSpace == "99GB"'
run --uninstall
ok
json '.builder.gc.defaultMaxUsedSpace == "99GB"'
removed
absent $state
report "Docker: a changed builder key stays"

reset
docker=1
mkdir -p "$r/etc/docker"
echo '{"builder":{"gc":{"enabled":false}}}' >"$r$daemon"
snapshot "$tmp/before"
run
ok
installed
says "different \"builder\" key"
silent "sudo systemctl restart docker"
absent $backup
run --uninstall
ok
unchanged "$tmp/before"
report "Docker: a file with its own builder key is not changed"

reset
docker=1
mkdir -p "$r/etc/docker"
jq '{builder}' "$root/system_files/etc/docker/daemon.json" >"$r$daemon"
snapshot "$tmp/before"
run
ok
run --uninstall
ok
unchanged "$tmp/before"
report "Docker: our key that was there before the install stays"

# --- No daemon.json
reset
docker=1
snapshot "$tmp/before"
run
ok
json ". == {builder: $builder}"
mode $daemon 644
absent $backup
snapshot "$tmp/installed"
run
ok
unchanged "$tmp/installed"
run --uninstall
ok
unchanged "$tmp/before"
report "Docker: a new daemon.json has only the builder key and is removed again"

reset
docker=1
run
jq '.debug = true' "$r$daemon" >"$tmp/edit.json"
cat "$tmp/edit.json" >"$r$daemon"
run --uninstall
ok
json '. == {debug: true}'
report "Docker: a created file with a later edit keeps the edit"

reset
mkdir -p "$r/etc/docker"
snapshot "$tmp/before"
run
ok
json ". == {builder: $builder}"
run --uninstall
ok
unchanged "$tmp/before"
report "Docker: /etc/docker without dockerd gets the key"

# --- Bad daemon.json
for content in '{"ip": ' '' '[1]' '{} {}'; do
	reset
	docker=1
	mkdir -p "$r/etc/docker"
	printf '%s' "$content" >"$r$daemon"
	cp "$r$daemon" "$tmp/old.json"
	run
	bad
	says "not a valid JSON object"
	installed
	same "$tmp/old.json" "$r$daemon"
	absent $backup
	run --uninstall
	ok
	removed
	same "$tmp/old.json" "$r$daemon"
	report "Docker: invalid content '$content' is not changed; the other parts are installed"
done

reset
docker=1
old_daemon
run
printf 'broken' >"$r$daemon"
run --uninstall
bad
removed
grep -qx broken "$r$daemon" || fail "the broken file was changed"
cp "$tmp/old.json" "$r$daemon"
jq ".builder = $builder" "$tmp/old.json" >"$r$daemon"
run --uninstall
ok
json 'has("builder") | not'
absent $state
report "Docker: uninstall with a broken file keeps the record for a later run"

reset
docker=1
old_daemon
export FAKE_DOCKERD_RC=1
run
bad
says "false dockerd: bad configuration"
says "dockerd does not accept"
installed
same "$tmp/old.json" "$r$daemon"
mode $daemon 600
absent $backup
[[ "$(find "$r/etc/docker" -type f | wc -l)" == 1 ]] || fail "a temporary file stays"
report "Docker: a failed validation leaves the old file"

reset
docker=1
export FAKE_DOCKERD_RC=1
run
bad
absent /etc/docker
report "Docker: a failed validation creates no file and no folder"

reset
docker=1
mkdir -p "$r/etc/docker"
echo '{}' >"$tmp/linked.json"
ln -s "$tmp/linked.json" "$r$daemon"
run
bad
says "not a regular file"
[[ -L "$r$daemon" && "$(<"$tmp/linked.json")" == "{}" ]] || fail "the link or its target changed"
report "Docker: a symbolic link is not changed"

# --- Files of somebody else
reset
mkdir -p "$r/usr/local/bin"
echo "another program" >"$r$program"
chmod 0700 "$r$program"
run
bad
says "$program exists, and this script did not install this content"
says "the timer is not enabled"
exists $journald
[[ "$(<"$r$program")" == "another program" ]] || fail "the program was overwritten"
mode $program 700
run --uninstall
ok
says "$program was not installed by this script"
[[ "$(<"$r$program")" == "another program" ]] || fail "the program was removed"
absent $journald
report "a file of somebody else is not overwritten and not removed"

reset
run
echo "SystemMaxUse=5G" >>"$r$journald"
cp "$r$journald" "$tmp/edited"
run
bad
same "$tmp/edited" "$r$journald"
run --uninstall
ok
says "$journald was changed after the install"
same "$tmp/edited" "$r$journald"
absent $program
absent $coredump
absent $state
report "an edited file is not overwritten and not removed"

# --- A new version of the sources, on a copy of the repository
copy_repo() {
	mkdir -p "$repo/scripts"
	cp "$root/scripts/install-cleanup.sh" "$repo/scripts/"
	cp -a "$root/system_files" "$repo/"
	script="$repo/scripts/install-cleanup.sh"
}

reset
copy_repo
run
echo "# new version" >>"$repo/system_files/usr/bin/agentic-clean"
run
ok
same "$repo/system_files/usr/bin/agentic-clean" "$r$program"
silent "sudo systemctl restart systemd-journald"
run --uninstall
ok
removed
report "a new install updates a file that is ours"

reset
run
rm -rf -- "${r:?}$state"
snapshot "$tmp/installed"
run
ok
says "has this content already"
run --uninstall
ok
removed
report "identical files without a record are recorded again"

# --- Refusals
for marker in /run/ostree-booted /usr/bin/agentic-clean; do
	reset
	mkdir -p "$r${marker%/*}"
	: >"$r$marker"
	snapshot "$tmp/before"
	for flag in --dry-run --uninstall; do
		run "$flag"
		bad
		says "image-based host"
	done
	run
	bad
	unchanged "$tmp/before"
	report "image host ($marker) is refused"
done

for source in usr/bin/agentic-clean usr/lib/systemd/user/fedora-agentic-cleanup.service \
	usr/lib/systemd/user/fedora-agentic-cleanup.timer \
	usr/lib/systemd/journald.conf.d/50-fedora-agentic.conf \
	usr/lib/systemd/coredump.conf.d/50-fedora-agentic.conf etc/docker/daemon.json; do
	reset
	copy_repo
	rm "$repo/system_files/$source"
	snapshot "$tmp/before"
	run
	bad
	says "source file is missing: $repo/system_files/$source"
	unchanged "$tmp/before"
	report "missing source $source"
done

reset
docker=1
copy_repo
echo '{}' >"$repo/system_files/etc/docker/daemon.json"
snapshot "$tmp/before"
run
bad
says "no \"builder\" key"
unchanged "$tmp/before"
report "source daemon.json without a builder key"

reset
snapshot "$tmp/before"
run --wrong
bad
says "unknown argument"
run --root
bad
says "--root needs a folder"
run --root "$tmp/nothing"
bad
says "no such folder"
unchanged "$tmp/before"
report "wrong arguments"

# --- The running system. A patched copy takes this path with all targets still
# below $r, so it calls only the false systemctl.
live_repo() {
	copy_repo
	sed -i 's/^live=0$/live=1/' "$script"
	grep -qx 'live=1' "$script" || fail "cannot patch the script: no 'live=0' line"
}

if ((EUID != 0)); then
	reset
	live_repo
	snapshot "$tmp/before"
	run
	bad
	says "Run it with sudo"
	unchanged "$tmp/before"
	report "without root, the running system is refused"
fi

live_case() {
	reset
	live_repo
	sed -i 's/live && EUID != 0/0/' "$script"
	! grep -q 'EUID' "$script" || fail "cannot patch the root check"
}
calls() { # calls VERB: number of systemctl calls
	cat "$rec/systemctl" 2>/dev/null | grep -c -- "--global $1 " || true
}

live_case
run --dry-run
ok
says "would: enable the timer"
[[ "$(calls enable)" == 0 ]] || fail "dry run enabled the timer"
run
ok
[[ "$(calls enable)" == 1 && -e "$rec/enabled" ]] || fail "the timer is not enabled once"
run
ok
says "nothing to change"
[[ "$(calls enable)" == 1 ]] || fail "a second install enabled the timer again"
run --uninstall --dry-run
ok
says "would: disable the timer"
[[ "$(calls disable)" == 0 ]] || fail "dry run disabled the timer"
run --uninstall
ok
[[ "$(calls disable)" == 1 && ! -e "$rec/enabled" ]] || fail "the timer is not disabled once"
[[ -e "$rec/unit-there-at-disable" ]] || fail "the unit file was removed before the disable"
says "systemctl --user stop fedora-agentic-cleanup.timer"
run --uninstall
ok
[[ "$(calls disable)" == 1 ]] || fail "a second uninstall called disable"
report "running system: enable and disable once; disable before the files go"

live_case
mkdir -p "$r/usr/local/bin"
echo "another program" >"$r$program"
run
bad
[[ "$(calls enable)" == 0 ]] || fail "the timer was enabled for a foreign program"
report "running system: no enable with a file of somebody else"

exit "$failed"
