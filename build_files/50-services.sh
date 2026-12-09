#!/usr/bin/env bash
# Units for P1. Later phases add their own 5N-*.sh files.
set -euo pipefail

systemctl enable tailscaled.service netbird.service netavark-firewalld-reload.service

# uCore ships these disabled. Keep them disabled.
systemctl disable cockpit.socket zincati.service 2>/dev/null || true
