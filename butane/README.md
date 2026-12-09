# Butane install config

`scripts/render-butane.sh` makes an Ignition file for a new fedora-agentic host.
Run it with `mise run butane`. The file goes to `.state/<hostname>.ign`
(git-ignored, mode 0600). It can hold secrets, so do not share it.

## Variables

| Variable | Default | Meaning |
| --- | --- | --- |
| `SSH_KEYS` | none | SSH public keys for user `core`, one per line |
| `SSH_KEY_FILE` | none | File with SSH public keys. One of the two key variables is required |
| `BUTANE_HOSTNAME` | exported `HOSTNAME`, else `fedora-agentic` | Host name. Written to `/etc/hostname` |
| `PASSWORD_HASH` | none | Password hash for `core` (`mkpasswd -m yescrypt`) |
| `IMAGE_REF` | `ghcr.io/dusansimic/fedora-agentic:stable` | Image to rebase to |
| `SIGNED` | `1` | `0` skips the signed stage |
| `TAILSCALE_AUTHKEY` | none | Written to `/etc/fedora-agentic/secrets/tailscale.authkey` |
| `TAILSCALE_ARGS` | none | Extra `tailscale up` arguments (`tailscale.args`) |
| `NETBIRD_SETUPKEY` | none | NetBird setup key (`netbird.setupkey`) |
| `NETBIRD_MANAGEMENT_URL` | none | NetBird management URL (`netbird.management-url`) |

Secret files are mode 0600, owner root. A file exists only if its variable is set.
The `vpn-join` service in the image reads them and deletes the key files after a join.

## Autorebase

The FCOS first boot runs two one-shot units. Each one reboots the host.

1. `fedora-agentic-unsigned-autorebase.service`:
   `rpm-ostree rebase --bypass-driver ostree-unverified-registry:$IMAGE_REF`
2. `fedora-agentic-signed-autorebase.service`:
   `rpm-ostree rebase --bypass-driver ostree-image-signed:docker://$IMAGE_REF`

Marker files in `/etc/fedora-agentic-autorebase/` (`unverified`, `signed`) stop a unit from running again.
Stage 2 needs the signing policy from the image, so the image must carry it.

## Local test registry

If the registry part of `IMAGE_REF` has a port (for example `10.0.2.2:5000/fedora-agentic:int`),
the script writes `/etc/containers/registries.conf.d/99-fedora-agentic-insecure.conf`
with `insecure = true`. Then `SIGNED=0` is required.

## Install

```sh
SSH_KEY_FILE=~/.ssh/id_ed25519.pub BUTANE_HOSTNAME=agent1 mise run butane
# Boot the Fedora CoreOS live ISO, then:
sudo coreos-installer install /dev/X --ignition-file .state/agent1.ign
```

On an existing uCore host, skip Butane and use `bootc switch` instead.
