#!/usr/bin/env bash
# Test the graphical install screen (kickstart/gui.py) and kickstart/launch.sh in
# containers. Rootless podman is sufficient. No VM, and no network in the tests.
# FA_GUI_SHOTS=DIR also writes screenshots of the window to DIR.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD

STABLE_VERSION="${STABLE_VERSION:-$(sed -n 's/^STABLE_VERSION=//p' image.env)}"
if [[ -z "${LOCAL_TAG:-}" ]]; then
	LOCAL_TAG="${root##*/}"
	LOCAL_TAG="${LOCAL_TAG,,}"
	LOCAL_TAG="${LOCAL_TAG//[_ ]/-}"
fi
image="localhost/fedora-agentic-gui-test:$LOCAL_TAG"

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

# Two CPU cores stay free.
cpus=$(($(nproc) - 2))
((cpus > 0)) || cpus=1
limit=()
# Rootless podman can limit CPU time only with the cpu cgroup controller.
if grep -qw cpu "/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/cgroup.controllers" 2>/dev/null; then
	limit=(--cpu-period=100000 "--cpu-quota=$((cpus * 100000))")
fi

if ! podman build "${limit[@]}" --build-arg "FEDORA_VERSION=$STABLE_VERSION" -t "$image" \
	-f containers/gui-test/Containerfile containers/gui-test >"$work/build.log" 2>&1; then
	cat "$work/build.log" >&2
	exit 1
fi

shots=()
if [[ -n "${FA_GUI_SHOTS:-}" ]]; then
	mkdir -p "$FA_GUI_SHOTS"
	shots=(-v "$(realpath "$FA_GUI_SHOTS"):/shots" -e FA_GUI_SHOTS=/shots)
fi

run() {
	timeout 600 podman run --rm --network=none --security-opt label=disable \
		-v "$root:/repo:ro" -w /repo -e PYTHONDONTWRITEBYTECODE=1 "${shots[@]}" \
		"$image" taskset -c "0-$((cpus - 1))" "$@"
}

# Each part has its own container, so they run at the same time.
run python3 -W ignore::DeprecationWarning -m unittest discover -s tests/gui -v >"$work/window.log" 2>&1 &
window=$!
run bash tests/launch.sh >"$work/launch.log" 2>&1 &
launch=$!

rc=0
wait "$window" || rc=1
wait "$launch" || rc=1
echo "--- window (tests/gui/test_gui.py)"
cat "$work/window.log"
echo "--- launcher (tests/launch.sh)"
cat "$work/launch.log"
exit "$rc"
