#!/usr/bin/env bash
# Render the Kickstart file for a fedora-agentic install. See kickstart/README.md.
# Every value is checked with a strict allow-list before it goes into the file.
set -euo pipefail

orig_dir="$PWD"
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# A "&" in a replacement must stay a plain character (bash 5.2 patsub_replacement).
shopt -u patsub_replacement 2>/dev/null || true
export LC_ALL=C

own_repo=ghcr.io/dusansimic/fedora-agentic

die() {
	echo "render-kickstart: $*" >&2
	exit 1
}

# Make a user-given path absolute, because this script changes directory.
abs() {
	case "$1" in
		/*) printf '%s' "$1" ;;
		*) printf '%s/%s' "$orig_dir" "$1" ;;
	esac
}

b64() { printf '%s' "$1" | base64 | tr -d '\n'; }

# --- Who selects the host name and the disk: this script, or the install screen
ask="${ASK_AT_INSTALL:-0}"
[[ "$ask" == 0 || "$ask" == 1 ]] || die "ASK_AT_INSTALL must be 0 or 1"
if [[ "$ask" == 1 ]]; then
	# A value here would be lost without a message.
	[[ -z "${DISK:-}" ]] || die "DISK must be empty with ASK_AT_INSTALL=1: the install screen asks for the disk"
	[[ -z "${INSTALL_HOSTNAME:-}" ]] || die "INSTALL_HOSTNAME must be empty with ASK_AT_INSTALL=1: the install screen asks for it"
fi
# The files of the install screen: the rules and the text screen, the window, and
# the program that selects one of the two.
screen_files=(ask.sh gui.py launch.sh)
if [[ "$ask" == 1 ]]; then
	for f in "${screen_files[@]}"; do
		[[ -f "kickstart/$f" && -r "kickstart/$f" && -s "kickstart/$f" ]] || die "install screen file is missing or empty: kickstart/$f"
	done
fi

# --- Host name
host="${INSTALL_HOSTNAME:-fedora-agentic}"
label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
[[ ${#host} -le 64 && "$host" =~ ^$label(\.$label)*$ ]] || die "bad INSTALL_HOSTNAME: $host"

# --- Disk (required). ignoredisk accepts lists and globs, so only plain names pass.
disk="${DISK:-}"
if [[ "$ask" == 0 ]]; then
	[[ -n "$disk" ]] || die "DISK is required (for example nvme0n1, sda or disk/by-id/...). The disk is erased completely"
	disk="${disk#/dev/}"
	if [[ "$disk" =~ ^(nvme[0-9]+n[0-9]+|sd[a-z]+|vd[a-z]+|xvd[a-z]+|mmcblk[0-9]+)$ ]]; then
		:
	elif [[ "$disk" =~ ^disk/by-id/([A-Za-z0-9._:+-]+)$ && "${BASH_REMATCH[1]}" != . && "${BASH_REMATCH[1]}" != .. ]]; then
		:
	else
		die "bad DISK: use a plain name (nvme0n1, sda, vda) or disk/by-id/NAME. No lists, spaces or globs"
	fi
fi

# --- Admin user
admin="${ADMIN_USER:-alice}"
[[ "$admin" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "bad ADMIN_USER: $admin"
[[ "$admin" != root ]] || die "ADMIN_USER must not be root"

# --- Swap (MiB). 0 means no swap partition.
swap="${SWAP_SIZE:-16384}"
[[ "$swap" =~ ^(0|[1-9][0-9]{0,7})$ ]] || die "SWAP_SIZE must be an integer in MiB (0 = no swap)"
swap_line=""
((swap == 0)) || swap_line="part swap --size=$swap"

# --- Action after the install
end_action="${END_ACTION:-reboot}"
[[ "$end_action" == reboot || "$end_action" == poweroff ]] || die "END_ACTION must be reboot or poweroff"

# --- Image reference: registry[:port]/path[:tag][@digest]
image_ref="${IMAGE_REF:-$own_repo:stable}"
[[ "$image_ref" =~ ^[A-Za-z0-9._:/@-]+$ ]] || die "bad IMAGE_REF: $image_ref"
repo="${image_ref%%@*}"
if [[ "$image_ref" == *@* ]]; then
	[[ "${image_ref#*@}" =~ ^sha(256:[0-9a-f]{64}|512:[0-9a-f]{128})$ ]] || die "bad digest in IMAGE_REF"
fi
[[ "$repo" == */* ]] || die "IMAGE_REF needs a registry host, for example ghcr.io/user/name:tag"
last="${repo##*/}"
[[ "$last" != *:* ]] || repo="${repo%:*}"
registry="${repo%%/*}"
[[ "$registry" == *[.:]* || "$registry" == localhost ]] || die "IMAGE_REF needs a registry host, for example ghcr.io/user/name:tag"
[[ "$repo" =~ ^[a-z0-9]([a-z0-9._:/-]*[a-z0-9])?$ ]] || die "bad repository in IMAGE_REF: $repo"
# A port in the registry part means a test registry on plain HTTP.
insecure=0
[[ "$registry" != *:* ]] || insecure=1

# --- Signature check
signed="${SIGNED:-1}"
[[ "$signed" == 0 || "$signed" == 1 ]] || die "SIGNED must be 0 or 1"
signed_identity="${SIGNED_IDENTITY:-}"
[[ -z "$signed_identity" || "$signed_identity" =~ ^[a-z0-9]([a-z0-9._:/-]*[a-z0-9])?/[a-z0-9._/-]+$ ]] || die "bad SIGNED_IDENTITY: use a repository name"
pub_b64=""
if [[ "$signed" == 1 ]]; then
	pub="$(abs "${COSIGN_PUB:-keys/cosign.pub}")"
	[[ -f "$pub" && -r "$pub" ]] || die "public key not found: $pub. Put the cosign public key there, or set SIGNED=0 for an unsigned image"
	[[ "$(stat -c %s "$pub")" -le 4096 ]] || die "public key file is too big: $pub"
	pub_text="$(<"$pub")"
	[[ "$pub_text" =~ ^-----BEGIN\ PUBLIC\ KEY-----$'\n'[A-Za-z0-9+/=$'\n']+$'\n'-----END\ PUBLIC\ KEY-----$ ]] || die "not a PEM public key: $pub"
	pub_b64="$(b64 "$pub_text"$'\n')"
else
	echo "render-kickstart: WARNING: SIGNED=0. The install does NOT check the image signature." >&2
fi

# --- SSH keys: SSH_KEYS (one per line) and/or SSH_KEY_FILE
keys_raw="${SSH_KEYS:-}"
if [[ -n "${SSH_KEY_FILE:-}" ]]; then
	kf="$(abs "$SSH_KEY_FILE")"
	[[ -r "$kf" ]] || die "cannot read SSH_KEY_FILE: $kf"
	keys_raw+=$'\n'"$(<"$kf")"
fi
key_re='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/]+={0,3}( [^"\\[:cntrl:]]+)?$'
sshkey_lines=""
nkeys=0
while IFS= read -r line; do
	line="${line#"${line%%[![:space:]]*}"}"
	line="${line%"${line##*[![:space:]]}"}"
	[[ -z "$line" || "$line" == \#* ]] && continue
	[[ "$line" =~ $key_re ]] || die "not a valid SSH public key (no double quotes, backslashes or control characters allowed): ${line:0:24}..."
	# A broken key would lock you out after the install.
	ssh-keygen -l -f - <<<"$line" >/dev/null 2>&1 || die "ssh-keygen cannot read this SSH public key: ${line:0:24}..."
	sshkey_lines+="sshkey --username=$admin \"$line\""$'\n'
	nkeys=$((nkeys + 1))
done <<<"$keys_raw"
((nkeys > 0)) || die "no SSH key: set SSH_KEYS or SSH_KEY_FILE"
sshkey_lines="${sshkey_lines%$'\n'}"

# --- Password hash (optional). Without it the user has no password, and SSH keys still work.
hash="${PASSWORD_HASH:-}"
user_password=""
if [[ -n "$hash" ]]; then
	[[ "$hash" =~ ^\$[A-Za-z0-9./$=,+-]+$ ]] || die "PASSWORD_HASH must be a crypt hash (mkpasswd -m yescrypt)"
	user_password=" --password=$hash --iscrypted"
fi

# --- Script parts. All file content is base64.
nl=$'\n'
# put_line MODE PATH VALUE
put_line() { printf 'put %s %s %s\n' "$1" "$2" "$(b64 "$3")"; }

policy_json() { # $1 = 1: also permit the other transports (policy for the host)
	local ident='{"type":"matchRepository"}'
	if [[ -n "$signed_identity" ]]; then
		ident="{\"type\":\"exactRepository\",\"dockerRepository\":\"$signed_identity\"}"
	fi
	local entry="\"$repo\":[{\"type\":\"sigstoreSigned\",\"keyPaths\":[\"$pub_dst\"],\"signedIdentity\":$ident}]"
	local any='[{"type":"insecureAcceptAnything"}]'
	if (($1)); then
		printf '{"default":[{"type":"reject"}],"transports":{"docker":{"":%s,%s}' "$any" "$entry"
		local t
		for t in docker-daemon atomic containers-storage dir oci oci-archive docker-archive tarball; do
			printf ',"%s":{"":%s}' "$t" "$any"
		done
		printf '}}\n'
	else
		printf '{"default":[{"type":"reject"}],"transports":{"docker":{%s}}}\n' "$entry"
	fi
}

pub_dst=/etc/pki/containers/fedora-agentic-install.pub
reg_conf=/etc/containers/registries.conf.d/99-fedora-agentic-insecure.conf
reg_dir=/etc/containers/registries.d/99-fedora-agentic-install.yaml

pre_body=""
post_body=""
if ((insecure)); then
	reg_text="[[registry]]${nl}location = \"$registry\"${nl}insecure = true${nl}"
	pre_body+="$(put_line 0644 "$reg_conf" "$reg_text")$nl"
	post_body+="$(put_line 0644 "$reg_conf" "$reg_text")$nl"
fi
ostree_opts=""
if [[ "$signed" == 1 ]]; then
	sig_text="docker:${nl}  $repo:${nl}    use-sigstore-attachments: true${nl}"
	# The installer accepts only our repository. Nothing else is permitted.
	pre_body+="put 0644 $pub_dst $pub_b64$nl"
	pre_body+="$(put_line 0644 "$reg_dir" "$sig_text")$nl"
	pre_body+="$(put_line 0644 /etc/containers/policy.json "$(policy_json 0)$nl")$nl"
	# Our own image carries key, registry entry and policy. Other repositories need them on the host.
	if [[ "$repo" != "$own_repo" ]]; then
		post_body+="put 0644 $pub_dst $pub_b64$nl"
		post_body+="$(put_line 0644 "$reg_dir" "$sig_text")$nl"
		post_body+="$(put_line 0644 /etc/containers/policy.json "$(policy_json 1)$nl")$nl"
	fi
else
	ostree_opts=" --no-signature-verification"
fi

# VPN secrets: directory 0700, files 0600.
secret_lines=""
add_secret() { # file name, value
	[[ -z "$2" ]] || secret_lines+="$(put_line 0600 "/etc/fedora-agentic/secrets/$1" "$2")$nl"
}
add_secret tailscale.authkey "${TAILSCALE_AUTHKEY:-}"
add_secret tailscale.args "${TAILSCALE_ARGS:-}"
add_secret netbird.setupkey "${NETBIRD_SETUPKEY:-}"
add_secret netbird.management-url "${NETBIRD_MANAGEMENT_URL:-}"
if [[ -n "$secret_lines" ]]; then
	post_body+="(umask 022 && mkdir -p /etc/fedora-agentic)${nl}(umask 077 && mkdir -p -m 0700 /etc/fedora-agentic/secrets)${nl}${secret_lines}"
fi

pre_body="${pre_body%"$nl"}"
post_body="${post_body%"$nl"}"
[[ -n "$pre_body" ]] || pre_body=":"
[[ -n "$post_body" ]] || post_body=":"

# --- Host name and disk lines, and the install screen
network_line="network --bootproto=dhcp --activate --hostname=$host"
disk_line="ignoredisk --only-use=$disk"
ask_section=""
out_name="$host"
if [[ "$ask" == 1 ]]; then
	# The install screen writes these files before Anaconda reads the command section.
	network_line="%include /tmp/fa-network.ks"
	disk_line="%include /tmp/fa-disk.ks"
	out_name=installer

	ask_values=""
	ask_value() { ask_values+="FA_ASK_$1=\"\$(val '$(b64 "$2")')\"$nl"; }
	# The screen gets the VPN state, never a key.
	netbird=0 netbird_url="" tailscale=0
	if [[ -n "${NETBIRD_SETUPKEY:-}" ]]; then
		netbird=1
		netbird_url="${NETBIRD_MANAGEMENT_URL:-}"
	fi
	[[ -z "${TAILSCALE_AUTHKEY:-}" ]] || tailscale=1
	ask_value IMAGE "$image_ref"
	ask_value SIGNED "$signed"
	ask_value ADMIN "$admin"
	# Smallest disk: swap plus 32 GiB.
	ask_value MIN_BYTES "$((swap * 1048576 + 32 * 1073741824))"
	ask_value NETBIRD "$netbird"
	ask_value NETBIRD_URL "$netbird_url"
	ask_value TAILSCALE "$tailscale"

	# All files are base64, so no line of them can end the section or look like a token.
	ask_files=""
	for f in "${screen_files[@]}"; do
		ask_files+="put_app $f $(base64 <"kickstart/$f" | tr -d '\n')$nl"
	done

	read -r -d '' ask_head <<'HEAD' || true
# A kernel argument "name=value" arrives here as an environment variable. Drop all
# FA_ASK_ names, so no argument can set a value or a test override of the screen.
unset "${!FA_ASK_@}"
set -eo pipefail
# The installer has no base64 command, but it has Python.
val() { printf '%s' "$1" | python3 -c 'import base64, sys; sys.stdout.buffer.write(base64.b64decode(sys.stdin.read()))'; }
HEAD
	read -r -d '' ask_dir <<'DIR' || true
export "${!FA_ASK_@}"
fa_dir=/run/fa-install
(umask 077 && mkdir -p "$fa_dir")
chmod 700 "$fa_dir"
# put_app NAME BASE64
put_app() {
	(umask 077 && val "$2" >"$fa_dir/$1")
	chmod 700 "$fa_dir/$1"
}
DIR
	ask_section="$nl$nl# The install screen. It asks for the host name and the disk, and writes the files of"
	ask_section+="$nl# the two include lines above.$nl%pre --interpreter /bin/bash --erroronfail$nl"
	ask_section+="$ask_head$nl$ask_values$ask_dir$nl${ask_files}exec bash \"\$fa_dir/launch.sh\"$nl%end"
fi

# --- Fill the template
out_dir="${OUT_DIR:-.state}"
[[ "$out_dir" == /* ]] || out_dir="$orig_dir/$out_dir"
out="$out_dir/$out_name.ks"
mkdir -p "$out_dir"
umask 077
tmp="$(mktemp "$out_dir/.render.XXXXXX")"
trap 'rm -f -- "$tmp"' EXIT

tpl="$(<kickstart/fedora-agentic.ks.tmpl)"
tpl="${tpl//@@NETWORK_LINE@@/$network_line}"
tpl="${tpl//@@DISK_LINE@@/$disk_line}"
tpl="${tpl//@@SWAP_LINE@@/$swap_line}"
tpl="${tpl//@@ADMIN_USER@@/$admin}"
tpl="${tpl//@@USER_PASSWORD@@/$user_password}"
tpl="${tpl//@@IMAGE_REF@@/$image_ref}"
tpl="${tpl//@@OSTREE_OPTS@@/$ostree_opts}"
tpl="${tpl//@@END_ACTION@@/$end_action}"
tpl="${tpl//@@PRE_BODY@@/$pre_body}"
tpl="${tpl//@@POST_BODY@@/$post_body}"
# The token goes with its line break, so an empty section leaves no empty line.
tpl="${tpl//$'\n'@@ASK_SECTION@@/$ask_section}"
# Last, because an SSH key comment may hold any text, also a token.
tpl="${tpl//@@SSHKEY_LINES@@/$sshkey_lines}"
printf '%s\n' "$tpl" >"$tmp"

chmod 600 "$tmp"
mv -f -- "$tmp" "$out"
echo "$out"
