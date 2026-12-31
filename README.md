<p align="center">
  <img src="assets/banner.svg" alt="Fedora Agentic: always-on bare-metal hosts for agentic coding">
</p>

# fedora-agentic

## What it is

fedora-agentic is a custom Fedora bootc image.
It builds on `quay.io/fedora/fedora-bootc`.
It targets a headless, always-on server.
Users connect over SSH or T3 Code and run coding agents there.
CI builds two channels, `stable` and `latest`. See [Channels and tags](#channels-and-tags).
A CI job rebuilds both channels every day and signs them with cosign.
You install a host with an installer ISO that you build with one command.

### What is in the image

| Component | Source | Notes |
| --- | --- | --- |
| tmux, rsync | RPM (Fedora) | tmux keeps agents running after you disconnect. |
| Tailscale | RPM (Tailscale repo) | dnf checks the package signature. The daily image build brings the newest version. Self-update is off. `tailscaled` is enabled. |
| NetBird | RPM (netbird repo) | RPM scripts are off. The image has its own `netbird.service`. |
| mise | RPM (COPR `jdxcode/mise`) | COPR is disabled after install. |
| Docker CE, buildx, compose, rootless extras | RPM (docker.com repo) | `docker.socket` is on. Podman stays. |
| KVM, QEMU, libvirt, virt-install, swtpm, OVMF | RPM (Fedora) | Headless build (no weak dependencies). Modular `virt*d` sockets are on. |
| toolbox, distrobox | RPM (Fedora) | |
| bash, fish, zsh | base and RPM | fish and zsh are listed in `/etc/shells`. |
| git, git-lfs | RPM (Fedora) | |
| which, ripgrep, fd, patch, xxd, yq, sqlite, zip, wget, tree, bc, poppler-utils, htop, vim, ImageMagick | RPM (Fedora) | Small CLI tools. Linters, cmake, ninja and similar project tools are not in the image. Use mise per project. |
| buildah | RPM (Fedora) | |
| gcc, g++, make, pkgconf | RPM (Fedora) | |
| node (lts), uv, claude, codex | mise, system scope | In `/usr/share/mise/installs`. |
| gh, fj (Forgejo) | mise, system scope | Both use `latest`. |
| Xvnc (TigerVNC), Openbox, xterm, xdotool, small X tools, Mesa | RPM (Fedora) | A private screen for each agent session. See [Agent screens](#agent-screens). |
| Chromium, DejaVu and Noto Color Emoji fonts | RPM (Fedora) | The browser of the agent screens. |

The image has no ZFS and no Cockpit.

Other settings in the image:

- The default target is `multi-user.target` (no graphical session). Agent screens are virtual displays.
- `fedora-agentic-screend.socket` is on for all users except root. No screen runs until an agent asks for one.
- Claude Code and Codex get system settings for agent screens (`/etc/claude-code/`, `/etc/codex/config.toml`).
  Codex shell snapshots are off.
- sshd allows keys only and no root login (`PermitRootLogin no`, `PasswordAuthentication no`).
- sshd sets `BASH_ENV`, so non-interactive SSH commands find the mise tools.
- `fwupd-refresh.timer` is on. It refreshes the list of firmware updates. It installs nothing.
- `DISABLE_AUTOUPDATER=1` stops claude from updating itself into read-only `/usr`.
- Docker uses `ip-forward-no-drop` so libvirt networks keep working.
- Docker uses the journald log driver.
- Old build caches are removed automatically. See [Automatic cleanup](#automatic-cleanup).
- The Docker build cache has a limit of 30 GiB, the journal 1 GiB and core dumps 1 GiB.
- inotify limits are high for file watchers (`60-fedora-agentic.conf`).
- Avahi (mDNS) is off. firewalld is on. See [Firewall](#firewall).
- `podman.socket` (system) is disabled because Docker owns the socket.

### Channels and tags

The image has two channels.

| Channel | Base image | Tags | What moves it to a new Fedora |
| --- | --- | --- | --- |
| `stable` | `fedora-bootc:<STABLE_VERSION>` (now 45) | `stable`, `45`, `stable-YYYYMMDD` | You change `STABLE_VERSION` in `image.env` (one-line pull request). |
| `latest` | `fedora-bootc:rawhide` (now 46) | `latest`, `46`, `latest-YYYYMMDD` | Fedora. It is automatic. |

Each build also pushes a unique tag `sha-<short sha>-<channel>`.

- `stable` moves to a new Fedora release only when `STABLE_VERSION` changes.
- `latest` is Fedora Rawhide. **Rawhide can break at any time.** Use `latest` only on hosts where this is acceptable.
  `sudo bootc rollback` returns to the previous image.
- Our `latest` is not the same as `fedora-bootc:latest`. The base `latest` is the newest released Fedora.
- A version tag gets no more updates after `STABLE_VERSION` moves on. The tag `45` stays in the registry, but it is frozen.
- If `latest` and `stable` have the same version number, only `stable` gets the version tag.
- When Fedora branches a new release (about two months before the release), Rawhide gets the next number.
  The `latest` channel then moves to this new number by itself.

## Install

Anaconda (the Fedora installer) installs the image in one boot. There are two methods:

- **Installer ISO:** you type the hostname and select the disk at the machine. Use this for most installs.
- **Kickstart file:** the hostname and the disk are in the file. Use this for an install without questions.

Both methods download the image from the registry, so the host needs a wired network with DHCP.
An ISO for an offline install is future work ([issue #2](https://github.com/dusansimic/fedora-agentic/issues/2)).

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
The Kickstart file checks the image signature by default (`SIGNED=1`). It needs `keys/cosign.pub`.

### Install a new host with the ISO

1. Build the ISO on your workstation:

   ```sh
   mise run iso --ssh-key-file ~/.ssh/id_ed25519.pub
   ```

   To join NetBird or Tailscale on first boot, give the keys to the same command.
   The word `ask` opens a hidden question, so the key does not go into the shell history:

   ```sh
   mise run iso --ssh-key-file ~/.ssh/id_ed25519.pub \
     --netbird-setup-key ask --netbird-management-url https://netbird.example.org \
     --tailscale-auth-key ask
   ```

   The ISO goes to `.state/iso/`. Without keys, the host joins nothing, and the installer does not ask.
2. Write the ISO to a USB stick. The command is at the end of the build output.
3. Boot the target machine from the stick in UEFI mode.
4. A window opens. Type the hostname, select the disk and click **Install…**. Type `erase` to start.
   **The install erases this disk completely.** Other disks stay untouched.
   Then the installer shows its progress as text.

   ![The install window with the hostname, the disks and the values of the ISO](assets/install-screen.png)

   If the window cannot open, a text screen asks the same questions.
   If the screen stays black, restart the machine and force the text screen:
   press `e` in the boot menu, add `fa.text` to the end of the `linux` line, and press `Ctrl+X`.
5. Wait for the reboot. Log in as the admin user (`alice` by default) and run `bootc status`.

**An ISO with VPN keys is a secret.** If you lose the stick, revoke the keys.
Use a one-use key for one host and a reusable key for more hosts.
See [kickstart/README.md](kickstart/README.md#installer-iso) for all settings.

### Install a new host with a Kickstart file

**WARNING: the install erases the target disk completely.**

1. Render a Kickstart file on your workstation:

   ```sh
   SSH_KEY_FILE=~/.ssh/id_ed25519.pub INSTALL_HOSTNAME=agent1 DISK=nvme0n1 mise run kickstart
   ```

   The file goes to `.state/agent1.ks` (mode 0600).
   It can hold secrets, so do not share it.
   `DISK` is required. Other disks stay untouched.
   Variables include `SSH_KEYS`, `SSH_KEY_FILE`, `PASSWORD_HASH`, `ADMIN_USER`, `SWAP_SIZE`,
   `IMAGE_REF`, `SIGNED`, and the VPN keys.
   See [kickstart/README.md](kickstart/README.md) for the full list.
2. Boot the target machine from the Fedora netinst ISO.
3. Give the file to Anaconda: a USB stick with the label `OEMDRV` and the file name `ks.cfg`,
   or the boot option `inst.ks=`. See [kickstart/README.md](kickstart/README.md).
4. Wait. Anaconda checks the image signature, installs the image, and reboots.
5. Log in as the admin user (`alice` by default) and check the result:

   ```sh
   bootc status
   ```

   The booted image must be `ghcr.io/dusansimic/fedora-agentic:stable`.

To install the Rawhide channel, set `IMAGE_REF=ghcr.io/dusansimic/fedora-agentic:latest`.

### Partition layout

The Kickstart file sets the layout. The image does not.

| Partition | File system | Size |
| --- | --- | --- |
| Boot partitions (`reqpart --add-boot`) | set by Anaconda | set by Anaconda |
| swap | swap | `SWAP_SIZE` MiB (default 16384 = 16 GiB). `0` means no swap partition. |
| `/` | ext4 | the rest of the disk |

### Swap

The default swap is a 16 GiB partition. Set another size with `SWAP_SIZE` (in MiB).
The image enables zswap and has no zram.
Disk swap lets the kernel move memory that nobody uses, for example from idle agents, out of RAM.
zswap compresses these pages in RAM first and moves the oldest ones to disk.
zram and disk swap together are a bad mix: zram fills with old pages, and active pages go to the slow disk.
The value 16 GiB is a starting value, not a measured one.
Without a swap partition, zswap has no effect.

### First boot: signature record

Anaconda checks the image signature, but `bootc` records the image as unverified.
At first boot, the unit `fedora-agentic-enforce-signature` runs `bootc switch --enforce-container-sigpolicy`
with the booted reference. It runs only if the signature policy has an entry for the image repository.
The image contains this entry for `ghcr.io/dusansimic/fedora-agentic`.
It does not reboot. The record changes at the next normal reboot.

## Administration

### Admin user

The Kickstart file creates one admin user, `alice` by default (`ADMIN_USER`).
The user is in group `wheel`. Group `wheel` has passwordless `sudo` (`NOPASSWD`).
**The admin has root on the host.** The root account is locked.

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
| `--admin` | Add the user to group `wheel` (passwordless sudo, root access). |
| `--docker` | Add the user to group `docker`. |
| `--virt` | Add the user to group `libvirt`. |

Example:

```sh
sudo agentic-user add erin --github erin-gh --shell fish --docker
```

The command also sets subuid and subgid for rootless Podman.
It enables linger, so user services and tmux sessions run after logout.

> **SECURITY.** Group `docker` gives root on the host.
> Group `libvirt` can reach root through VMs.
> Group `wheel` gives root.
> Add only trusted users to these groups.
> Rootless Docker (`--rootless-docker` in bootstrap) is the safer option.

### VPN join

The service `fedora-agentic-vpn-join` joins Tailscale and NetBird at boot.
It starts only if a file exists in `/etc/fedora-agentic/secrets/`.
The service deletes a key file after a successful join.
If a join fails, the service keeps the file and tries again.
It makes 5 attempts in total. The wait grows: about 30 s, 1.5 min, 5 min and 15 min.
After a reboot, it makes 5 new attempts if a key file is still there.

After the fifth failure, the service stops in the `failed` state.
The journal gets an error.
You see a notice when you log in with SSH and on the console.

| File | Content |
| --- | --- |
| `tailscale.authkey` | Tailscale auth key. |
| `tailscale.args` | Optional extra arguments for `tailscale up`. |
| `netbird.setupkey` | NetBird setup key. |
| `netbird.management-url` | Optional NetBird management URL (self-hosted). |

The Kickstart file writes these files for you (`TAILSCALE_AUTHKEY`, `NETBIRD_SETUPKEY`, ...).
You can also create them by hand with mode 0600 and owner root.
Then run this command. It also tries again after a failure:

```sh
sudo systemctl reset-failed fedora-agentic-vpn-join && sudo systemctl restart fedora-agentic-vpn-join
```

`reset-failed` sets the attempt count to zero.
Check the log with `journalctl -u fedora-agentic-vpn-join`.

To join by hand:

```sh
sudo tailscale up
sudo tailscale set --auto-update=false
sudo netbird up
```

`tailscale up` resets the self-update setting. The second command turns self-update off again.

### NetBird and Tailscale address overlap

Both VPNs use `100.64.0.0/10` by default.
When both run on one host, NetBird traffic can break.
Use one of these fixes:

- Change the NetBird network range in the NetBird dashboard. This is the best fix.
- Add the node attribute `disable-linux-cgnat-drop-rule` in the Tailscale policy file.

### Firewall

firewalld is on. The default zone is `public`. It allows `ssh` and `dhcpv6-client`.
The image removes `mdns` from this zone.
The interfaces `tailscale0` and `wt0` are in the firewalld `trusted` zone.
All ports are open on the VPN.

### Updates and rollback

- The service `bootc-fetch-apply-updates` only stages updates (`bootc upgrade`, no `--apply`).
  The host never reboots by itself.
- A staged update does not apply by itself. Reboot to apply it: `sudo systemctl reboot`.
  You choose the time.
- To fetch an update by hand: `sudo bootc upgrade`.
- CI builds a new image every day at 10:05 UTC.
  The daily build also brings the newest Tailscale version. Tailscale does not update itself.
- To go back to the previous image: `sudo bootc rollback`. Then reboot.
  The update timer stages the newest image again after some hours.
  To stay on the old image, pin a dated tag (next item), or stop the timer:
  `sudo systemctl disable --now bootc-fetch-apply-updates.timer`.
- To pin a version, switch to a dated tag:
  `sudo bootc switch --enforce-container-sigpolicy ghcr.io/dusansimic/fedora-agentic:stable-YYYYMMDD`.
- To change the channel, switch to the other tag. Then reboot:

  ```sh
  sudo bootc switch --enforce-container-sigpolicy ghcr.io/dusansimic/fedora-agentic:latest
  ```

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
- registers the `desktop` MCP server for Claude Code (see [Agent screens](#agent-screens)),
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

### Agent screens

Each Claude Code or Codex session can get its own virtual X screen (1440x900).
The screen starts when the agent first needs it.
The agent sees and controls only this screen, through the MCP server `desktop`.
Shell commands of the session get the `DISPLAY` of the screen, so `pnpm dev:desktop` opens there.
Headless browsers do not need a screen.

Setup:

- Codex: nothing to do.
- Claude Code: run `mise run agentic:bootstrap`, then start a new session.
  **If you ran the task before the image had agent screens, run it again.**

#### Watch a screen

You can watch a screen and take control with a VNC viewer on your computer (for example TigerVNC).
On the host, list the screens and get the commands:

```sh
agentic-screen list
agentic-screen watch 101
```

Then run the two printed commands on your computer. For example:

```sh
ssh -N -L 5901:/run/user/1000/agentic-screens/101.vnc erin@agent1
vncviewer localhost:5901
```

You can also ask the agent. Its tool `screen_info` gives the same commands.
The host opens no VNC port. The screen is a Unix socket that only your user can open, so SSH protects it.
The VNC connection has no password.
While the tunnel is open, other users of your computer can connect to its local port.

To sign in to a website, do it yourself on the screen. Do not give a password to the agent in the chat.

#### Lifetime and limits

- When a session ends, its screen and apps wait 30 minutes. The same session gets the screen back.
- At most 3 screens of a user wait at the same time. After that, the oldest one stops.
- When a screen stops, its apps and its browser profile (with the logins) are deleted.
- Each screen has a limit of 6 GB of memory and 1 GB of swap.
- One user can have 20 screens. All users of the host share the display numbers `:101` to `:199`.

To change the wait time, set it in seconds in a drop-in of the user service:

```sh
systemctl --user edit fedora-agentic-screend.service
```

```ini
[Service]
Environment=AGENTIC_SCREEN_KEEP=7200
```

Then run `systemctl --user restart fedora-agentic-screend.service`. This stops all your screens.
The service log is in `journalctl --user -u fedora-agentic-screend`.

### Forge CLI logins

| Forge | Command |
| --- | --- |
| GitHub | `gh auth login` |
| Forgejo (Codeberg) | `fj auth login`. If it fails, see `fj auth --help`. |

### Docker

- Group `docker`: ask the admin for `--docker`. This is root-equivalent.
- Rootless Docker: run `mise run agentic:bootstrap -- --rootless-docker`.
  Then log in again. Docker uses your own socket.

Rootless Podman works without setup.

### Automatic cleanup

Builds of many agents can fill the disk. The program `agentic-clean` removes old build data of your user.
A timer starts it each hour, but it cleans only one time each day.
If the disk is 85% full or more, it cleans at most every 6 hours. If normal rules are not sufficient, it applies the strict rules.

| Item | Data | Normal rule | Strict rule |
| --- | --- | --- | --- |
| `podman` | Podman images without a tag | created more than 7 days ago | 1 day |
| `go` | Go build cache | at most 30 GiB, the oldest entries go first | 10 GiB |
| `golangci-lint` | golangci-lint cache | at most 2 GiB | 1 GiB |
| `cargo` | Rust build folders. The finished programs stay | no build for 21 days | same |
| `npm` | npm cache | deleted if it is larger than 5 GiB | 1 GiB |
| `npx` | packages in `~/.npm/_npx` | not used for 14 days | 7 days |
| `grype` | Grype database | no update for 7 days | same |
| `buildah-cache` | Podman cache of `RUN --mount=type=cache` | not used for 14 days | same |

It never deletes containers (also stopped ones and toolboxes), volumes, images with a tag, Docker images,
Git worktrees or VM disks. It does not touch data that a running build uses.

```sh
agentic-clean status                   # size and rule of each item
agentic-clean run --dry-run            # show what the normal rules would delete
agentic-clean run --strict --only go   # apply a rule now
journalctl --user -u fedora-agentic-cleanup
```

If the disk is 90% full or more after a cleanup, you see a message at login.
Then look for data that only you can delete, for example VM disks, tagged images and old worktrees.

To change a value, write only this value to `~/.config/fedora-agentic/cleanup.toml`.
The admin can do the same for all users in `/etc/fedora-agentic/cleanup.toml`. Your file has priority.

```toml
enabled = true         # false stops the automatic cleanup
strict_percent = 85
warn_percent = 90

[go]
max_gib = 60
strict_max_gib = 20

[podman]
max_age_days = 14
strict_max_age_days = 2

[npx]
enabled = false        # each item has this key
```

The size items (`go`, `golangci-lint`, `npm`) have `max_gib` and `strict_max_gib`. The other items have `max_age_days`.
Only `podman` and `npx` also have `strict_max_age_days`.
If a file has an error, nothing is deleted and the service fails with a message.

To stop the timer of your user: `systemctl --user mask --now fedora-agentic-cleanup.timer`.

Docker limits its build cache itself, at 30 GiB. If less than 50 GiB of the disk is free, it goes down to 5 GiB.
The values are in `/etc/docker/daemon.json`. If you changed this file on a host, an update keeps your version.
Then add the `builder` key from [daemon.json](system_files/etc/docker/daemon.json) by hand and restart Docker.
For rootless Docker, the bootstrap task writes the same limit, but only if you have no `~/.config/docker/daemon.json`.

#### On a normal Fedora host

You can use the same cleanup on a Fedora host that does not run this image. Run this in the repository:

```sh
mise run cleanup:install --dry-run     # show each action
mise run cleanup:install
mise run cleanup:install --uninstall
```

The task asks for `sudo`. It installs the program, the timer and the three limits.
It does not change a file that it did not install, and it adds only the `builder` key to `/etc/docker/daemon.json`.
**It does not restart Docker**, because this stops all running containers. It prints the command.
The message at login is only in the image. On other hosts, look at `agentic-clean status`.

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
image.env              image name, registry, base image, STABLE_VERSION
mise.toml              dev tools and tasks
build_files/NN-*.sh    build steps, run in order. 99-cleanup.sh runs last
system_files/          copied to / in the image
keys/cosign.pub        public signing key (maintainer adds it)
kickstart/             Kickstart template, install screen (launch.sh, gui.py, ask.sh) and README
containers/iso-builder image with the tools for the ISO build
containers/gui-test    image with GTK and a headless display for test:gui
scripts/               channel.sh, ports.sh, render-kickstart.sh, iso.sh, build-iso.sh, vm.sh, install-cleanup.sh
tests/                 container-smoke.sh + smoke.d/, unit/, lib/, kickstart-render.sh, ask.sh, gui.sh + gui/, launch.sh, iso-args.sh, install-cleanup.sh, vm-acceptance.sh
.github/workflows/     CI build, test, push, sign
```

### Tasks

Install the tools with `mise install`. Then run `mise run <task>`.

| Task | Action |
| --- | --- |
| `build [tag] [--channel stable\|latest]` | Build the image as `localhost/fedora-agentic:<dir-name>` (`<dir-name>-latest` for `latest`). |
| `lint` | shellcheck, shfmt, ruff, hadolint, [arbitre](https://arbitre.jdx.dev), taplo, and the tests of `test:kickstart`, `test:iso` and `test:cleanup-install`. |
| `test:unit` | Python unit tests in `tests/unit/`. They need no X, systemd or root. |
| `test:smoke [tag] [--channel stable\|latest]` | Run `tests/container-smoke.sh` in the local image. |
| `test:kickstart` | Test `scripts/render-kickstart.sh` (no root, no network). |
| `test:iso` | Test the text install screen and the values of `iso` (no root, no network). |
| `test:cleanup-install` | Test `scripts/install-cleanup.sh` in temporary folders (no root, no network). |
| `cleanup:install [--dry-run] [--uninstall]` | Install the [automatic cleanup](#on-a-normal-fedora-host) on a normal Fedora host. |
| `test:gui` | Test the install window and its launcher in a container (rootless Podman, no VM). |
| `ports` | Write `.state/ports.env` (ports 20000-29999, from a hash of the repo path). |
| `kickstart` | Render `.state/<hostname>.ks`. See [kickstart/README.md](kickstart/README.md). |
| `iso [flags]` | Build an installer ISO in `.state/iso/`. See `mise run iso --help` and [kickstart/README.md](kickstart/README.md#installer-iso). |
| `vm:registry [tag] [--channel stable\|latest]` | Start a local registry (rootless Podman). Push the local image to it and sign it with a throwaway key. |
| `vm:up [tag] [--channel stable\|latest]` | Install a VM from the Fedora 45 installer with Kickstart (unattended). Then boot it. |
| `vm:refuse [tag] [--channel stable\|latest]` | Try to install an unsigned image. The installer must refuse it. Uses its own disk files. |
| `vm:iso [tag] [--channel stable\|latest]` | Like `vm:up`, but install with the real installer ISO. The test uses the install window. |
| `vm:iso-keys [tag] [--channel stable\|latest]` | Install an ISO with false VPN keys through the text screen and test the failed join. Uses its own disk files. |
| `vm:iso-fallback [tag] [--channel stable\|latest]` | Start the ISO without a display driver. The text screen must open. No install. |
| `vm:ssh` | SSH into the VM as `alice` with a throwaway key. |
| `vm:test` | Run `tests/vm-acceptance.sh` against the VM. |
| `vm:down [--purge]` | Stop the VM and registry. `--purge` removes the VM state. It keeps the installer cache. |

### VM test

The VM test installs the image the same way as a real host.
It uses the real Kickstart file with `SIGNED=1`, so it tests the signed install too.
It also tests the agent screens: two sessions, two users, the SSH tunnel, the Chromium sandbox,
the wait time and SELinux. `tests/lib/mcp-client.py` calls the desktop tools in the VM.

```sh
mise run build && mise run test:smoke
mise run vm:registry && mise run vm:up && mise run vm:test
mise run vm:down

# The same with the installer ISO
mise run vm:registry && mise run vm:iso && mise run vm:test
mise run vm:down
```

- Add `--channel latest` to `build`, `test:smoke`, `vm:registry` and `vm:up` to test the Rawhide channel.
  The Fedora 45 installer also installs the Rawhide image.
- `vm:refuse` proves that the installer refuses an unsigned image. Run it after `vm:registry`, before `vm:up`.
- `vm:registry` signs the image with a throwaway key in `.state/vm/`. Nothing is committed.
- `vm:up` downloads the installer files once. They are 1.2 GB in `.state/installer/`.
  `vm:down --purge` keeps this cache.
- The VM uses these ports from `.state/ports.env`:
  `REGISTRY_PORT` (base), `VM_SSH_PORT` (base + 1), `HTTP_PORT` (base + 2) and
  `VNC_PORT` (base + 3, the local end of the SSH tunnel to a screen).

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

Tools go to `/usr/share/mise/installs`. Do not use `/usr/local` on a host: it is read-only there.

### New Fedora release

When Fedora releases a new version (for example 46), move `stable` to it:

1. Change `STABLE_VERSION` in `image.env`.
2. Run `mise run build` and `mise run test:smoke`.
3. Run the VM test (`vm:registry`, `vm:up`, `vm:test`).
4. Merge the pull request. CI checks that the stable image has this version.

The old version tag stays in the registry and gets no more updates.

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
- A matrix builds the two channels, `stable` and `latest`, in separate jobs.
  A failed `latest` job (Rawhide) does not stop `stable`.
- Every run does lint, unit tests, build, a check of the image version, and smoke tests.
  The version comes from `VERSION_ID` in the image. For `stable`, it must be `STABLE_VERSION`.
- Only runs on `main` outside pull requests publish and sign.
  They publish only when both `keys/cosign.pub` and `SIGNING_SECRET` exist.
- First the job pushes the tag `sha-<short>-<channel>`. It signs the image digest
  with `SIGNING_SECRET` (old bundle format, because containers/image and rpm-ostree
  cannot read the new one yet). It verifies the signature with `keys/cosign.pub`.
  Then it moves the tags `<channel>-YYYYMMDD`, `<version>` and `<channel>` to this digest.
  See [Channels and tags](#channels-and-tags).

## Known limits

- Real hardware, real VPN logins and T3 Code are not covered by automated tests. Test them by hand.
  The VM tests use one virtual UEFI machine.
- The image is for x86_64 only. The Docker repo check uses x86_64.
- Agents of one user share access. One agent can open the screen of another agent of the same user.
  Separate screens prevent accidents, not attacks. For real isolation, use separate users.
- The image adds one SELinux rule, so that `ssh -L` can reach the VNC socket of a screen.
  A host with its own `semodule` changes keeps its own policy after an update. Install the rule there by hand:
  `sudo semodule -i /usr/share/selinux/packages/fedora-agentic-screens.cil`.
- Automatic tests do not cover GPU rendering on agent screens. Test it by hand on real hardware.
- In the Codex sandbox modes `read-only` and `workspace-write`, shell commands cannot connect to a screen.
  The agent must use the `launch` tool.
- Your own `developer_instructions` in `~/.codex/config.toml` replace the system text about screens.
  The tools still work.
- The system settings of Claude Code set `BASH_ENV`. Your own value in the Claude settings has no effect.
- The automatic cleanup knows only the default cache locations. If you set `GOCACHE`, `CARGO_HOME` or
  `npm_config_cache`, that cache is not cleaned. A `docker buildx` builder of your own also has its own cache.
- The automatic cleanup cannot see a build that uses the Podman API socket.
  If such a build uses an old layer without a tag at the same moment, it can fail one time. Start it again.
- The Kickstart admin has no linger, so the cleanup timer of this user runs only while the user is logged in.
- Rawhide (`latest`) can break at any time.
- The docker.com repo can lag a new Fedora release.
  `35-docker.sh` then falls back to the repo of an older release (at most two back) and prints a warning.
- System mise tools update only with the image (daily CI build).
  Users can install newer versions with `mise use -g`.
- The daily build takes the newest Tailscale version without review.
  The smoke tests run before publish. dnf checks the signature, but it gets the key from the
  Tailscale site on each build. The Docker and NetBird repos work the same way.
- The admin user has no password by default. Group `wheel` has a `NOPASSWD` rule,
  so `sudo` works without one.
- Docker publishes ports (`-p 8080:80`) on 127.0.0.1 by default, because Docker ports bypass
  firewalld. Publish to a VPN or public address on purpose: `-p 0.0.0.0:8080:80` or `-p <vpn-ip>:8080:80`.
