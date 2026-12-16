#!/usr/bin/env bash
# Packages and defaults that fedora-bootc lacks. Runs before 20-mise.sh.
set -euo pipefail

# dnf5-plugins gives "dnf5 copr". openssl3-libs is needed by fj (libssl.so.3).
dnf5 -y install dnf5-plugins firewalld tmux rsync openssl3-libs pciutils audit

systemctl set-default multi-user.target
systemctl enable firewalld.service
# Fedora enables Avahi. We do not want mDNS on a server.
systemctl disable avahi-daemon.service avahi-daemon.socket
firewall-offline-cmd --zone=public --remove-service-from-zone=mdns
