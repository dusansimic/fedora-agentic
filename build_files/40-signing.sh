#!/usr/bin/env bash
# Trust our own cosign key for ghcr.io/dusansimic/fedora-agentic.
# uCore ships /etc/containers/policy.json (no /usr/etc copy), so we edit it in place.
# 99-cleanup.sh does not touch this file.
set -euo pipefail

repo="ghcr.io/dusansimic/fedora-agentic"
pub_src=/ctx/keys/cosign.pub
pub_dst=/etc/pki/containers/fedora-agentic.pub
policy=/etc/containers/policy.json

if [[ ! -f "$pub_src" ]]; then
	echo "WARNING: keys/cosign.pub is missing. Image signature policy NOT configured." >&2
	echo "WARNING: This is fine for local builds. CI refuses to publish without it." >&2
	exit 0
fi

install -Dpm 0644 "$pub_src" "$pub_dst"

tmp="$(mktemp)"
jq --arg repo "$repo" --arg key "$pub_dst" '
	.transports.docker[$repo] = [{
		type: "sigstoreSigned",
		keyPaths: [$key],
		signedIdentity: {type: "matchRepository"}
	}]' "$policy" >"$tmp"
install -m 0644 "$tmp" "$policy"
rm -f "$tmp"

jq -e --arg repo "$repo" '.transports.docker[$repo][0].type == "sigstoreSigned"' "$policy" >/dev/null
echo "Signature policy added for $repo"
