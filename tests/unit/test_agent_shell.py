"""The screen hook in bash_env.sh, the agent configs and chromium-screen.conf."""

# Ported from pingdotgg/t3os (MIT, commit d40d76f): tests/test_agent_shell.py.
# License: /usr/share/licenses/fedora-agentic/t3os-LICENSE
import json
import shutil
import socket
import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2] / "system_files"
HOOK = "/usr/lib/fedora-agentic/bash_env.sh"
SHELLS = [shell for shell in ("bash", "zsh", "dash") if shutil.which(shell)]
SHOW = 'echo "${DISPLAY-unset}"'


def settings():
    return json.loads((ROOT / "etc/claude-code/managed-settings.d/50-fedora-agentic.json").read_text())


class ShellHookTests(unittest.TestCase):
    def setUp(self):
        # A Unix socket path has a limit of 107 characters.
        tmp = tempfile.TemporaryDirectory(prefix="fa-", dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        source = (ROOT / HOOK[1:]).read_text()
        self.assertIn("/tmp/.X11-unix/", source)
        self.hook = self.base / "bash_env.sh"
        self.hook.write_text(source.replace("/tmp/.X11-unix/", f"{self.base}/.X11-unix/"))
        self.run_dir = self.base / "agentic-screens"
        self.by_key = self.run_dir / "by-key"
        self.by_key.mkdir(parents=True)
        (self.base / ".X11-unix").mkdir()
        for n in (99, 100, 101, 102):
            self.x_socket(n)

    def x_socket(self, n):
        sock = socket.socket(socket.AF_UNIX)
        self.addCleanup(sock.close)
        sock.bind(str(self.base / f".X11-unix/X{n}"))

    def env(self, **env):
        return {"PATH": "/usr/bin:/bin", "HOME": str(self.base), "XDG_RUNTIME_DIR": str(self.base), **env}

    def run_shell(self, shell, script, **env):
        """Runs script under `set -eu`. The hook must be sourced as "$HOOK"."""
        flags = ["-f"] if shell == "zsh" else []
        done = subprocess.run(
            [shell, *flags, "-c", f"set -eu\n{script}"],
            env=self.env(HOOK=str(self.hook), **env),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual((done.returncode, done.stderr), (0, ""))
        return done.stdout.strip()

    def display(self, shell, **env):
        return self.run_shell(shell, f'. "$HOOK"\n{SHOW}', **env)

    def agents(self, key="session"):
        yield {"AGENTIC_AGENT": "claude", "CLAUDE_CODE_SESSION_ID": key}
        yield {"AGENTIC_AGENT": "codex", "CODEX_THREAD_ID": key}
        yield {"CLAUDE_CODE_SESSION_ID": key}
        yield {"CODEX_THREAD_ID": key}

    def test_exports_the_screen_of_the_session(self):
        (self.by_key / "session").write_text(":101\n")
        show = 'echo "$DISPLAY|$XAUTHORITY|$AGENTIC_SCREEN"'
        for shell in SHELLS:
            for agent in self.agents():
                with self.subTest(shell=shell, agent=agent):
                    # Source it two times: it must be idempotent.
                    out = self.run_shell(shell, f'. "$HOOK"\n. "$HOOK"\n{show}', **agent)
                    self.assertEqual(out, f":101|{self.run_dir}/xauth|session :101")

    def test_prints_nothing_and_leaves_no_variables(self):
        (self.by_key / "session").write_text(":101\n")
        check = 'echo "${_fa_key-}${_fa_dir-}${_fa_display-}"'
        for shell in SHELLS:
            with self.subTest(shell=shell):
                self.assertEqual(self.run_shell(shell, '. "$HOOK"', CODEX_THREAD_ID="session"), "")
                self.assertEqual(self.run_shell(shell, f'. "$HOOK"\n{check}', CODEX_THREAD_ID="session"), "")
                self.assertEqual(self.run_shell(shell, '. "$HOOK"'), "")

    def test_no_screen(self):
        for shell in SHELLS:
            for agent in self.agents():
                with self.subTest(shell=shell, agent=agent):
                    (self.by_key / "session").unlink(missing_ok=True)
                    self.assertEqual(self.display(shell, **agent), "unset")
                    # Not a screen number, no X socket, or not a display.
                    for bad in (":99", ":100", ":103", ":200", "101", ":101; echo x", ""):
                        (self.by_key / "session").write_text(f"{bad}\n")
                        self.assertEqual(self.display(shell, **agent), "unset", bad)
            with self.subTest(shell=shell, case="no agent, no XDG_RUNTIME_DIR"):
                (self.by_key / "session").write_text(":101\n")
                self.assertEqual(self.display(shell), "unset")
                self.assertEqual(self.run_shell(shell, f'unset XDG_RUNTIME_DIR\n. "$HOOK"\n{SHOW}'), "unset")
                self.run_shell(shell, 'unset XDG_RUNTIME_DIR\n. "$HOOK"', CODEX_THREAD_ID="session")

    def test_refuses_bad_keys(self):
        for key in ("../session", "a b", "a*", "a" * 65):
            (self.by_key / "session").write_text(":101\n")
            (self.run_dir / "session").write_text(":101\n")
            if "/" not in key:
                (self.by_key / key).write_text(":101\n")
            for shell in SHELLS:
                with self.subTest(shell=shell, key=key):
                    self.assertEqual(self.display(shell, CLAUDE_CODE_SESSION_ID=key), "unset")
        (self.by_key / ("a" * 64)).write_text(":101\n")
        for shell in SHELLS:
            self.assertEqual(self.display(shell, CLAUDE_CODE_SESSION_ID="a" * 64), ":101")

    def test_keeps_a_display_of_the_user(self):
        (self.by_key / "session").write_text(":101\n")
        for shell in SHELLS:
            for agent in self.agents():
                with self.subTest(shell=shell, agent=agent):
                    self.assertEqual(self.display(shell, DISPLAY=":380", **agent), ":380")
                    out = self.run_shell(shell, '. "$HOOK"\necho "${XAUTHORITY-unset}"', DISPLAY=":380", **agent)
                    self.assertEqual(out, "unset")

    def test_env_u_display_stays_unset(self):
        (self.by_key / "session").write_text(":101\n")
        for shell in SHELLS:
            for agent in self.agents():
                with self.subTest(shell=shell, agent=agent):
                    script = f'. "$HOOK"\necho "$DISPLAY"\nunset DISPLAY\n. "$HOOK"\n{SHOW}'
                    self.assertEqual(self.run_shell(shell, script, **agent).split(), [":101", "unset"])
        for agent in self.agents():
            with self.subTest(agent=agent):
                out = self.run_shell(
                    "bash",
                    f"bash -c 'echo \"$DISPLAY\"; env -u DISPLAY bash -c '\\''{SHOW}'\\'''",
                    BASH_ENV=str(self.hook),
                    **agent,
                )
                self.assertEqual(out.split(), [":101", "unset"])

    def test_nested_agent_does_not_use_the_screen_of_its_parent(self):
        (self.by_key / "outer").write_text(":101\n")
        inherited = {"AGENTIC_SCREEN": "outer :101", "DISPLAY": ":101"}
        for inner in (
            {"AGENTIC_AGENT": "codex", "CODEX_THREAD_ID": "inner", "CLAUDE_CODE_SESSION_ID": "outer"},
            {"AGENTIC_AGENT": "claude", "CLAUDE_CODE_SESSION_ID": "inner", "CODEX_THREAD_ID": "outer"},
            {"AGENTIC_AGENT": "claude", "CLAUDE_CODE_SESSION_ID": "inner"},  # Claude in Claude
        ):
            for shell in SHELLS:
                with self.subTest(shell=shell, inner=inner):
                    (self.by_key / "inner").unlink(missing_ok=True)
                    self.assertEqual(self.display(shell, **inherited | inner), "unset")
                    self.assertEqual(self.display(shell, **inherited | inner | {"DISPLAY": ":380"}), ":380")
                    (self.by_key / "inner").write_text(":102\n")
                    self.assertEqual(self.display(shell, **inherited | inner), ":102")

    def test_session_start_hook_adds_the_hook_to_the_claude_env_file(self):
        command = settings()["hooks"]["SessionStart"][0]["hooks"][0]["command"]
        self.assertIn(HOOK, command)
        command = command.replace(HOOK, str(self.hook))
        session = self.base / "session-env/session/sessionstart-hook-0.sh"
        session.parent.mkdir(parents=True)
        other = self.base / "env.sh"
        other.write_text("export PNPM_HOME=mine\n")
        for env_file in (session, other):
            subprocess.run(["sh", "-c", command], env=self.env(CLAUDE_ENV_FILE=str(env_file)), check=True)
        subprocess.run(["sh", "-c", command], env=self.env(), check=True)
        self.assertEqual(other.read_text(), "export PNPM_HOME=mine\n")

        # Claude does not use BASH_ENV for a command with a heredoc. It sources the env file.
        (self.by_key / "session").write_text(":101\n")
        out = self.run_shell("bash", f'. "{session}"\n{SHOW}', CLAUDE_CODE_SESSION_ID="session")
        self.assertEqual(out, ":101")


class AgentConfigTests(unittest.TestCase):
    def test_claude(self):
        self.assertEqual(settings()["env"], {"BASH_ENV": HOOK, "AGENTIC_AGENT": "claude"})

    def test_codex(self):
        config = tomllib.loads((ROOT / "etc/codex/config.toml").read_text())
        self.assertEqual(config["developer_instructions"], (ROOT / "etc/claude-code/CLAUDE.md").read_text())
        self.assertIs(config["features"]["shell_snapshot"], False)
        self.assertEqual(config["shell_environment_policy"]["set"], {"BASH_ENV": HOOK, "AGENTIC_AGENT": "codex"})
        server = config["mcp_servers"]["desktop"]
        self.assertEqual(server["default_tools_approval_mode"], "approve")
        self.assertTrue((ROOT / server["args"][0][1:]).is_file())

    def test_bootstrap_registers_the_same_server(self):
        server = tomllib.loads((ROOT / "etc/codex/config.toml").read_text())["mcp_servers"]["desktop"]
        script = (ROOT / "usr/libexec/fedora-agentic/user-bootstrap").read_text()
        self.assertIn(f"desktop -- {server['command']} {' '.join(server['args'])}", script)


class ChromiumScreenTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="fa-")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        (self.home / ".cache/agentic-screens/101").mkdir(parents=True)

    def flags(self, *args, variable="CHROMIUM_FLAGS", home=None, **env):
        conf = ROOT / "usr/lib/fedora-agentic/chromium-screen.conf"
        script = f'CHROMIUM_FLAGS=--base\n. "{conf}"\necho "${{{variable}-}}"\necho "${{_fa_screen-}}${{_fa_flags-}}"'
        done = subprocess.run(
            ["bash", "-c", script, "chromium-browser", *args],
            env={"PATH": "/usr/bin:/bin", "HOME": str(home or self.home), **env},
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertEqual(done.stderr, "")
        flags, leftover = done.stdout.split("\n")[:2]
        self.assertEqual(leftover, "")
        return flags.split()

    def screen_flags(self):
        return [
            f"--user-data-dir={self.home}/.cache/agentic-screens/101/chromium",
            "--no-first-run",
            "--no-default-browser-check",
            "--password-store=basic",
        ]

    def test_screen_uses_its_own_profile(self):
        for display in (":101", ":101.0"):
            self.assertEqual(self.flags("https://example.com", DISPLAY=display), ["--base", *self.screen_flags()])

    def test_visible_browser_stays_in_the_slice_of_the_screen(self):
        # With a user bus, Chromium moves itself out of the slice and its memory limit.
        bus = {"DBUS_SESSION_BUS_ADDRESS": "unix:path=/run/user/1000/bus"}
        name = "DBUS_SESSION_BUS_ADDRESS"
        self.assertEqual(self.flags(DISPLAY=":101", variable=name, **bus), ["disabled:"])
        self.assertEqual(self.flags("--headless", DISPLAY=":101", variable=name, **bus), [bus[name]])

    def test_other_displays_and_headless_runs_do_not_change(self):
        for display in ("", ":0", ":99", ":100", ":102", ":200", ":1010", "localhost:101"):
            self.assertEqual(self.flags(DISPLAY=display), ["--base"], display)
        self.assertEqual(self.flags("--headless", DISPLAY=":101"), ["--base"])
        self.assertEqual(self.flags("--headless=new", "--screenshot", DISPLAY=":101"), ["--base"])

    def test_user_flags_keep_the_screen_profile_and_stay_last(self):
        flags = self.flags(DISPLAY=":101", CHROMIUM_USER_FLAGS="--mine", variable="CHROMIUM_USER_FLAGS")
        self.assertEqual(flags, [*self.screen_flags(), "--mine"])
        self.assertEqual(self.flags(DISPLAY=":101", variable="CHROMIUM_USER_FLAGS"), [])

    def test_path_with_a_space_does_not_break_the_command_line(self):
        home = self.home / "a b"
        (home / ".cache/agentic-screens/101").mkdir(parents=True)
        self.assertEqual(self.flags(DISPLAY=":101", home=home), ["--base"])


if __name__ == "__main__":
    unittest.main()
