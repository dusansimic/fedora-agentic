# Kickstart install

`scripts/render-kickstart.sh` makes a Kickstart file for a new fedora-agentic host.
Anaconda (the Fedora installer) reads this file and installs the image.
Run the script with `mise run kickstart`. The file goes to `.state/<hostname>.ks`
(git-ignored, mode 0600). It can hold secrets, so do not share it.

**WARNING: the install erases the target disk completely.**
Set `DISK` with care. Other disks stay untouched.

To type the hostname and select the disk at the machine, build an [installer ISO](#installer-iso) instead.

## Variables

| Variable | Default | Meaning |
| --- | --- | --- |
| `DISK` | none, required | Target disk: `nvme0n1`, `sda`, `vda`, or `disk/by-id/NAME`. A leading `/dev/` is removed. Lists, spaces and globs are refused |
| `ADMIN_USER` | `alice` | Admin user (group `wheel`, sudo without password). `root` is refused |
| `SSH_KEYS` | none | SSH public keys for the admin user, one per line |
| `SSH_KEY_FILE` | none | File with SSH public keys. One of the two key variables is required. Keys must not contain double quotes, backslashes or control characters |
| `PASSWORD_HASH` | none | Password hash for the admin user (`mkpasswd -m yescrypt`). Without it the user has no password. SSH key login still works |
| `INSTALL_HOSTNAME` | `fedora-agentic` | Host name. Also the name of the output file |
| `SWAP_SIZE` | `16384` | Swap partition size in MiB. `0` means no swap partition |
| `IMAGE_REF` | `ghcr.io/dusansimic/fedora-agentic:stable` | Image to install. Use `:latest` for the Rawhide channel |
| `SIGNED` | `1` | `1` checks the image signature. `0` turns the check off and prints a warning |
| `COSIGN_PUB` | `keys/cosign.pub` | Cosign public key. Required when `SIGNED=1` |
| `SIGNED_IDENTITY` | none | Repository name for the signature check. Use it with a test registry (see below) |
| `END_ACTION` | `reboot` | `reboot` or `poweroff` at the end of the install |
| `TAILSCALE_AUTHKEY` | none | Written to `/etc/fedora-agentic/secrets/tailscale.authkey` |
| `TAILSCALE_ARGS` | none | Extra `tailscale up` arguments (`tailscale.args`) |
| `NETBIRD_SETUPKEY` | none | NetBird setup key (`netbird.setupkey`) |
| `NETBIRD_MANAGEMENT_URL` | none | NetBird management URL (`netbird.management-url`) |
| `OUT_DIR` | `.state` | Output directory |

The script stops with an error for each value that is not valid. It writes no file in that case.

## How to use the file

Download the Fedora netinst ISO and boot the target host from it.
Then give the file to Anaconda in one of two ways.

1. USB stick. Label a stick `OEMDRV`. Copy the file to it with the name `ks.cfg`.
   Keep the stick in the host when it boots. Anaconda finds the file by itself.
2. Boot option. Put the file on an HTTP server the host can reach. At the boot menu,
   edit the kernel line and add `inst.ks=http://SERVER/agent1.ks`.
   HTTP is not encrypted. If the file holds VPN keys, use a USB stick or a trusted network.

Example:

```sh
SSH_KEY_FILE=~/.ssh/id_ed25519.pub INSTALL_HOSTNAME=agent1 DISK=nvme0n1 mise run kickstart
```

The install takes one boot. After it, the host is ready for SSH login with the admin user.

After the install, remove the USB stick with the installer and the `OEMDRV` stick.
**If the host boots from the installer again, it finds `ks.cfg` and erases the disk again.**

## Installer ISO

`mise run iso` puts a Kickstart file into the Fedora netinst ISO.
At the install, a window asks for the hostname and the disk. Nothing has a default,
and nothing is erased before you type `erase`.
If the USB stick stays in the host, the installer waits at the first question.

Each value comes from the flag, then from the variable, then from the default.

| Flag | Variable | Meaning |
| --- | --- | --- |
| `--ssh-key-file` | `SSH_KEY_FILE`, `SSH_KEYS` | Required. SSH public keys of the admin user |
| `--netbird-setup-key` | `NETBIRD_SETUPKEY` | NetBird setup key, or `ask` for a hidden question |
| `--netbird-management-url` | `NETBIRD_MANAGEMENT_URL` | NetBird management URL. Without it: the NetBird cloud |
| `--tailscale-auth-key` | `TAILSCALE_AUTHKEY` | Tailscale auth key, or `ask` |
| `--tailscale-args` | `TAILSCALE_ARGS` | Extra `tailscale up` arguments. Write `--tailscale-args=--login-server=URL` with `=` |
| `--channel` | | `stable` (default) or `latest` |

`IMAGE_REF`, `ADMIN_USER`, `PASSWORD_HASH`, `SWAP_SIZE`, `SIGNED`, `COSIGN_PUB`, `SIGNED_IDENTITY`
and `END_ACTION` work as in the table above. `IMAGE_REF` wins over `--channel`.
`DISK` and `INSTALL_HOSTNAME` are refused. `ISO_OUT` sets the output file (absolute path).

- **VPN join:** with a key, the host joins on first boot with the hostname that you typed.
  Without a key, it joins nothing. A URL or arguments without a key stop the build.
- **Key expiry:** after a key expires, the ISO still installs, but the host does not join.
- **Image check:** with `SIGNED=1`, the build first checks that the image is public and signed.
- **Disks:** the disk needs the swap size plus 32 GiB. USB, removable and read-only disks cannot be selected.
- **Firmware:** the ISO is tested with UEFI only.

The build checks the signature and the checksum of the Fedora ISO, and keeps it in `.state/installer/`.
The work runs in a container without root (`scripts/build-iso.sh`).
`mkksiso` cannot update the UEFI boot image without root. The script repairs this image and reads it back.
Without this repair, the host starts the normal Fedora installer.

`iso` calls `render-kickstart.sh` with `ASK_AT_INSTALL=1`.
Then a `%pre` script writes three files to `/run/fa-install/` and starts `launch.sh`.

| File | Work |
| --- | --- |
| `launch.sh` | Starts `gnome-kiosk` (a display server in the Fedora installer) and `gui.py`. After an error it stops the display and starts `ask.sh` |
| `gui.py` | The window (GTK 4, libadwaita). It has no rules: it calls `ask.sh` for each decision |
| `ask.sh` | The text screen, and the rules for hostnames and disks. It writes the hostname and disk lines |

- **Keyboard:** `Enter` in the hostname goes to the disks. The arrow keys move, `Space` selects.
  `Ctrl+Enter` opens the confirmation, `Esc` closes it, and `Alt+H` goes to the hostname.
- **Text screen:** it opens when there is no display, when the window fails, or with the kernel argument `fa.text`.
- **Log:** `/tmp/fa-gui.log` in the installer. It holds no keys.
- **New Fedora version:** the ISO build gives a warning when the installer has no GTK 4, libadwaita or `gnome-kiosk`.
- **Commands:** the installer has no `timeout`, `pkill` or `base64`. Do not use them in these files.

## Warnings

- The file uses the Kickstart verb `ostreecontainer`. Do not change it to `bootc`.
  The `bootc` verb gives the home directory the wrong SELinux label (`var_t`).
  Then sshd cannot read `authorized_keys`, and every SSH login fails.
  There is no password, so the host is locked out.
- `clearpart --all` erases every disk that Anaconda may use. The file limits this with
  `ignoredisk --only-use=DISK`. This is why `DISK` is required. Check the disk name
  (`lsblk`, or `ls /dev/disk/by-id`) before you start. A `disk/by-id` name is the safest choice.

## Secrets

- The VPN values go into the file as base64 text. A special character cannot break the script.
- `%post` writes them to `/etc/fedora-agentic/secrets/` in the new system.
  The directory is mode 0700. The files are mode 0600. No file is readable by other users, not even for a moment.
- The `%pre` and `%post` sections do not use `set -x` or `--log`, so no secret goes to a log.
- Anaconda keeps a full copy of the Kickstart file in `/root/original-ks.cfg` and `/root/anaconda-ks.cfg`.
  The image deletes both files at first boot. `%post` deletes the script copy that Anaconda leaves in `/tmp`.
  The file on your USB stick or server stays.
  Delete it after the install.
- The `vpn-join` service of the image reads the key files and deletes them after a join.

## Signature check

With `SIGNED=1`, `%pre` puts the public key, a `registries.d` entry and a policy in the installer.
The policy rejects everything except the image repository. Anaconda then checks the signature
and stops the install when it fails.

The image already holds a policy for `ghcr.io/dusansimic/fedora-agentic`.
For any other repository, `%post` also writes the key, the `registries.d` entry and a policy
into the new system. This policy rejects other signers but permits the other transports,
so Podman keeps working.

## Test registry

If the registry part of `IMAGE_REF` has a port (for example `10.0.2.2:5000/fedora-agentic:int`),
the script treats it as a test registry on plain HTTP. It writes
`/etc/containers/registries.conf.d/99-fedora-agentic-insecure.conf` with `insecure = true`
in the installer and in the new system. `SIGNED=1` also works with a test registry.

A signed image has the identity of the name it was pushed with. In a VM test, the host pushes
to `127.0.0.1:5000` and the VM pulls from `10.0.2.2:5000`. Set `SIGNED_IDENTITY` to the pushed name.
The policy then uses `exactRepository` with this name:

```sh
IMAGE_REF=10.0.2.2:5000/fedora-agentic:int SIGNED_IDENTITY=127.0.0.1:5000/fedora-agentic \
	SSH_KEY_FILE=key.pub DISK=vda COSIGN_PUB=test.pub mise run kickstart
```

## Tests

`mise run test:kickstart` tests the script with good and bad values. It needs no root and no network.
`mise run test:iso` tests the text screen and the values of `mise run iso`.
`mise run lint` runs these tests too. It also validates sample files with `ksvalidator`.
`mise run test:gui` tests the window and `launch.sh` in a container. `FA_GUI_SHOTS=DIR` also saves screenshots.
`mise run vm:iso`, `vm:iso-keys` and `vm:iso-fallback` test the real ISO in a VM (see the main README).
