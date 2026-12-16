#!/usr/bin/env bash
# Trust our own cosign key for ghcr.io/dusansimic/fedora-agentic.
# fedora-bootc ships its policy in /usr/share/containers/policy.json with default
# insecureAcceptAnything, and bootc refuses that. A file in /etc replaces the
# vendor file completely, so we write our own policy with default reject.
# 99-cleanup.sh does not touch this file. Without a key we write no policy.
set -euo pipefail

repo="ghcr.io/dusansimic/fedora-agentic"
pub_src=/ctx/keys/cosign.pub
pub_dst=/etc/pki/containers/fedora-agentic.pub
vendor=/usr/share/containers/policy.json
policy=/etc/containers/policy.json

if [[ ! -f "$pub_src" ]]; then
	echo "WARNING: keys/cosign.pub is missing. Image signature policy NOT configured." >&2
	echo "WARNING: This is fine for local builds. CI refuses to publish without it." >&2
	exit 0
fi

[[ -f "$vendor" ]] || {
	echo "ERROR: vendor policy $vendor is missing" >&2
	exit 1
}

install -Dpm 0644 "$pub_src" "$pub_dst"

tmp="$(mktemp)"
jq --arg repo "$repo" --arg key "$pub_dst" '
	([{type: "insecureAcceptAnything"}]) as $any
	| .default = [{type: "reject"}]
	| .transports.docker[""] = $any
	| reduce ("docker-daemon", "atomic", "containers-storage", "dir", "oci",
		"oci-archive", "docker-archive", "tarball") as $t
		(.; .transports[$t][""] = $any)
	| .transports.docker[$repo] = [{
		type: "sigstoreSigned",
		keyPaths: [$key],
		signedIdentity: {type: "matchRepository"}
	}]' "$vendor" >"$tmp"
install -Dm 0644 "$tmp" "$policy"
rm -f "$tmp"

jq -e --arg repo "$repo" '.transports.docker[$repo][0].type == "sigstoreSigned"' "$policy" >/dev/null
echo "Signature policy written for $repo"
