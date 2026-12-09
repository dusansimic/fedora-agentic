#!/usr/bin/env bash
# NetBird RPM. Its %post runs "netbird service install", which fails in a
# container build, so scriptlets are off. We ship our own unit file.
set -euo pipefail

dnf5 -y --enable-repo=netbird --setopt=tsflags=noscripts install netbird
