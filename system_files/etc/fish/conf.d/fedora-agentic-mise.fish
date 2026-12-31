# fedora-agentic: mise PATH for fish. fish reads conf.d in every mode.
# Not fish_add_path: it skips directories that do not exist yet.
if not contains /usr/share/mise/shims $PATH
    set -gx PATH $HOME/.local/share/mise/shims /usr/share/mise/shims $PATH
end

if status is-interactive
    if command -q mise
        mise activate fish | source
    end
    set -l state_dir $HOME/.local/state
    set -q XDG_STATE_HOME; and set state_dir $XDG_STATE_HOME
    if not test -e $state_dir/fedora-agentic/bootstrapped
        and test -x /usr/libexec/fedora-agentic/user-bootstrap
        and test (id -u) -ne 0
        echo "fedora-agentic: run 'mise run agentic:bootstrap' to set up this account."
    end
    # agentic-clean writes one line here when the disk stays full.
    set -l warning $state_dir/fedora-agentic/disk-warning
    if test -f "$warning"
        and test -r "$warning"
        and test -s "$warning"
        and test (id -u) -ne 0
        command cat "$warning"
    end
end
