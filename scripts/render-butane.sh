#!/usr/bin/env bash
# Render the Ignition file for a fedora-agentic install. See butane/README.md.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

die() {
	echo "render-butane: $*" >&2
	exit 1
}

# Quote a string as a YAML double-quoted scalar (JSON string rules).
yq_str() {
	local s="$1"
	s="${s//\\/\\\\}"
	s="${s//\"/\\\"}"
	s="${s//$'\n'/\\n}"
	s="${s//$'\r'/\\r}"
	s="${s//$'\t'/\\t}"
	printf '"%s"' "$s"
}

# HOSTNAME is set by bash itself, so only an exported value counts.
host="${BUTANE_HOSTNAME:-$(printenv HOSTNAME || true)}"
host="${host:-fedora-agentic}"
[[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "bad hostname: $host"

image_ref="${IMAGE_REF:-ghcr.io/dusansimic/fedora-agentic:stable}"
[[ "$image_ref" =~ ^[A-Za-z0-9._:/@-]+$ ]] || die "bad IMAGE_REF: $image_ref"
signed="${SIGNED:-1}"
[[ "$signed" == 0 || "$signed" == 1 ]] || die "SIGNED must be 0 or 1"

# A port in the registry part (host:port) means a test registry on plain HTTP.
registry="${image_ref%%/*}"
insecure=0
if [[ "$image_ref" == */* && "$registry" == *:* ]]; then
	insecure=1
	[[ "$signed" == 0 ]] || die "IMAGE_REF uses an insecure registry ($registry): set SIGNED=0"
fi

# SSH keys: SSH_KEYS (one per line) and/or SSH_KEY_FILE.
keys_raw="${SSH_KEYS:-}"
if [[ -n "${SSH_KEY_FILE:-}" ]]; then
	[[ -r "$SSH_KEY_FILE" ]] || die "cannot read SSH_KEY_FILE: $SSH_KEY_FILE"
	keys_raw+=$'\n'"$(<"$SSH_KEY_FILE")"
fi
keys=()
while IFS= read -r line; do
	line="${line#"${line%%[![:space:]]*}"}"
	line="${line%"${line##*[![:space:]]}"}"
	[[ -z "$line" || "$line" == \#* ]] && continue
	[[ "$line" =~ ^(ssh-|ecdsa-|sk-) ]] || die "not an SSH public key: ${line:0:20}..."
	keys+=("$line")
done <<<"$keys_raw"
((${#keys[@]} > 0)) || die "no SSH key: set SSH_KEYS or SSH_KEY_FILE"

hash="${PASSWORD_HASH:-}"
[[ -z "$hash" || "$hash" =~ ^\$[^[:space:]]+$ ]] || die "PASSWORD_HASH must be a crypt hash (mkpasswd -m yescrypt)"

out_dir=.state
out="$out_dir/$host.ign"
mkdir -p "$out_dir"
umask 077
tmp="$(mktemp "$out_dir/.render.XXXXXX")"
trap 'rm -f -- "$tmp"' EXIT

files=()
add_file() { # path, mode, content
	files+=("    - path: $1" "      mode: $2" "      overwrite: true" "      contents:" "        inline: $(yq_str "$3")")
}
add_secret() { # name, value
	files+=("    - path: /etc/fedora-agentic/secrets/$1" "      mode: 0600" "      user:" "        name: root" "      group:" "        name: root" "      contents:" "        inline: $(yq_str "$2"$'\n')")
}

{
	echo "variant: fcos"
	echo "version: 1.4.0"
	echo "passwd:"
	echo "  users:"
	echo "    - name: core"
	echo "      ssh_authorized_keys:"
	for k in "${keys[@]}"; do echo "        - $(yq_str "$k")"; done
	[[ -z "$hash" ]] || echo "      password_hash: $(yq_str "$hash")"
} >"$tmp"

add_file /etc/hostname 0644 "$host"$'\n'
if ((insecure)); then
	add_file /etc/containers/registries.conf.d/99-fedora-agentic-insecure.conf 0644 "[[registry]]
location = \"$registry\"
insecure = true
"
fi
[[ -z "${TAILSCALE_AUTHKEY:-}" ]] || add_secret tailscale.authkey "$TAILSCALE_AUTHKEY"
[[ -z "${TAILSCALE_ARGS:-}" ]] || add_secret tailscale.args "$TAILSCALE_ARGS"
[[ -z "${NETBIRD_SETUPKEY:-}" ]] || add_secret netbird.setupkey "$NETBIRD_SETUPKEY"
[[ -z "${NETBIRD_MANAGEMENT_URL:-}" ]] || add_secret netbird.management-url "$NETBIRD_MANAGEMENT_URL"

{
	echo "storage:"
	echo "  directories:"
	echo "    - path: /etc/fedora-agentic-autorebase"
	echo "      mode: 0754"
	if [[ -n "${TAILSCALE_AUTHKEY:-}${TAILSCALE_ARGS:-}${NETBIRD_SETUPKEY:-}${NETBIRD_MANAGEMENT_URL:-}" ]]; then
		echo "    - path: /etc/fedora-agentic/secrets"
		echo "      mode: 0700"
		echo "      user:"
		echo "        name: root"
		echo "      group:"
		echo "        name: root"
	fi
	echo "  files:"
	printf '%s\n' "${files[@]}"
} >>"$tmp"

signed_unit=""
((signed)) && signed_unit="$(<butane/signed-unit.tmpl)"
tpl="$(<butane/fedora-agentic.bu.tmpl)"
tpl="${tpl//@@SIGNED_UNIT@@/$signed_unit}"
tpl="${tpl//@@IMAGE_REF@@/$image_ref}"
printf '%s\n' "$tpl" >>"$tmp"

butane --pretty --strict --output "$out" "$tmp"
chmod 600 "$out"
echo "$out"
