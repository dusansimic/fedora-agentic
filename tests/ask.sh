#!/usr/bin/env bash
# Test kickstart/ask.sh with saved "lsblk -P" lines. No root, no network, no terminal.
# shellcheck disable=SC2015,SC2016 # ok and bad always succeed; some strings are literal on purpose
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
export LC_ALL=C
script=kickstart/ask.sh
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
case_dir="$work/case"

fails=0
ok() { echo "ok   $1"; }
bad() {
	echo "FAIL $1" >&2
	fails=$((fails + 1))
}

gib=$((1024 * 1024 * 1024))
min=$((48 * gib))

# Fixtures. The columns are the ones ask.sh asks lsblk for.
line() { # KNAME PKNAME TYPE RM RO TRAN ROTA SIZE FSTYPE LABEL MODEL
	printf 'KNAME="%s" PKNAME="%s" TYPE="%s" RM="%s" RO="%s" TRAN="%s" ROTA="%s" SIZE="%s" FSTYPE="%s" LABEL="%s" MODEL="%s"\n' "$@" >>"$work/lsblk"
}
disk() { # NAME TRAN ROTA GIB [MODEL] [RM] [RO] [FSTYPE] [LABEL]
	line "$1" "" disk "${6:-0}" "${7:-0}" "$2" "$3" "$(($4 * gib))" "${8:-}" "${9:-}" "${5:-}"
}
part() { # DISK NAME [FSTYPE] [LABEL]
	line "$2" "$1" part 0 0 "" 0 "$gib" "${3:-}" "${4:-}" ""
}
new_disks() { : >"$work/lsblk"; }
# The disks of the mock-up in the plan.
usual_disks() {
	new_disks
	disk nvme0n1 nvme 0 931 'Samsung SSD 980'
	disk sda sata 1 3726 'WDC WD40EFRX'
	part sda sda1 ext4 backup
	disk sdb usb 0 29 'USB Flash' 1
}

# Values that the renderer sets.
values=(FA_ASK_IMAGE=ghcr.io/dusansimic/fedora-agentic:stable FA_ASK_SIGNED=1 FA_ASK_ADMIN=alice
	"FA_ASK_MIN_BYTES=$min" FA_ASK_NETBIRD=0 FA_ASK_NETBIRD_URL= FA_ASK_TAILSCALE=0)
extra=()

# answer LINE...: run the screen with these answers, then end of input.
# Sets $rc, $screen and $marks.
answer() {
	rm -rf -- "$case_dir"
	mkdir -p "$case_dir/out"
	: >"$case_dir/in"
	(($# == 0)) || printf '%s\n' "$@" >"$case_dir/in"
	rc=0
	# "extra" comes last, so that a case can replace any value.
	env -i PATH="$PATH" "${values[@]}" \
		FA_ASK_TTY_IN="$case_dir/in" FA_ASK_TTY_OUT="$case_dir/screen" \
		FA_ASK_LSBLK_CMD="cat $(printf '%q' "$work/lsblk")" \
		FA_ASK_OUT_DIR="$case_dir/out" FA_ASK_KMSG="$case_dir/kmsg" "${extra[@]}" \
		timeout 20 bash "$script" >"$case_dir/stdout" 2>"$case_dir/stderr" </dev/null || rc=$?
	screen="$(<"$case_dir/screen")"
	marks=""
	[[ ! -e "$case_dir/kmsg" ]] || marks="$(<"$case_dir/kmsg")"
}

# installed NAME HOST DISK: the two files have exactly the expected lines.
installed() {
	if ((rc == 0)) &&
		cmp -s "$case_dir/out/fa-network.ks" <(printf 'network --bootproto=dhcp --activate --hostname=%s\n' "$2") &&
		cmp -s "$case_dir/out/fa-disk.ks" <(printf 'ignoredisk --only-use=%s\n' "$3"); then
		ok "$1"
	else
		bad "$1: rc=$rc $(tail -n 3 "$case_dir/stderr")"
	fi
}
# aborted NAME: a failure, and no output file.
aborted() {
	if ((rc != 0 && rc != 124)) && [[ -z "$(ls -A "$case_dir/out")" ]] && [[ "$marks" != *"fa-ask: done"* ]]; then
		ok "$1"
	else
		bad "$1: rc=$rc files=$(ls -A "$case_dir/out")"
	fi
}
# count TEXT: how often TEXT is on the screen.
count() { { grep -oF -- "$1" "$case_dir/screen" || true; } | wc -l; }
has() { [[ "$screen" == *"$2"* ]] && ok "$1" || bad "$1: missing '$2'"; }
has_not() { [[ "$screen" != *"$2"* ]] && ok "$1" || bad "$1: found '$2'"; }
row() { grep -qE -- "$2" "$case_dir/screen" && ok "$1" || bad "$1: no row like '$2'"; }

p_host='Hostname: '
p_disk='Number of the disk to install on: '
p_confirm='Type "erase" to start, or "back" to change your answers: '

# --- The normal way
usual_disks
answer agent1 1 erase
installed "hostname, disk, erase" agent1 nvme0n1
[[ "$(stat -c %a "$case_dir/out/fa-network.ks") $(stat -c %a "$case_dir/out/fa-disk.ks")" == "600 600" ]] && ok "output files are 0600" || bad "output files are 0600"
[[ "$marks" == $'fa-ask: hostname\nfa-ask: disk\nfa-ask: confirm\nfa-ask: done disk=nvme0n1' ]] && ok "markers in order" || bad "markers in order: $marks"
has "header: image" 'Image     : ghcr.io/dusansimic/fedora-agentic:stable (signature checked)'
has "header: admin" 'Admin user: alice'
has "header: NetBird off" 'NetBird   : not configured'
has "header: Tailscale off" 'Tailscale : not configured'
row "NVMe row" '^  1\) +nvme0n1 +931 GiB +NVMe SSD +Samsung SSD 980 +empty$'
row "HDD row" '^  2\) +sda +3726 GiB +SATA HDD +WDC WD40EFRX +1 partition: ext4 "backup"$'
row "USB row has no number" '^  -\) +sdb +29 GiB +USB +cannot be used: USB disk$'
has "confirmation: disk" 'Disk     : /dev/nvme0n1, 931 GiB, Samsung SSD 980'
has "confirmation: warning" '*** ALL DATA ON nvme0n1 WILL BE ERASED. Other disks are not changed. ***'
[[ ! -s "$case_dir/stdout" ]] && ok "all screen text goes to the terminal" || bad "all screen text goes to the terminal"

# --- Host name
usual_disks
answer "" agent1 1 erase
installed "empty hostname asks again" agent1 nvme0n1
[[ "$(count "$p_host")" == 2 ]] && ok "two hostname questions" || bad "two hostname questions"
has "empty hostname: reason" 'There is no default.'

long64="$(printf 'a%.0s' {1..63}).b"
long64="${long64:0:64}"
label63="$(printf 'a%.0s' {1..63})"
answer -bad 'a b' a_b a..b a. "$label63.a" "$label63"a agent1 1 erase
installed "bad hostnames ask again" agent1 nvme0n1
[[ "$(count "$p_host")" == 8 ]] && ok "each bad hostname was refused" || bad "each bad hostname was refused: $(count "$p_host")"
has "hostname reason: characters" "Use only letters, digits, '-' and '.'."
has "hostname reason: parts" 'Each part between dots'
has "hostname reason: length" 'Too long: 64 characters are the maximum.'

# The same rule as INSTALL_HOSTNAME in the renderer.
ssh-keygen -q -t ed25519 -N '' -C 'test key' -f "$work/key"
names=(a A1 agent-1 agent1.example.org 1.2 "$label63" "${label63}a" "$long64" "${long64}c" "$label63.a"
	-a a- a.-b a-.b .a a. a..b a_b 'a b' 'a/b' 'a;b' 'a*' $'a\tb')
for name in "${names[@]}"; do
	if env -i PATH="$PATH" HOME="$HOME" SIGNED=0 DISK=sda SSH_KEYS="$(<"$work/key.pub")" \
		INSTALL_HOSTNAME="$name" OUT_DIR="$work/render" scripts/render-kickstart.sh >/dev/null 2>&1; then
		want=0
	else
		want=1
	fi
	answer "$name" 1 erase
	got=1
	((rc)) || got=0
	[[ "$got" == "$want" ]] && ok "hostname rule equals the renderer: ${name@Q}" || bad "hostname rule differs from the renderer: ${name@Q}"
done

# --- Disk number
new_disks
disk vda "" 1 60
answer agent1 "" 1 erase
installed "one disk only: empty answer asks again" agent1 vda
[[ "$(count "$p_disk")" == 2 ]] && ok "two disk questions" || bad "two disk questions"
answer agent1 ""
aborted "one disk only: it is never selected by itself"

usual_disks
answer agent1 "" 0 3 01 1x 'a[0]' 'x[$(touch '"$work"'/pwned)]' 99999999999999999999 -1 sda '1 2' 1+0 2 erase
installed "bad numbers ask again" agent1 sda
[[ "$(count "$p_disk")" == 13 ]] && ok "each bad number was refused" || bad "each bad number was refused: $(count "$p_disk")"
has "bad number: reason" 'Type a number from the list (1 to 2).'
[[ ! -e "$work/pwned" ]] && ok "an answer cannot run a command" || bad "an answer cannot run a command"

# --- Disks that cannot be used
new_disks
disk sda sata 0 500 'Read Only' 0 1
disk sdb sata 0 500 'Removable' 1
disk sdc usb 0 500 'Big USB'
disk sdd sata 0 40 'Small'
disk zram0 "" 0 64 "" 0 0 swap zram0
disk loop0 "" 0 64
disk ram0 "" 0 64
disk mmcblk0 mmc 0 0 'Empty reader'
line sr0 "" rom 1 0 sata 1 "$((64 * gib))" iso9660 Fedora DVD
line dm-0 sda lvm 0 0 "" 0 "$((64 * gib))" ext4 root ""
disk sde sata 0 500 'Good'
answer agent1 2 1 erase
installed "only the good disk has a number" agent1 sde
row "read-only disk" '^  -\) +sda .*cannot be used: read-only disk$'
row "removable disk" '^  -\) +sdb .*cannot be used: removable disk$'
row "USB disk without the removable flag" '^  -\) +sdc .*cannot be used: USB disk$'
row "disk that is too small" '^  -\) +sdd +40 GiB .*cannot be used: too small \(needs 48 GiB\)$'
row "good disk" '^  1\) +sde '
for hidden in zram0 loop0 ram0 mmcblk0 sr0 dm-0; do
	has_not "$hidden is hidden" "$hidden"
done

new_disks
line vda "" disk 0 0 "" 1 "$min" "" "" ""
line vdb "" disk 0 0 "" 1 "$((min - 1))" "" "" ""
answer agent1 1 erase
installed "the minimum size is enough" agent1 vda
row "one byte less is too small" '^  -\) +vdb .*too small'

new_disks
line 'sd a' "" disk 0 0 sata 0 "$min" "" "" ""
line '../sda' "" disk 0 0 sata 0 "$min" "" "" ""
disk vda "" 1 60
answer agent1 1 erase
installed "a strange disk name never goes into the file" agent1 vda

# --- No disk
new_disks
disk sda usb 0 500 Stick
answer agent1 1 erase
aborted "no usable disk stops"
has "no usable disk: the list is shown" 'cannot be used: USB disk'
has "no usable disk: error" 'ERROR: no disk can be used.'
new_disks
answer agent1 1 erase
aborted "no disk at all stops"

usual_disks
extra=(FA_ASK_LSBLK_CMD=false)
answer agent1 1 erase
aborted "a failed lsblk stops"
extra=()

# --- back and erase
usual_disks
answer agent1 1 back agent2 2 erase
installed "back starts again from the hostname" agent2 sda
[[ "$(count "$p_host")" == 2 && "$(count "$p_disk")" == 2 ]] && ok "back asks both again" || bad "back asks both again"
answer agent1 1 back
aborted "back, then end of input"

answer agent1 1 yes ERASE "" y 'erase me' erase
installed "only the word erase starts" agent1 nvme0n1
[[ "$(count "$p_confirm")" == 6 && "$(count "$p_host")" == 1 ]] && ok "other words ask the confirmation again" || bad "other words ask the confirmation again"

# --- End of input
answer
aborted "end of input at the hostname"
answer agent1
aborted "end of input at the disk"
answer agent1 1
aborted "end of input at the confirmation"
answer agent1 1 yes
aborted "end of input after a wrong word"

# --- Types, contents and order
new_disks
disk sdb sata 0 100 SSD
disk sda sata 1 100 HDD
disk nvme10n1 nvme 0 100 N10
disk nvme2n1 nvme 0 100 N2
disk vda virtio 1 100
disk vdb "" 1 100
disk xvda "" 0 100
disk sdc sas 0 100 SAS 0 0 ext4 data
disk sdd sata 0 100 LVM 0 0 LVM2_member
part nvme2n1 nvme2n1p1 vfat
part nvme2n1 nvme2n1p2 ext4 backup
part nvme2n1 nvme2n1p3
part nvme10n1 nvme10n1p1
part nvme10n1 nvme10n1p2
answer agent1 1 erase
installed "natural order of the names" agent1 nvme2n1
order="$(awk '$1 ~ /\)$/ {print $2}' "$case_dir/screen" | tr '\n' ' ')"
[[ "$order" == "nvme2n1 nvme10n1 sda sdb sdc sdd vda vdb xvda " ]] && ok "list order" || bad "list order: $order"
row "partitions with file systems" 'nvme2n1 .* 3 partitions: vfat, ext4 "backup"$'
row "partitions without file system" 'nvme10n1 .* 2 partitions$'
row "SATA SSD" 'sdb +100 GiB +SATA SSD .* empty$'
row "SATA HDD" 'sda +100 GiB +SATA HDD '
row "virtio with a transport" 'vda +100 GiB +virtio '
row "virtio without a transport" 'vdb +100 GiB +virtio '
row "other type" 'xvda +100 GiB +other '
row "whole disk file system" 'sdc +100 GiB +other +SAS +whole disk: ext4 "data"$'
row "LVM member" 'sdd .* whole disk: LVM2_member$'

# --- Text from unknown disks
esc=$'\x1b'
new_disks
# lsblk writes unsafe bytes as \xNN. A raw byte must be removed too.
disk sda sata 0 100 'E\x1b[2J\x22Disk\x22\x5cn $(id) %s'
part sda sda1 ext4 'a\x22b\x0a\x9b'
disk sdb sata 0 100 "Raw${esc}]0;x"$'\x07'"model"
part sdb sdb1 ext4 "l${esc}[31m"
disk sdc sata 0 100 '  Padded model   '
answer agent1 1 erase
installed "strange model and label" agent1 sda
has "quotes, backslash and dollar stay text" 'E?[2J"Disk"\n $(id) %s'
has "label with a quote" '"a"b??"'
has_not "no escape byte on the screen" "$esc"
has_not "no bell byte on the screen" $'\x07'
row "model spaces are removed" 'SATA SSD  Padded model +empty$'

# --- Header values
usual_disks
extra=(FA_ASK_SIGNED=0 FA_ASK_NETBIRD=1 "FA_ASK_NETBIRD_URL=https://nb.example${esc}[2J"$'\n'"/x" FA_ASK_TAILSCALE=1)
answer agent1 1 erase
installed "header values" agent1 nvme0n1
has "unsigned image" '(signature NOT checked)'
has "NetBird URL without control characters" 'NetBird   : joins on first boot (https://nb.example?[2J?/x)'
has "Tailscale on" 'Tailscale : joins on first boot'
has_not "URL has no escape byte" "$esc"
extra=(FA_ASK_NETBIRD=1)
answer agent1 1 erase
has "NetBird cloud without a URL" 'NetBird   : joins on first boot (NetBird cloud)'
extra=()

# --- The commands for the window: disks, check-host, write

# command_ ARG...: run a command of ask.sh. Sets $rc and $marks. stdout goes to
# $case_dir/stdout. The terminal does not exist, so a command cannot open it.
command_() {
	rm -rf -- "$case_dir/stdout" "$case_dir/stderr" "$case_dir/kmsg" "$case_dir/screen"
	mkdir -p "$case_dir/out"
	rc=0
	env -i PATH="$PATH" "${values[@]}" \
		FA_ASK_TTY_IN="$case_dir/none/in" FA_ASK_TTY_OUT="$case_dir/screen" \
		FA_ASK_LSBLK_CMD="cat $(printf '%q' "$work/lsblk")" \
		FA_ASK_OUT_DIR="$case_dir/out" FA_ASK_KMSG="$case_dir/kmsg" "${extra[@]}" \
		timeout 20 bash "$script" "$@" >"$case_dir/stdout" 2>"$case_dir/stderr" </dev/null || rc=$?
	marks=""
	[[ ! -e "$case_dir/kmsg" ]] || marks="$(<"$case_dir/kmsg")"
}
fresh() { rm -rf -- "$case_dir"; }
# one_reason: stdout is exactly one line of printable ASCII.
one_reason() {
	[[ "$(wc -l <"$case_dir/stdout")" == 1 && -n "$(<"$case_dir/stdout")" ]] &&
		! grep -q '[^ -~]' "$case_dir/stdout"
}
# refused NAME REASON: exit 1, the reason, no file, no marker.
refused() {
	if ((rc == 1)) && one_reason && [[ "$(<"$case_dir/stdout")" == *"$2"* && -z "$(ls -A "$case_dir/out")" && -z "$marks" ]]; then
		ok "$1"
	else
		bad "$1: rc=$rc out=$(<"$case_dir/stdout") files=$(ls -A "$case_dir/out") marks=$marks"
	fi
}
# disks_are NAME LINE...: "disks" prints exactly these lines.
disks_are() {
	local name="$1"
	shift
	command_ disks
	: >"$work/expected"
	(($# == 0)) || printf '%s\n' "$@" >"$work/expected"
	if ((rc == 0)) && cmp -s "$case_dir/stdout" "$work/expected"; then
		ok "$name"
	else
		bad "$name: rc=$rc $(cat -A "$case_dir/stdout")"
	fi
}
# row_of FIELD...: a line of "disks".
row_of() {
	local IFS=$'\t'
	printf '%s' "$*"
}

fresh
usual_disks
disks_are "disks: the usual disks" \
	"$(row_of nvme0n1 1 931 'NVMe SSD' 'Samsung SSD 980' empty)" \
	"$(row_of sda 1 3726 'SATA HDD' 'WDC WD40EFRX' '1 partition: ext4 "backup"')" \
	"$(row_of sdb 0 29 USB 'USB Flash' 'cannot be used: USB disk')"
[[ -z "$marks" && ! -e "$case_dir/screen" && -z "$(ls -A "$case_dir/out")" ]] && ok "disks: no marker, no screen, no file" || bad "disks: side effects"

new_disks
disks_are "disks: no disk, no output"

new_disks
disk sdb sata 0 100 SSD
disk sda sata 1 100 HDD
disk nvme10n1 nvme 0 100 N10
disk nvme2n1 nvme 0 100 N2
disk vda virtio 1 100
disk vdb "" 1 100
disk xvda "" 0 100
disk sdc sas 0 100 SAS 0 0 ext4 data
part nvme2n1 nvme2n1p1 vfat
part nvme2n1 nvme2n1p2 ext4 backup
part nvme10n1 nvme10n1p1
disks_are "disks: all types, contents and natural order" \
	"$(row_of nvme2n1 1 100 'NVMe SSD' N2 '2 partitions: vfat, ext4 "backup"')" \
	"$(row_of nvme10n1 1 100 'NVMe SSD' N10 '1 partition')" \
	"$(row_of sda 1 100 'SATA HDD' HDD empty)" \
	"$(row_of sdb 1 100 'SATA SSD' SSD empty)" \
	"$(row_of sdc 1 100 other SAS 'whole disk: ext4 "data"')" \
	"$(row_of vda 1 100 virtio '' empty)" \
	"$(row_of vdb 1 100 virtio '' empty)" \
	"$(row_of xvda 1 100 other '' empty)"

unusable_disks() {
	new_disks
	disk sda sata 0 500 'Read Only' 0 1
	disk sdb sata 0 500 'Removable' 1
	disk sdc usb 0 500 'Big USB'
	disk sdd sata 0 40 'Small'
	disk zram0 "" 0 64 "" 0 0 swap zram0
	disk loop0 "" 0 64
	disk mmcblk0 mmc 0 0 'Empty reader'
	line sr0 "" rom 1 0 sata 1 "$((64 * gib))" iso9660 Fedora DVD
	line 'sd a' "" disk 0 0 sata 0 "$min" "" "" ""
	disk sde sata 0 500 'Good'
}
unusable_disks
disks_are "disks: each unusable reason" \
	"$(row_of sda 0 500 'SATA SSD' 'Read Only' 'cannot be used: read-only disk')" \
	"$(row_of sdb 0 500 'SATA SSD' Removable 'cannot be used: removable disk')" \
	"$(row_of sdc 0 500 USB 'Big USB' 'cannot be used: USB disk')" \
	"$(row_of sdd 0 40 'SATA SSD' Small 'cannot be used: too small (needs 48 GiB)')" \
	"$(row_of sde 1 500 'SATA SSD' Good empty)"

new_disks
disk sda sata 0 100 'E\x1b[2J\x09<b>&amp;'
part sda sda1 ext4 'a\x09b\x0a<i>'
disk sdb sata 0 100 "Raw${esc}]0;x"$'\x07\t'"model"
part sdb sdb1 ext4 $'l\t'"${esc}[31m"
disks_are "disks: hostile labels lose tabs and escapes, markup stays text" \
	"$(row_of sda 1 100 'SATA SSD' 'E?[2J?<b>&amp;' '1 partition: ext4 "a?b?<i>"')" \
	"$(row_of sdb 1 100 'SATA SSD' 'Raw?]0;x??model' '1 partition: ext4 "l??[31m"')"

usual_disks
extra=(FA_ASK_LSBLK_CMD=false)
command_ disks
((rc == 1)) && one_reason && ok "disks: a failed lsblk gives a reason" || bad "disks: failed lsblk rc=$rc"
extra=()

# check-host: the same rules and reasons as on the text screen.
fresh
for name in a A1 agent-1 agent1.example.org 1.2 "$label63" "${label63:0:62}.b"; do
	command_ check-host "$name"
	((rc == 0)) && [[ ! -s "$case_dir/stdout" ]] && ok "check-host accepts ${name@Q}" || bad "check-host accepts ${name@Q}: rc=$rc"
done
bad_host() { # NAME REASON
	command_ check-host "$1"
	((rc == 1)) && one_reason && [[ "$(<"$case_dir/stdout")" == *"$2"* && -z "$marks" ]] &&
		ok "check-host refuses ${1@Q}" || bad "check-host refuses ${1@Q}: rc=$rc $(<"$case_dir/stdout")"
}
bad_host "" 'There is no default.'
bad_host "${long64}c" 'Too long: 64 characters are the maximum.'
for name in a_b 'a b' 'a/b' '../x' 'vda;reboot' 'a[$(id)]' 'x[$(touch '"$work"'/pwned)]' '$(id)' '*' $'a\tb' \
	$'a\nb' $'agent1\n' $'agent1\nreboot' $'a\x1b[2J'; do
	bad_host "$name" "Use only letters, digits, '-' and '.'."
done
for name in "${label63}a" -a a- a.-b .a a. a..b; do
	bad_host "$name" 'Each part between dots'
done
[[ ! -e "$work/pwned" && ! -e "$case_dir/screen" ]] && ok "check-host runs nothing and opens no screen" || bad "check-host side effects"

# write: success
fresh
new_disks
disk vda "" 1 60
disk vdc "" 1 60
mkdir -p "$case_dir/out"
echo old >"$case_dir/out/fa-network.ks"
echo old >"$case_dir/out/fa-disk.ks"
chmod 644 "$case_dir/out/"*
command_ write iso-vm-7 vdc
installed "write: the two files" iso-vm-7 vdc
[[ "$(stat -c %a "$case_dir/out/fa-network.ks") $(stat -c %a "$case_dir/out/fa-disk.ks")" == "600 600" ]] && ok "write: files are 0600" || bad "write: files are 0600"
[[ "$(find "$case_dir/out" -mindepth 1 | wc -l)" == 2 ]] && ok "write: no other file" || bad "write: $(ls -A "$case_dir/out")"
[[ "$marks" == 'fa-ask: done disk=vdc' && ! -s "$case_dir/stdout" && ! -e "$case_dir/screen" ]] && ok "write: only the done marker" || bad "write: marks=$marks"

# write: each refusal also removes the files of an earlier call.
stale() {
	fresh
	mkdir -p "$case_dir/out"
	echo old >"$case_dir/out/fa-network.ks"
	echo old >"$case_dir/out/fa-disk.ks"
}
refuse_write() { # NAME HOST DISK REASON
	stale
	command_ write "$2" "$3"
	refused "$1" "$4"
}
usual_disks
refuse_write "write: empty host name" "" sda 'There is no default.'
refuse_write "write: host name with a newline" $'agent1\nreboot' sda 'Use only letters'
refuse_write "write: host name with a command" 'a[$(id)]' sda 'Use only letters'
refuse_write "write: USB disk" agent1 sdb 'sdb cannot be used: USB disk'
for name in "" 'vda;reboot' '../x' 'a[$(id)]' 'x[$(touch '"$work"'/pwned)]' $'sda\n' $'sda\nreboot' $'nvme0n1 sda' \
	'*' 'sd?' '/dev/sda' 1 0 -1 '@' 'sda1' SDA; do
	refuse_write "write: hostile disk ${name@Q}" agent1 "$name" 'the selected disk is not there'
done
[[ ! -e "$work/pwned" ]] && ok "write: an argument cannot run a command" || bad "write: an argument ran a command"

unusable_disks
refuse_write "write: read-only disk" agent1 sda 'read-only disk'
refuse_write "write: removable disk" agent1 sdb 'removable disk'
refuse_write "write: too small disk" agent1 sdd 'too small (needs 48 GiB)'
refuse_write "write: hidden zram" agent1 zram0 'not there'
refuse_write "write: hidden empty reader" agent1 mmcblk0 'not there'
refuse_write "write: name with a space" agent1 'sd a' 'not there'

# The disk vanishes between the list and the write, or changes.
usual_disks
command_ disks
grep -q '^sda'$'\t''1' "$case_dir/stdout" && ok "the disk is in the list" || bad "the disk is in the list"
new_disks
disk nvme0n1 nvme 0 931
refuse_write "write: the disk vanished" agent1 sda 'the selected disk is not there'
new_disks
disk sda usb 0 931
refuse_write "write: the disk is not usable any more" agent1 sda 'sda cannot be used: USB disk'
new_disks
refuse_write "write: no disk at all" agent1 sda 'the selected disk is not there'

usual_disks
extra=(FA_ASK_LSBLK_CMD=false)
refuse_write "write: a failed lsblk" agent1 sda 'cannot read the disks'

# write: the files cannot be written.
extra=(FA_ASK_OUT_DIR="$work/lsblk")
fresh
command_ write agent1 sda
((rc == 1)) && one_reason && [[ -z "$marks" ]] && ok "write: the output directory is a file" || bad "write: out is a file rc=$rc"
extra=(FA_ASK_OUT_DIR="$case_dir/none")
command_ write agent1 sda
((rc == 1)) && one_reason && [[ -z "$marks" && ! -e "$case_dir/none" ]] && ok "write: no output directory" || bad "write: no out dir rc=$rc"
answer agent1 1 erase
aborted "text screen: a failed write stops"
extra=()
if ((EUID)); then
	fresh
	mkdir -p "$case_dir/out"
	chmod 500 "$case_dir/out"
	command_ write agent1 sda
	chmod 700 "$case_dir/out"
	refused "write: unwritable output directory" 'cannot write the answer files'
fi
fresh
mkdir -p "$case_dir/out/fa-disk.ks"
command_ write agent1 sda
((rc == 1)) && one_reason && [[ ! -e "$case_dir/out/fa-network.ks" && -z "$marks" ]] &&
	ok "write: the second path is a directory" || bad "write: second path is a directory rc=$rc"
# The second move fails after the first file is in place.
mkdir -p "$work/badmv"
printf '#!/bin/sh\ncase "$*" in *fa-disk.ks) exit 1 ;; esac\nexec %q "$@"\n' "$(command -v mv)" >"$work/badmv/mv"
chmod +x "$work/badmv/mv"
extra=(PATH="$work/badmv:$PATH")
refuse_write "write: the second file fails, neither file stays" agent1 sda 'cannot write the answer files'
extra=()

# Wrong use: exit 2, and nothing happens.
usual_disks
wrong() {
	fresh
	command_ "$@"
	((rc == 2)) && [[ ! -s "$case_dir/stdout" && -z "$(ls -A "$case_dir/out")" && -z "$marks" ]] &&
		ok "exit 2: ${*@Q}" || bad "exit 2: ${*@Q} rc=$rc"
}
wrong ""
wrong list
wrong --help
wrong disks x
wrong check-host
wrong check-host a b
wrong write
wrong write agent1
wrong write agent1 sda x

# --- The real terminal. A copy of the script uses files as /dev/tty8, and a false chvt.
mkdir -p "$work/bin"
printf '#!/bin/sh\necho "$1" >>"%s/chvt.log"\n' "$work" >"$work/bin/chvt"
printf '#!/bin/sh\necho "udevadm $*" >>"%s/tools.log"\n' "$work" >"$work/bin/udevadm"
printf '#!/bin/sh\necho "lsblk $*" >>"%s/tools.log"\ncat "%s/lsblk"\n' "$work" "$work" >"$work/bin/lsblk"
chmod +x "$work/bin/"*
sed -e "s|FA_ASK_TTY_IN:-/dev/tty8|FA_ASK_TTY_IN_UNUSED:-$case_dir/in|" \
	-e "s|FA_ASK_TTY_OUT:-/dev/tty8|FA_ASK_TTY_OUT_UNUSED:-$case_dir/screen|" "$script" >"$work/real.sh"
[[ "$(grep -c "_UNUSED:-$case_dir/" "$work/real.sh")" == 2 ]] || {
	echo "FAIL cannot replace /dev/tty8 in the copy" >&2
	exit 1
}
real() { # SECONDS LINE...
	local limit="$1"
	shift
	rm -rf -- "$case_dir" "$work/chvt.log" "$work/tools.log"
	mkdir -p "$case_dir/out"
	printf '%s\n' "$@" >"$case_dir/in"
	rc=0
	env -i PATH="$work/bin:$PATH" "${values[@]}" FA_ASK_OUT_DIR="$case_dir/out" FA_ASK_KMSG="$case_dir/kmsg" \
		timeout "$limit" bash "$work/real.sh" >/dev/null 2>"$case_dir/stderr" </dev/null || rc=$?
	screen="$(<"$case_dir/screen")"
	marks="$(<"$case_dir/kmsg")"
}

usual_disks
real 20 agent1 1 erase
installed "real terminal" agent1 nvme0n1
[[ "$(tr '\n' ' ' <"$work/chvt.log")" == "8 1 " ]] && ok "shows VT 8, then VT 1" || bad "VT switches"
[[ "$(head -n 1 "$work/tools.log")" == "udevadm settle" && "$(sed -n 2p "$work/tools.log")" == "lsblk -b -P -o KNAME,PKNAME,TYPE,RM,RO,TRAN,ROTA,SIZE,FSTYPE,LABEL,MODEL" ]] &&
	ok "waits for udev, then reads the disks" || bad "udevadm and lsblk calls"

real 2 agent1 1
[[ $rc == 124 && -z "$(ls -A "$case_dir/out")" && "$(count "$p_confirm")" -ge 2 ]] &&
	ok "real terminal: end of input asks again and never continues" || bad "real terminal: end of input (rc=$rc)"

new_disks
real 2 agent1
[[ $rc == 124 && -z "$(ls -A "$case_dir/out")" ]] && ok "no disk: waits for Enter" || bad "no disk: waits for Enter (rc=$rc)"
real 20 agent1 ""
aborted "no disk: stops after Enter"
[[ "$(tr '\n' ' ' <"$work/chvt.log")" == "8 1 " ]] && ok "no disk: back to VT 1" || bad "no disk: back to VT 1"

# The commands never switch the VT and never open the terminal.
usual_disks
for args in disks 'check-host agent1' 'write agent1 sda'; do
	rm -rf -- "$case_dir" "$work/chvt.log"
	mkdir -p "$case_dir/out"
	rc=0
	# shellcheck disable=SC2086 # the words of $args are the arguments
	env -i PATH="$work/bin:$PATH" "${values[@]}" FA_ASK_OUT_DIR="$case_dir/out" FA_ASK_KMSG="$case_dir/kmsg" \
		timeout 20 bash "$work/real.sh" $args >/dev/null 2>"$case_dir/stderr" </dev/null || rc=$?
	((rc == 0)) && [[ ! -e "$work/chvt.log" && ! -e "$case_dir/screen" ]] &&
		ok "no VT switch and no terminal: $args" || bad "VT or terminal: $args (rc=$rc)"
done

if ((fails)); then
	echo "$fails test(s) failed" >&2
	exit 1
fi
echo "all install screen tests passed"
