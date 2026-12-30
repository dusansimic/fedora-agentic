#!/usr/bin/env bash
# Open the graphical install screen (gui.py). If it cannot work, open the text
# screen (ask.sh). The rendered %pre script runs this file with exec, so its exit
# code is the exit code of %pre.
#
# Test overrides. The rendered script unsets them:
#   FA_ASK_CMDLINE      file with the kernel arguments, instead of /proc/cmdline
#   FA_ASK_OUT_DIR      directory for the answer files and the log, instead of /tmp
#   FA_ASK_SOCKET_WAIT  seconds to wait for the display (30)
#   FA_ASK_READY_WAIT   seconds to wait for the window (30)
#   FA_ASK_KILL_WAIT    seconds from SIGTERM to SIGKILL (5)
# No "set -e": each failure must reach the text screen at the end of this file.
set -uo pipefail

dir=$(dirname "${BASH_SOURCE[0]}")
out_dir=${FA_ASK_OUT_DIR:-/tmp}
log=$out_dir/fa-gui.log
socket_wait=${FA_ASK_SOCKET_WAIT:-30}
ready_wait=${FA_ASK_READY_WAIT:-30}
kill_wait=${FA_ASK_KILL_WAIT:-5}
runtime=/run/user/0
display="" gui=""

note() {
	echo "launch.sh: $1" >&2
	{ echo "launch.sh: $1" >>"$log"; } 2>/dev/null
}

# A process that ended, but that has no "wait" yet, is a zombie. It does not run.
running() {
	local stat=""
	{ read -r -d '' stat <"/proc/$1/stat"; } 2>/dev/null
	[[ -n $stat && ${stat##*) } != [ZX]* ]]
}

# wait_while SECONDS COMMAND...: wait while COMMAND succeeds. Fail after SECONDS.
wait_while() {
	local tries=$(($1 * 10))
	shift
	while "$@"; do
		((tries-- > 0)) || return 1
		sleep 0.1
	done
}

# limited SECONDS COMMAND...: stop COMMAND after SECONDS. The installer has no timeout.
limited() {
	local limit=$1 pid
	shift
	"$@" </dev/null >>"$log" 2>&1 &
	pid=$!
	if ! wait_while "$limit" running "$pid"; then
		note "no end after $limit s: $*"
		kill -KILL "$pid" 2>/dev/null
		return 1
	fi
	wait "$pid"
}

# The installer has no pkill.
kiosk_pids() {
	local proc name
	for proc in /proc/[0-9]*; do
		name=""
		{ read -r name <"$proc/comm"; } 2>/dev/null
		if [[ $name == gnome-kiosk ]] && running "${proc#/proc/}"; then
			echo "${proc#/proc/}"
		fi
	done
}

signal_kiosk() {
	local pid
	for pid in $(kiosk_pids); do
		kill -"$1" "$pid" 2>/dev/null
	done
}

display_runs() { running "$display" || [[ -n $(kiosk_pids) ]]; }

# If the display stays open, the install stops without a message.
stop_display() {
	[[ -n $display ]] || return 0
	# A signal to $display alone is not sufficient. The session ends after the kiosk.
	signal_kiosk TERM
	wait_while 1 running "$display" || kill "$display" 2>/dev/null
	if ! wait_while "$kill_wait" display_runs; then
		note "the display ignores SIGTERM"
		signal_kiosk KILL
		kill -KILL "$display" 2>/dev/null
		wait_while 2 display_runs
	fi
	running "$display" || wait "$display" 2>/dev/null
	display=""
}

stop_gui() {
	[[ -n $gui ]] || return 0
	if running "$gui"; then
		kill "$gui" 2>/dev/null
		wait_while "$kill_wait" running "$gui" || kill -KILL "$gui" 2>/dev/null
		wait_while 2 running "$gui"
	fi
	gui=""
}

no_socket() { [[ ! -S $runtime/fa-gui ]] && running "$display"; }

# These commands are tested in the Fedora 45 installer.
start_display() {
	limited "$socket_wait" systemctl start user@0.service || return 1
	export XDG_RUNTIME_DIR=$runtime DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus
	export XDG_DATA_DIRS=/usr/share/anaconda/window-manager:/usr/share
	export XDG_CONFIG_DIRS=/usr/share/anaconda XDG_SESSION_TYPE=wayland
	rm -f "$runtime/fa-gui" "$runtime/fa-gui.lock"
	/usr/libexec/anaconda/run-in-new-session --user root --service anaconda \
		--session-type wayland --session-class user --vt 6 \
		gnome-kiosk --wayland --wayland-display fa-gui </dev/null >>"$log" 2>&1 &
	display=$!
	wait_while "$socket_wait" no_socket
	[[ -S $runtime/fa-gui ]] && running "$display"
}

not_ready() { [[ ! -e $dir/ready ]] && running "$gui"; }

# The exit code is the one of gui.py, or 1.
run_gui() {
	rm -f "$dir/ready" || return 1
	WAYLAND_DISPLAY=fa-gui GDK_BACKEND=wayland python3 "$dir/gui.py" </dev/null >>"$log" 2>&1 &
	gui=$!
	wait_while "$ready_wait" not_ready
	if [[ ! -e $dir/ready ]] && running "$gui"; then
		note "the window did not open in $ready_wait s"
		stop_gui
		return 1
	fi
	# No time limit from here, because a person types. A window without a display is lost.
	while running "$gui"; do
		if ! running "$display"; then
			note "the display stopped"
			if ! wait_while "$kill_wait" running "$gui"; then
				stop_gui
				return 1
			fi
			break
		fi
		sleep 0.2
	done
	wait "$gui"
}

graphical() {
	if ! start_display; then
		note "no display"
		return 1
	fi
	if ! run_gui; then
		note "the window failed"
		return 1
	fi
	if [[ ! -e $out_dir/fa-network.ks || ! -e $out_dir/fa-disk.ks ]]; then
		note "the window ended without the answer files"
		return 1
	fi
}

cleanup() {
	stop_gui
	stop_display
}
trap cleanup EXIT

rm -f "$out_dir/fa-network.ks" "$out_dir/fa-disk.ks"
cmdline=""
{ read -r cmdline <"${FA_ASK_CMDLINE:-/proc/cmdline}"; } 2>/dev/null
if [[ " $cmdline " == *" fa.text "* ]]; then
	note "fa.text: text screen"
else
	answered=0
	graphical && answered=1
	cleanup
	limited 10 chvt 1
	((answered)) && exit 0
fi

# The text screen. No answer of the window stays.
trap - EXIT
rm -f "$out_dir/fa-network.ks" "$out_dir/fa-disk.ks"
exec bash "$dir/ask.sh"
