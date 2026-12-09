# fedora-agentic: mise PATH for zsh. Sourced from /etc/zshenv in every mode.
[[ -r /usr/lib/fedora-agentic/bash_env.sh ]] && source /usr/lib/fedora-agentic/bash_env.sh

if [[ -o interactive && -z "${__fedora_agentic_mise_active:-}" ]] && (( $+commands[mise] )); then
  __fedora_agentic_mise_active=1
  eval "$(mise activate zsh)"
fi
