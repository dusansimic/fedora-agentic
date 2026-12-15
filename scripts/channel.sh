#!/usr/bin/env bash
# Print the base image tag for a channel: stable or latest.
# stable -> STABLE_VERSION (image.env), latest -> rawhide.
# An already exported STABLE_VERSION wins over image.env.
# Usage: scripts/channel.sh stable|latest
set -euo pipefail

case "${1:-}" in
	stable)
		root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
		if [[ -z "${STABLE_VERSION:-}" ]]; then
			STABLE_VERSION="$(sed -n 's/^STABLE_VERSION=//p' "$root/image.env")"
		fi
		[[ -n "$STABLE_VERSION" ]] || {
			echo "channel.sh: STABLE_VERSION is not set" >&2
			exit 1
		}
		echo "$STABLE_VERSION"
		;;
	latest) echo rawhide ;;
	*)
		echo "usage: $0 stable|latest" >&2
		exit 2
		;;
esac
