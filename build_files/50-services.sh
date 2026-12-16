#!/usr/bin/env bash
# Units for P1. Later phases add their own 5N-*.sh files.
set -euo pipefail

systemctl enable tailscaled.service netbird.service netavark-firewalld-reload.service
# Stages image updates (see the 10-stage-only.conf drop-in).
systemctl enable bootc-fetch-apply-updates.timer
# Refreshes the list of firmware updates. It installs nothing.
systemctl enable fwupd-refresh.timer
