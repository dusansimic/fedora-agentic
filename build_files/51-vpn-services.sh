#!/usr/bin/env bash
# P4: VPN join unit and firewall (D12). tailscaled and netbird are enabled in 50-services.sh.
set -euo pipefail

systemctl enable fedora-agentic-vpn-join.service

# Offline firewalld writes /etc/firewalld/zones/trusted.xml. Cleanup keeps /etc.
firewall-offline-cmd --zone=trusted --add-interface=tailscale0
firewall-offline-cmd --zone=trusted --add-interface=wt0
