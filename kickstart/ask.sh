#!/usr/bin/env bash
# The text install screen, and the rules of both install screens. With
# ASK_AT_INSTALL=1, render-kickstart.sh puts this file into a %pre script.
# It asks for the host name and the disk, then writes fa-network.ks and
# fa-disk.ks for the %include lines of the Kickstart file.
# No answer has a default: the disk is erased only after the word "erase".
#
# The commands for the window (gui.py). They use no terminal and no VT:
#   ask.sh disks            name, usable (0|1), GiB, type, model, detail (tabs)
#   ask.sh check-host NAME  exit 1 and the reason for a bad host name
#   ask.sh write HOST DISK  write the two files, or neither and the reason
#
# The renderer exports these values first:
#   FA_ASK_IMAGE, FA_ASK_SIGNED (0|1), FA_ASK_ADMIN, FA_ASK_MIN_BYTES,
#   FA_ASK_NETBIRD (0|1), FA_ASK_NETBIRD_URL, FA_ASK_TAILSCALE (0|1)
# Test overrides. The rendered script unsets them, so no kernel argument can set them:
#   FA_ASK_TTY_IN     file with the answers, instead of /dev/tty8
#   FA_ASK_TTY_OUT    file for the screen, instead of /dev/tty8
#   FA_ASK_LSBLK_CMD  command that prints "lsblk -P" lines
#   FA_ASK_OUT_DIR    directory for the output files, instead of /tmp
#   FA_ASK_KMSG       file for the markers, instead of /dev/kmsg
set -euo pipefail
export LC_ALL=C

# A terminal override means a test run: no VT switch, and end of input is an error.
test_mode=0
[[ -z ${FA_ASK_TTY_IN:-}${FA_ASK_TTY_OUT:-} ]] || test_mode=1
tty_in=${FA_ASK_TTY_IN:-/dev/tty8}
tty_out=${FA_ASK_TTY_OUT:-/dev/tty8}
out_dir=${FA_ASK_OUT_DIR:-/tmp}
kmsg=${FA_ASK_KMSG:-/dev/kmsg}
gib=$((1024 * 1024 * 1024))

# The installer can miss chvt, but it always has Python.
to_vt() {
	if command -v chvt >/dev/null 2>&1; then
		chvt "$1" </dev/null || true
	else
		python3 -c 'import fcntl, os, sys
vt = int(sys.argv[1])
fd = os.open("/dev/tty0", os.O_RDWR)
fcntl.ioctl(fd, 0x5606, vt)  # VT_ACTIVATE
fcntl.ioctl(fd, 0x5607, vt)  # VT_WAITACTIVE' "$1" </dev/null || true
	fi
}

# The VM test waits for these lines before it types.
mark() { printf 'fa-ask: %s\n' "$1" 2>/dev/null >>"$kmsg" || true; }

# ask PROMPT MARKER: read one line into $answer.
ask() {
	while :; do
		printf '%s' "$1"
		mark "$2"
		if read -r answer; then
			return 0
		fi
		printf '\n'
		if ((test_mode)); then
			echo "fa-ask: end of input" >&2
			exit 1
		fi
		# A failed read is never an answer.
		sleep 1
	done
}

# Parse one "lsblk -P" line into F. No eval: labels come from unknown disks.
declare -A F
parse_line() {
	local rest=$1
	F=()
	while [[ $rest =~ ^[[:space:]]*([A-Z_]+)=\"([^\"]*)\"(.*)$ ]]; do
		F[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
		rest=${BASH_REMATCH[3]}
	done
}

# Set $cleaned to a text that is safe for the screen. lsblk writes unsafe bytes
# as \xNN. Only printable ASCII comes back, so no disk can send escape codes.
clean() {
	local rest=$1 out="" char
	while [[ $rest =~ ^([^\\]*)\\x([0-9A-Fa-f]{2})(.*)$ ]]; do
		out+=${BASH_REMATCH[1]}
		rest=${BASH_REMATCH[3]}
		printf -v char '%b' "\\x${BASH_REMATCH[2]}"
		[[ $char == [[:print:]] ]] || char='?'
		out+=$char
	done
	out+=$rest
	out=${out//[![:print:]]/?}
	out=${out#"${out%%[![:space:]]*}"}
	cleaned=${out%"${out##*[![:space:]]}"}
}

# Set $text to the file system of the current line, for example: ext4 "backup"
fs_text() {
	clean "${F[FSTYPE]:-}"
	text=$cleaned
	clean "${F[LABEL]:-}"
	[[ -z $cleaned ]] || text+=" \"${cleaned:0:16}\""
}

# Set $choices (disks with a number), $rows (the screen list), $table (the lines
# of "disks"), $size_of, $model_of and $reason_of.
choices=()
rows=""
table=""
host_error=""
declare -A size_of model_of reason_of
scan_disks() {
	local lines line name parent size model type reason summary count row usable detail
	local -a names=()
	local -A disk_line=() parts=() contents=()

	if [[ -n ${FA_ASK_LSBLK_CMD:-} ]]; then
		lines=$(bash -c "$FA_ASK_LSBLK_CMD" </dev/null) || return
	else
		# Disks can appear late.
		udevadm settle </dev/null || true
		lines=$(lsblk -b -P -o KNAME,PKNAME,TYPE,RM,RO,TRAN,ROTA,SIZE,FSTYPE,LABEL,MODEL </dev/null) || return
	fi

	while IFS= read -r line; do
		parse_line "$line"
		case ${F[TYPE]:-} in
			disk)
				# The name goes into the Kickstart file, so only plain names pass.
				name=${F[KNAME]:-}
				[[ $name =~ ^[A-Za-z0-9._-]+$ && $name != zram* && $name != loop* && $name != ram* ]] || continue
				# A size of 0 is an empty card reader.
				[[ ${F[SIZE]:-} =~ ^[1-9][0-9]{0,17}$ ]] || continue
				names+=("$name")
				disk_line[$name]=$line
				;;
			part)
				parent=${F[PKNAME]:-}
				[[ $parent =~ ^[A-Za-z0-9._-]+$ ]] || continue
				parts[$parent]=$((${parts[$parent]:-0} + 1))
				if [[ -n ${F[FSTYPE]:-} ]]; then
					fs_text
					contents[$parent]+="${contents[$parent]:+, }$text"
				fi
				;;
		esac
	done <<<"$lines"

	choices=()
	rows=""
	table=""
	reason_of=()
	while IFS= read -r name; do
		[[ -n $name ]] || continue
		parse_line "${disk_line[$name]}"
		size=${F[SIZE]}
		clean "${F[MODEL]:-}"
		model=${cleaned:0:24}

		case ${F[TRAN]:-} in
			nvme) type='NVMe SSD' ;;
			sata)
				type='SATA HDD'
				[[ ${F[ROTA]:-} != 0 ]] || type='SATA SSD'
				;;
			usb) type=USB ;;
			virtio) type=virtio ;;
			*)
				type=other
				[[ $name != vd* ]] || type=virtio
				;;
		esac

		reason=""
		if [[ ${F[TRAN]:-} == usb ]]; then
			reason="USB disk"
		elif [[ ${F[RM]:-} != 0 ]]; then
			reason="removable disk"
		elif [[ ${F[RO]:-} != 0 ]]; then
			reason="read-only disk"
		elif ((size < FA_ASK_MIN_BYTES)); then
			reason="too small (needs $(((FA_ASK_MIN_BYTES + gib - 1) / gib)) GiB)"
		fi

		if [[ -n $reason ]]; then
			usable=0
			detail="cannot be used: $reason"
			reason_of[$name]=$reason
			printf -v row '  %-2s %-8s %6s GiB  %-8s  cannot be used: %s' \
				'-)' "$name" "$((size / gib))" "$type" "$reason"
		else
			count=${parts[$name]:-0}
			if ((count)); then
				summary="$count partition"
				((count == 1)) || summary+=s
				[[ -z ${contents[$name]:-} ]] || summary+=": ${contents[$name]}"
			elif [[ -n ${F[FSTYPE]:-} ]]; then
				fs_text
				summary="whole disk: $text"
			else
				summary=empty
			fi
			((${#summary} <= 60)) || summary="${summary:0:57}..."
			usable=1
			detail=$summary
			choices+=("$name")
			size_of[$name]=$((size / gib))
			model_of[$name]=$model
			printf -v row '  %-2s %-8s %6s GiB  %-8s  %-24s  %s' \
				"${#choices[@]})" "$name" "$((size / gib))" "$type" "$model" "$summary"
		fi
		rows+=$row$'\n'
		# No field can hold a tab: clean removes it.
		printf -v row '%s\t%s\t%s\t%s\t%s\t%s' "$name" "$usable" "$((size / gib))" "$type" "$model" "$detail"
		table+=$row$'\n'
	done < <(printf '%s\n' "${names[@]}" | sort -V)
}

header() {
	local signature="signature NOT checked" netbird="not configured" tailscale="not configured"
	[[ $FA_ASK_SIGNED != 1 ]] || signature="signature checked"
	if [[ $FA_ASK_NETBIRD == 1 ]]; then
		clean "$FA_ASK_NETBIRD_URL"
		netbird="joins on first boot (${cleaned:-NetBird cloud})"
	fi
	[[ $FA_ASK_TAILSCALE != 1 ]] || tailscale="joins on first boot"
	printf '\n=== Fedora Agentic installer ===\n\n'
	printf 'Image     : %s (%s)\n' "$FA_ASK_IMAGE" "$signature"
	printf 'Admin user: %s\n' "$FA_ASK_ADMIN"
	printf 'NetBird   : %s\n' "$netbird"
	printf 'Tailscale : %s\n\n' "$tailscale"
}

# The same rule as INSTALL_HOSTNAME in render-kickstart.sh. For a bad name it
# sets $host_error and returns 1.
check_host() {
	local label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
	if [[ -z $1 ]]; then
		host_error="Type a name. There is no default."
	elif ((${#1} > 64)); then
		host_error="Too long: 64 characters are the maximum."
	elif [[ ! $1 =~ ^[A-Za-z0-9.-]+$ ]]; then
		host_error="Use only letters, digits, '-' and '.'."
	elif [[ ! $1 =~ ^$label(\.$label)*$ ]]; then
		host_error="Each part between dots needs 1 to 63 characters, and no '-' at its start or end."
	else
		return 0
	fi
	return 1
}

# write_files HOST DISK: write the two files with mode 0600. After an error,
# neither file exists. Call it only with a checked name and a disk from the scan.
write_files() {
	local network=$out_dir/fa-network.ks disks=$out_dir/fa-disk.ks
	if (
		umask 077
		rm -f -- "$network" "$disks" "$network.new" "$disks.new" &&
			printf 'network --bootproto=dhcp --activate --hostname=%s\n' "$1" >"$network.new" &&
			printf 'ignoredisk --only-use=%s\n' "$2" >"$disks.new" &&
			mv -f -- "$network.new" "$network" &&
			mv -f -- "$disks.new" "$disks"
	); then
		return 0
	fi
	rm -f -- "$network" "$disks" "$network.new" "$disks.new"
	return 1
}

ask_hostname() {
	while :; do
		ask 'Hostname: ' hostname
		host=$answer
		if check_host "$host"; then
			return 0
		fi
		echo "$host_error"
	done
}

ask_disk() {
	scan_disks
	printf '\nDisks:\n%s' "$rows"
	if ((${#choices[@]} == 0)); then
		printf '\nERROR: no disk can be used. Nothing is erased.\n'
		echo "fa-ask: no usable disk" >&2
		if ((! test_mode)); then
			printf 'Press Enter to stop the installation.\n'
			until read -r _; do sleep 1; done
		fi
		exit 1
	fi
	while :; do
		ask 'Number of the disk to install on: ' disk
		# Check the text first: bash arithmetic can run code from a text.
		if [[ $answer =~ ^[1-9][0-9]{0,2}$ ]] && ((answer <= ${#choices[@]})); then
			disk=${choices[answer - 1]}
			return 0
		fi
		printf 'Type a number from the list (1 to %s).\n' "${#choices[@]}"
	done
}

# Set confirmed=1 for "erase", or confirmed=0 for "back".
ask_confirm() {
	printf '\nHostname : %s\n' "$host"
	printf 'Disk     : /dev/%s, %s GiB%s\n\n' "$disk" "${size_of[$disk]}" "${model_of[$disk]:+, ${model_of[$disk]}}"
	printf '*** ALL DATA ON %s WILL BE ERASED. Other disks are not changed. ***\n' "$disk"
	while :; do
		ask 'Type "erase" to start, or "back" to change your answers: ' confirm
		case $answer in
			erase)
				confirmed=1
				return 0
				;;
			back)
				confirmed=0
				return 0
				;;
		esac
	done
}

# fail REASON: the last line of a command that cannot continue.
fail() {
	printf '%s\n' "$1"
	exit 1
}

usage() {
	echo "usage: ask.sh [disks | check-host NAME | write HOST DISK]" >&2
	exit 2
}

# The "write" command. The disks can differ from the list that the user saw.
write_answers() {
	local host=$1 disk=$2 name
	# An error must not leave the files of an earlier call.
	rm -f -- "$out_dir/fa-network.ks" "$out_dir/fa-disk.ks" || fail "cannot remove the old answer files"
	check_host "$host" || fail "$host_error"
	scan_disks || fail "cannot read the disks"
	# Compare as text. The argument is never a pattern, an index or a number.
	for name in "${choices[@]}"; do
		if [[ $name == "$disk" ]]; then
			write_files "$host" "$name" || fail "cannot write the answer files"
			mark "done disk=$name"
			return 0
		fi
	done
	for name in "${!reason_of[@]}"; do
		[[ $name != "$disk" ]] || fail "$name cannot be used: ${reason_of[$name]}"
	done
	fail "the selected disk is not there"
}

if (($#)); then
	case $1 in
		disks)
			(($# == 1)) || usage
			scan_disks || fail "cannot read the disks"
			printf '%s' "$table"
			;;
		check-host)
			(($# == 2)) || usage
			check_host "$2" || fail "$host_error"
			;;
		write)
			(($# == 3)) || usage
			write_answers "$2" "$3"
			;;
		*) usage ;;
	esac
	exit 0
fi

exec <"$tty_in" >"$tty_out"
if ((! test_mode)); then
	trap 'to_vt 1' EXIT
	to_vt 8
fi

host="" disk="" answer="" confirmed=0
while ((! confirmed)); do
	header
	ask_hostname
	ask_disk
	ask_confirm
done

write_files "$host" "$disk" || exit 1
printf '\nThe installation starts on %s.\n' "$disk"
mark "done disk=$disk"
echo "fa-ask: hostname=$host disk=$disk" >&2
