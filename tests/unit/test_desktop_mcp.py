"""Tests for the desktop MCP server. They need no screen.

Ported from pingdotgg/t3os (MIT, commit d40d76f): tests/test_desktop_mcp.py.
License: /usr/share/licenses/fedora-agentic/t3os-LICENSE
"""

import importlib.machinery
import importlib.util
import json
import os
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True

SERVER = Path(__file__).resolve().parents[2] / "system_files/usr/libexec/fedora-agentic/desktop-mcp"
SCREEN = {"n": 101, "display": ":101", "xauthority": "/run/x/xauth", "vnc": "/run/x/101.vnc"}


def load_server():
    loader = importlib.machinery.SourceFileLoader("desktop_mcp", str(SERVER))
    server = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    loader.exec_module(server)
    return server


def with_screen():
    """A server that already has a screen."""
    server = load_server()
    server.current = lambda: dict(SCREEN)
    return server


def talk(runtime: str, *messages: dict) -> dict:
    """Sends messages to a fresh server and returns its replies by id. Not for tool calls: the server can end first."""
    lines = "".join(json.dumps({"jsonrpc": "2.0", **m}) + "\n" for m in messages)
    env = {**os.environ, "XDG_RUNTIME_DIR": runtime}
    env.pop("CLAUDE_CODE_SESSION_ID", None)
    out = subprocess.run(
        [sys.executable, str(SERVER)], check=True, input=lines, capture_output=True, text=True, env=env, timeout=10
    ).stdout
    return {r["id"]: r for r in map(json.loads, out.splitlines())}


def call_tool(runtime: str, name: str, meta: dict | None = None, **arguments) -> dict:
    """Runs one tool in a fresh server. Keeps stdin open until the reply is there."""
    env = {**os.environ, "XDG_RUNTIME_DIR": runtime}
    env.pop("CLAUDE_CODE_SESSION_ID", None)
    params = {"name": name, "arguments": arguments, "_meta": meta or {}}
    with subprocess.Popen(
        [sys.executable, str(SERVER)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env
    ) as server:
        timer = threading.Timer(10, server.kill)
        timer.start()
        server.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params}) + "\n")
        server.stdin.flush()
        reply = json.loads(server.stdout.readline())
        timer.cancel()
        server.stdin.close()
    return reply["result"]


def fake_daemon(test: unittest.TestCase, path: str, answers: int = 100) -> list[dict]:
    """Serves the daemon protocol on path and returns the requests it gets.
    It closes a connection after `answers` replies."""
    requests = []

    class Session(socketserver.StreamRequestHandler):
        def handle(self):
            for _ in range(answers):
                line = self.rfile.readline()
                if not line:
                    return
                requests.append(json.loads(line))
                reply = SCREEN if requests[-1]["op"] == "create" else {"ok": True}
                self.wfile.write((json.dumps(reply) + "\n").encode())

    class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
        daemon_threads = True

    Path(path).parent.mkdir(exist_ok=True)
    server = Server(path, Session)
    threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True).start()
    test.addCleanup(server.server_close)
    test.addCleanup(server.shutdown)
    return requests


class DesktopMcpTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = tmp.name
        self.sock = f"{self.tmp}/agentic-screens/ctl.sock"

    def test_tools_have_schemas_from_their_signatures(self):
        replies = talk(
            self.tmp,
            {"id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}},
            {"method": "notifications/initialized"},
            {"id": 1, "method": "tools/list"},
        )
        instructions = replies[0]["result"]["instructions"]
        for hint in ("headless Chromium", "Codex sandbox, use the launch tool", "sign in on the screen"):
            self.assertIn(hint, instructions)
        tools = {t["name"]: t for t in replies[1]["result"]["tools"]}
        names = ["screen_info", "screenshot", "click", "move", "drag", "type_text", "key", "scroll", "windows"]
        self.assertEqual(list(tools), [*names, "open_url", "launch", "wait"])
        click = tools["click"]["inputSchema"]
        self.assertEqual(click["required"], ["x", "y"])
        self.assertEqual(click["properties"]["count"], {"type": "integer"})
        self.assertEqual(tools["wait"]["inputSchema"]["properties"]["seconds"], {"type": "number"})

    def test_tool_errors_are_results_and_unknown_methods_are_errors(self):
        self.assertTrue(call_tool(self.tmp, "nope")["isError"])
        replies = talk(self.tmp, {"id": 2, "method": "resources/list"})
        self.assertEqual(replies[2]["error"]["code"], -32601)

    def test_a_missing_daemon_socket_says_what_to_run(self):
        result = call_tool(self.tmp, "screen_info")
        self.assertTrue(result["isError"])
        self.assertIn("systemctl --user start fedora-agentic-screend.socket", result["content"][0]["text"])

    @unittest.skipUnless(sys.platform == "linux", "needs /proc")
    def test_launch_creates_a_screen_for_the_thread_and_runs_in_its_slice(self):
        requests = fake_daemon(self, self.sock)
        result = call_tool(self.tmp, "launch", {"threadId": "abc-123"}, command="xterm")
        create, run = requests
        self.assertEqual((create["op"], create["key"]), ("create", "abc-123"))
        self.assertTrue(create["label"].endswith(f" · {os.path.basename(os.getcwd())}"), create["label"])
        self.assertEqual((run["op"], run["argv"], run["cwd"]), ("run", ["bash", "-lc", "xterm"], os.getcwd()))
        self.assertRegex(run["unit"], r"^agentic-screen-101-[0-9a-f]{8}\.service$")
        self.assertIn(run["unit"], result["content"][0]["text"])

    def test_a_restarted_daemon_removes_the_screen(self):
        server = load_server()
        server.SOCK = self.sock
        requests = fake_daemon(self, self.sock, answers=1)
        self.assertEqual(server.daemon({"op": "create"})["n"], 101)
        with self.assertRaisesRegex(RuntimeError, "no screen now"):
            server.daemon({"op": "run"})
        self.assertEqual(server.space, {})
        self.assertEqual(server.daemon({"op": "create"})["n"], 101)  # a new connection
        self.assertEqual([r["op"] for r in requests], ["create", "create"])
        server.drop()

    def test_a_daemon_that_closes_each_connection_points_to_its_log(self):
        server = load_server()
        server.SOCK = self.sock
        fake_daemon(self, self.sock, answers=0)
        with self.assertRaisesRegex(RuntimeError, "journalctl --user -u fedora-agentic-screend"):
            server.daemon({"op": "create"})
        self.assertEqual(server.space, {})

    def test_every_x_command_gets_the_display_and_the_cookie_file(self):
        server = with_screen()
        calls = []

        def run(args, **kwargs):
            calls.append((args[0], kwargs["env"]["DISPLAY"], kwargs["env"]["XAUTHORITY"]))
            out = "window id # 0x1" if args[0] == "xprop" else ""
            return subprocess.CompletedProcess(args, 0, out if kwargs.get("text") else out.encode(), b"")

        with mock.patch.object(subprocess, "run", run):
            server.screen_info()
            server.screenshot()
            server.click(1, 2)
            server.type_text("a")
            server.key("F1")
            server.windows()
        self.assertEqual(
            {c[0] for c in calls},
            {"xdpyinfo", "import", "xprop", "xdotool", "xwininfo", "xmodmap", sys.executable},
        )
        self.assertEqual({c[1:] for c in calls}, {(":101", "/run/x/xauth")})

    def test_screen_info_gives_the_commands_to_watch_a_screen_that_answers(self):
        server = with_screen()
        with (
            mock.patch.object(server.os, "uname") as uname,
            mock.patch.object(server.pwd, "getpwuid") as user,
            mock.patch.object(subprocess, "run") as run,
        ):
            uname.return_value.nodename = "agent1"
            user.return_value.pw_name = "alice"
            run.return_value = subprocess.CompletedProcess([], 0)
            info = server.screen_info()
            self.assertIn("DISPLAY=:101 XAUTHORITY=/run/x/xauth", info)
            self.assertIn("\nssh -N -L 5901:/run/x/101.vnc alice@agent1\nvncviewer localhost:5901\n", info)
            run.return_value = subprocess.CompletedProcess([], 1)
            with self.assertRaisesRegex(RuntimeError, "Cannot connect to screen :101"):
                server.screen_info()
            run.side_effect = subprocess.TimeoutExpired("xdpyinfo", 30)
            with self.assertRaisesRegex(RuntimeError, "Screen :101 did not answer X11"):
                server.screen_info()

    def test_open_url_starts_chromium_with_the_profile_of_the_screen(self):
        server = with_screen()
        with mock.patch.object(server, "spawn") as spawn:
            server.open_url("https://example.com/")
            spawn.assert_called_once_with(
                [
                    "chromium-browser",
                    "--ozone-platform=x11",
                    "--password-store=basic",
                    "--no-first-run",
                    "--no-default-browser-check",
                    "--start-maximized",
                    f"--user-data-dir={os.path.expanduser('~')}/.cache/agentic-screens/101/chromium",
                    "--new-window",
                    "https://example.com/",
                ]
            )
            spawn.reset_mock()
            for url in ("--no-sandbox", "-h", " \n--remote-debugging-port=9222"):
                with self.subTest(url=url), self.assertRaisesRegex(ValueError, "cannot start with"):
                    server.open_url(url)
            spawn.assert_not_called()

    def test_click_answers_after_x_shows_the_button_as_released(self):
        server = load_server()
        with (
            mock.patch.object(server, "run", side_effect=[b"", subprocess.TimeoutExpired("X", 15)]) as run,
            self.assertRaisesRegex(RuntimeError, "did not arrive"),
        ):
            server.click(20, 30, "right")
        self.assertEqual(
            run.call_args_list,
            [
                mock.call("xdotool", "mousemove", "20", "30", "click", "--repeat", "1", "3"),
                mock.call(sys.executable, "-IS", str(SERVER.with_name("wait-button")), "3", timeout=15),
            ],
        )

        def new_screen(*args, **kwargs):  # the old one died after the click
            if args[0] == sys.executable:
                server.notices.append("Your old screen is gone.")

        with mock.patch.object(server, "run", side_effect=new_screen):
            self.assertEqual(server.click(20, 30), "ok\nYour old screen is gone.")

    def test_text_outside_ascii_gets_its_own_keys_before_it_is_typed(self):
        server = load_server()
        calls = []

        def run(*args: str, timeout: float = 30) -> bytes:
            calls.append(args)
            return b"keycode   8 =\nkeycode  38 = a A a A\nkeycode  97 =\n" if args[1] == "-pke" else b""

        with mock.patch.object(server, "run", run), mock.patch.object(server, "KEYS_WAIT", 0):
            server.type_text("plain")
            self.assertEqual([c[-1] for c in calls], ["plain"])  # ASCII needs no new keys
            calls.clear()
            server.type_text("\u00e9")
            self.assertEqual(calls[-1], ("xmodmap", "-e", "keycode 8 = "))  # not the unused key 97
            calls.clear()
            server.type_text("\u00e9a\u0436\x92\u00e9\U0001f680b")  # 3 characters, 2 spare keys. \x92 has no key name
        self.assertEqual(
            [c[-1] if c[0] == "xdotool" else c[2::2] for c in calls[1:]],
            [
                ("keycode 8 = U00E9", "keycode 97 = U0436"),
                "\u00e9a\u0436\x92\u00e9",
                ("keycode 8 = U1F680",),
                "\U0001f680b",
                ("keycode 8 = ", "keycode 97 = "),
            ],
        )

    def test_a_line_break_types_a_return_key(self):
        server = load_server()
        typed = []
        with mock.patch.object(server, "type_keys", typed.append):
            server.type_text("one\ntwo\r\n\nfour")
        self.assertEqual(typed, ["one\rtwo\r\rfour"])  # GTK ignores the Linefeed that xdotool makes of \n

    def test_key_reports_a_name_xdotool_ignored_even_when_it_exits_zero(self):
        server = with_screen()
        server.notices.append("Your old screen is gone.")
        warning = b"(symbol) No such key name 'cmd'. Ignoring it.\n"
        with mock.patch.object(subprocess, "run") as run:
            run.return_value = subprocess.CompletedProcess([], 0, b"", warning * 2)
            with self.assertRaises(RuntimeError) as error:
                server.key("cmd+a")
            self.assertEqual(str(error.exception).count("No such key name 'cmd'"), 1)
            self.assertIn("Other keys may have been pressed.", str(error.exception))
            self.assertIn("Your old screen is gone.", str(error.exception))
            run.return_value = subprocess.CompletedProcess([], 0, b"", b"")
            self.assertEqual(server.key("ctrl+a"), "ok")

    def test_drag_ends_with_three_motions_over_the_target(self):
        server = with_screen()
        for x2 in (0, 1, 2, 1439):
            with mock.patch.object(subprocess, "run") as run:
                run.return_value = subprocess.CompletedProcess([], 0, b"", b"")
                server.drag(400, 300, x2, 80)
            held = " ".join(run.call_args.args[0]).split("mousedown 1")[1].split("mouseup 1")[0]
            moves = [tuple(map(int, m.split()[:2])) for m in held.split("mousemove ")[1:]]
            self.assertEqual(moves[-1], (x2, 80))
            for (x, y), (after, _) in zip(moves[-3:], moves[-2:]):
                self.assertEqual((abs(x - after), y), (1, 80))
            self.assertTrue(all(0 <= x < 1440 for x, _ in moves), moves)

    def test_windows_gives_the_place_on_the_screen_and_skips_a_window_that_closed(self):
        server = with_screen()

        def run(args, **_):
            out, code = "", 0
            if "_NET_CLIENT_LIST" in args:
                out = "_NET_CLIENT_LIST(WINDOW): window id # 0x40000c, 0x60000c\n"
            elif args[1] == "getwindowname":
                out = "notes\n"
            elif args[0] == "xwininfo":
                code = int("0x60000c" in args)
                out = (
                    '\nxwininfo: Window id: 0x40000c "notes"\n\n  Absolute upper-left X:  2\n'
                    "  Absolute upper-left Y:  -4\n  Relative upper-left X:  2\n  Relative upper-left Y:  28\n"
                    "  Width: 604\n  Height: 289\n  Border Width: 0\n"
                )
            return subprocess.CompletedProcess(args, code, out, "")

        with mock.patch.object(subprocess, "run", run):
            self.assertEqual(server.windows(), "0x40000c 2 -4 604 289 notes")

    @unittest.skipUnless(sys.platform == "linux", "needs /proc")
    def test_screenshot_fails_when_its_screen_is_replaced_during_it(self):
        server = load_server()
        alive, dies = [True], [False]  # the X server, and whether it dies after the next capture

        def run(*args: str) -> bytes:
            server.display()
            if dies.pop():
                alive[0] = False
            dies.append(False)
            return b"png"

        def daemon(msg: dict) -> dict:
            alive[0] = True
            return {**SCREEN, "conn": object()}  # the old number can be free again

        with mock.patch.multiple(
            server,
            run=run,
            daemon=daemon,
            drop=server.space.clear,
            owned=lambda: True,
            answers=lambda path: alive[0],
            app_windows=lambda *a, **k: ["0x1"],
        ):
            server.display()
            dies[0] = True
            with self.assertRaisesRegex(RuntimeError, "(?s)replaced.*old screen is gone"):
                server.screenshot()
            self.assertEqual(server.screenshot().data, b"png")

    def test_one_non_utf8_title_does_not_hide_the_other_windows(self):
        server = with_screen()
        titles = {"0x1": b"M\xfcller\n", "0x2": "café\n".encode()}

        def run(args, **kwargs):
            if args[0] == "xprop":
                out = "window id # 0x1, 0x2"
            elif args[1] == "getwindowname":
                out = titles[args[2]].decode(errors=kwargs.get("errors", "strict"))
            else:
                out = "  Absolute upper-left X:  1\n  Absolute upper-left Y:  2\n  Width: 30\n  Height: 40\n"
            return subprocess.CompletedProcess(args, 0, out, "")

        with mock.patch.object(subprocess, "run", run):
            self.assertEqual(server.windows(), "0x1 1 2 30 40 M\ufffdller\n0x2 1 2 30 40 café")

    def test_the_socket_file_of_a_killed_x_server_is_not_a_screen(self):
        server = load_server()
        path = Path(self.tmp, "X101")
        with socket.socket(socket.AF_UNIX) as x:
            x.bind(str(path))
            x.listen()
            self.assertTrue(server.answers(str(path)))
        self.assertTrue(path.exists())
        self.assertFalse(server.answers(str(path)))

    @unittest.skipUnless(sys.platform == "linux", "needs /proc")
    def test_apps_still_open_after_the_session_folder_is_removed(self):
        server = load_server()
        self.addCleanup(os.chdir, os.getcwd())
        work = Path(self.tmp).resolve() / "worktree"
        work.mkdir()
        os.chdir(work)
        work.rmdir()
        with (
            mock.patch.object(server, "owned", return_value=False),
            mock.patch.object(server, "daemon", return_value=SCREEN) as daemon,
        ):
            server.launch("xterm")
            self.assertEqual(daemon.call_args.args[0]["cwd"], "/")
            work.mkdir()  # the branch with this folder is back
            server.launch("xterm")
            self.assertEqual(daemon.call_args.args[0]["cwd"], str(work))

    def test_function_keys_are_sent_by_keycode_because_xdotool_adds_alt_to_their_names(self):
        server = load_server()
        calls = []

        def run(*args: str, timeout: float = 30) -> bytes:
            calls.append(args)
            keymap = (
                b"keycode  67 = F1 F1 F1 F1 F1 F1 XF86Switch_VT_1\nkeycode  70 = F4 F4\n"
                b"keycode  76 = F10 F10\nkeycode  86 = KP_Add KP_Add\n"
            )
            return keymap if args[0] == "xmodmap" else b""

        with mock.patch.object(server, "run", run):
            server.key("F1 alt+F4 ctrl+shift+F10 KP_Add F13 a")
            self.assertEqual(calls.pop(), ("xdotool", "key", "--", "67", "alt+70", "ctrl+shift+76", "86", "F13", "a"))
            calls.clear()
            server.key("ctrl+l XF86Reload Return")
            self.assertEqual(calls, [("xdotool", "key", "--", "ctrl+l", "XF86Reload", "Return")])


if __name__ == "__main__":
    unittest.main()
