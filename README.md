<p align="center">
  <img src="assets/banner.svg" alt="Fedora Agentic: always-on bare-metal hosts for agentic coding">
</p>

# fedora-agentic

## What it is

fedora-agentic is a custom Fedora bootc image.
It builds on `ghcr.io/ublue-os/ucore-minimal:stable`.
It targets a headless, always-on server.
Users connect over SSH or T3 Code and run coding agents there.
The image is `ghcr.io/dusansimic/fedora-agentic:stable`.
A CI job rebuilds it every day and signs it with cosign.

### What is in the image

| Component | Source | Notes |
| --- | --- | --- |
| tmux | base | Keeps agents running after you disconnect. |
| Tailscale | base | `tailscaled` is enabled. |
| NetBird | RPM (netbird repo) | RPM scripts are off. The image has its own `netbird.service`. |
| mise | RPM (COPR `jdxcode/mise`) | COPR is disabled after install. |
| Docker CE, buildx, compose, rootless extras | RPM (docker.com repo) | Replaces the Fedora moby packages. `docker.socket` is on. Podman stays. |
| KVM, QEMU, libvirt, virt-install, swtpm, OVMF | RPM (Fedora) | Headless build (no weak dependencies). Modular `virt*d` sockets are on. |
| toolbox, distrobox | RPM (Fedora) | |
| bash, fish, zsh | base and RPM | fish and zsh are listed in `/etc/shells`. |
| git, git-lfs | RPM (Fedora) | |
| gcc, g++, make, pkgconf | RPM (Fedora) | |
| node (lts), uv, claude, codex | mise, system scope | In `/usr/share/mise/installs`. |
| gh, glab, fj (Forgejo), tea (Gitea) | mise, system scope | `tea` is pinned (0.16.0). The others use `latest`. |

Other settings in the image:

- sshd allows keys only and no root login (`PermitRootLogin no`, `PasswordAuthentication no`).
  The base uCore drop-in still allows passwords from loopback.
- sshd sets `BASH_ENV`, so non-interactive SSH commands find the mise tools.
- `DISABLE_AUTOUPDATER=1` stops claude from updating itself into read-only `/usr`.
- Docker uses `ip-forward-no-drop` so libvirt networks keep working.
- Docker uses the journald log driver.
- inotify limits are high for file watchers (`60-fedora-agentic.conf`).
- `tailscale0` and `wt0` are in the firewalld `trusted` zone.
- Cockpit and zincati stay disabled. `podman.socket` (system) is disabled because Docker owns the socket.

## Install

### Prerequisites (maintainer, one time)

Do these steps once, before the first CI build.

1. Generate a cosign key pair with an empty password:
   `COSIGN_PASSWORD= cosign generate-key-pair`
2. Copy `cosign.pub` to `keys/cosign.pub` and commit it.
3. Save the private key as a GitHub secret:
   `gh secret set SIGNING_SECRET < cosign.key`
4. Delete `cosign.key`. Keep no copy outside GitHub secrets.
5. Run the CI build. Then make the GHCR package public
   (GitHub, Packages, `fedora-agentic`, Package settings, Change visibility).
   Hosts pull the image without a login.

CI builds and tests the image without these. It does not publish until both `keys/cosign.pub` and the `SIGNING_SECRET` secret exist, and it shows a warning on the run.

### Install a new host

1. Render an Ignition file on your workstation:

   ```sh
   SSH_KEY_FILE=~/.ssh/id_ed25519.pub BUTANE_HOSTNAME=agent1 mise run butane
   ```

   The file goes to `.state/agent1.ign` (mode 0600).
   It can hold secrets, so do not share it.
   Variables include `SSH_KEYS`, `SSH_KEY_FILE`, `PASSWORD_HASH`, `IMAGE_REF`,
   `SIGNED`, and the VPN keys.
   See [butane/README.md](butane/README.md) for the full list.
2. Boot the target machine from the Fedora CoreOS live ISO.
3. Copy the `.ign` file to the live system. Then install:

   ```sh
   sudo coreos-installer install /dev/X --ignition-file agent1.ign
   ```

4. Reboot into the installed system.
5. Wait. The host reboots two times by itself:
   first it rebases to the image without signature check,
   then it rebases again with signature check.
6. Log in as `core` and check the result:

   ```sh
   bootc status
   ```

   The booted image must be `ghcr.io/dusansimic/fedora-agentic:stable`.
   For a signed image, the image reference starts with `ostree-image-signed:`.

### Switch an existing uCore or bootc host

Use `bootc switch`:

```sh
sudo bootc switch ghcr.io/dusansimic/fedora-agentic:stable
sudo systemctl reboot
```

The first switch cannot check signatures. The old host has no policy for our key.
After the reboot, the image brings `/etc/containers/policy.json` with the key.
Then switch again with signature check:

```sh
sudo bootc switch --enforce-container-sigpolicy ghcr.io/dusansimic/fedora-agentic:stable
```

## Administration

### Users: `agentic-user`

Run `agentic-user` as root (`sudo`). Users get SSH keys only, with no password.

| Command | Action |
| --- | --- |
| `agentic-user add NAME [options]` | Create a user, or update an existing one. |
| `agentic-user remove NAME [--keep-home]` | Delete a user. The home directory goes too, unless you use `--keep-home`. |
| `agentic-user list` | List users with UID 1000 or higher: shell, linger, groups. |
| `agentic-user set-shell NAME bash\|zsh\|fish` | Change the login shell. |

Options of `add`:

| Option | Meaning |
| --- | --- |
| `--github USER` | Add the SSH keys of `github.com/USER`. You can repeat it. |
| `--key "PUBKEY"` | Add one SSH public key. You can repeat it. |
| `--shell bash\|zsh\|fish` | Login shell. Default: bash. |
| `--admin` | Add the user to group `sudo` (passwordless sudo). |
| `--docker` | Add the user to group `docker`. |
| `--virt` | Add the user to group `libvirt`. |

Example:

```sh
sudo agentic-user add alice --github alice-gh --shell fish --docker
```

The command also sets subuid and subgid for rootless Podman.
It enables linger, so user services and tmux sessions run after logout.

> **SECURITY.** Group `docker` gives root on the host.
> Group `libvirt` can reach root through VMs.
> Add only trusted users to these groups.
> Rootless Docker (`--rootless-docker` in bootstrap) is the safer option.

### VPN join

The service `fedora-agentic-vpn-join` joins Tailscale and NetBird at boot.
It starts only if a file exists in `/etc/fedora-agentic/secrets/`.
The service deletes a key file after a successful join.
If a join fails, the service keeps the file and retries every 30 seconds.

| File | Content |
| --- | --- |
| `tailscale.authkey` | Tailscale auth key. |
| `tailscale.args` | Optional extra arguments for `tailscale up`. |
| `netbird.setupkey` | NetBird setup key. |
| `netbird.management-url` | Optional NetBird management URL (self-hosted). |

Butane writes these files for you (`TAILSCALE_AUTHKEY`, `NETBIRD_SETUPKEY`, ...).
You can also create them by hand with mode 0600 and owner root.
Then run `sudo systemctl restart fedora-agentic-vpn-join`.
Check the log with `journalctl -u fedora-agentic-vpn-join`.

To join by hand:

```sh
sudo tailscale up
sudo netbird up
```

### NetBird and Tailscale address overlap

Both VPNs use `100.64.0.0/10` by default.
When both run on one host, NetBird traffic can break.
Use one of these fixes:

- Change the NetBird network range in the NetBird dashboard. This is the best fix.
- Add the node attribute `disable-linux-cgnat-drop-rule` in the Tailscale policy file.

### Firewall

The interfaces `tailscale0` and `wt0` are in the firewalld `trusted` zone.
All ports are open on the VPN. Other interfaces use the default zone of the base image.

### Updates and rollback

- The base image (uCore) stages updates by itself with `rpm-ostreed-automatic`.
  Check the timer with `systemctl status rpm-ostreed-automatic.timer`.
- A staged update does not apply by itself. Reboot to apply it: `sudo systemctl reboot`.
- CI builds a new image every day at 10:05 UTC.
- To go back to the previous image: `sudo bootc rollback`. Then reboot.
- To pin a version, switch to a dated tag:
  `sudo bootc switch ghcr.io/dusansimic/fedora-agentic:stable-YYYYMMDD`.

## For users

### First login

Log in over SSH. A hint tells you to run the bootstrap task:

```sh
mise run agentic:bootstrap
```

Options (put them after `--`):

```sh
mise run agentic:bootstrap -- [--dotfiles GIT_URL] [--rootless-docker] [REPO]
```

| Option | Action |
| --- | --- |
| `--dotfiles GIT_URL` | Adopt a dotfiles repository with `mise bootstrap --adopt`. A bare `REPO` argument does the same. |
| `--rootless-docker` | Install rootless Docker. Set `DOCKER_HOST` in `~/.config/mise/conf.d/50-fedora-agentic-docker.toml`. |

The task also:

- creates a minimal `~/.config/mise/config.toml` when you have none,
- enables `podman.socket` for your user,
- writes a marker, so the login hint stops.

Open a new shell after the task.

### Shell

Ask the admin to run `sudo agentic-user set-shell NAME fish` (or `zsh`, `bash`).
The change applies at your next login.

### Tools and versions

System tools come from the image. Your own settings have higher priority.

- Project toolchain: `mise use node@24` in the project directory.
- Own version of a system tool: `mise use -g claude@<version>`.
- New global tool: `mise use -g go@latest`.
- Show what is active: `mise ls`.

The system tools update only when the image updates.
Your versions in `~/.local/share/mise` update when you update them.

### Keep agents running

Use tmux. A session survives a lost SSH connection.

```sh
tmux new -s work     # start
tmux attach -t work  # come back
```

### Forge CLI logins

| Forge | Command |
| --- | --- |
| GitHub | `gh auth login` |
| GitLab | `glab auth login` |
| Forgejo (Codeberg) | `fj auth login`. If it fails, see `fj auth --help`. |
| Gitea | `tea login add` |

### Docker

- Group `docker`: ask the admin for `--docker`. This is root-equivalent.
- Rootless Docker: run `mise run agentic:bootstrap -- --rootless-docker`.
  Then log in again. Docker uses your own socket.

Rootless Podman works without setup.

### Virtual machines

| URI | Needs | Use |
| --- | --- | --- |
| `qemu:///session` | nothing | VMs of your own user. No bridge network by default. |
| `qemu:///system` | group `libvirt` | System VMs and the default network. |

```sh
virsh -c qemu:///system list --all
```

### toolbox and distrobox

Use `toolbox create` or `distrobox create` for a mutable Fedora, Ubuntu or other userland.
The image is read-only, so install extra system packages in a container.

### Optional: Claude Code and mise

mise can update the environment of Claude Code when a session starts.
See [mise and agents](https://mise.jdx.dev/agents.html) for the hook to add to your Claude Code settings.
This is optional. The shims already work in non-interactive SSH.

## Development

### Layout

```text
Containerfile          image definition (build.sh runs in one RUN step)
image.env              image name, registry, base image and tag
mise.toml              dev tools and tasks
build_files/NN-*.sh    build steps, run in order. 99-cleanup.sh runs last
system_files/          copied to / in the image
keys/cosign.pub        public signing key (maintainer adds it)
butane/                Ignition templates and README
scripts/               ports.sh, render-butane.sh, vm.sh
tests/                 container-smoke.sh + smoke.d/, vm-acceptance.sh
.github/workflows/     CI build, test, push, sign
```

### Tasks

Install the tools with `mise install`. Then run `mise run <task>`.

| Task | Action |
| --- | --- |
| `build [tag]` | Build the image as `localhost/fedora-agentic:<dir-name>`. |
| `lint` | shellcheck, shfmt, hadolint, jactionlint, taplo. |
| `test:smoke [tag]` | Run `tests/container-smoke.sh` in the local image. |
| `ports` | Write `.state/ports.env` (ports 20000-29999, from a hash of the repo path). |
| `butane` | Render `.state/<hostname>.ign`. |
| `vm:registry [tag]` | Start a local registry (rootless Podman). Push the local image to it. |
| `vm:up [tag]` | Boot a Fedora CoreOS VM. It rebases to the image in the local registry. |
| `vm:ssh` | SSH into the VM as `core` with a throwaway key. |
| `vm:test` | Run `tests/vm-acceptance.sh` against the VM. |
| `vm:down [--purge]` | Stop the VM and registry. `--purge` removes the VM state. |

A full local check:

```sh
mise run build && mise run test:smoke
mise run vm:registry && mise run vm:up && mise run vm:test
mise run vm:down
```

### Add a package

1. Add a new script `build_files/NN-name.sh` (two digits, for example `37-tools.sh`).
   Or add the package to `10-packages.sh`.
2. Use `dnf5 -y install ...`. Start the script with `set -euo pipefail`.
3. Do not edit `build.sh`. It runs every `NN-*.sh` file in order.
4. Enable services in a `5N-*.sh` file with `systemctl enable`.
5. Add a check to `tests/smoke.d/`.
6. Run `mise run lint`, `mise run build` and `mise run test:smoke`.

Note: `99-cleanup.sh` empties `/var`. Create needed directories with `tmpfiles.d`.

### Add a system-wide mise tool

1. Edit `system_files/etc/mise/config.toml` and add the tool under `[tools]`.
2. If the tool must exist as a shim, add its name to the check loop in `build_files/20-mise.sh`.
3. Add a check to `tests/smoke.d/20-mise.sh`.
4. Build and test.

Tools go to `/usr/share/mise/installs`. Never use `/usr/local` (it is `/var` on bootc).

### Worktrees and CPU use

- The local image tag comes from the directory name, so each worktree has its own tag.
- `scripts/ports.sh` hashes the repo path into a base port. Worktrees do not collide.
- `build` and the VM leave two CPU cores free for the laptop.
- `build` uses a lock, so only one build runs per checkout.
- Set `GITHUB_TOKEN` (or log in with `gh`) to avoid GitHub API rate limits in the build.

### CI

File: `.github/workflows/build.yml`.

- Triggers: pull request to `main`, push to `main` (README changes are ignored),
  daily at 10:05 UTC, and manual run.
- Every run does lint, build and smoke tests.
- Only runs on `main` outside pull requests publish and sign.
- Tags: `stable`, `stable-YYYYMMDD`, `sha-<short>`.
- The job signs the image digest with `SIGNING_SECRET` (old bundle format, because
  containers/image and rpm-ostree cannot read the new one yet).
  Then it verifies the signature with `keys/cosign.pub`.

## Known limits

- The signed rebase stage (stage 2) is not tested locally. The local VM test uses an
  insecure test registry with `SIGNED=0`.
- Real VPN joins and T3 Code are not covered by automated tests. Test them by hand.
- The docker.com repo can lag a new Fedora release.
  `35-docker.sh` then falls back to the repo of the previous release and prints a warning.
- System mise tools update only with the image (daily CI build).
  Users can install newer versions with `mise use -g`.
- The `--admin` user has no password. Group `sudo` has a `NOPASSWD` rule (from uCore/FCOS),
  so `sudo` works without one.
- Docker publishes ports (`-p 8080:80`) on 127.0.0.1 by default, because Docker ports bypass
  firewalld. Publish to a VPN or public address on purpose: `-p 0.0.0.0:8080:80` or `-p <vpn-ip>:8080:80`.
