#!/usr/bin/env bash
# Tailscale static binaries (D8). Same signature chain as Tailscale's own
# updater (clientupdate/distsign): root key -> distsign.pub -> tarball.
set -euo pipefail
url=https://pkgs.tailscale.com
min_version=1.106.6
roots=("Psrabv2YNiEDhPlnLVSMtB5EKACm7zxvKxfvYD4i7X8=" "ZjjKhUHBtLNRSO1dhOTjrXJGJ8lDe1594WM2XDuheVQ=")
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
get() { curl -fsSL --retry 3 -o "$work/$2" "$url/$1"; }

# verify KEY_BASE64 MESSAGE_FILE SIGNATURE_FILE (raw Ed25519)
verify() {
	{
		printf '\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00'
		base64 -d <<<"$1"
	} >"$work/key.der"
	openssl pkeyutl -verify -pubin -keyform DER -inkey "$work/key.der" \
		-rawin -in "$2" -sigfile "$3" >/dev/null 2>&1
}
# verify_any MESSAGE_FILE SIGNATURE_FILE KEY...
verify_any() {
	local msg="$1" sig="$2" k
	shift 2
	for k in "$@"; do verify "$k" "$msg" "$sig" && return 0; done
	echo "Tailscale signature check failed: ${msg##*/}" >&2
	return 1
}

version="$(curl -fsSL --retry 3 "$url/stable/?mode=json" | jq -er .TarballsVersion)"
[[ "$version" =~ ^[0-9]+\.([0-9]+)\.[0-9]+$ ]]
# The version list has no signature, and old releases have a valid one. Refuse
# a version below min_version, and an unstable one (odd minor number).
if ((BASH_REMATCH[1] % 2)) || [[ "$(printf '%s\n' "$min_version" "$version" | sort -V | head -n1)" != "$min_version" ]]; then
	echo "Tailscale version $version refused (minimum $min_version, stable only)" >&2
	exit 1
fi
name="tailscale_${version}_amd64"
get distsign.pub distsign.pub
get distsign.pub.sig distsign.pub.sig
get "stable/$name.tgz" pkg.tgz
get "stable/$name.tgz.sig" pkg.tgz.sig

verify_any "$work/distsign.pub" "$work/distsign.pub.sig" "${roots[@]}"
mapfile -t keys < <(grep -v -- '-----' "$work/distsign.pub")
# Signed message: BLAKE2s-256 digest, then the file size as 8 bytes little-endian.
{
	openssl dgst -blake2s256 -binary "$work/pkg.tgz"
	size="$(stat -c %s "$work/pkg.tgz")"
	for i in 0 1 2 3 4 5 6 7; do printf %b "\\x$(printf %02x $(((size >> (8 * i)) & 255)))"; done
} >"$work/pkg.msg"
verify_any "$work/pkg.msg" "$work/pkg.tgz.sig" "${keys[@]}"
echo "Tailscale $version: signature OK"

tar -xzf "$work/pkg.tgz" -C "$work" --no-same-owner
src="$work/$name"
install -m 0755 "$src/tailscale" "$src/tailscaled" /usr/bin/
install -m 0644 "$src"/systemd/*.service "$src"/systemd/*.target /usr/lib/systemd/system/
install -Dm 0644 "$src/systemd/tailscaled.defaults" /etc/default/tailscaled
