#!/usr/bin/env bash
# P3: user tooling. Make sure the scripts are executable (git may lose modes).
set -euo pipefail
chmod 0755 /usr/bin/agentic-user /usr/libexec/fedora-agentic/user-bootstrap \
	/usr/libexec/fedora-agentic/enforce-signature

# sudo refuses a drop-in with a wrong mode. Check the syntax too.
# The copy of system_files/ also changed the directory mode. Restore it.
chmod 0750 /etc/sudoers.d
chmod 0440 /etc/sudoers.d/fedora-agentic-wheel
visudo -cf /etc/sudoers.d/fedora-agentic-wheel
