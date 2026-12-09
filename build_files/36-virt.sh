#!/usr/bin/env bash
# P6: headless KVM/libvirt stack (D13). Based on uCore install-ucore-hci.sh.
# Weak deps off: they add audio, GPU and display QEMU modules (headless server).
set -euo pipefail

dnf5 -y install --setopt=install_weak_deps=False \
	qemu-kvm libvirt-daemon-kvm libvirt-daemon-config-network libvirt-client \
	virt-install qemu-img edk2-ovmf swtpm swtpm-tools
