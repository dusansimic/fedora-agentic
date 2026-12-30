#!/usr/bin/env bash
# Container side of scripts/iso.sh: get the Fedora netinst ISO, check it, add the
# Kickstart file and repair the UEFI boot image. It runs in the image from
# containers/iso-builder. It needs no root on the host and no loop devices.
# Mounts: /ks (read-only) Kickstart file, /cache Fedora ISO, /out result.
# Env: FEDORA_RELEASE and OUT_NAME (required), KS_FILE (/ks/installer.ks),
#      EXTRA_CMDLINE (more kernel arguments, for VM tests only).
# Adapted from rc3dmi/fedora-kickstart (build-iso.sh, fedora-source.sh).
set -euo pipefail
# The Kickstart file and the ISO can hold VPN keys.
umask 077

log() { echo "build-iso: $*" >&2; }
die() {
	log "$*"
	exit 1
}

release="${FEDORA_RELEASE:-}"
out_name="${OUT_NAME:-}"
ks="${KS_FILE:-/ks/installer.ks}"
extra="${EXTRA_CMDLINE:-}"
cache=/cache
out=/out

[[ "$release" =~ ^[0-9]+$ ]] || die "FEDORA_RELEASE must be a number"
[[ "$out_name" =~ ^[^/]+\.iso$ ]] || die "OUT_NAME must be a file name that ends in .iso"
[[ -f "$ks" ]] || die "Kickstart file not found: $ks"
ks_name="${ks##*/}"
[[ "$ks_name" =~ ^[A-Za-z0-9._-]+$ ]] || die "bad Kickstart file name"
# Quotes, "$" and backslashes would change grub.cfg.
[[ "$extra" =~ ^[A-Za-z0-9\ ._,:/=@+-]*$ ]] || die "bad character in EXTRA_CMDLINE"

work="" staging=""
cleanup() {
	trap '' INT TERM
	# As PID 1, stop the tools that still write before their files go away.
	if (($$ == 1)); then
		kill -KILL -1 2>/dev/null || true
		# Without the redirect, bash prints "Killed".
		wait 2>/dev/null
	fi
	rm -rf -- "$work" "$staging"
}
trap cleanup EXIT
# PID 1 ignores signals that have no handler.
trap 'exit 130' INT
trap 'exit 143' TERM

# Run a noisy tool. Show its output only when it fails.
quietly() {
	"$@" >"$work/tool.log" 2>&1 || {
		cat "$work/tool.log" >&2
		die "$1 failed"
	}
}

# Set $base to the verified netinst ISO in the cache.
get_fedora_iso() {
	local path index checksum compose iso iso_url gpg_key want part
	path="fedora/linux/releases/$release/Everything/x86_64/iso"

	# The name holds a compose number (for example 45-1.4), so read the index.
	index="$(curl -fsSL --connect-timeout 30 --max-time 120 --retry 3 "https://dl.fedoraproject.org/pub/$path/")" ||
		die "cannot read the Fedora $release ISO directory"
	checksum="$(grep -Eo "href=\"Fedora-Everything-$release-[0-9]+\.[0-9]+-x86_64-CHECKSUM\"" <<<"$index" |
		cut -d'"' -f2 | sort -V | tail -n1 || true)"
	[[ -n "$checksum" ]] || die "no CHECKSUM file for Fedora $release"
	compose="${checksum#"Fedora-Everything-$release-"}"
	compose="${compose%-x86_64-CHECKSUM}"
	iso="Fedora-Everything-netinst-x86_64-$release-$compose.iso"
	grep -qF "href=\"$iso\"" <<<"$index" || die "$iso is not in the ISO directory"

	gpg_key="/usr/share/distribution-gpg-keys/fedora/RPM-GPG-KEY-fedora-$release-primary"
	[[ -f "$gpg_key" ]] || die "no GPG key for Fedora $release. Remove the builder image (podman rmi) and run again"
	curl -fsSL --connect-timeout 30 --max-time 120 --retry 3 -o "$work/CHECKSUM" \
		"https://dl.fedoraproject.org/pub/$path/$checksum" || die "cannot download $checksum"

	# Only the key of this Fedora version is in this keyring.
	export GNUPGHOME="$work/gnupg"
	mkdir -m 0700 "$GNUPGHOME"
	quietly gpg --batch --import "$gpg_key"
	# The file is clearsigned. Read the checksum only from the text that gpg
	# verified, never from the downloaded file.
	quietly gpg --batch --status-file "$work/gpg.status" --output "$work/CHECKSUM.signed" --decrypt "$work/CHECKSUM"
	if ! grep -q '^\[GNUPG:\] VALIDSIG ' "$work/gpg.status" ||
		grep -Eq '^\[GNUPG:\] (BADSIG|ERRSIG|REVKEYSIG) ' "$work/gpg.status"; then
		die "CHECKSUM signature verification FAILED"
	fi
	want="$(sed -nE "s/^SHA256 \(${iso//./\\.}\) = ([0-9a-f]{64})\$/\1/p" "$work/CHECKSUM.signed" | head -n1)"
	[[ -n "$want" ]] || die "no SHA256 for $iso in the signed CHECKSUM"
	log "CHECKSUM signature OK"

	base="$cache/$iso"
	part="$base.part"
	# download.fedoraproject.org redirects to a mirror. The checksum protects us.
	iso_url="https://download.fedoraproject.org/pub/$path/$iso"
	if [[ -f "$base" ]]; then
		if checksum_ok "$want" "$base"; then
			log "cached $iso has the correct checksum"
			return
		fi
		log "cached ISO has a wrong checksum. Downloading again"
		rm -f -- "$base" "$part"
	fi

	local resumed=0
	[[ ! -s "$part" ]] || resumed=1
	if ! { ((resumed)) && checksum_ok "$want" "$part"; }; then
		fetch "$iso_url" "$part"
		if ! checksum_ok "$want" "$part"; then
			rm -f -- "$part"
			((resumed)) || die "the downloaded ISO has a wrong checksum"
			log "the continued download has a wrong checksum. Downloading from the start"
			fetch "$iso_url" "$part"
			checksum_ok "$want" "$part" || {
				rm -f -- "$part"
				die "the downloaded ISO has a wrong checksum"
			}
		fi
	fi
	mv -- "$part" "$base"
	log "download OK: $iso"
}

checksum_ok() { echo "$1  $2" | sha256sum -c --status; }

# fetch URL FILE: each attempt continues where the last one stopped.
fetch() {
	local attempt rc code progress=(--no-progress-meter)
	[[ ! -t 2 ]] || progress=(--progress-bar)
	for attempt in 1 2 3 4 5; do
		[[ ! -s "$2" ]] || log "continuing the download at $(stat -c %s "$2") bytes"
		log "downloading ${1##*/}"
		rc=0
		code="$(curl -fL --connect-timeout 30 --speed-limit 1024 --speed-time 60 "${progress[@]}" \
			-C - -w '%{http_code}' -o "$2" "$1")" || rc=$?
		((rc != 0)) || return 0
		# The mirror cannot continue, or the partial file is too long.
		if ((rc == 33)) || [[ "$code" == 416 ]]; then rm -f -- "$2"; fi
		log "download stopped (curl exit $rc), attempt $attempt of 5"
		sleep 5
	done
	die "download failed. Run the build again to continue it"
}

# check_screen ISO: the install window (kickstart/gui.py) needs these files in the
# installer. Without them the text screen opens, so this is only a warning.
check_screen() {
	local lba list path missing=()
	# unsquashfs reads install.img in place in the ISO: no copy of 900 MB.
	lba="$(xorriso -indev "$1" -find /images/install.img -exec report_lba 2>/dev/null |
		sed -nE 's/^File data lba: *[0-9]+ *, *([0-9]+) *,.*/\1/p')" || lba=""
	local paths=(
		usr/bin/gnome-kiosk
		usr/libexec/anaconda/run-in-new-session
		usr/lib64/girepository-1.0/Gtk-4.0.typelib
		usr/lib64/girepository-1.0/Adw-1.typelib
	)
	if [[ ! "$lba" =~ ^[0-9]+$ ]] || ! list="$(unsquashfs -offset $((lba * 2048)) -l "$1" "${paths[@]}" 2>/dev/null)"; then
		log "WARNING: cannot read images/install.img. The installer may use the text screen, not the window"
		return 0
	fi
	for path in "${paths[@]}"; do
		grep -qxF "squashfs-root/$path" <<<"$list" || missing+=("$path")
	done
	if ((${#missing[@]})); then
		log "WARNING: the installer of this Fedora ISO has no ${missing[*]}"
		log "WARNING: the installer will use the text screen, not the window"
	else
		log "the installer has the parts for the install window"
	fi
}

# check_grub FILE WHERE: entry 0 starts the installer with our Kickstart file.
check_grub() {
	local word words=()
	grep -Eq '^[[:space:]]*set default="0"[[:space:]]*$' "$1" ||
		die "$2: no 'set default=\"0\"'. The Fedora boot menu changed"
	grep -Eq '^[[:space:]]*set timeout=5[[:space:]]*$' "$1" ||
		die "$2: no 'set timeout=5'. The Fedora boot menu changed"
	grep -E '^[[:space:]]*linux(efi)?[[:space:]]' "$1" >"$work/kernel-lines" ||
		die "$2: no kernel line"
	if grep -Evq "[[:space:]]inst\.ks=hd:LABEL=[^ ]+:/${ks_name//./\\.}( |\$)" "$work/kernel-lines"; then
		die "$2: a kernel line has no inst.ks. The installer would ignore the Kickstart file"
	fi
	read -ra words <<<"inst.text $extra"
	for word in "${words[@]}"; do
		grep -qF -- "$word" "$work/kernel-lines" || die "$2: kernel argument missing: $word"
	done
}

main() {
	local base image
	get_fedora_iso
	check_screen "$base"

	# mkksiso cannot rebuild the UEFI boot image without real root, so it is
	# skipped here and repaired below.
	log "adding the Kickstart file"
	quietly mkksiso --ks "$ks" -c "inst.text${extra:+ $extra}" --skip-mkefiboot --no-md5sum \
		-R 'set default="1"' 'set default="0"' \
		-R 'set timeout=60' 'set timeout=5' \
		"$base" "$staging/patched.iso"

	quietly xorriso -osirrox on -indev "$staging/patched.iso" \
		-extract_boot_images "$work/boot" \
		-extract /EFI/BOOT/grub.cfg "$work/grub.cfg"
	chmod u+rw "$work"/boot/* "$work/grub.cfg"
	# mkksiso -R does nothing, without an error, when the text is not there.
	check_grub "$work/grub.cfg" "grub.cfg"

	log "repairing the UEFI boot image"
	quietly mcopy -o -i "$work/boot/gpt_part2_efi.img" "$work/grub.cfg" ::EFI/BOOT/grub.cfg
	quietly xorriso -indev "$staging/patched.iso" -outdev "$staging/new.iso" -boot_image any replay \
		-append_partition 2 C12A7328-F81F-11D2-BA4B-00A0C93EC93B "$work/boot/gpt_part2_efi.img" \
		-commit
	rm -f -- "$staging/patched.iso"
	quietly implantisomd5 "$staging/new.iso"

	# Prove the repair: UEFI firmware reads these two images, not the ISO files.
	quietly xorriso -osirrox on -indev "$staging/new.iso" \
		-extract_boot_images "$work/proof" \
		-extract "/$ks_name" "$work/proof.ks"
	# The image has no cmp.
	[[ "$(sha256sum <"$ks")" == "$(sha256sum <"$work/proof.ks")" ]] ||
		die "proof FAILED: the Kickstart file in the ISO differs"
	for image in eltorito_img2_uefi.img gpt_part2_efi.img; do
		mtype -i "$work/proof/$image" ::EFI/BOOT/grub.cfg >"$work/proof.cfg" ||
			die "proof FAILED: cannot read grub.cfg in $image"
		check_grub "$work/proof.cfg" "proof FAILED: $image"
		log "proof OK: $image starts the Kickstart file"
	done

	chmod 0600 "$staging/new.iso"
	(cd "$staging" && sha256sum new.iso) | sed "s/  new\.iso\$//" >"$staging/sum"
	printf '%s  %s\n' "$(<"$staging/sum")" "$out_name" >"$staging/new.sha256"
	# Remove the old checksum first: it must never describe a different ISO.
	rm -f -- "$out/$out_name.sha256"
	mv -f -- "$staging/new.iso" "$out/$out_name"
	mv -f -- "$staging/new.sha256" "$out/$out_name.sha256"
}

work="$(mktemp -d)"
# Large files go next to the result, so that the last move is atomic.
staging="$(mktemp -d "$out/.iso-build.XXXXXX")"
# In the background, so that a signal stops the build at once.
main &
wait "$!"
