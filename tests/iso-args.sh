#!/usr/bin/env bash
# Tests for scripts/iso.sh on a copy of the repository, with a false podman,
# cosign, ksvalidator and renderer. No network, no container. All keys are false.
# Usage: tests/iso-args.sh
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

repo="$tmp/repo"
rec="$tmp/rec"
bin="$tmp/bin"
today="$(date +%Y%m%d)"
failed=0
errors=""

fail() { errors+="    $*"$'\n'; }
report() {
	if [[ -z "$errors" ]]; then
		echo "ok   $1"
	else
		echo "FAIL $1"
		printf '%s' "$errors"
		failed=1
	fi
	errors=""
}

# --- The false tools record their arguments and environment in $rec.
mkdir -p "$bin"
fake() { # fake PATH: write a script from stdin that knows $rec
	{
		printf '#!%s\nrec=%q\n' "$BASH" "$rec"
		cat
	} >"$1"
	chmod +x "$1"
}
# shellcheck disable=SC2016
record='name=${0##*/}
printf "%s\n" "$@" >>"$rec/argv.$name"
env >>"$rec/env.$name"
'
fake "$bin/podman" <<FAKE
$record
case "\$1" in
	build)
		echo "noisy build output"
		exit "\${FAKE_BUILD_RC:-0}"
		;;
	run)
		out="" iso=""
		for arg in "\$@"; do
			case "\$arg" in
				*:/out) out="\${arg%:/out}" ;;
				*:/ks:ro) ls "\${arg%:/ks:ro}" >"\$rec/ks-files" ;;
				OUT_NAME=*) iso="\${arg#OUT_NAME=}" ;;
			esac
		done
		if [[ -n "\${FAKE_SLEEP:-}" ]]; then
			echo \$\$ >"\$rec/pid"
			exec sleep 30
		fi
		[[ "\${FAKE_RUN_RC:-0}" == 0 ]] || exit "\$FAKE_RUN_RC"
		echo false-iso >"\$out/\$iso"
		;;
esac
FAKE
fake "$bin/cosign" <<FAKE
$record
cat "\$DOCKER_CONFIG/config.json" "\$REGISTRY_AUTH_FILE" >"\$rec/auth"
if [[ "\${FAKE_COSIGN_RC:-0}" != 0 ]]; then
	echo "false cosign: UNAUTHORIZED" >&2
	exit "\$FAKE_COSIGN_RC"
fi
FAKE
fake "$bin/ksvalidator" <<FAKE
$record
exit "\${FAKE_KSVALIDATOR_RC:-0}"
FAKE

reset() {
	rm -rf -- "$repo" "$rec"
	mkdir -p "$repo/scripts" "$repo/keys" "$repo/sub" "$rec"
	cp "$root/scripts/iso.sh" "$root/scripts/channel.sh" "$repo/scripts/"
	cp "$root/image.env" "$repo/"
	echo "false public key" >"$repo/keys/cosign.pub"
	fake "$repo/scripts/render-kickstart.sh" <<'FAKE'
env >"$rec/env.render"
stat -c %a "$OUT_DIR/.." >"$rec/tmp-mode"
echo "false kickstart" >"$OUT_DIR/installer.ks"
echo "$OUT_DIR/installer.ks"
FAKE
}

key_line="ssh-ed25519 AAAAfalse test"
# run [NAME=VALUE...]: iso.sh with only these variables, without a terminal.
run() {
	rc=0
	env -i PATH="$bin:$PATH" HOME="$tmp" SSH_KEYS="$key_line" "$@" \
		bash "$repo/scripts/iso.sh" </dev/null >"$tmp/stdout" 2>"$tmp/stderr" || rc=$?
}

ok() { ((rc == 0)) || fail "exit $rc: $(<"$tmp/stderr")"; }
has() { # has FILE TEXT...
	local file="$1" text
	shift
	for text in "$@"; do
		grep -qF -- "$text" "$file" 2>/dev/null || fail "${file##*/} lacks '$text'"
	done
}
lacks() { # lacks FILE TEXT...
	local file="$1" text
	shift
	for text in "$@"; do
		! grep -qF -- "$text" "$file" 2>/dev/null || fail "${file##*/} has '$text'"
	done
}
not_called() {
	local tool
	for tool in "$@"; do
		[[ ! -e "$rec/env.$tool" ]] || fail "$tool was called"
	done
}
refused() { # refused TEXT...: exit 1, message, and nothing was started
	((rc == 1)) || fail "expected exit 1, got $rc: $(<"$tmp/stderr")"
	has "$tmp/stderr" "$@"
	not_called podman cosign render
}
rendered() { # rendered NAME VALUE: the renderer got this environment value
	grep -qxF -- "$1=$2" "$rec/env.render" || fail "renderer has no $1 with the expected value"
}
# no_secret VALUE...: only the renderer may get it.
no_secret() {
	local value file
	for value in "$@"; do
		for file in "$tmp/stdout" "$tmp/stderr" "$rec"/argv.* "$rec"/env.podman "$rec"/env.cosign "$rec"/env.ksvalidator; do
			[[ -f "$file" ]] || continue
			! grep -qF -- "$value" "$file" || fail "a secret is in ${file##*/}"
		done
	done
}
podman_stopped() {
	if [[ ! -s "$rec/pid" ]] || kill -0 "$(<"$rec/pid")" 2>/dev/null; then
		fail "the false podman did not start, or it still runs"
	fi
}
no_tmp() {
	! compgen -G "$repo/.state/iso-tmp.*" >/dev/null || fail "the temporary directory is still there"
}

nb=NBKEY-1111-false
ts=tskey-auth-2222-false
nb_env=NBKEY-3333-false
ts_args="--login-server=https://hs.example --advertise-tags=tag:false"
url=https://netbird.example.org
stable_ref=ghcr.io/dusansimic/fedora-agentic:stable

# --- The VPN table
reset
run
ok
rendered NETBIRD_SETUPKEY ""
rendered TAILSCALE_AUTHKEY ""
rendered ASK_AT_INSTALL 1
has "$tmp/stdout" "NetBird    : not configured" "Tailscale  : not configured" \
	"Image      : $stable_ref (signature check: on)" "Admin user : alice" "of=/dev/sdX" \
	"$repo/.state/iso/fedora-agentic-stable-$today.iso"
lacks "$tmp/stdout" "is a secret"
[[ "$(<"$rec/tmp-mode")" == 700 ]] || fail "the temporary directory is not mode 700"
[[ "$(<"$rec/ks-files")" == installer.ks ]] || fail "the Kickstart directory has other files"
no_tmp
report "no keys: no join, no secret warning"

reset
run NETBIRD_SETUPKEY=$nb
ok
rendered NETBIRD_SETUPKEY $nb
has "$tmp/stdout" "joins on first boot (NetBird cloud)" "is a secret. It holds VPN keys"
no_secret $nb
report "NetBird key without URL"

reset
run NETBIRD_SETUPKEY=$nb NETBIRD_MANAGEMENT_URL=$url
ok
rendered NETBIRD_MANAGEMENT_URL $url
has "$tmp/stdout" "joins on first boot ($url)"
lacks "$tmp/stderr" WARNING
no_secret $nb
report "NetBird key with URL"

reset
run TAILSCALE_AUTHKEY=$ts TAILSCALE_ARGS="$ts_args"
ok
rendered TAILSCALE_AUTHKEY $ts
rendered TAILSCALE_ARGS "$ts_args"
has "$tmp/stdout" "Tailscale  : joins on first boot" "NetBird    : not configured" "is a secret"
no_secret $ts "tag:false"
report "Tailscale key with arguments"

reset
run NETBIRD_SETUPKEY=$nb TAILSCALE_AUTHKEY=$ts
ok
has "$tmp/stderr" "100.64.0.0/10"
no_secret $nb $ts
report "both keys give the address range warning"

reset
run NETBIRD_MANAGEMENT_URL=$url
refused "without a NetBird setup key"
report "NetBird URL without a key is refused"

reset
run TAILSCALE_ARGS="$ts_args"
refused "without a Tailscale auth key"
report "Tailscale arguments without a key are refused"

# --- Flags, checks of the values
# A false hash with "$" signs.
# shellcheck disable=SC2016
hash='$6$salt$falsehash'
reset
run usage_netbird_setup_key=$nb NETBIRD_SETUPKEY=$nb_env \
	usage_netbird_management_url=https://flag.example NETBIRD_MANAGEMENT_URL=$url \
	usage_tailscale_auth_key=$ts TAILSCALE_AUTHKEY=other-false \
	usage_tailscale_args=--ssh TAILSCALE_ARGS="$ts_args" PASSWORD_HASH="$hash" \
	ADMIN_USER=bob SWAP_SIZE=0 END_ACTION=poweroff SIGNED_IDENTITY=example.org/name
ok
rendered NETBIRD_SETUPKEY $nb
rendered NETBIRD_MANAGEMENT_URL https://flag.example
rendered TAILSCALE_AUTHKEY $ts
rendered TAILSCALE_ARGS --ssh
rendered PASSWORD_HASH "$hash"
rendered ADMIN_USER bob
rendered SWAP_SIZE 0
rendered END_ACTION poweroff
rendered SIGNED_IDENTITY example.org/name
lacks "$rec/env.render" usage_
has "$tmp/stdout" "Admin user : bob" "VPN keys and a password hash"
no_secret $nb $ts $nb_env other-false "$hash" usage_
report "flags win over variables; other variables pass; podman gets no secret"

reset
run NETBIRD_SETUPKEY=$nb NETBIRD_MANAGEMENT_URL=netbird.example.org
refused "https:// or http://"
no_secret $nb
report "URL without http(s) is refused"

reset
run NETBIRD_SETUPKEY=$nb NETBIRD_MANAGEMENT_URL=http://netbird.example.org
ok
has "$tmp/stderr" "without encryption"
report "http:// URL gives a warning"

reset
run NETBIRD_SETUPKEY="NBKEY false"
refused "NetBird setup key has whitespace"
no_secret NBKEY
run TAILSCALE_AUTHKEY=$'tskey\nfalse'
refused "Tailscale auth key has whitespace"
no_secret tskey
run TAILSCALE_AUTHKEY=$'  \n'
refused "is blank"
report "keys with whitespace inside and blank keys are refused"

reset
run NETBIRD_SETUPKEY=$' \t'"$nb"$'\r\n'
ok
rendered NETBIRD_SETUPKEY $nb
report "whitespace around a key is removed"

reset
run NETBIRD_SETUPKEY=ask
refused "no terminal"
run usage_tailscale_auth_key=ask
refused "no terminal"
report "'ask' without a terminal is refused"

reset
run DISK=vda
refused "DISK is set"
run INSTALL_HOSTNAME=agent1
refused "INSTALL_HOSTNAME is set"
report "DISK and INSTALL_HOSTNAME are refused"

reset
run SSH_KEYS=
refused "no SSH key"
run SSH_KEY_FILE=missing.pub
refused "cannot read SSH_KEY_FILE"
report "no SSH key, or a key file that is missing, is refused"

reset
echo "$key_line" >"$repo/sub/id.pub"
echo "false" >"$repo/sub/my.pub"
(cd "$repo/sub" && run usage_ssh_key_file=id.pub SSH_KEY_FILE=other.pub COSIGN_PUB=my.pub &&
	printf '%s' "$rc" >"$rec/rc")
rc="$(<"$rec/rc")"
ok
rendered SSH_KEY_FILE "$repo/sub/id.pub"
rendered COSIGN_PUB "$repo/sub/my.pub"
lacks "$rec/env.render" SSH_KEYS=
has "$rec/argv.cosign" "$repo/sub/my.pub"
run usage_ssh_key_file=id.pub MISE_ORIGINAL_CWD="$repo/sub"
ok
rendered SSH_KEY_FILE "$repo/sub/id.pub"
report "user paths are relative to the user's directory; the flag wins over SSH_KEYS"

# --- Image check
reset
rm "$repo/keys/cosign.pub"
run NETBIRD_SETUPKEY=$nb
refused "keys/cosign.pub is missing" 'README.md, section "Install"'
run COSIGN_PUB=nothing.pub
refused "public key not found"
report "missing public key is refused"

run SIGNED=0
ok
has "$tmp/stderr" "SIGNED=0"
has "$tmp/stdout" "signature check: OFF"
rendered SIGNED 0
not_called cosign
report "SIGNED=0 needs no key and skips the check with a warning"

reset
run FAKE_COSIGN_RC=1 NETBIRD_SETUPKEY=$nb
((rc == 1)) || fail "exit $rc"
has "$tmp/stderr" "false cosign: UNAUTHORIZED" "not published" "private" "not signed with the key"
not_called podman render ksvalidator
no_secret $nb
no_tmp
report "failed image check stops before the render, with the causes"

reset
run
ok
has "$rec/argv.cosign" verify --key "$repo/keys/cosign.pub" "$stable_ref"
has "$rec/env.cosign" "DOCKER_CONFIG=$repo/.state/iso-tmp." "REGISTRY_AUTH_FILE=$repo/.state/iso-tmp."
[[ "$(<"$rec/auth")" == $'{}\n{}' ]] || fail "the login file is not empty"
report "image check is anonymous"

reset
run ISO_SKIP_CHECK=1
ok
has "$tmp/stderr" "ISO_SKIP_CHECK"
not_called cosign
run IMAGE_REF=10.0.2.2:5000/fedora-agentic:int
ok
has "$tmp/stderr" "test registry"
not_called cosign
report "ISO_SKIP_CHECK and a registry with a port skip the check"

# --- Names, image reference, output
reset
run usage_channel=latest
ok
rendered IMAGE_REF ghcr.io/dusansimic/fedora-agentic:latest
[[ -f "$repo/.state/iso/fedora-agentic-latest-$today.iso" ]] || fail "no latest ISO"
run IMAGE_REF=ghcr.io/example/other:tag usage_channel=latest
ok
rendered IMAGE_REF ghcr.io/example/other:tag
[[ -f "$repo/.state/iso/fedora-agentic-custom-$today.iso" ]] || fail "no custom ISO"
has "$tmp/stdout" "Image      : ghcr.io/example/other:tag"
run ISO_OUT="$tmp/elsewhere/my.iso"
ok
[[ -f "$tmp/elsewhere/my.iso" ]] || fail "ISO_OUT was not used"
has "$tmp/stdout" "$tmp/elsewhere/my.iso"
report "channel, IMAGE_REF and ISO_OUT select the image and the file name"

reset
run usage_channel=nightly
refused "bad channel"
run ISO_OUT=relative.iso
refused "ISO_OUT"
run IMAGE_REF=--help
refused "bad IMAGE_REF"
rc=0
env -i PATH="$bin:$PATH" SSH_KEYS="$key_line" bash "$repo/scripts/iso.sh" --netbird-setup-key "$nb" \
	>"$tmp/stdout" 2>"$tmp/stderr" || rc=$?
refused "takes no arguments"
no_secret $nb
report "bad channel, ISO_OUT, IMAGE_REF and arguments are refused"

# --- Container
reset
run STABLE_VERSION=99 LOCAL_TAG=my-tag EXTRA_CMDLINE="console=ttyS0,115200"
ok
has "$rec/argv.podman" "localhost/fedora-agentic-iso-builder:my-tag" "FEDORA_VERSION=99" \
	"--security-opt" "label=disable" "EXTRA_CMDLINE=console=ttyS0,115200" taskset \
	"$repo/scripts/build-iso.sh:/build-iso.sh:ro" "$repo/.state/installer/99/iso:/cache"
has "$rec/argv.ksvalidator" F99
[[ "$(grep -cx -- -v "$rec/argv.podman")" == 4 ]] || fail "not exactly 4 mounts"
lacks "$rec/argv.podman" -it
lacks "$tmp/stdout" "noisy build output"
lacks "$tmp/stderr" "noisy build output"
report "podman: builder tag, mounts, CPU limit, no -it without a terminal"

reset
run FAKE_BUILD_RC=1 NETBIRD_SETUPKEY=$nb
((rc == 1)) || fail "exit $rc"
has "$tmp/stderr" "noisy build output" "cannot build the builder image"
no_tmp
run FAKE_RUN_RC=3 NETBIRD_SETUPKEY=$nb
((rc == 1)) || fail "exit $rc"
has "$tmp/stderr" "the ISO build failed"
lacks "$tmp/stdout" "ISO ready"
no_secret $nb
no_tmp
run FAKE_RUN_RC=130
((rc == 130)) || fail "exit $rc"
lacks "$tmp/stderr" "the ISO build failed"
no_tmp
run FAKE_KSVALIDATOR_RC=1
((rc == 1)) || fail "exit $rc"
has "$tmp/stderr" "not valid"
no_tmp
report "failures are shown and remove the temporary directory"

# A killed build can leave files with keys.
reset
mkdir -p "$repo/.state/iso-tmp.old/ks" "$repo/.state/iso/.iso-build.old"
run
ok
no_tmp
[[ ! -e "$repo/.state/iso/.iso-build.old" ]] || fail "old partial files are still there"
report "files of a killed build are removed"

reset
env -i PATH="$bin:$PATH" HOME="$tmp" SSH_KEYS="$key_line" NETBIRD_SETUPKEY=$nb FAKE_SLEEP=1 \
	bash "$repo/scripts/iso.sh" </dev/null >"$tmp/stdout" 2>"$tmp/stderr" &
pid=$!
for _ in {1..100}; do
	[[ ! -s "$rec/pid" ]] || break
	sleep 0.1
done
compgen -G "$repo/.state/iso-tmp.*/ks/installer.ks" >/dev/null || fail "no Kickstart file during the build"
start=$SECONDS
kill -TERM "$pid"
rc=0
wait "$pid" || rc=$?
((rc == 143)) || fail "expected exit 143, got $rc"
((SECONDS - start < 10)) || fail "the build did not stop at once"
podman_stopped
no_tmp
report "SIGTERM stops podman and removes the temporary directory"

# --- With a terminal: hidden questions and Ctrl+C
# tty_run ANSWER...: iso.sh on a pseudo terminal. Each answer goes to the next
# question. The word CTRL-C goes after the false podman started.
tty_run() {
	rc=0
	env -i PATH="$bin:$PATH" HOME="$tmp" SSH_KEYS="$key_line" "${tty_env[@]}" \
		"$(command -v python3)" -I - "$rec/pid" "$BASH" "$repo/scripts/iso.sh" "$@" \
		>"$tmp/stdout" 2>"$tmp/stderr" <<'PY' || rc=$?
import os, pty, select, signal, sys, time
pidfile, argv, answers = sys.argv[1], sys.argv[2:4], sys.argv[4:]
pid, fd = pty.fork()
if pid == 0:
    # A background shell ignores SIGINT, but a terminal user does not.
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    os.execv(argv[0], argv)
out, seen, end = b"", 0, time.time() + 20
while time.time() < end:
    if answers and answers[0] == "CTRL-C" and os.path.exists(pidfile):
        time.sleep(0.2)
        os.write(fd, b"\x03")
        answers.pop(0)
    if not select.select([fd], [], [], 0.1)[0]:
        continue
    try:
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    out += data
    if answers and answers[0] != "CTRL-C" and (b"key: " in out[seen:]):
        seen = len(out)
        time.sleep(0.1)
        os.write(fd, answers.pop(0).encode() + b"\n")
sys.stdout.buffer.write(out)
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PY
	cp "$tmp/stdout" "$tmp/stderr" # one terminal holds both streams
}

if command -v python3 >/dev/null; then
	reset
	tty_env=(NETBIRD_SETUPKEY=ask usage_tailscale_auth_key=ask)
	tty_run "  $nb " "$ts"
	ok
	rendered NETBIRD_SETUPKEY $nb
	rendered TAILSCALE_AUTHKEY $ts
	has "$tmp/stdout" "NetBird setup key: " "Tailscale auth key: "
	has "$rec/argv.podman" -it
	no_secret $nb $ts
	report "hidden questions: the answers are used and not shown"

	reset
	tty_env=(NETBIRD_SETUPKEY=ask)
	tty_run ""
	((rc == 1)) || fail "exit $rc"
	has "$tmp/stderr" "empty answer"
	not_called podman render
	report "hidden question: empty answer is refused"

	reset
	tty_env=(FAKE_SLEEP=1)
	tty_run CTRL-C
	((rc == 130)) || fail "expected exit 130, got $rc"
	podman_stopped
	no_tmp
	report "Ctrl+C stops podman and removes the temporary directory"
else
	echo "skip tests with a terminal (no python3)"
fi

exit "$failed"
