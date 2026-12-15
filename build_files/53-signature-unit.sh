#!/usr/bin/env bash
# First-boot unit: mark the installed image as signature verified.
set -euo pipefail

chmod 0755 /usr/libexec/fedora-agentic/enforce-signature
systemctl enable fedora-agentic-enforce-signature.service
