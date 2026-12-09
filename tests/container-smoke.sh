#!/usr/bin/env bash
# Run every tests/smoke.d/NN-*.sh inside the built image.
# Usage: tests/container-smoke.sh IMAGE
set -euo pipefail

image="${1:-${SMOKE_IMAGE:-}}"
if [[ -z "$image" ]]; then
	echo "usage: $0 IMAGE" >&2
	exit 2
fi

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/smoke.d"
fail=0
shopt -s nullglob
for t in "$dir"/[0-9][0-9]-*.sh; do
	name="$(basename "$t")"
	echo "=== $name"
	if podman run --rm -i --security-opt label=disable "$image" bash -s <"$t"; then
		echo "PASS $name"
	else
		echo "FAIL $name"
		fail=1
	fi
done
exit "$fail"
