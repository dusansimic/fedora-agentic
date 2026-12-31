#!/usr/bin/env bash
# Script mode and the per-user timer of the automatic cleanup.
set -euo pipefail

chmod 0755 /usr/bin/agentic-clean

systemctl --global enable fedora-agentic-cleanup.timer
