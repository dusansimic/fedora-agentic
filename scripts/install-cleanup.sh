#!/usr/bin/env bash
# Install the automatic cleanup on a normal Fedora host. The image has it already.
# Usage: sudo scripts/install-cleanup.sh [--dry-run] [--uninstall] [--root DIR]
#   --dry-run    print each action and change nothing
#   --uninstall  remove what this script installed
#   --root DIR   put all targets below DIR and do not call systemctl (for tests)
# All sources come from system_files/ of this repository.
#
# What is "ours": the folder /var/lib/fedora-agentic-cleanup holds the checksum
# of each installed file, the folders that were created and the Docker builder
# key that was added. A target with other content than the new file and than the
# recorded checksum belongs to somebody else (or was edited): it is not changed
# and not removed. A target with exactly the new content is recorded as ours.
set -euo pipefail
umask 022

unit=fedora-agentic-cleanup
timer=$unit.timer
state=/var/lib/$unit
program=/usr/local/bin/agentic-clean
service_file=/etc/systemd/user/$unit.service
timer_file=/etc/systemd/user/$timer
journald_file=/etc/systemd/journald.conf.d/50-fedora-agentic.conf
coredump_file=/etc/systemd/coredump.conf.d/50-fedora-agentic.conf
docker_file=/etc/docker/daemon.json
backup_file=$docker_file.fedora-agentic.bak
targets=("$program" "$service_file" "$timer_file" "$journald_file" "$coredump_file")

say() { echo "install-cleanup: $*"; }
warn() { echo "install-cleanup: $*" >&2; }
die() {
	warn "$*"
	exit 1
}
# error: one part failed. The other parts continue and the exit code is 1.
rc=0
error() {
	warn "ERROR: $*"
	rc=1
}

# --- Arguments
dry=0 uninstall=0 root_dir=/
while (($#)); do
	case "$1" in
		--dry-run) dry=1 ;;
		--uninstall) uninstall=1 ;;
		--root)
			[[ -n "${2:-}" ]] || die "--root needs a folder"
			root_dir="$2"
			shift
			;;
		-h | --help)
			echo "Usage: install-cleanup.sh [--dry-run] [--uninstall] [--root DIR]"
			exit 0
			;;
		*) die "unknown argument: $1" ;;
	esac
	shift
done

prefix="$(realpath -e -- "$root_dir" 2>/dev/null)" || die "no such folder: $root_dir"
[[ -d "$prefix" ]] || die "not a folder: $root_dir"
[[ "$prefix" != / ]] || prefix=""
# live: the targets are the running system. Only then is systemctl called.
live=0
[[ -n "$prefix" ]] || live=1
if ((live && EUID != 0)); then
	die "this changes system files. Run it with sudo, or use: mise run cleanup:install"
fi

if [[ -e "$prefix/run/ostree-booted" || -e "$prefix/usr/bin/agentic-clean" ]]; then
	die "this is an image-based host. The image already has the cleanup service, so there is nothing to do here"
fi

src="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/system_files"

work="$(mktemp -d)"
pending="" # temporary file next to a target
cleanup() {
	[[ -z "$pending" ]] || rm -f -- "$pending"
	rm -rf -- "$work"
}
trap cleanup EXIT

# --- Helpers. Paths are without the prefix, unless the name says otherwise.
changed=0
# step TEXT COMMAND...: print the action. Run it, unless this is a dry run.
step() {
	local text="$1"
	shift
	changed=1
	if ((dry)); then
		say "would: $text"
	else
		say "$text"
		"$@"
	fi
}

sum() {
	local out
	out="$(sha256sum <"$1")"
	echo "${out%% *}"
}

# The file that holds the checksum of an installed target.
mark_of() { echo "$prefix$state/sum${1//\//_}"; }

declare -A listed=() # folders that a dry run has printed
# mkdirs DIR: create the missing folders and record them for --uninstall.
mkdirs() {
	local dir="" part parts made=()
	IFS=/ read -ra parts <<<"${1#/}"
	for part in "${parts[@]}"; do
		dir+="/$part"
		[[ ! -d "$prefix$dir" && -z "${listed[$dir]:-}" ]] || continue
		((! dry)) || listed[$dir]=1
		step "create the folder $dir" mkdir -- "$prefix$dir"
		made+=("$dir")
	done
	((${#made[@]} && ! dry)) || return 0
	[[ -d "$prefix$state" ]] || mkdirs "$state"
	printf '%s\n' "${made[@]}" >>"$prefix$state/dirs"
}

# record FILE VALUE: write a state file.
record() {
	((! dry)) || return 0
	mkdirs "$state"
	printf '%s\n' "$2" >"$1"
}

# put SOURCE DEST MODE: replace DEST (with prefix) in one step.
put() {
	pending="$(mktemp "$2.XXXXXX")"
	cat -- "$1" >"$pending"
	chmod "$3" "$pending"
	mv -f -- "$pending" "$2"
	pending=""
}

# install_file SOURCE TARGET MODE. Sets conflict=1 if the target is not ours.
# It does not return 1: "install_file || ..." would switch off "set -e" in it.
conflict=0
install_file() {
	local new cur old="" mark dest="$prefix$2"
	new="$(sum "$1")"
	mark="$(mark_of "$2")"
	[[ ! -f "$mark" ]] || old="$(<"$mark")"
	if [[ -L "$dest" || (-e "$dest" && ! -f "$dest") ]]; then
		error "$2 is not a regular file. It is not changed"
		conflict=1
		return
	fi
	if [[ -f "$dest" ]]; then
		cur="$(sum "$dest")"
		if [[ "$cur" == "$new" ]]; then
			[[ "$(stat -c %a -- "$dest")" == "${3#0}" ]] || step "set mode $3 on $2" chmod "$3" "$dest"
			if [[ "$old" != "$new" ]]; then
				step "record $2 as installed (it has this content already)" record "$mark" "$new"
			fi
			return 0
		fi
		if [[ "$cur" != "$old" ]]; then
			error "$2 exists, and this script did not install this content. It is not changed. Move the file away and run again"
			conflict=1
			return
		fi
	fi
	mkdirs "${2%/*}"
	step "install $2" put "$1" "$dest" "$3"
	# After the file: if the script stops here, the next run records it.
	record "$mark" "$new"
}

# ---------------------------------------------------------------- Docker

# True if the file holds exactly one JSON object.
is_object() { jq -es 'length == 1 and (.[0] | type == "object")' "$1" >/dev/null 2>&1; }

# Check a new daemon.json before it goes into place.
valid_for_docker() {
	command -v dockerd >/dev/null || return 0
	dockerd --validate --config-file "$1" >"$work/validate.log" 2>&1 && return 0
	cat "$work/validate.log" >&2
	return 1
}

# replace_json NEW DEST: rename a copy over DEST. Keep owner, mode and label.
replace_json() {
	pending="$(mktemp "$2.XXXXXX")"
	if [[ -f "$2" ]]; then
		cp --preserve=all -- "$2" "$pending"
	else
		chmod 0644 "$pending"
	fi
	cat -- "$1" >"$pending"
	mv -f -- "$pending" "$2"
	pending=""
}

docker_changed=0
docker_install() {
	local file="$prefix$docker_file" created=0
	if [[ -L "$file" || (-e "$file" && ! -f "$file") ]]; then
		error "$docker_file is not a regular file. It is not changed"
		return
	fi
	if [[ -f "$file" ]]; then
		if ! is_object "$file"; then
			error "$docker_file is not a valid JSON object. It is not changed"
			return
		fi
		if jq -e 'has("builder")' "$file" >/dev/null; then
			if ! jq -e --argjson builder "$builder" '.builder == $builder' "$file" >/dev/null; then
				say "$docker_file has a different \"builder\" key. It is not changed. Compare it with system_files$docker_file"
			fi
			return
		fi
		jq --argjson builder "$builder" '. + {builder: $builder}' "$file" >"$work/daemon.json"
	else
		created=1
		jq -n --argjson builder "$builder" '{builder: $builder}' >"$work/daemon.json"
	fi
	if ((! dry)) && ! valid_for_docker "$work/daemon.json"; then
		error "dockerd does not accept the new $docker_file. The old state stays"
		return
	fi
	mkdirs "${docker_file%/*}"
	if ((! created)); then
		step "save a backup in $backup_file" cp --preserve=all -- "$file" "$prefix$backup_file"
	fi
	# Record before the change: then --uninstall always knows about the key.
	record "$prefix$state/builder.json" "$builder"
	record "$prefix$state/daemon.sum" "$(sum "$work/daemon.json")"
	record "$prefix$state/daemon.created" "$created"
	step "add the \"builder\" key (build cache limit) to $docker_file" replace_json "$work/daemon.json" "$file"
	docker_changed=1
}

forget_docker() {
	((dry)) || rm -f -- "$prefix$state/builder.json" "$prefix$state/daemon.sum" "$prefix$state/daemon.created"
}

docker_uninstall() {
	local file="$prefix$docker_file" ours created
	[[ -f "$prefix$state/builder.json" ]] || return 0
	ours="$(<"$prefix$state/builder.json")"
	created="$(cat "$prefix$state/daemon.created" 2>/dev/null || echo 0)"
	if [[ ! -e "$file" && ! -L "$file" ]]; then
		forget_docker
		return
	fi
	if ! command -v jq >/dev/null; then
		error "jq not found, so $docker_file is not changed. Install it (sudo dnf install jq) and run again"
		return
	fi
	if [[ -L "$file" || ! -f "$file" ]] || ! is_object "$file"; then
		error "$docker_file is not a regular file with a JSON object. It is not changed. Correct it and run again"
		return
	fi
	if jq -e 'has("builder") | not' "$file" >/dev/null; then
		forget_docker
		return
	fi
	if ! jq -e --argjson ours "$ours" '.builder == $ours' "$file" >/dev/null; then
		say "the \"builder\" key in $docker_file is not the one that was added. It stays"
		forget_docker
		return
	fi
	if ((created)) && jq -e 'del(.builder) == {}' "$file" >/dev/null; then
		step "remove $docker_file (this script created it)" rm -- "$file"
	elif ((! created)) && [[ -f "$prefix$backup_file" && "$(sum "$file")" == "$(<"$prefix$state/daemon.sum")" ]]; then
		# No edit since the install: put the old file back, byte for byte.
		step "restore $docker_file from $backup_file" mv -f -- "$prefix$backup_file" "$file"
	else
		jq 'del(.builder)' "$file" >"$work/daemon.json"
		if ((! dry)) && ! valid_for_docker "$work/daemon.json"; then
			error "dockerd does not accept $docker_file without the \"builder\" key. It is not changed"
			return
		fi
		step "remove the \"builder\" key from $docker_file" replace_json "$work/daemon.json" "$file"
		[[ ! -f "$prefix$backup_file" ]] || say "$backup_file stays. Delete it if you do not need it"
	fi
	forget_docker
	docker_changed=1
}

# ---------------------------------------------------------------- Install

do_install() {
	local source units_changed journald_changed units_ok=1 docker=0

	# Check everything that can stop the run, before the first change.
	for source in usr/bin/agentic-clean usr/lib/systemd/user/$unit.service usr/lib/systemd/user/$timer \
		usr/lib/systemd/journald.conf.d/50-fedora-agentic.conf \
		usr/lib/systemd/coredump.conf.d/50-fedora-agentic.conf etc/docker/daemon.json; do
		[[ -f "$src/$source" ]] || die "source file is missing: $src/$source"
	done
	sed "s|^ExecStart=/usr/bin/agentic-clean|ExecStart=$program|" \
		"$src/usr/lib/systemd/user/$unit.service" >"$work/service"
	grep -q "^ExecStart=$program " "$work/service" ||
		die "no 'ExecStart=/usr/bin/agentic-clean' line in $src/usr/lib/systemd/user/$unit.service"
	if command -v dockerd >/dev/null || [[ -d "$prefix${docker_file%/*}" ]]; then
		docker=1
		command -v jq >/dev/null || die "jq not found. It is necessary for $docker_file: sudo dnf install jq"
		builder="$(jq -ce '.builder | objects' "$src/etc/docker/daemon.json")" ||
			die "no \"builder\" key in $src/etc/docker/daemon.json"
	fi

	# "changed" is read per group, to print only the necessary next steps.
	changed=0
	install_file "$src/usr/bin/agentic-clean" "$program" 0755
	install_file "$work/service" "$service_file" 0644
	install_file "$src/usr/lib/systemd/user/$timer" "$timer_file" 0644
	units_changed=$changed
	((! conflict)) || units_ok=0

	changed=0
	install_file "$src/usr/lib/systemd/journald.conf.d/50-fedora-agentic.conf" "$journald_file" 0644
	journald_changed=$changed
	changed=$((units_changed | journald_changed))
	install_file "$src/usr/lib/systemd/coredump.conf.d/50-fedora-agentic.conf" "$coredump_file" 0644

	# The timer must not start a program that is not ours.
	if ((! units_ok)); then
		warn "the timer is not enabled, because a file of the service is not ours"
	elif ((! live)); then
		say "--root is set, so this is not run: systemctl --global enable $timer"
	elif ! systemctl --global is-enabled --quiet "$timer" 2>/dev/null; then
		step "enable the timer for all users" systemctl --global enable "$timer"
		units_changed=1
	fi

	if ((docker)); then
		docker_install
	else
		say "Docker not found: no build cache limit is set"
	fi

	((! dry)) || return 0
	if ((units_changed && units_ok)); then
		cat <<EOT

The timer starts at the next login of each user. To start it now, each user
who is logged in runs (without sudo):
  systemctl --user daemon-reload && systemctl --user start $timer
EOT
	fi
	if ((journald_changed)); then
		printf '\nTo use the journal limit now, run:\n  sudo systemctl restart systemd-journald\n'
	fi
	print_docker_restart
}

print_docker_restart() {
	((docker_changed)) || return 0
	cat <<EOT

Docker reads $docker_file when it starts. Docker was NOT restarted.
WARNING: a restart stops all running containers. Select the time and run:
  sudo systemctl restart docker
EOT
}

# ---------------------------------------------------------------- Uninstall

do_uninstall() {
	local target mark dest dir units_changed=0 journald_changed=0

	# Disable while the unit file is still there.
	if [[ -f "$(mark_of "$timer_file")" ]]; then
		if ((live)); then
			step "disable the timer for all users" systemctl --global disable "$timer" ||
				error "cannot disable $timer"
		else
			say "--root is set, so this is not run: systemctl --global disable $timer"
		fi
	fi

	for target in "${targets[@]}"; do
		mark="$(mark_of "$target")"
		dest="$prefix$target"
		if [[ ! -f "$mark" ]]; then
			[[ ! -e "$dest" && ! -L "$dest" ]] || say "$target was not installed by this script. It stays"
			continue
		fi
		if [[ -f "$dest" && ! -L "$dest" && "$(sum "$dest")" == "$(<"$mark")" ]]; then
			step "remove $target" rm -- "$dest"
			case "$target" in
				"$journald_file") journald_changed=1 ;;
				"$program" | "$service_file" | "$timer_file") units_changed=1 ;;
			esac
		elif [[ -e "$dest" || -L "$dest" ]]; then
			say "$target was changed after the install. It stays"
		fi
		((dry)) || rm -f -- "$mark"
	done

	docker_uninstall

	# Keep the records if a part failed: a later run needs them.
	if [[ -d "$prefix$state" ]] && ((! rc)); then
		: >"$work/dirs"
		[[ ! -f "$prefix$state/dirs" ]] || sort -ur "$prefix$state/dirs" >"$work/dirs"
		((dry)) || rm -f -- "$prefix$state/dirs"
		# Deeper folders come first. A folder that is in use stays.
		while IFS= read -r dir; do
			if ((dry)); then
				say "would: remove the folder $dir, if it is empty"
			elif [[ -d "$prefix$dir" ]]; then
				rmdir -- "$prefix$dir" 2>/dev/null || true
			fi
		done <"$work/dirs"
		if ((! dry)) && [[ -d "$prefix$state" ]]; then
			rmdir -- "$prefix$state" 2>/dev/null || true
		fi
	fi

	((! dry)) || return 0
	if ((units_changed)); then
		cat <<EOT

The user state files stay. Each user who is logged in runs (without sudo):
  systemctl --user stop $timer; systemctl --user daemon-reload
EOT
	fi
	if ((journald_changed)); then
		printf '\nTo drop the journal limit now, run:\n  sudo systemctl restart systemd-journald\n'
	fi
	print_docker_restart
}

if ((uninstall)); then
	do_uninstall
	nothing="nothing to remove"
else
	do_install
	nothing="nothing to change: already installed"
fi

((! rc)) || die "some parts failed. See the messages above"
if ((! changed)); then
	say "$nothing"
elif ((dry)); then
	say "dry run: nothing was changed"
fi
