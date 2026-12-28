"""The agent screens daemon, with no systemd, X server or root.

Ported from pingdotgg/t3os (MIT, commit d40d76f): tests/test_desktop.py.
License: /usr/share/licenses/fedora-agentic/t3os-LICENSE
"""

import importlib.machinery
import importlib.util
import io
import json
import os
import pwd
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True

SCRIPT = Path(__file__).resolve().parents[2] / "system_files/usr/bin/agentic-screen"


def load_screen():
    loader = importlib.machinery.SourceFileLoader("agentic_screen", str(SCRIPT))
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    loader.exec_module(module)
    return module


@unittest.skipUnless(sys.platform == "linux", "the daemon needs Linux")
class DaemonTests(unittest.TestCase):
    """The bookkeeping of the daemon. A fake X server is a pair of real sockets in a temporary folder."""

    def setUp(self):
        self.screen = screen = load_screen()
        # A Unix socket path has a limit of 107 characters.
        tmp = tempfile.TemporaryDirectory(prefix="fa-", dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.by_key = self.home / "by-key"
        self.xauth = self.home / "xauth"
        self.servers: dict[int, list[socket.socket]] = {}
        self.commands: list[list[str]] = []  # every command that the daemon runs
        self.addCleanup(lambda: [self.stop(n) for n in list(self.servers)])
        screen.x_socket = lambda n: f"{tmp.name}/X{n}"
        screen.x_lock = lambda n: f"{tmp.name}/X{n}-lock"
        mocks = mock.patch.multiple(
            screen,
            DIR=tmp.name,
            HOME=tmp.name,
            sweep=mock.DEFAULT,
            in_screen=mock.DEFAULT,
            subprocess=mock.DEFAULT,
            time=mock.DEFAULT,
            keep_awake=mock.DEFAULT,
            on_display=mock.DEFAULT,
            in_slice=mock.DEFAULT,
        )
        self.mocks = mocks.start()
        self.addCleanup(mocks.stop)
        self.mocks["on_display"].return_value = {}
        self.mocks["in_slice"].return_value = True
        self.mocks["in_screen"].side_effect = self.in_screen
        self.mocks["subprocess"].run.side_effect = self.run_command

    def listen(self, address: str) -> socket.socket:
        server = socket.socket(socket.AF_UNIX)
        self.addCleanup(server.close)
        server.bind(address)
        server.listen(1000)
        return server

    def x_server(self, n: int) -> None:
        path = self.screen.x_socket(n)
        self.servers[n] = [self.listen(path), self.listen("\0" + path)]

    def stop(self, n: int) -> None:
        for server in self.servers.pop(n, []):
            server.close()
        if os.path.exists(self.screen.x_socket(n)):
            os.remove(self.screen.x_socket(n))

    def in_screen(self, n: int, *argv: str, **options) -> None:
        if argv[0] == "Xvnc":
            self.x_server(n)

    def run_command(self, argv: list[str], **options) -> mock.Mock:
        self.commands.append(argv)
        if argv[0] == "xauth":
            Path(argv[argv.index("-f") + 1]).write_text(options["input"])
        elif argv[:3] == ["systemctl", "--user", "stop"] and "*" not in argv[3]:
            self.stop(int(argv[3].removeprefix("agentic-screen-").removesuffix(".slice")))
        return mock.Mock(returncode=0, stdout="", stderr="")

    def cookies(self, path: Path | None = None) -> dict[int, list[str]]:
        """The entries of a cookie file: display number -> fields."""
        entries = [line.split() for line in (path or self.xauth).read_text().splitlines()]
        return {int(bytes.fromhex(fields[4])): fields for fields in entries}

    def test_a_screen_that_fails_to_start_frees_its_number(self):
        def broken(n, *argv, **options):
            self.in_screen(n, *argv)
            if argv[0] == "openbox":
                raise OSError("systemd is busy")

        screens = self.screen.Screens()
        self.mocks["in_screen"].side_effect = broken
        for _ in range(len(self.screen.NUMBERS) + 1):
            with self.assertRaisesRegex(OSError, "busy"):
                screens.create("Claude", "session")
        self.assertEqual((screens.live, screens.cookies, self.servers), ({}, {}, {}))
        self.assertEqual(len(screens.free), len(self.screen.NUMBERS))

    def test_the_x_server_has_a_cookie_and_no_tcp_port_and_keeps_its_size(self):
        self.screen.Screens().create("Claude")
        argv = self.mocks["in_screen"].call_args_list[0].args[1:]
        options = {
            name: argv[argv.index(name) + 1]
            for name in argv
            if name.startswith("-") and argv.index(name) + 1 < len(argv)
        }
        self.assertEqual(argv[:2], ("Xvnc", ":101"))
        self.assertEqual(options["-auth"], f"{self.home}/101.auth")
        self.assertEqual(options["-rfbport"], "-1")
        self.assertEqual(options["-nolisten"], "tcp")
        self.assertEqual(options["-rfbunixpath"], f"{self.home}/101.vnc")
        self.assertEqual(options["-rfbunixmode"], "0600")
        self.assertEqual(options["-SecurityTypes"], "None")
        self.assertIn("-AcceptSetDesktopSize=0", argv)

    def test_the_cookie_file_has_one_entry_per_screen_and_no_cookie_is_on_a_command_line(self):
        screens = self.screen.Screens()
        first, second = screens.create("Claude"), screens.create("Codex")
        entries = self.cookies()
        self.assertEqual(sorted(entries), [first, second])
        for n, fields in entries.items():
            # family, then length and value of: host name, number, protocol, cookie
            self.assertEqual(fields[0], "ffff")  # any host name
            self.assertEqual(bytes.fromhex(fields[6]), b"MIT-MAGIC-COOKIE-1")
            self.assertEqual((fields[7], bytes.fromhex(fields[8])), ("0010", screens.cookies[n]))
        self.assertNotEqual(screens.cookies[first], screens.cookies[second])
        for cookie in screens.cookies.values():
            self.assertFalse([argv for argv in self.commands if cookie.hex() in " ".join(argv)])

        screens.destroy(first)
        self.assertEqual(sorted(self.cookies()), [second])
        screens.destroy(second)
        self.assertFalse(self.xauth.exists())

    def test_each_x_server_accepts_only_the_cookie_of_its_screen(self):
        screens = self.screen.Screens()
        first, second = screens.create("Claude"), screens.create("Codex")
        servers = [call.args for call in self.mocks["in_screen"].call_args_list if call.args[1] == "Xvnc"]
        self.assertEqual(
            [args[args.index("-auth") + 1] for args in servers],
            [f"{self.home}/{first}.auth", f"{self.home}/{second}.auth"],
        )
        for n in (first, second):
            server_file = self.cookies(self.home / f"{n}.auth")
            self.assertEqual(server_file, {n: self.cookies()[n]})  # this cookie and no other
        self.assertEqual(sorted(self.cookies()), [first, second])  # clients have all

        # The X server stops first: with no cookie file it can let each user in.
        seen = []

        def run(argv, **options):
            if argv[:3] == ["systemctl", "--user", "stop"]:
                seen.append(sorted(path.name for path in self.home.glob("*.auth")))
            return self.run_command(argv, **options)

        self.mocks["subprocess"].run.side_effect = run
        screens.destroy(first)
        screens.destroy(second)
        self.assertEqual(seen, [[f"{first}.auth", f"{second}.auth"], [f"{second}.auth"]])
        self.assertEqual(list(self.home.glob("*.auth*")), [])

    def test_no_screen_starts_when_the_cookie_cannot_be_written(self):
        def full_disk(argv, **options):
            if argv[0] == "xauth":
                return mock.Mock(returncode=1, stderr="no space left")
            return self.run_command(argv, **options)

        self.mocks["subprocess"].run.side_effect = full_disk
        screens = self.screen.Screens()
        with redirect_stderr(io.StringIO()), self.assertRaisesRegex(OSError, "no space left"):
            screens.create("Claude")
        self.assertEqual((screens.live, self.servers), ({}, {}))
        self.mocks["in_screen"].assert_not_called()

    def test_a_number_that_another_user_takes_before_the_start_is_not_used(self):
        def taken_first(n, *argv, **options):
            if argv[0] == "Xvnc":
                self.x_server(n)  # for 101 this is the server of the other user, which was faster

        def run(argv, **options):
            if argv[:3] == ["systemctl", "--user", "is-active"]:
                return mock.Mock(returncode=3)  # our Xvnc stopped: "Server is already active"
            if argv[0] == "xdpyinfo":
                asked.append(options["env"]["DISPLAY"])
            if argv[:3] == ["systemctl", "--user", "stop"] and "101" in argv[3]:
                return mock.Mock(returncode=0)  # the other server goes on
            return self.run_command(argv, **options)

        asked = []
        self.mocks["in_screen"].side_effect = taken_first
        self.mocks["subprocess"].run.side_effect = run
        self.mocks["in_slice"].side_effect = lambda pid, n: n != 101
        screens = self.screen.Screens()
        with redirect_stderr(io.StringIO()) as err:
            self.assertEqual(screens.create("Claude", "session"), 102)
        self.assertIn(":101", err.getvalue())
        self.assertEqual(asked, [":102"])  # the other server never got a cookie
        self.assertEqual((sorted(screens.live), sorted(self.cookies())), ([102], [102]))
        self.assertTrue(os.path.exists(self.screen.x_socket(101)))  # not our file
        self.assertEqual((self.by_key / "session").read_text(), ":102\n")
        self.assertNotIn(mock.call(101, "session"), self.mocks["sweep"].call_args_list)

    def test_create_gives_up_when_no_x_server_starts(self):
        self.mocks["in_screen"].side_effect = None  # no sockets
        self.mocks["subprocess"].run.side_effect = lambda argv, **options: (
            mock.Mock(returncode=3) if "is-active" in argv else self.run_command(argv, **options)
        )
        screens = self.screen.Screens()
        with redirect_stderr(io.StringIO()), self.assertRaisesRegex(RuntimeError, "cannot start a screen"):
            screens.create("Claude")
        self.assertEqual(self.mocks["in_screen"].call_count, self.screen.TRIES)
        self.assertEqual(screens.live, {})

    def test_one_user_has_a_limit_of_screens(self):
        self.screen.MAX = 3
        screens = self.screen.Screens()
        first, *_ = [screens.create("Claude") for _ in range(3)]
        with self.assertRaisesRegex(RuntimeError, "3 screens"):
            screens.create("Claude")
        self.assertEqual(len(screens.live), 3)
        screens.destroy(first)
        screens.create("Claude")

    def test_a_display_is_ours_only_with_our_user_and_our_slice(self):
        self.assertFalse(self.screen.ours(101))  # nothing listens
        Path(self.screen.x_socket(101)).touch()  # a plain file proves nothing
        self.assertFalse(self.screen.ours(101))
        os.remove(self.screen.x_socket(101))
        self.x_server(101)
        self.assertTrue(self.screen.ours(101))
        with mock.patch("os.getuid", return_value=os.getuid() + 1):
            self.assertFalse(self.screen.ours(101))
        self.mocks["in_slice"].return_value = False
        self.assertFalse(self.screen.ours(101))
        self.assertFalse(load_screen().in_slice(os.getpid(), 101))

    def test_a_number_that_something_else_uses_is_not_given_out(self):
        self.mocks["on_display"].side_effect = lambda n, kept: {4242: "7"} if n == 101 else {}
        self.listen(self.screen.x_socket(102))
        self.listen("\0" + self.screen.x_socket(103))  # an X server with its own /tmp
        Path(self.screen.x_socket(104)).touch()
        Path(self.screen.x_lock(105)).touch()
        others = {self.screen.x_socket(104), self.screen.x_lock(105)}
        self.screen.foreign = lambda path: path in others
        self.assertEqual(self.screen.Screens().create("Claude"), 106)

    def test_the_files_of_another_user_stay(self):
        path, lock = Path(self.screen.x_socket(101)), Path(self.screen.x_lock(101))
        path.touch()
        lock.touch()
        with mock.patch("os.getuid", return_value=os.getuid() + 1):
            self.assertTrue(self.screen.foreign(str(path)))
            self.screen.remove_x_files(101)
        self.assertTrue(path.exists() and lock.exists())
        self.screen.remove_x_files(101)  # ours, as after a kill
        self.assertFalse(path.exists() or lock.exists())

    def test_the_number_of_a_closed_screen_is_given_out_last(self):
        self.screen.NUMBERS = range(101, 104)
        screens = self.screen.Screens()
        a, b = screens.create("a"), screens.create("b")
        screens.destroy(b)
        screens.destroy(a)
        self.assertNotIn(screens.create("c"), (a, b))  # unused first
        self.assertEqual(screens.create("d"), b)  # then the one free longest
        self.assertEqual(screens.create("e"), a)
        with self.assertRaisesRegex(RuntimeError, "no display number"):
            screens.create("f")

    def test_a_new_screen_never_gets_the_files_of_an_old_one(self):
        self.screen.NUMBERS = range(101, 102)  # so the next screen must get the old number
        screens = self.screen.Screens()
        n = screens.create("Claude")
        folder = self.home / f".cache/agentic-screens/{n}"
        self.assertEqual(folder.stat().st_mode & 0o777, 0o700)
        (folder / "chromium").mkdir()
        with mock.patch.object(self.screen.shutil, "rmtree"):  # as when a file cannot be deleted
            screens.destroy(n)
            with self.assertRaises(RuntimeError):
                screens.create("Codex")
        self.assertEqual(screens.create("Codex"), n)
        self.assertEqual(list(folder.iterdir()), [])

    def test_closing_an_old_screen_keeps_the_new_one_of_the_same_session(self):
        screens = self.screen.Screens()
        old, new = screens.create("Claude", "session"), screens.create("Claude", "session")
        screens.destroy(old)
        self.assertEqual((self.by_key / "session").read_text(), f":{new}\n")
        screens.destroy(new)
        self.assertEqual(list(self.by_key.iterdir()), [])

    def test_closing_the_newest_screen_does_not_leave_its_number_to_the_session(self):
        screens = self.screen.Screens()
        screens.create("Claude", "session")
        screens.destroy(screens.create("Claude", "session"))
        self.assertEqual(list(self.by_key.iterdir()), [])

    def test_a_bad_session_key_gets_no_file(self):
        screens = self.screen.Screens()
        for key in ("", "../x", "a b", "a" * 65):
            screens.create("Claude", key)
        self.assertFalse(self.by_key.exists())

    def test_an_app_goes_on_after_its_first_process_and_gets_the_display_and_cookie(self):
        in_screen = load_screen().in_screen
        in_screen.__globals__.update(subprocess=self.mocks["subprocess"], DIR=str(self.home))
        in_screen(101, "bash", "-lc", "code .", cwd="/work", unit="agentic-screen-101-app.service", app=True)
        in_screen(101, "openbox")
        app, own = self.commands
        options = app[: app.index("--")]
        self.assertIn("--property=ExitType=cgroup", options)
        self.assertNotIn("--property=ExitType=cgroup", own)
        for wanted in (
            "--slice=agentic-screen-101.slice",
            "DISPLAY=:101",
            f"XAUTHORITY={self.xauth}",
            "--unit=agentic-screen-101-app.service",
            "--working-directory=/work",
            "--expand-environment=no",
        ):
            self.assertIn(wanted, options)

    def test_a_screen_waits_for_its_session_and_for_no_other(self):
        screen, screens, shell = self.screen, self.screen.SCREENS, self.by_key / "login"
        server = screen.Server(screen.ctl(), screen.Session)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True).start()
        self.addCleanup(server.shutdown)

        def start(key=""):
            conn = screen.connect()
            self.addCleanup(conn.close)
            reply = screen.request(conn, {"op": "create", "key": key})
            n = reply["n"]
            self.assertEqual(
                reply,
                {"n": n, "display": f":{n}", "xauthority": str(self.xauth), "vnc": f"{self.home}/{n}.vnc"},
            )
            return n, conn

        def end(conn, live, waiting):
            conn.close()
            deadline = time.monotonic() + 10
            while (set(screens.live), set(screens.waiting)) != (live, waiting):
                self.assertLess(time.monotonic(), deadline, (screens.live, screens.waiting))
                time.sleep(0.01)

        (login, first), (_, second) = start("login"), start()
        end(second, {login}, set())  # no session can ask for this one
        twin, second = start("login")  # two agents with one session
        end(first, {login, twin}, {login})
        self.assertEqual(shell.read_text(), f":{twin}\n")
        self.assertEqual((self.by_key / f"login.{login}").read_text(), f":{login}\n")  # for the next daemon
        other, third = start("other")
        again, first = start("login")
        self.assertEqual((again, len({login, twin, other})), (login, 3))
        self.assertEqual(shell.read_text(), f":{login}\n")
        end(first, {login, twin, other}, {login})
        # The end of the wait stops what has this DISPLAY, so new shell commands do not get it.
        self.assertFalse(shell.exists())
        self.stop(login)  # its X server dies
        new, first = start("login")
        self.assertNotIn(new, (login, twin, other))
        screen.KEEP_MAX = 1
        end(second, {new, twin, other}, {twin})  # the dead one closed too
        end(third, {new, other}, {other})  # the oldest goes first
        end(first, {new}, {new})
        screens.keep = 0
        end(start("login")[1], set(), set())
        self.assertEqual(list(self.by_key.iterdir()), [])
        self.assertEqual(list(self.home.glob("*auth*")), [])

    def test_a_bad_request_keeps_the_connection(self):
        server = self.screen.Server(self.screen.ctl(), self.screen.Session)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True).start()
        self.addCleanup(server.shutdown)
        with self.screen.connect() as conn, conn.makefile("rw") as io_:
            replies = []
            for line in ("no json", '{"op": "run", "argv": ["xterm"]}', "{}", '{"op": "list"}'):
                io_.write(line + "\n")
                io_.flush()
                replies.append(json.loads(io_.readline()))
        self.assertEqual([list(reply) for reply in replies], [["error"]] * 3 + [["screens"]])

    def test_the_daemon_takes_the_socket_of_systemd_and_leaves_its_file(self):
        screen = self.screen
        with self.listen(screen.ctl()) as systemd:
            inode = os.stat(screen.ctl()).st_ino
            fd = os.dup(systemd.fileno())
            env = {"LISTEN_FDS": "1", "LISTEN_PID": str(os.getpid())}
            with (
                mock.patch.dict(os.environ, env),
                mock.patch.object(screen, "LISTEN_FD", fd),
                screen.listener() as server,
            ):
                self.assertEqual(server.socket.fileno(), fd)
                threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True).start()
                with screen.connect() as conn:
                    self.assertEqual(screen.request(conn, {"op": "list"}), {"screens": {}})
                server.shutdown()
            self.assertEqual(os.stat(screen.ctl()).st_ino, inode)

    def test_without_the_socket_of_systemd_the_daemon_makes_its_own(self):
        path = Path(self.screen.ctl())
        # The variables of another process, such as a parent that systemd started.
        for env in ({}, {"LISTEN_FDS": "1", "LISTEN_PID": "1"}):
            with self.subTest(env=env), mock.patch.dict(os.environ, env):
                path.unlink(missing_ok=True)
                path.touch()  # left by a daemon that ran before
                with self.screen.listener():
                    self.assertTrue(path.is_socket())
                    self.assertEqual(path.stat().st_mode & 0o777, 0o600)

    def test_the_daemon_removes_the_screens_that_ran_before_it_and_no_others(self):
        self.by_key.mkdir()
        (self.by_key / "cut").touch()  # a full disk
        (self.by_key / "session").write_text(":103\n")
        (self.by_key / "waiting.104").write_text(":104\n")
        for name in ("103.auth", "103.vnc", "105.auth", "106.auth.new", "xauth", "xauth.new"):  # 105 had no session key
            (self.home / name).touch()
        profile = self.home / ".cache/agentic-screens/105/chromium"
        profile.mkdir(parents=True)
        self.screen.clean_up()
        # Not every number, because tests that run under xvfb-run use these too.
        self.assertCountEqual(
            self.mocks["sweep"].call_args_list,
            [mock.call(103, "session"), mock.call(104, "waiting"), mock.call(105, "")],
        )
        self.assertIn(["systemctl", "--user", "stop", "agentic-screen-*.slice"], self.commands)
        self.assertEqual(list(self.home.iterdir()), [self.home / ".cache"])
        self.assertFalse(profile.exists())

    def test_the_wait_time_comes_from_the_environment_at_start(self):
        for env, keep in (({"AGENTIC_SCREEN_KEEP": "5"}, 5), ({}, 30 * 60)):
            with (
                self.subTest(env=env),
                mock.patch.dict(os.environ, env),
                mock.patch.object(self.screen, "listener") as listener,
            ):
                if not env:
                    os.environ.pop("AGENTIC_SCREEN_KEEP", None)
                self.screen.daemon()
                self.assertEqual(self.screen.SCREENS.keep, keep)
                listener.return_value.__enter__.return_value.serve_forever.assert_called_once()

    def test_watch_shows_the_commands_for_a_screen(self):
        with self.assertRaises(SystemExit):
            self.screen.watch(101)
        (self.home / "101.vnc").touch()
        with redirect_stdout(io.StringIO()) as out:
            self.screen.watch(101)
        user, host = pwd.getpwuid(os.getuid()).pw_name, os.uname().nodename
        self.assertEqual(
            out.getvalue().splitlines(),
            [
                f"ssh -N -L 5901:{self.home}/101.vnc {user}@{host}",
                "vncviewer localhost:5901        # TigerVNC on your computer",
            ],
        )


class HoldTests(unittest.TestCase):
    def test_hold_closes_the_connection_on_enter_eof_and_interrupt(self):
        screen = load_screen()
        for end, code in (
            ("", None),
            (EOFError(), "agentic-screen hold: standard input closed"),
            (KeyboardInterrupt(), 130),
        ):
            with (
                self.subTest(end=end),
                mock.patch.object(sys, "argv", ["agentic-screen", "hold"]),
                mock.patch.object(screen, "connect") as connect,
                mock.patch.object(screen, "request", return_value={"n": 101}),
                mock.patch("builtins.input", side_effect=[end]),
                redirect_stdout(io.StringIO()),
            ):
                if code is None:
                    screen.main()
                else:
                    with self.assertRaises(SystemExit) as stopped:
                        screen.main()
                    self.assertEqual(stopped.exception.code, code)
                connect.return_value.__exit__.assert_called_once()

    def test_hold_stops_when_the_daemon_cannot_create_a_screen(self):
        screen = load_screen()
        with (
            mock.patch.object(sys, "argv", ["agentic-screen", "hold"]),
            mock.patch.object(screen, "connect") as connect,
            mock.patch.object(screen, "request", return_value={"error": "no screen"}),
            mock.patch("builtins.input") as wait,
            self.assertRaises(SystemExit) as stopped,
        ):
            screen.main()
        self.assertEqual(stopped.exception.code, "no screen")
        wait.assert_not_called()
        connect.return_value.__exit__.assert_called_once()


@unittest.skipUnless(sys.platform == "linux", "the sweep reads /proc")
class SweepTests(unittest.TestCase):
    def test_finds_the_apps_of_a_screen_but_no_agent_with_its_own_screen(self):
        screen = load_screen()
        n = 1000 + os.getpid()  # no real screen has this number
        pids = {}
        with tempfile.TemporaryDirectory() as tmp:
            # Real processes: copies of Bash. Each starts the next one, and the last one waits.
            script = Path(tmp, "script")
            script.write_text('echo $$; shift; if [ $# -gt 0 ]; then "${0%/*}/$1" "$0" "$@"; else read -r _; fi; :\n')
            long = "a" + "\N{CJK UNIFIED IDEOGRAPH-684C}" * 6  # Linux cuts it inside a letter
            for name in ("codex", "app", "timeout", "tmux: server", long):
                shutil.copy(shutil.which("bash"), Path(tmp, name))
            for names in (["codex", "app"], ["app", "codex"], ["timeout"], ["tmux: server", "app"], [long]):
                process = subprocess.Popen(
                    [Path(tmp, names[0]), script, *names],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    text=True,
                    env={"DISPLAY": f":{n}"},
                )
                self.addCleanup(process.communicate)  # ends them all, because the last one reads
                pids.update({int(process.stdout.readline()): f"{names[0]} > {name}" for name in names})
            found = {pids[pid] for pid in screen.on_display(n)}
            self.assertEqual(found, {"app > app", "tmux: server > app", f"{long} > {long}"})
            self.assertEqual(set(screen.on_display(n, kept=True)), set(pids))

    def test_finds_session_parent_loops_and_screen_suffixes_without_partial_matches(self):
        screen = load_screen()
        n = 2000 + os.getpid()
        key = f"session-{os.getpid()}"
        with tempfile.TemporaryDirectory() as tmp:
            # Chain: claude (key) -> loop (key) -> timeout (key) -> app (key, DISPLAY=:N.0)
            script = Path(tmp, "chain")
            script.write_text(
                "echo $$; name=$1; shift\n"
                "if [ $# -gt 0 ]; then\n"
                '  if [ "$1" = app ]; then export DISPLAY="$TARGET_DISPLAY"; fi\n'
                '  "${0%/*}/$1" "$0" "$@"\n'
                "else\n"
                "  read -r _\n"
                "fi; :\n"
            )
            for exe in ("claude", "loop", "timeout", "app", "decoy"):
                shutil.copy(shutil.which("bash"), Path(tmp, exe))
            chain = subprocess.Popen(
                [Path(tmp, "claude"), script, "claude", "loop", "timeout", "app"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                text=True,
                env={"CLAUDE_CODE_SESSION_ID": key, "TARGET_DISPLAY": f":{n}.0"},
                stderr=subprocess.DEVNULL,  # Bash reports the children that the sweep stops
            )
            self.addCleanup(chain.communicate)
            roles = {int(chain.stdout.readline()): role for role in ("claude", "loop", "timeout", "app")}
            # Decoys with prefix/suffix traps on DISPLAY must not match.
            for env in ({"FOO_DISPLAY": f":{n}"}, {"DISPLAY": f":{n}0"}, {"DISPLAY": f":{n}.00"}):
                decoy = subprocess.Popen(
                    [Path(tmp, "decoy"), script, "decoy"],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    text=True,
                    env=env,
                )
                self.addCleanup(decoy.communicate)
                decoy.stdout.readline()
            self.assertEqual({roles[pid] for pid in screen.on_display(n, key=key)}, {"app", "loop"})
            # Without the session key, only the app with DISPLAY is returned.
            self.assertEqual({roles[pid] for pid in screen.on_display(n)}, {"app"})
            # The sweep stops them. The agent then ends by itself, with no signal.
            with redirect_stderr(io.StringIO()):
                screen.sweep(n, key)
            self.assertEqual(screen.on_display(n, key=key), {})
            self.assertEqual(chain.wait(10), 0)


if __name__ == "__main__":
    unittest.main()
