# shellcheck shell=sh disable=SC2123
# fedora-agentic: put the mise shims on PATH. POSIX sh, idempotent, no output.
# Used as BASH_ENV (non-interactive bash, sshd SetEnv) and sourced by the
# profile.d and zshenv hooks, so there is one definition of the PATH.
case ":${PATH:-}:" in
	*":/usr/share/mise/shims:"*) ;;
	*) PATH="${HOME:+$HOME/.local/share/mise/shims:}/usr/share/mise/shims${PATH:+:$PATH}" ;;
esac
export PATH
