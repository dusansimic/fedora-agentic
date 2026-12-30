#!/usr/bin/env bash
# Test scripts/render-kickstart.sh. Runs on the host. No root, no network.
# shellcheck disable=SC2015,SC2016 # ok and bad always succeed; some strings are literal on purpose
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
render=scripts/render-kickstart.sh
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

fails=0
ok() { echo "ok   $1"; }
bad() {
	echo "FAIL $1" >&2
	fails=$((fails + 1))
}

# Throwaway test values.
ssh-keygen -q -t ed25519 -N '' -C 'test key' -f "$work/key"
good_key="$(<"$work/key.pub")"
cat >"$work/pub.pem" <<'PEM'
-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEAhgYD6Z/w3KSdsCq9KsudoqnUVBchGYOAyFWwHdIZtRE=
-----END PUBLIC KEY-----
PEM
digest=sha256:0000000000000000000000000000000000000000000000000000000000000000

# render [VAR=value...]: render into a fresh dir. Sets $ks and $err, returns the exit code.
n=0
render() {
	n=$((n + 1))
	ks="$work/out$n/fedora-agentic.ks"
	local rc=0
	env -i PATH="$PATH" HOME="$HOME" OUT_DIR="$work/out$n" DISK=sda \
		SSH_KEYS="$good_key" COSIGN_PUB="$work/pub.pem" "$@" \
		"$render" >"$work/stdout" 2>"$work/stderr" || rc=$?
	err="$(<"$work/stderr")"
	((rc)) || ks="$(<"$work/stdout")"
	return "$rc"
}
expect_ok() { # name, VAR=value...
	local name="$1"
	shift
	if render "$@"; then ok "$name"; else bad "$name: $err"; fi
}
expect_fail() {
	local name="$1"
	shift
	if render "$@"; then bad "$name: render did not fail"; else ok "$name"; fi
}

# section NAME: print the body of the %pre or %post section of $ks.
section() { awk -v s="%$1" '$1 == s {on = 1; next} on && /^%end$/ {on = 0} on' "$ks"; }
# decode SECTION PATH: print the decoded content of the "put" line for PATH. Fails if there is none.
decode() {
	local b64
	b64="$(section "$1" | awk -v p="$2" '$1 == "put" && $3 == p {print $4; f = 1} END {exit !f}')" || return 1
	printf '%s' "$b64" | base64 -d
}
has_put() { section "$1" | awk -v p="$2" '$1 == "put" && $3 == p {f = 1} END {exit !f}'; }

# --- Input checks
expect_fail "missing DISK refused" DISK=
expect_fail "disk list refused" DISK=sda,sdb
expect_fail "disk glob refused" 'DISK=sd*'
expect_fail "disk with space refused" 'DISK=sda sdb'
expect_fail "disk by-id glob refused" 'DISK=disk/by-id/*'
expect_fail "disk path traversal refused" 'DISK=disk/by-id/..'
expect_fail "disk partition-like junk refused" 'DISK=sda;reboot'
expect_ok "nvme disk" DISK=nvme0n1
expect_ok "vda disk" DISK=vda
expect_ok "/dev/ prefix stripped" DISK=/dev/sda
grep -qx 'ignoredisk --only-use=sda' "$ks" && ok "ignoredisk line" || bad "ignoredisk line"
expect_ok "disk by-id" DISK=disk/by-id/nvme-Samsung_SSD_980_S64DNX0
grep -qx 'ignoredisk --only-use=disk/by-id/nvme-Samsung_SSD_980_S64DNX0' "$ks" && ok "by-id ignoredisk line" || bad "by-id ignoredisk line"

expect_fail "bad hostname (dash first)" INSTALL_HOSTNAME=-bad
expect_fail "bad hostname (space)" 'INSTALL_HOSTNAME=a b'
expect_fail "bad hostname (underscore)" INSTALL_HOSTNAME=a_b
expect_fail "bad hostname (newline)" "INSTALL_HOSTNAME=a"$'\n'"reboot"
expect_fail "bad hostname (path)" INSTALL_HOSTNAME=../x
expect_fail "bad hostname (empty label)" INSTALL_HOSTNAME=a..b
expect_ok "full domain name" INSTALL_HOSTNAME=agent1.example.org
expect_ok "good hostname" INSTALL_HOSTNAME=agent1
[[ "$ks" == */out"$n"/agent1.ks && -f "$ks" ]] && ok "output named after hostname" || bad "output named after hostname"

expect_fail "no SSH key" SSH_KEYS=
expect_fail "bad SSH key" SSH_KEYS="hello world"
expect_fail "SSH key with bad base64" SSH_KEYS="ssh-ed25519 not*base64"
expect_fail "SSH key with quote" SSH_KEYS="$good_key \"; reboot"
expect_fail "SSH key with backslash" SSH_KEYS="$good_key a\\b"
expect_fail "SSH key with control char" SSH_KEYS="$good_key a"$'\x01'"b"
expect_fail "SSH key with unknown type" SSH_KEYS="ssh-foo AAAA"
expect_fail "SSH key truncated" SSH_KEYS="ssh-ed25519 AAAA x"
expect_fail "SSH key type ssh-dss" SSH_KEYS="ssh-dss AAAAB3NzaC1kc3M= x"
expect_ok "SSH key without comment" SSH_KEYS="${good_key% *}"
expect_ok "two SSH keys" SSH_KEYS="$good_key"$'\n'"# note"$'\n'"$good_key"
[[ "$(grep -c '^sshkey ' "$ks")" == 2 ]] && ok "two sshkey lines" || bad "two sshkey lines"
expect_ok "SSH_KEY_FILE" SSH_KEYS= SSH_KEY_FILE="$work/key.pub"
grep -q '^sshkey --username=alice "ssh-ed25519 ' "$ks" && ok "default admin is alice" || bad "default admin is alice"
expect_ok "SSH key with %end in comment" SSH_KEYS="${good_key% *} a %end b"
[[ "$(grep -c '^%end$' "$ks")" == 2 ]] && ok "%end in key does not end a section" || bad "%end in key does not end a section"

expect_fail "ADMIN_USER=root" ADMIN_USER=root
expect_fail "ADMIN_USER with space" 'ADMIN_USER=a b'
expect_fail "ADMIN_USER uppercase" ADMIN_USER=Alice
expect_fail "ADMIN_USER with newline" ADMIN_USER=$'a\nreboot'
expect_ok "ADMIN_USER=bob" ADMIN_USER=bob
grep -qx 'user --name=bob --groups=wheel' "$ks" && grep -q '^sshkey --username=bob ' "$ks" && ok "admin user in user and sshkey" || bad "admin user in user and sshkey"

expect_ok "default swap" SWAP_SIZE=
grep -qx 'part swap --size=16384' "$ks" && ok "default swap 16384" || bad "default swap 16384"
expect_ok "SWAP_SIZE=2048" SWAP_SIZE=2048
grep -qx 'part swap --size=2048' "$ks" && ok "swap size" || bad "swap size"
expect_ok "SWAP_SIZE=0" SWAP_SIZE=0
grep -q 'part swap' "$ks" && bad "SWAP_SIZE=0 has a swap line" || ok "SWAP_SIZE=0 has no swap line"
expect_fail "SWAP_SIZE not a number" SWAP_SIZE=abc
expect_fail "SWAP_SIZE negative" SWAP_SIZE=-1
expect_fail "SWAP_SIZE decimal" SWAP_SIZE=1.5
expect_fail "SWAP_SIZE injection" SWAP_SIZE=$'1\nreboot'

expect_fail "bad END_ACTION" END_ACTION=halt
expect_ok "END_ACTION=poweroff" END_ACTION=poweroff
grep -qx poweroff "$ks" && ok "poweroff line" || bad "poweroff line"
expect_ok "default END_ACTION" END_ACTION=
grep -qx reboot "$ks" && ok "reboot line" || bad "reboot line"

expect_fail "bad PASSWORD_HASH" 'PASSWORD_HASH=plain text'
expect_fail "PASSWORD_HASH with quote" 'PASSWORD_HASH=$6$a"b'
expect_ok "PASSWORD_HASH" 'PASSWORD_HASH=$y$j9T$abc.d/e$xyz'
grep -qxF 'user --name=alice --groups=wheel --password=$y$j9T$abc.d/e$xyz --iscrypted' "$ks" && ok "password hash line" || bad "password hash line"

expect_fail "bad IMAGE_REF chars" 'IMAGE_REF=ghcr.io/a/b c'
expect_fail "IMAGE_REF without registry" IMAGE_REF=fedora-agentic:stable
expect_fail "IMAGE_REF bad digest" IMAGE_REF=ghcr.io/a/b@@HOSTNAME@@
expect_fail "bad SIGNED" SIGNED=2
expect_fail "SIGNED_IDENTITY bad" 'SIGNED_IDENTITY=a"b/c'

# --- Signature handling
expect_fail "SIGNED=1 without key" COSIGN_PUB="$work/none.pem"
printf 'not a key\n' >"$work/junk.pem"
expect_fail "SIGNED=1 with junk key" COSIGN_PUB="$work/junk.pem"
expect_ok "SIGNED=0" SIGNED=0
grep -q -- '--no-signature-verification' "$ks" && ok "SIGNED=0 adds the option" || bad "SIGNED=0 adds the option"
[[ "$err" == *WARNING* ]] && ok "SIGNED=0 warns" || bad "SIGNED=0 warns"
has_put pre /etc/containers/policy.json && bad "SIGNED=0 writes a policy" || ok "SIGNED=0 writes no policy"

expect_ok "SIGNED=1 own repo"
grep -q -- '--no-signature-verification' "$ks" && bad "SIGNED=1 has no-verification option" || ok "SIGNED=1 verifies"
if decode pre /etc/containers/policy.json | jq -e '.default == [{type: "reject"}] and (.transports | keys == ["docker"]) and (.transports.docker | keys == ["ghcr.io/dusansimic/fedora-agentic"]) and .transports.docker["ghcr.io/dusansimic/fedora-agentic"][0].type == "sigstoreSigned" and .transports.docker["ghcr.io/dusansimic/fedora-agentic"][0].signedIdentity.type == "matchRepository"' >/dev/null; then
	ok "%pre policy is valid, default reject, only our repo"
else bad "%pre policy"; fi
decode pre /etc/pki/containers/fedora-agentic-install.pub | cmp -s - "$work/pub.pem" && ok "%pre key matches" || bad "%pre key matches"
grep -qx '  ghcr.io/dusansimic/fedora-agentic:' < <(decode pre /etc/containers/registries.d/99-fedora-agentic-install.yaml) && ok "%pre registries.d entry" || bad "%pre registries.d entry"
has_put post /etc/containers/policy.json && bad "own repo: %post writes a policy" || ok "own repo: %post writes no policy"
has_put post /etc/pki/containers/fedora-agentic-install.pub && bad "own repo: %post writes a key" || ok "own repo: %post writes no key"

expect_ok "own repo with tag and digest" IMAGE_REF="ghcr.io/dusansimic/fedora-agentic:stable@$digest"
has_put post /etc/containers/policy.json && bad "own repo with digest: %post policy" || ok "own repo with tag and digest: no %post policy"

expect_ok "repo with port" IMAGE_REF=10.0.2.2:5000/fedora-agentic:int SIGNED_IDENTITY=127.0.0.1:5000/fedora-agentic
for sec in pre post; do
	grep -qx 'location = "10.0.2.2:5000"' < <(decode "$sec" /etc/containers/registries.conf.d/99-fedora-agentic-insecure.conf) && ok "%$sec insecure registry entry" || bad "%$sec insecure registry entry"
done
for sec in pre post; do
	if decode "$sec" /etc/containers/policy.json | jq -e '.default == [{type: "reject"}] and (.transports.docker | has("10.0.2.2:5000/fedora-agentic")) and .transports.docker["10.0.2.2:5000/fedora-agentic"][0].signedIdentity == {type: "exactRepository", dockerRepository: "127.0.0.1:5000/fedora-agentic"}' >/dev/null; then
		ok "%$sec policy: port kept, exactRepository"
	else bad "%$sec policy: port kept, exactRepository"; fi
done
if decode post /etc/containers/policy.json | jq -e '(.transports | keys | sort) == (["atomic","containers-storage","dir","docker","docker-archive","docker-daemon","oci","oci-archive","tarball"])' >/dev/null; then
	ok "%post policy permits the other transports"
else bad "%post policy permits the other transports"; fi
grep -qx '  10.0.2.2:5000/fedora-agentic:' < <(decode post /etc/containers/registries.d/99-fedora-agentic-install.yaml) && ok "%post registries.d entry" || bad "%post registries.d entry"
grep -qx 'ostreecontainer --url=10.0.2.2:5000/fedora-agentic:int --transport=registry' "$ks" && ok "ostreecontainer line" || bad "ostreecontainer line"

expect_ok "port registry with digest and no tag" IMAGE_REF="localhost:5000/x/y@$digest" SIGNED_IDENTITY=
decode pre /etc/containers/policy.json | jq -e '.transports.docker | has("localhost:5000/x/y")' >/dev/null && ok "repo parsed: digest removed, port kept" || bad "repo parsed: digest removed, port kept"
expect_ok "SIGNED=0 with port registry" IMAGE_REF=10.0.2.2:5000/x:y SIGNED=0
has_put pre /etc/containers/registries.conf.d/99-fedora-agentic-insecure.conf && ok "SIGNED=0 test registry entry" || bad "SIGNED=0 test registry entry"
expect_ok "no insecure entry for a normal registry" SIGNED=0
has_put pre /etc/containers/registries.conf.d/99-fedora-agentic-insecure.conf && bad "normal registry has insecure entry" || ok "normal registry has no insecure entry"

# --- Secrets
nl=$'\n'
hostile=(
	'a"b'"'"'c $(touch /tmp/pwned) `id` ${HOME} \ & @@HOSTNAME@@'
	"line1${nl}%end${nl}%post${nl}reboot"
	"x'; reboot; echo '"
	'$(echo)'"${nl}"'`x`'
)
files=(tailscale.authkey tailscale.args netbird.setupkey netbird.management-url)
expect_ok "hostile VPN values" TAILSCALE_AUTHKEY="${hostile[0]}" TAILSCALE_ARGS="${hostile[1]}" \
	NETBIRD_SETUPKEY="${hostile[2]}" NETBIRD_MANAGEMENT_URL="${hostile[3]}"
for i in 0 1 2 3; do
	got="$(
		decode post "/etc/fedora-agentic/secrets/${files[$i]}"
		echo x
	)"
	[[ "${got%x}" == "${hostile[$i]}" ]] && ok "${files[$i]} comes back byte-exact" || bad "${files[$i]} comes back byte-exact"
	grep -qF -- "${hostile[$i]%%$'\n'*}" "$ks" && bad "${files[$i]} appears in plain text" || ok "${files[$i]} is not in plain text"
done
grep -qxF 'rm -f -- "$0"' < <(section post | grep -v '^#' | head -n1) && ok "%post deletes its own copy first" || bad "%post deletes its own copy first"
[[ "$(grep -c '^%end$' "$ks")" == 2 && "$(grep -c '^%post' "$ks")" == 1 && "$(grep -c '^%pre' "$ks")" == 1 ]] && ok "hostile values keep the section structure" || bad "hostile values keep the section structure"
[[ ! -e /tmp/pwned ]] && ok "no command ran" || bad "no command ran"
grep -qx '(umask 077 && mkdir -p -m 0700 /etc/fedora-agentic/secrets)' < <(section post) && ok "secrets dir is 0700" || bad "secrets dir is 0700"
section post | awk '$1 == "put" && $3 ~ /secrets/ && $2 != "0600" {f = 1} END {exit f}' && ok "secret files are 0600" || bad "secret files are 0600"
expect_ok "no VPN values"
grep -q secrets < <(section post) && bad "no VPN values: secrets in %post" || ok "no VPN values: no secrets dir"
grep -E '^(%post|%pre).*(--log|set -x)' "$ks" >/dev/null && bad "section has --log" || ok "sections have no --log"
grep -q 'set -x' "$ks" && bad "set -x in file" || ok "no set -x in file"

# --- File mode and output
expect_ok "output file"
[[ "$(stat -c %a "$ks")" == 600 ]] && ok "output mode is 0600" || bad "output mode is 0600"
[[ "$(<"$work/stdout")" == "$ks" ]] && ok "prints the path" || bad "prints the path"
leftover=("$(dirname "$ks")"/.render.*)
[[ ! -e "${leftover[0]}" ]] && ok "no temporary file left" || bad "temporary file left"

# --- ASK_AT_INSTALL: the install screen asks for the host name and the disk
expect_fail "bad ASK_AT_INSTALL" ASK_AT_INSTALL=2
expect_fail "ASK_AT_INSTALL=yes refused" ASK_AT_INSTALL=yes
expect_fail "install screen with DISK refused" ASK_AT_INSTALL=1
expect_fail "install screen with INSTALL_HOSTNAME refused" ASK_AT_INSTALL=1 DISK= INSTALL_HOSTNAME=agent1

expect_ok "default mode" SIGNED=1
default_ks="$(<"$ks")"
expect_ok "ASK_AT_INSTALL=0" ASK_AT_INSTALL=0
[[ "$(<"$ks")" == "$default_ks" ]] && ok "ASK_AT_INSTALL=0 equals the default" || bad "ASK_AT_INSTALL=0 equals the default"
grep -qE '%include|FA_ASK|@@[A-Z_]+@@' "$ks" && bad "default mode has install screen text" || ok "default mode has no install screen text"

expect_ok "install screen" ASK_AT_INSTALL=1 DISK=
[[ "$ks" == */out"$n"/installer.ks && -f "$ks" ]] && ok "output is installer.ks" || bad "output is installer.ks"
[[ "$(stat -c %a "$ks")" == 600 ]] && ok "installer.ks mode is 0600" || bad "installer.ks mode is 0600"
ask_ks="$(<"$ks")"
# Only the two command lines differ before %pre, and %post is the same.
commands() { sed '/^%pre /,$d' <<<"$1"; }
changes="$(diff <(commands "$default_ks") <(commands "$ask_ks") | grep '^[<>]' || true)"
[[ "$changes" == '< network --bootproto=dhcp --activate --hostname=fedora-agentic
> %include /tmp/fa-network.ks
< ignoredisk --only-use=sda
> %include /tmp/fa-disk.ks' ]] && ok "only the network and ignoredisk lines change" || bad "command section: $changes"
[[ "$(sed -n '/^%post /,$p' <<<"$default_ks")" == "$(sed -n '/^%post /,$p' <<<"$ask_ks")" ]] && ok "%post does not change" || bad "%post does not change"
# The signature %pre stays first and unchanged.
first_pre() { awk '/^%pre / {on = 1} on {print} on && /^%end$/ {exit}' <<<"$1"; }
[[ "$(first_pre "$default_ks")" == "$(first_pre "$ask_ks")" ]] && ok "signature %pre does not change" || bad "signature %pre does not change"

# ask_pre: the body of the second %pre of $ks, the install screen.
ask_pre() { awk '/^%pre / {n++; on = (n == 2); next} on && /^%end$/ {on = 0} on' "$ks"; }
[[ "$(grep -c '^%pre --interpreter /bin/bash --erroronfail$' "$ks")" == 2 && "$(grep -c '^%end$' "$ks")" == 3 ]] && ok "two %pre sections" || bad "two %pre sections"
ask_pre | bash -n && ok "install screen script parses" || bad "install screen script parses"
screen_files=(ask.sh gui.py launch.sh)
# app_file NAME: the decoded content of an embedded file. Fails if there is none.
app_file() {
	local b64
	b64="$(ask_pre | awk -v n="$1" '$1 == "put_app" && $2 == n && NF == 3 {print $3; f = 1} END {exit !f}')" || return 1
	printf '%s' "$b64" | base64 -d
}
for f in "${screen_files[@]}"; do
	app_file "$f" | cmp -s - "kickstart/$f" && ok "$f is embedded byte-exact" || bad "$f is embedded byte-exact"
done
[[ "$(ask_pre | grep -c '^put_app ')" == 3 ]] && ok "three embedded files" || bad "three embedded files"
# A "%" at the start of a line can end a section. "@@" looks like a token.
ask_pre | grep -E '^[[:space:]]*%|@@' >/dev/null && bad "install screen has a line that Anaconda can misread" || ok "install screen has no %-line or token"
[[ "$(ask_pre | grep -v '^#' | head -n 1)" == 'unset "${!FA_ASK_@}"' ]] && ok "FA_ASK_ names are dropped first" || bad "FA_ASK_ names are dropped first"
[[ "$(ask_pre | tail -n 1)" == 'exec bash "$fa_dir/launch.sh"' && "$(ask_pre | grep -c '^fa_dir=/run/fa-install$')" == 1 ]] && ok "runs launch.sh from /run/fa-install" || bad "runs launch.sh from /run/fa-install"

# A missing file stops the render with a clear message.
mkdir -p "$work/repo"
cp -R scripts kickstart "$work/repo/"
for f in "${screen_files[@]}"; do
	rm -- "$work/repo/kickstart/$f"
	render="$work/repo/scripts/render-kickstart.sh"
	if render ASK_AT_INSTALL=1 DISK=; then
		bad "render without $f did not fail"
	elif [[ "$err" == *"install screen file is missing or empty: kickstart/$f"* && ! -e "$work/out$n" ]]; then
		ok "render without $f fails with a clear error"
	else
		bad "render without $f: $err"
	fi
	render=scripts/render-kickstart.sh
	cp "kickstart/$f" "$work/repo/kickstart/"
done
rm -- "$work/repo/kickstart/launch.sh"
render="$work/repo/scripts/render-kickstart.sh"
expect_ok "without the install screen, its files are not needed" SIGNED=0
render=scripts/render-kickstart.sh
expect_ok "install screen" ASK_AT_INSTALL=1 DISK=

# value NAME: the decoded value that the renderer gives to ask.sh.
value() {
	local b64
	b64="$(ask_pre | sed -n "s/^FA_ASK_$1=\"\\\$(val '\\([A-Za-z0-9+\\/=]*\\)')\"\$/\\1/p")"
	printf '%s' "$b64" | base64 -d
}
value_is() { [[ "$(value "$1")" == "$2" ]] && ok "$3" || bad "$3: $1 is '$(value "$1")'"; }
value_is IMAGE ghcr.io/dusansimic/fedora-agentic:stable "image value"
value_is SIGNED 1 "signed value"
value_is ADMIN alice "admin value"
value_is MIN_BYTES $((48 * 1024 * 1024 * 1024)) "minimum size with default swap"
value_is NETBIRD 0 "no NetBird key"
value_is TAILSCALE 0 "no Tailscale key"
expect_ok "install screen, no swap, unsigned" ASK_AT_INSTALL=1 DISK= SWAP_SIZE=0 SIGNED=0 ADMIN_USER=bob
value_is MIN_BYTES $((32 * 1024 * 1024 * 1024)) "minimum size without swap"
value_is SIGNED 0 "unsigned value"
value_is ADMIN bob "admin bob value"
expect_ok "URL and arguments without a key" ASK_AT_INSTALL=1 DISK= NETBIRD_MANAGEMENT_URL=https://nb.example.org TAILSCALE_ARGS=--ssh
value_is NETBIRD 0 "URL without key: NetBird off"
value_is NETBIRD_URL "" "URL without key: no URL on the screen"
value_is TAILSCALE 0 "arguments without key: Tailscale off"

secrets=(tskey-SECRET-ts 'SECRET-netbird-key' '--login-server=https://SECRET-args')
expect_ok "install screen with keys" ASK_AT_INSTALL=1 DISK= TAILSCALE_AUTHKEY="${secrets[0]}" \
	NETBIRD_SETUPKEY="${secrets[1]}" TAILSCALE_ARGS="${secrets[2]}" NETBIRD_MANAGEMENT_URL=https://nb.example.org
value_is NETBIRD 1 "NetBird joins"
value_is TAILSCALE 1 "Tailscale joins"
value_is NETBIRD_URL https://nb.example.org "NetBird URL value"
[[ "$(decode post /etc/fedora-agentic/secrets/netbird.setupkey)" == "${secrets[1]}" ]] && ok "%post still gets the key" || bad "%post still gets the key"
# No key in the install screen, plain or base64.
decoded="$(ask_pre | { grep -oE "val '[A-Za-z0-9+/=]*'" || true; } | cut -d"'" -f2 | while read -r b; do
	printf '%s' "$b" | base64 -d
	echo
done)"
for f in "${screen_files[@]}"; do
	decoded+="$(app_file "$f")" || bad "no embedded $f"
done
for s in "${secrets[@]}"; do
	if [[ "$(ask_pre)" == *"$s"* || "$(ask_pre)" == *"$(printf '%s' "$s" | base64 | tr -d '\n')"* || "$decoded" == *"$s"* ]]; then
		bad "a key is in the install screen: $s"
	else
		ok "no key in the install screen: $s"
	fi
done

url="https://x/\"'\$(touch $work/pwned)\`id\` & \\ @@HOSTNAME@@ @@ASK_SECTION@@"$'\x1b[2J\n%end\n%post\nreboot'
expect_ok "install screen with hostile values" ASK_AT_INSTALL=1 DISK= NETBIRD_SETUPKEY=k NETBIRD_MANAGEMENT_URL="$url" \
	SSH_KEYS="${good_key% *} a @@ASK_SECTION@@ %include x"
value_is NETBIRD_URL "$url" "hostile URL comes back byte-exact"
grep -qF 'a @@ASK_SECTION@@ %include x"' "$ks" && ok "token in an SSH key comment stays text" || bad "token in an SSH key comment stays text"
[[ "$(grep -c '^%pre ' "$ks")" == 2 && "$(grep -c '^%post ' "$ks")" == 1 && "$(grep -c '^%end$' "$ks")" == 3 ]] && ok "hostile URL keeps the section structure" || bad "hostile URL keeps the section structure"
ask_pre | bash -n && ok "hostile values: script parses" || bad "hostile values: script parses"

# Run the rendered script, as the installer does. Files replace /dev, /run and /tmp,
# and false tools replace the hardware. The environment plays a hostile kernel
# command line. "fa.text" selects the text screen.
sim="$work/sim"
mkdir -p "$sim/bin" "$sim/out"
for tool in chvt udevadm systemctl journalctl; do
	printf '#!/bin/sh\nexit 0\n' >"$sim/bin/$tool"
done
printf '#!/bin/sh\necho %s\n' "'KNAME=\"vda\" PKNAME=\"\" TYPE=\"disk\" RM=\"0\" RO=\"0\" TRAN=\"\" ROTA=\"1\" SIZE=\"64424509440\" FSTYPE=\"\" LABEL=\"\" MODEL=\"\"'" >"$sim/bin/lsblk"
chmod +x "$sim/bin/"*
printf 'agent1\n1\nerase\n' >"$sim/in"
echo 'inst.ks=hd:LABEL=x:/installer.ks inst.text fa.text quiet' >"$sim/cmdline"
# The test overrides go in after the rendered script dropped all FA_ASK_ names.
overrides="export FA_ASK_TTY_IN=$sim/in FA_ASK_TTY_OUT=$sim/screen FA_ASK_OUT_DIR=$sim/out FA_ASK_KMSG=$sim/kmsg FA_ASK_CMDLINE=$sim/cmdline"
ask_pre | sed -e "s|^fa_dir=/run/fa-install\$|fa_dir=$sim/run|" -e "s|^exec bash |$overrides\\nexec bash |" >"$sim/pre.sh"
# Never run it with a real path left in it.
if ! grep -qxF "fa_dir=$sim/run" "$sim/pre.sh" || ! grep -qxF "$overrides" "$sim/pre.sh" || grep -qF /run/fa-install "$sim/pre.sh"; then
	bad "cannot prepare the simulated run"
else
	rc=0
	env -i PATH="$sim/bin:$PATH" FA_ASK_IMAGE=evil FA_ASK_MIN_BYTES=1 FA_ASK_TTY_IN=/dev/null FA_ASK_TTY_OUT=/dev/null \
		FA_ASK_OUT_DIR=/nonexistent FA_ASK_KMSG=/dev/null FA_ASK_LSBLK_CMD=false FA_ASK_CMDLINE=/dev/null \
		timeout 20 bash "$sim/pre.sh" >/dev/null 2>"$sim/stderr" || rc=$?
	if ((rc == 0)) && [[ "$(<"$sim/out/fa-network.ks")" == "network --bootproto=dhcp --activate --hostname=agent1" &&
		"$(<"$sim/out/fa-disk.ks")" == "ignoredisk --only-use=vda" ]]; then
		ok "rendered script writes the two files, environment ignored"
	else
		bad "rendered script: rc=$rc $(<"$sim/stderr")"
	fi
	[[ "$(stat -c %a "$sim/run" "$sim/run/ask.sh" "$sim/run/gui.py" "$sim/run/launch.sh" | tr '\n' ' ')" == "700 700 700 700 " ]] && ok "the screen files and their directory are 0700" || bad "screen file modes"
	for f in "${screen_files[@]}"; do
		cmp -s "$sim/run/$f" "kickstart/$f" && ok "rendered script decodes $f byte-exact" || bad "rendered script decodes $f"
	done
	grep -qF 'Image     : ghcr.io/dusansimic/fedora-agentic:stable (signature checked)' "$sim/screen" && ok "rendered script shows the real image" || bad "rendered script shows the real image"
	grep -qF 'joins on first boot (https://x/"' "$sim/screen" && ok "rendered script shows the URL" || bad "rendered script shows the URL"
	grep -q $'\x1b' "$sim/screen" && bad "escape byte on the screen" || ok "no escape byte on the screen"
	[[ ! -e "$work/pwned" ]] && ok "hostile URL ran no command" || bad "hostile URL ran no command"
fi

# --- Kickstart syntax (optional)
if command -v ksvalidator >/dev/null; then
	for s in 0 1; do
		render SIGNED=$s TAILSCALE_AUTHKEY=k && ksvalidator -v F45 "$ks" >/dev/null && ok "ksvalidator SIGNED=$s" || bad "ksvalidator SIGNED=$s"
		render SIGNED=$s ASK_AT_INSTALL=1 DISK= && ksvalidator -v F45 "$ks" >/dev/null && ok "ksvalidator install screen SIGNED=$s" || bad "ksvalidator install screen SIGNED=$s"
		render SIGNED=$s ASK_AT_INSTALL=1 DISK= TAILSCALE_AUTHKEY=k NETBIRD_SETUPKEY=k && ksvalidator -v F45 "$ks" >/dev/null && ok "ksvalidator install screen with keys SIGNED=$s" || bad "ksvalidator install screen with keys SIGNED=$s"
	done
else
	echo "skip ksvalidator not installed"
fi

if ((fails)); then
	echo "$fails test(s) failed" >&2
	exit 1
fi
echo "all kickstart render tests passed"
