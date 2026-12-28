# shellcheck shell=sh disable=SC2123
# fedora-agentic: put the mise shims on PATH. POSIX sh, idempotent, no output.
# Used as BASH_ENV (non-interactive bash, sshd SetEnv) and sourced by the
# profile.d and zshenv hooks, so there is one definition of the PATH.
case ":${PATH:-}:" in
	*":/usr/share/mise/shims:"*) ;;
	*) PATH="${HOME:+$HOME/.local/share/mise/shims:}/usr/share/mise/shims${PATH:+:$PATH}" ;;
esac
export PATH

# Agent screen: set DISPLAY to the screen of this agent session.
# Ported from pingdotgg/t3os (MIT, commit d40d76f): stick/root/usr/local/lib/t3os/agent-shell.sh.
# License: /usr/share/licenses/fedora-agentic/t3os-LICENSE
# Claude Code also runs this before each command (SessionStart hook). Use only builtins.
# A nested agent has both session IDs. AGENTIC_AGENT comes from the config of the inner agent.
case ${AGENTIC_AGENT:-} in
	claude) _fa_key=${CLAUDE_CODE_SESSION_ID:-} ;;
	codex) _fa_key=${CODEX_THREAD_ID:-} ;;
	*) _fa_key=${CLAUDE_CODE_SESSION_ID:-${CODEX_THREAD_ID:-}} ;;
esac
case $_fa_key in
	*[!a-zA-Z0-9-]*) _fa_key= ;;
esac
if [ -n "$_fa_key" ] && [ "${#_fa_key}" -le 64 ]; then
	# The DISPLAY came from the screen of an outer agent. Remove it.
	if [ -n "${AGENTIC_SCREEN:-}" ] && [ "${DISPLAY:-}" = "${AGENTIC_SCREEN#* }" ] &&
		[ "${AGENTIC_SCREEN% *}" != "$_fa_key" ]; then
		unset DISPLAY
	fi
	# shellcheck disable=SC3028 # dash has no UID. It then needs XDG_RUNTIME_DIR.
	_fa_dir=${XDG_RUNTIME_DIR:-/run/user/${UID:-}}/agentic-screens
	# Keep a DISPLAY that the user set. If AGENTIC_SCREEN already names this screen,
	# the user removed DISPLAY (env -u DISPLAY).
	if [ -z "${DISPLAY:-}" ] && [ -r "$_fa_dir/by-key/$_fa_key" ] &&
		read -r _fa_display 2>/dev/null <"$_fa_dir/by-key/$_fa_key" &&
		[ "${AGENTIC_SCREEN:-}" != "$_fa_key $_fa_display" ]; then
		case $_fa_display in
			:10[1-9] | :1[1-9][0-9])
				if [ -S "/tmp/.X11-unix/X${_fa_display#:}" ]; then
					export DISPLAY="$_fa_display" XAUTHORITY="$_fa_dir/xauth"
					export AGENTIC_SCREEN="$_fa_key $_fa_display"
				fi
				;;
		esac
	fi
fi
unset _fa_key _fa_dir _fa_display
