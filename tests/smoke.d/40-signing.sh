#!/usr/bin/env bash
# P2 checks. Runs inside the image.
set -euo pipefail

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

repo="ghcr.io/dusansimic/fedora-agentic"
policy=/etc/containers/policy.json
script=/usr/libexec/fedora-agentic/enforce-signature
unit=fedora-agentic-enforce-signature.service

if [[ -f /etc/pki/containers/fedora-agentic.pub ]]; then
	jq -e . "$policy" >/dev/null
	jq -e '.default == [{"type": "reject"}]' "$policy" >/dev/null || fail "default is not reject"
	# Every normal transport needs an "" entry, or local tools fail.
	for t in docker docker-daemon atomic containers-storage dir oci oci-archive docker-archive tarball; do
		jq -e --arg t "$t" '.transports[$t][""] == [{"type": "insecureAcceptAnything"}]' "$policy" >/dev/null ||
			fail "transport $t has no \"\" entry"
	done
	jq -e --arg repo "$repo" '
		.transports.docker[$repo][0]
		| .type == "sigstoreSigned"
		and .keyPaths == ["/etc/pki/containers/fedora-agentic.pub"]
		and .signedIdentity.type == "matchRepository"' "$policy" >/dev/null || fail "no entry for $repo"
	echo "signing: policy present"
else
	[[ ! -e "$policy" ]] || fail "policy exists without a public key"
	echo "signing: no public key in this build (local build), no policy"
fi

grep -q 'use-sigstore-attachments: true' /etc/containers/registries.d/fedora-agentic.yaml

# The first-boot unit.
[[ -L /etc/systemd/system/multi-user.target.wants/$unit ]] || fail "$unit is not enabled"
systemd-analyze verify "/usr/lib/systemd/system/$unit" || fail "systemd-analyze verify failed"

# Test the script with a fake bootc and a fake policy.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
cat >"$work/bin/bootc" <<'FAKE'
#!/usr/bin/env bash
if [[ "$1" == status ]]; then
	cat "$FAKE_STATUS"
else
	echo "$*" >>"$FAKE_CALLS"
fi
FAKE
chmod +x "$work/bin/bootc"

# status IMAGE SIGNATURE_JSON [STAGED_SIGNATURE_JSON]: write a fake status file.
status() {
	jq -n --arg image "$1" --argjson sig "$2" --argjson staged "${3:-null}" '
		{status: {booted: {image: {image: {image: $image, transport: "registry", signature: $sig}}},
		staged: (if $staged == null then null else
			{image: {image: {image: $image, transport: "registry", signature: $staged}}} end)}}' >"$work/status.json"
}

cat >"$work/policy.json" <<'JSON'
{"default":[{"type":"reject"}],"transports":{"docker":{
"ghcr.io/example/app":[{"type":"sigstoreSigned","keyPaths":["/k"]}],
"10.0.2.2:5000/name":[{"type":"sigstoreSigned","keyPaths":["/k"]}],
"ghcr.io/example/open":[{"type":"insecureAcceptAnything"}]}}}
JSON

# run_script EXPECTED_CALLS...: run the script, compare the recorded bootc calls.
run_script() {
	local expect=("$@")
	: >"$work/calls"
	PATH="$work/bin:$PATH" FAKE_STATUS="$work/status.json" FAKE_CALLS="$work/calls" \
		POLICY="$work/policy.json" bash "$script"
	local got
	mapfile -t got <"$work/calls"
	[[ "${got[*]}" == "${expect[*]}" ]] || fail "bootc calls: [${got[*]}], expected [${expect[*]}]"
}

status ghcr.io/example/app:stable null
run_script "switch --enforce-container-sigpolicy ghcr.io/example/app:stable"
status ghcr.io/example/app@sha256:abcd null
run_script "switch --enforce-container-sigpolicy ghcr.io/example/app@sha256:abcd"
status 10.0.2.2:5000/name:test null
run_script "switch --enforce-container-sigpolicy 10.0.2.2:5000/name:test"
status 10.0.2.2:5000/name null
run_script "switch --enforce-container-sigpolicy 10.0.2.2:5000/name"
# Already verified: booted, or staged for the same image.
status ghcr.io/example/app:stable '"containerPolicy"'
run_script
status ghcr.io/example/app:stable null '"containerPolicy"'
run_script
# The admin staged another image: keep it.
jq '.status.staged.image.image = {image: "ghcr.io/example/app:latest", transport: "registry", signature: null}' \
	"$work/status.json" >"$work/s2" && mv "$work/s2" "$work/status.json"
run_script
# No signature entry, or an entry that is not sigstoreSigned.
status ghcr.io/example/other:stable null
run_script
status ghcr.io/example/open:stable null
run_script
# A port must not be taken for a tag: 10.0.2.2:5000 alone has no entry.
status 10.0.2.2:5000/other:test null
run_script
# No policy file.
status ghcr.io/example/app:stable null
: >"$work/calls"
PATH="$work/bin:$PATH" FAKE_STATUS="$work/status.json" FAKE_CALLS="$work/calls" \
	POLICY="$work/missing.json" bash "$script"
[[ ! -s "$work/calls" ]] || fail "bootc called without a policy"
# A transport other than registry is ignored.
jq '.status.booted.image.image.transport = "oci"' "$work/status.json" >"$work/s2" && mv "$work/s2" "$work/status.json"
run_script
# No booted image.
echo '{"status":{"booted":null}}' >"$work/status.json"
run_script

echo "signing smoke OK"
