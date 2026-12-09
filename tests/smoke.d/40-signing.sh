#!/usr/bin/env bash
# P5 checks. Runs inside the image.
set -euo pipefail

repo="ghcr.io/dusansimic/fedora-agentic"
policy=/etc/containers/policy.json

jq -e . "$policy" >/dev/null
jq -e '.transports.docker["ghcr.io/ublue-os"][0].type == "sigstoreSigned"' "$policy" >/dev/null
jq -e '.transports.docker | has("")' "$policy" >/dev/null

if [[ -f /etc/pki/containers/fedora-agentic.pub ]]; then
	jq -e --arg repo "$repo" '
		.transports.docker[$repo][0]
		| .type == "sigstoreSigned"
		and .keyPaths == ["/etc/pki/containers/fedora-agentic.pub"]
		and .signedIdentity.type == "matchRepository"' "$policy" >/dev/null
	echo "signing: policy entry present"
else
	if jq -e --arg repo "$repo" '.transports.docker | has($repo)' "$policy" >/dev/null; then
		echo "FAIL: policy entry without public key" >&2
		exit 1
	fi
	echo "signing: no public key in this build (local build), policy entry skipped"
fi

grep -q 'use-sigstore-attachments: true' /etc/containers/registries.d/fedora-agentic.yaml
echo "signing smoke OK"
