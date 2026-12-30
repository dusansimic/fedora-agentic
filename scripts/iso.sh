#!/usr/bin/env bash
# Host side of `mise run iso`: check the values, render the Kickstart file and
# build the installer ISO in a container (scripts/build-iso.sh).
#
# Each value: flag (usage_* from mise), then environment variable, then default.
#   --ssh-key-file            SSH_KEY_FILE, SSH_KEYS    required
#   --netbird-setup-key       NETBIRD_SETUPKEY          a key or "ask"
#   --netbird-management-url  NETBIRD_MANAGEMENT_URL
#   --tailscale-auth-key      TAILSCALE_AUTHKEY         a key or "ask"
#   --tailscale-args          TAILSCALE_ARGS
#   --channel                                           stable (or latest)
# Environment only: IMAGE_REF, ADMIN_USER, PASSWORD_HASH, SWAP_SIZE, SIGNED,
#   COSIGN_PUB, SIGNED_IDENTITY, END_ACTION (see kickstart/README.md),
#   ISO_OUT (absolute path of the ISO).
# For VM tests only:
#   ISO_SKIP_CHECK=1  do not check the image in the registry
#   EXTRA_CMDLINE     more kernel arguments for the installer
# Secrets never go into a process argument or into the environment of podman.
set +x +a
set -euo pipefail

# Take the secrets out of the environment before any other process starts.
unset nb_key nb_url ts_key ts_args pw_hash
nb_key="${usage_netbird_setup_key:-${NETBIRD_SETUPKEY:-}}"
nb_url="${usage_netbird_management_url:-${NETBIRD_MANAGEMENT_URL:-}}"
ts_key="${usage_tailscale_auth_key:-${TAILSCALE_AUTHKEY:-}}"
ts_args="${usage_tailscale_args:-${TAILSCALE_ARGS:-}}"
pw_hash="${PASSWORD_HASH:-}"
ssh_flag="${usage_ssh_key_file:-}"
channel="${usage_channel:-stable}"
unset NETBIRD_SETUPKEY NETBIRD_MANAGEMENT_URL TAILSCALE_AUTHKEY TAILSCALE_ARGS PASSWORD_HASH "${!usage_@}"

log() { echo "iso: $*" >&2; }
die() {
	log "$*"
	exit 1
}

# Do not print the arguments: one of them can be a key.
(($# == 0)) || die "iso.sh takes no arguments. Use the flags of 'mise run iso'"

# mise runs a task in the project root. User paths belong to the user's directory.
orig_dir="${MISE_ORIGINAL_CWD:-$PWD}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

abs() {
	case "$1" in
		/*) printf '%s' "$1" ;;
		*) printf '%s/%s' "$orig_dir" "$1" ;;
	esac
}

# trim NAME: remove whitespace at both ends of a variable, in place.
trim() {
	local -n trimmed="$1"
	trimmed="${trimmed#"${trimmed%%[![:space:]]*}"}"
	trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
}

child="" tmp=""
cleanup() {
	trap '' INT TERM HUP
	if [[ -n "$child" ]]; then
		kill -TERM "$child" 2>/dev/null || true
		wait "$child" 2>/dev/null || true
	fi
	[[ -z "$tmp" ]] || rm -rf -- "$tmp"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Run a command so that a signal to this script stops it at once. bash delays
# a trap while a foreground command runs. Descriptor 9 is the lock.
run() {
	local rc=0
	"$@" <&0 9>&- &
	child=$!
	wait "$child" || rc=$?
	child=""
	return "$rc"
}

# --- Image settings. mise sets them; a direct call reads image.env.
from_image_env() { sed -n "s/^$1=//p" "$root/image.env"; }
IMAGE_NAME="${IMAGE_NAME:-$(from_image_env IMAGE_NAME)}"
IMAGE_REGISTRY="${IMAGE_REGISTRY:-$(from_image_env IMAGE_REGISTRY)}"
STABLE_VERSION="${STABLE_VERSION:-$(from_image_env STABLE_VERSION)}"
export STABLE_VERSION
if [[ -z "${LOCAL_TAG:-}" ]]; then
	LOCAL_TAG="${root##*/}"
	LOCAL_TAG="${LOCAL_TAG,,}"
	LOCAL_TAG="${LOCAL_TAG//[_ ]/-}"
fi
[[ "$STABLE_VERSION" =~ ^[0-9]+$ ]] || die "STABLE_VERSION must be a number"

# --- Values that need no question
[[ -z "${DISK:-}" ]] || die "DISK is set. You select the disk on the install screen. For an install without questions, use 'mise run kickstart'"
[[ -z "${INSTALL_HOSTNAME:-}" ]] || die "INSTALL_HOSTNAME is set. You type the hostname on the install screen. For an install without questions, use 'mise run kickstart'"

"$root/scripts/channel.sh" "$channel" >/dev/null 2>&1 || die "bad channel: $channel (use stable or latest)"
if [[ -n "${IMAGE_REF:-}" ]]; then
	image_ref="$IMAGE_REF"
	name_part=custom
else
	image_ref="$IMAGE_REGISTRY/$IMAGE_NAME:$channel"
	name_part="$channel"
fi
# The first character rule stops a reference that looks like an option.
[[ "$image_ref" =~ ^[A-Za-z0-9][A-Za-z0-9._:/@-]*$ ]] || die "bad IMAGE_REF: $image_ref"

signed="${SIGNED:-1}"
[[ "$signed" == 0 || "$signed" == 1 ]] || die "SIGNED must be 0 or 1"

# The flag wins over both variables.
if [[ -n "$ssh_flag" ]]; then
	SSH_KEY_FILE="$ssh_flag"
	unset SSH_KEYS
fi
[[ -n "${SSH_KEY_FILE:-}${SSH_KEYS:-}" ]] || die "no SSH key: use --ssh-key-file, or set SSH_KEY_FILE or SSH_KEYS"
if [[ -n "${SSH_KEY_FILE:-}" ]]; then
	SSH_KEY_FILE="$(abs "$SSH_KEY_FILE")"
	[[ -r "$SSH_KEY_FILE" && ! -d "$SSH_KEY_FILE" ]] || die "cannot read SSH_KEY_FILE: $SSH_KEY_FILE"
	export SSH_KEY_FILE
fi

pub=""
if [[ "$signed" == 1 ]]; then
	if [[ -n "${COSIGN_PUB:-}" ]]; then
		pub="$(abs "$COSIGN_PUB")"
		[[ -f "$pub" ]] || die "public key not found (COSIGN_PUB): $pub"
	else
		pub="$root/keys/cosign.pub"
		[[ -f "$pub" ]] || die "keys/cosign.pub is missing. See README.md, section \"Install\" (prerequisites), or set SIGNED=0 for an unsigned image"
	fi
fi

extra="${EXTRA_CMDLINE:-}"
[[ "$extra" =~ ^[A-Za-z0-9\ ._,:/=@+-]*$ ]] || die "bad character in EXTRA_CMDLINE"

if [[ -n "${ISO_OUT:-}" ]]; then
	[[ "$ISO_OUT" == /*.iso && "$ISO_OUT" != *:* && ! -d "$ISO_OUT" ]] || die "ISO_OUT must be an absolute file path that ends in .iso, with no colon"
	iso="$ISO_OUT"
else
	iso="$root/.state/iso/fedora-agentic-$name_part-$(date +%Y%m%d).iso"
fi

# --- VPN values
trim nb_url
trim ts_args
[[ -z "$nb_url" || -n "$nb_key" ]] || die "NetBird management URL without a NetBird setup key. Did you forget the key?"
[[ -z "$ts_args" || -n "$ts_key" ]] || die "Tailscale arguments without a Tailscale auth key. Did you forget the key?"
[[ -z "$nb_url" || "$nb_url" =~ ^https?://[^[:space:]]+$ ]] || die "the NetBird management URL must start with https:// or http://"

# take_key VARIABLE LABEL: clean a given key, or ask for it. Never print it.
take_key() {
	local -n key="$1"
	[[ -n "$key" ]] || return 0
	trim key
	if [[ "$key" == ask ]]; then
		[[ -t 0 ]] || die "$2 is 'ask', but there is no terminal. Give the key with the flag or the variable"
		IFS= read -r -s -p "$2: " key || key=""
		echo >&2
		trim key
		[[ -n "$key" ]] || die "empty answer: no $2"
	fi
	[[ -n "$key" ]] || die "$2 is blank"
	[[ "$key" != *[[:space:]]* ]] || die "$2 has whitespace inside"
}
take_key nb_key "NetBird setup key"
take_key ts_key "Tailscale auth key"

if [[ -n "$nb_key" && -n "$ts_key" ]]; then
	log "WARNING: NetBird and Tailscale both use the 100.64.0.0/10 range (see README.md)"
fi
if [[ -n "$nb_key" && "$nb_url" == http://* ]]; then
	log "WARNING: the NetBird URL uses http://. The setup key goes to the server without encryption"
fi

check=0
if [[ "$signed" == 0 ]]; then
	log "WARNING: SIGNED=0. The image signature is not checked, now or at the install"
elif [[ "${image_ref%%/*}" == *:* ]]; then
	log "test registry (it has a port): the image is not checked now"
elif [[ "${ISO_SKIP_CHECK:-}" == 1 ]]; then
	log "WARNING: ISO_SKIP_CHECK=1. The image is not checked now (for VM tests only)"
else
	check=1
fi

tools=(podman flock ksvalidator)
((check == 0)) || tools+=(cosign)
for tool in "${tools[@]}"; do
	command -v "$tool" >/dev/null || die "$tool not found. Run this through 'mise run iso'"
done

# --- One build at a time per checkout
mkdir -p "$root/.state/iso"
exec 9>"$root/.state/iso.lock"
if ! flock -n 9; then
	log "another ISO build runs. Waiting"
	flock 9
fi
# A killed build can leave files with keys. No other build runs now.
rm -rf -- "$root"/.state/iso-tmp.* "$root"/.state/iso/.iso-build.*
tmp="$(mktemp -d "$root/.state/iso-tmp.XXXXXX")"
mkdir "$tmp/ks" "$tmp/auth"

# --- Is the image public and signed with this key?
if ((check)); then
	log "checking the signature of $image_ref"
	# An empty login file makes the request anonymous, as in the installer.
	echo '{}' >"$tmp/auth/config.json"
	if ! DOCKER_CONFIG="$tmp/auth" REGISTRY_AUTH_FILE="$tmp/auth/config.json" \
		run cosign verify --key "$pub" "$image_ref" >/dev/null 2>"$tmp/cosign.log"; then
		cat "$tmp/cosign.log" >&2
		log "cannot verify $image_ref without a login. Possible causes:"
		log "  - the image is not published yet (README.md, section \"Install\")"
		log "  - the registry package is private (the installer has no login)"
		log "  - the image is not signed with the key in $pub"
		exit 1
	fi
fi

# --- Kickstart file
export IMAGE_REF="$image_ref"
[[ -z "$pub" ]] || export COSIGN_PUB="$pub"
# Assignments before a command reach only its environment, not an argument list.
NETBIRD_SETUPKEY="$nb_key" NETBIRD_MANAGEMENT_URL="$nb_url" \
	TAILSCALE_AUTHKEY="$ts_key" TAILSCALE_ARGS="$ts_args" \
	PASSWORD_HASH="$pw_hash" ASK_AT_INSTALL=1 OUT_DIR="$tmp/ks" \
	run "$root/scripts/render-kickstart.sh" >"$tmp/render.out" || die "cannot render the Kickstart file"
ks="$(<"$tmp/render.out")"
[[ "$ks" == "$tmp/ks/"* && -f "$ks" ]] || die "render-kickstart.sh did not write the Kickstart file"
if ! run ksvalidator -v "F$STABLE_VERSION" "$ks" >"$tmp/ksvalidator.log" 2>&1; then
	cat "$tmp/ksvalidator.log" >&2
	die "the Kickstart file is not valid"
fi

netbird="not configured"
[[ -z "$nb_key" ]] || netbird="joins on first boot (${nb_url:-NetBird cloud})"
tailscale="not configured"
[[ -z "$ts_key" ]] || tailscale="joins on first boot"
secrets=()
[[ -z "$nb_key$ts_key" ]] || secrets+=("VPN keys")
[[ -z "$pw_hash" ]] || secrets+=("a password hash")
unset nb_key ts_key ts_args pw_hash

# --- Build. Two CPU cores stay free.
cpus=$(($(nproc) - 2))
((cpus > 0)) || cpus=1
limit=()
# Rootless podman can limit CPU time only with the cpu cgroup controller.
if grep -qw cpu "/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/cgroup.controllers" 2>/dev/null; then
	limit=(--cpu-period=100000 "--cpu-quota=$((cpus * 100000))")
fi

builder="localhost/fedora-agentic-iso-builder:$LOCAL_TAG"
log "preparing the builder image"
if ! run podman build "${limit[@]}" --build-arg "FEDORA_VERSION=$STABLE_VERSION" -t "$builder" \
	-f "$root/containers/iso-builder/Containerfile" "$root/containers/iso-builder" >"$tmp/build.log" 2>&1; then
	cat "$tmp/build.log" >&2
	die "cannot build the builder image"
fi

cache="$root/.state/installer/$STABLE_VERSION/iso"
out_dir="$(dirname "$iso")"
mkdir -p "$cache" "$out_dir"
# With a terminal, -it lets Ctrl+C stop the tools in the container.
tty=()
[[ ! (-t 0 && -t 1) ]] || tty=(-it)
# taskset must run in the container: the runtime resets the CPU affinity, so
# taskset in front of podman has no effect.
rc=0
run podman run --rm "${tty[@]}" --security-opt label=disable \
	-v "$root/scripts/build-iso.sh:/build-iso.sh:ro" \
	-v "$tmp/ks:/ks:ro" \
	-v "$cache:/cache" \
	-v "$out_dir:/out" \
	-e "FEDORA_RELEASE=$STABLE_VERSION" \
	-e "OUT_NAME=${iso##*/}" \
	-e "KS_FILE=/ks/${ks##*/}" \
	-e "EXTRA_CMDLINE=$extra" \
	"$builder" taskset -c "0-$((cpus - 1))" bash /build-iso.sh || rc=$?
# With -it, Ctrl+C reaches only the container. Keep its exit code.
if ((rc == 130 || rc == 143)); then
	log "stopped"
	exit "$rc"
fi
((rc == 0)) || die "the ISO build failed"
[[ -f "$iso" ]] || die "the build wrote no ISO"

signature=on
[[ "$signed" == 1 ]] || signature="OFF"
cat <<EOT

ISO ready: $iso
  Image      : $image_ref (signature check: $signature)
  Admin user : ${ADMIN_USER:-alice}
  NetBird    : $netbird
  Tailscale  : $tailscale

Write it to a USB stick (replace /dev/sdX; all data on the stick is erased):
  sudo dd if=${iso@Q} of=/dev/sdX bs=4M status=progress oflag=sync
EOT
if ((${#secrets[@]})); then
	what="${secrets[0]}"
	((${#secrets[@]} == 1)) || what+=" and ${secrets[1]}"
	printf '\nWARNING: this ISO is a secret. It holds %s.\nDo not share it. If you lose the file or the stick, revoke the keys.\n' "$what"
fi
