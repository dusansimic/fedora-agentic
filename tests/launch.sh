#!/usr/bin/env bash
# Test kickstart/launch.sh with fake tools: display, window and text screen.
# It writes files in system directories, so it runs only in the container of
# tests/gui.sh.
# shellcheck disable=SC2015,SC2016 # ok and bad always succeed; "prepare" runs later
set -euo pipefail

[[ ${FA_GUI_TEST:-} == 1 && -e /run/.containerenv && $(id -u) == 0 ]] || {
	echo "tests/launch.sh: run it with tests/gui.sh (it needs the test container)" >&2
	exit 2
}

cd "$(dirname "${BASH_SOURCE[0]}")/.."
repo=$PWD
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
runtime=/run/user/0
session=/usr/libexec/anaconda/run-in-new-session
mkdir -p "$work/bin" "${session%/*}"

fails=0
ok() { echo "ok   $1"; }
bad() {
	echo "FAIL $1" >&2
	fails=$((fails + 1))
}

# --- Fake tools. Each one writes what it does into $EVENTS.
fake() { # PATH: the script comes on standard input
	cat >"$1"
	chmod 755 "$1"
}

fake "$work/bin/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >>"$EVENTS"
[ "$FAKE_DISPLAY" != systemd-hangs ] || exec sleep 60
[ "$FAKE_DISPLAY" != no-systemd ] && mkdir -p /run/user/0
EOF

fake "$work/bin/chvt" <<'EOF'
#!/bin/sh
echo "chvt $*" >>"$EVENTS"
EOF

# The real installer does not have these commands (Fedora 45).
for missing in base64 pkill timeout; do
	fake "$work/bin/$missing" <<'EOF'
#!/bin/sh
echo "missing ${0##*/}" >>"$EVENTS"
exit 127
EOF
done

# Like the real one, it starts the command as a child and waits for it.
fake "$session" <<'EOF'
#!/bin/bash
echo "session $*" >>"$EVENTS"
while [[ $1 != gnome-kiosk ]]; do shift; done
"$@" &
wait $!
EOF

# Python, so that the process name is "gnome-kiosk" as for the real program.
fake "$work/bin/gnome-kiosk" <<'EOF'
#!/usr/bin/python3
import os, signal, socket, sys, time

mode = os.environ["FAKE_DISPLAY"]


def note(text):
    with open(os.environ["EVENTS"], "a") as events:
        events.write(f"kiosk {text}\n")


def stop(*_):
    note("TERM")
    if mode != "ignore-term":
        sys.exit(0)


signal.signal(signal.SIGTERM, stop)
note("start")
if mode == "dies":
    sys.exit(1)
if mode != "no-socket":
    server = socket.socket(socket.AF_UNIX)
    server.bind(f"{os.environ['XDG_RUNTIME_DIR']}/{sys.argv[sys.argv.index('--wayland-display') + 1]}")
if mode == "dies-later":
    time.sleep(1)
    sys.exit(1)
while True:
    time.sleep(1)
EOF

# The window. FAKE_GUI selects what it does.
cat >"$work/gui.py" <<'EOF'
import os, signal, sys, time
from pathlib import Path

mode = os.environ["FAKE_GUI"]
here = Path(__file__).parent
out = Path(os.environ["FA_ASK_OUT_DIR"])


def note(text):
    with open(os.environ["EVENTS"], "a") as events:
        events.write(f"gui {text}\n")


def answer(*names):
    for name in names:
        (out / name).write_text("from the window\n")


note(f"start {os.environ['WAYLAND_DISPLAY']} {os.environ['GDK_BACKEND']} {os.environ['XDG_RUNTIME_DIR']}")
print("output of the window", flush=True)
print("errors of the window", file=sys.stderr, flush=True)
if mode == "crash-early":
    os.kill(os.getpid(), signal.SIGSEGV)
if mode in ("hang", "hang-ignore-term"):
    if mode == "hang-ignore-term":
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    time.sleep(60)
(here / "ready").touch()
if mode == "crash":
    answer("fa-disk.ks")
    os.kill(os.getpid(), signal.SIGSEGV)
if mode == "fails":
    answer("fa-network.ks", "fa-disk.ks")
    sys.exit(1)
if mode == "no-files":
    sys.exit(0)
if mode == "one-file":
    answer("fa-disk.ks")
    sys.exit(0)
if mode == "waits":
    time.sleep(60)
if mode == "slow-user":
    time.sleep(4)
answer("fa-network.ks", "fa-disk.ks")
note("done")
EOF

# The text screen. It tells if the display or the window still runs.
cat >"$work/ask.sh" <<'EOF'
#!/usr/bin/env bash
running=0
for p in /proc/[0-9]*; do
	stat=""
	{ read -r -d '' stat <"$p/stat"; } 2>/dev/null || true
	[[ -n $stat && ${stat##*) } != [ZX]* ]] || continue
	args="$(tr '\0' ' ' <"$p/cmdline" 2>/dev/null || true)"
	[[ $args != *gnome-kiosk* && $args != *gui.py* ]] || running=1
done
files=0
for f in "$FA_ASK_OUT_DIR"/fa-*.ks; do
	[[ ! -e $f ]] || files=$((files + 1))
done
echo "ask running=$running files=$files args=$#" >>"$EVENTS"
exit "${FAKE_ASK_RC:-0}"
EOF

# launch DISPLAY GUI [NAME=VALUE...]: one run. Sets $rc, $events, $log and $seconds.
launch() {
	local display=$1 gui=$2 start
	shift 2
	case_dir="$work/case"
	rm -rf -- "$case_dir" "$runtime"
	mkdir -p "$case_dir/app" "$case_dir/out"
	cp "$repo/kickstart/launch.sh" "$work/gui.py" "$work/ask.sh" "$case_dir/app/"
	echo "BOOT_IMAGE=vmlinuz quiet" >"$case_dir/cmdline"
	# Stale files of an earlier start must not count.
	eval "${prepare:-}"
	: >"$case_dir/events"
	rc=0
	start=$SECONDS
	timeout 40 env PATH="$work/bin:$PATH" EVENTS="$case_dir/events" FAKE_DISPLAY="$display" FAKE_GUI="$gui" \
		FA_ASK_OUT_DIR="$case_dir/out" FA_ASK_CMDLINE="$case_dir/cmdline" \
		FA_ASK_SOCKET_WAIT=2 FA_ASK_READY_WAIT=2 FA_ASK_KILL_WAIT=1 "$@" \
		bash "$case_dir/app/launch.sh" >"$case_dir/stdout" 2>&1 || rc=$?
	seconds=$((SECONDS - start))
	events="$(<"$case_dir/events")"
	[[ $events != *"missing "* ]] || bad "launch.sh uses a command that the installer does not have"
	log=""
	[[ ! -e "$case_dir/out/fa-gui.log" ]] || log="$(<"$case_dir/out/fa-gui.log")"
}

# Nothing of the display or the window stays.
clean_end() {
	local p args left=""
	for p in /proc/[0-9]*; do
		args="$(tr '\0' ' ' <"$p/cmdline" 2>/dev/null || true)"
		[[ $args != *gnome-kiosk* && $args != *gui.py* ]] || left+="$args; "
	done
	[[ -z $left ]] || bad "$1: still runs: $left"
}
# The text screen opened once, after the display stopped, and after "chvt 1".
text_screen() { # NAME [EXIT CODE] [chvt|no-chvt]
	local want="ask running=0 files=0 args=0"
	[[ ${3:-chvt} == no-chvt ]] || want=$'chvt 1\n'"$want"
	if [[ $rc == "${2:-0}" && $events == *"$want" && $(grep -c '^ask ' <<<"$events") == 1 ]]; then
		ok "$1 (${seconds} s)"
	else
		bad "$1: rc=$rc events=${events//$'\n'/ | } log=${log//$'\n'/ | }"
	fi
	clean_end "$1"
}
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1: missing '$3' in: ${2//$'\n'/ | }"; }
has_not() { [[ "$2" != *"$3"* ]] && ok "$1" || bad "$1: found '$3' in: ${2//$'\n'/ | }"; }

# --- The normal way
prepare='echo old >"$case_dir/out/fa-disk.ks"'
launch ok ok FAKE_ASK_RC=7
prepare=""
if [[ $rc == 0 && $events == *"gui done"*"kiosk TERM"*"chvt 1" && $events != *"ask "* &&
	$(<"$case_dir/out/fa-disk.ks") == "from the window" ]]; then
	ok "window: exit 0, the display stops, no text screen"
else
	bad "window: rc=$rc events=${events//$'\n'/ | }"
fi
clean_end "window"
has "window: environment" "$events" "gui start fa-gui wayland $runtime"
has "display: command" "$events" \
	"session --user root --service anaconda --session-type wayland --session-class user --vt 6 gnome-kiosk --wayland --wayland-display fa-gui"
has "display: user session first" "$events" $'systemctl start user@0.service\nsession '
has "log: output of the window" "$log" "output of the window"
has "log: errors of the window" "$log" "errors of the window"

launch ok slow-user
[[ $rc == 0 && $events != *"ask "* && $seconds -ge 4 ]] && ok "no time limit after ready (${seconds} s)" ||
	bad "no time limit after ready: rc=$rc ${seconds} s"

# --- fa.text
prepare='echo "quiet fa.text inst.text" >"$case_dir/cmdline"; echo old >"$case_dir/out/fa-disk.ks"'
launch ok ok FAKE_ASK_RC=3
text_screen "fa.text: text screen, its exit code" 3 no-chvt
has_not "fa.text: no display" "$events" "systemctl"
prepare='echo "quiet fa.textual xfa.text" >"$case_dir/cmdline"'
launch ok ok
prepare=""
[[ $rc == 0 && $events == *"gui done"* ]] && ok "fa.text is a whole word" || bad "fa.text is a whole word: rc=$rc"

# --- No display
launch no-socket ok FAKE_ASK_RC=5
text_screen "no socket: text screen, its exit code" 5
has_not "no socket: no window" "$events" "gui start"
has "no socket: display gets SIGTERM" "$events" "kiosk TERM"

# A socket of an earlier display is not a display.
prepare='mkdir -p "$runtime"; python3 -c "import socket; socket.socket(socket.AF_UNIX).bind(\"$runtime/fa-gui\")"'
launch no-socket ok
prepare=""
text_screen "stale socket"
has_not "stale socket: no window" "$events" "gui start"

launch dies ok
text_screen "display ends at the start"
((seconds < 2)) && ok "display ends at the start: no wait" || bad "display ends at the start: ${seconds} s"

launch no-systemd ok
text_screen "systemctl fails"
has_not "systemctl fails: no display" "$events" "session "

launch systemd-hangs ok
text_screen "systemctl hangs"
has_not "systemctl hangs: no display" "$events" "session "

# --- The window fails
launch ok crash-early
text_screen "crash before ready"
launch ok crash FAKE_ASK_RC=4
text_screen "crash after ready" 4
launch ok fails
text_screen "exit code 1 with files"
launch ok no-files
text_screen "exit 0 without files"
launch ok one-file
text_screen "exit 0 with one file"

prepare=': >"$case_dir/app/ready"'
launch ok hang
prepare=""
text_screen "hang before ready, with a stale ready file"
has "hang: reason in the log" "$log" "the window did not open"
((seconds >= 2 && seconds < 12)) && ok "hang: stopped after the limit" || bad "hang: ${seconds} s"
launch ok hang-ignore-term
text_screen "hang before ready, ignores SIGTERM"

# --- The display fails after the window opened, or does not stop
launch dies-later waits
text_screen "display dies while the window waits"
has "display dies: reason in the log" "$log" "the display stopped"

launch ignore-term crash
text_screen "display ignores SIGTERM"
has "display ignores SIGTERM: it got SIGTERM first" "$events" "kiosk TERM"
has "display ignores SIGTERM: SIGKILL" "$log" "the display ignores SIGTERM"

launch ignore-term ok
[[ $rc == 0 && $events == *"kiosk TERM"*"chvt 1" && $events != *"ask "* ]] &&
	ok "success with a display that ignores SIGTERM" || bad "success with a display that ignores SIGTERM: rc=$rc"
clean_end "success with a display that ignores SIGTERM"

# --- No window file at all
prepare='rm "$case_dir/app/gui.py"'
launch ok ok
prepare=""
text_screen "gui.py is missing"

if ((fails)); then
	echo "$fails test(s) failed" >&2
	exit 1
fi
echo "all launcher tests passed"
