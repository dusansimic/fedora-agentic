#!/usr/bin/env bash
# P6: Docker CE from download.docker.com replaces the Fedora moby packages (D14).
set -euo pipefail

echo "Installed before removal:"
rpm -qa | grep -Ei 'moby|docker|containerd' | sort || true

# Names from ucore-minimal. Podman keeps crun, runc and conmon.
old=(moby-engine docker-cli docker-buildx docker-compose docker-compose-switch containerd moby-filesystem)
present=()
for p in "${old[@]}"; do
	rpm -q "$p" >/dev/null 2>&1 && present+=("$p")
done
if ((${#present[@]})); then
	dnf5 -y remove "${present[@]}"
fi

# The docker.com repo can lag a new Fedora release. Fall back to the previous one.
releasever="$(rpm -E %fedora)"
repo_opts=()
url="https://download.docker.com/linux/fedora/${releasever}/x86_64/stable/repodata/repomd.xml"
if ! curl -fsSI "$url" >/dev/null; then
	fallback=$((releasever - 1))
	echo "::warning::docker.com has no Fedora ${releasever} repo. Using Fedora ${fallback}."
	repo_opts=(--setopt="docker-ce-stable.baseurl=https://download.docker.com/linux/fedora/${fallback}/\$basearch/stable")
fi

dnf5 -y --enable-repo=docker-ce-stable "${repo_opts[@]}" install \
	docker-ce docker-ce-cli containerd.io docker-buildx-plugin \
	docker-compose-plugin docker-ce-rootless-extras

# Fail the build if a conflicting package came back.
if rpm -q moby-engine >/dev/null 2>&1; then
	echo "moby-engine is still installed" >&2
	exit 1
fi

# docker-ce creates group docker in a scriptlet (groupadd). bootc lint wants a
# sysusers.d entry, so ship one. systemd-sysusers keeps an existing group as is.
echo 'g docker -' >/usr/lib/sysusers.d/fedora-agentic-docker.conf
systemd-sysusers /usr/lib/sysusers.d/fedora-agentic-docker.conf
getent group docker

# Check the daemon.json option names against this dockerd version.
dockerd --validate --config-file /etc/docker/daemon.json
