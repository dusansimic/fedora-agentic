"""kickstart/gui.py with the real kickstart/ask.sh and saved "lsblk -P" lines.

tests/gui.sh runs these tests in a container. A headless sway is the display,
and wtype types real keys into it. FA_GUI_SHOTS=DIR also writes screenshots.
"""

import atexit
import importlib
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True

if not shutil.which("sway"):
    raise unittest.SkipTest("needs the container of tests/gui.sh")

REPO = Path(__file__).resolve().parents[2]
GIB = 1024**3
SHOTS = os.environ.get("FA_GUI_SHOTS")

# The same layout as in the installer: gui.py and ask.sh in one directory that it can write.
TMP = Path(tempfile.mkdtemp())
APP = TMP / "app"
APP.mkdir()
for name in ("gui.py", "ask.sh"):
    shutil.copy(REPO / "kickstart" / name, APP / name)


def start_display():
    """A 1024x768 screen, with a keyboard that stays: without one, no window is active."""
    runtime = TMP / "runtime"
    runtime.mkdir(mode=0o700)
    (TMP / "sway.conf").write_text("output HEADLESS-1 resolution 1024x768\ndefault_border none\n")
    os.environ.update(
        XDG_RUNTIME_DIR=str(runtime),
        WLR_BACKENDS="headless",
        WLR_RENDERER="pixman",
        WLR_LIBINPUT_NO_DEVICES="1",
    )
    log = (TMP / "sway.log").open("w")
    processes = [subprocess.Popen(["sway", "-c", str(TMP / "sway.conf")], stdout=log, stderr=log)]
    atexit.register(lambda: [process.kill() for process in processes])
    end = time.monotonic() + 10
    while not (runtime / "wayland-1").exists():
        if time.monotonic() > end:
            raise RuntimeError((TMP / "sway.log").read_text())
        time.sleep(0.05)
    os.environ.update(
        WAYLAND_DISPLAY="wayland-1",
        GDK_BACKEND="wayland",
        GSK_RENDERER="cairo",
    )
    processes.append(subprocess.Popen(["wtype", "-s", "600000", "-k", "Shift_L"]))


start_display()
sys.path.insert(0, str(APP))
gui = importlib.import_module("gui")
from gi.repository import Adw, GLib, Gtk

VALUES = {
    "FA_ASK_IMAGE": "ghcr.io/dusansimic/fedora-agentic:stable",
    "FA_ASK_SIGNED": "1",
    "FA_ASK_ADMIN": "alice",
    "FA_ASK_MIN_BYTES": str(48 * GIB),
    "FA_ASK_NETBIRD": "0",
    "FA_ASK_NETBIRD_URL": "",
    "FA_ASK_TAILSCALE": "0",
}


def disk(name, tran="virtio", gib=64, model="", rota=0, rm=0, ro=0, fstype="", label=""):
    return (
        f'KNAME="{name}" PKNAME="" TYPE="disk" RM="{rm}" RO="{ro}" TRAN="{tran}" ROTA="{rota}" '
        f'SIZE="{gib * GIB}" FSTYPE="{fstype}" LABEL="{label}" MODEL="{model}"'
    )


def part(parent, name, fstype="", label=""):
    return (
        f'KNAME="{name}" PKNAME="{parent}" TYPE="part" RM="0" RO="0" TRAN="" ROTA="0" '
        f'SIZE="{GIB}" FSTYPE="{fstype}" LABEL="{label}" MODEL=""'
    )


NVME = disk("nvme0n1", "nvme", 931, "Samsung SSD 980")
SDA = disk("sda", "sata", 3726, "WDC WD40EFRX", rota=1)
USB = disk("sdb", "usb", 29, "USB Flash", rm=1)
USUAL = [NVME, SDA, part("sda", "sda1", "ext4", "backup"), USB]


def pump(seconds=0.05):
    context = GLib.MainContext.default()
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if not context.iteration(False):
            time.sleep(0.005)


def walk(widget):
    yield widget
    child = widget.get_first_child()
    while child:
        yield from walk(child)
        child = child.get_next_sibling()


def labels(widget):
    return [child for child in walk(widget) if isinstance(child, Gtk.Label) and child.get_mapped()]


class GuiCase(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(dir=TMP))
        self.out = self.dir / "out"
        self.out.mkdir()
        self.disks(*USUAL)
        self.env = VALUES | {
            "FA_ASK_LSBLK_CMD": f"cat {self.dir / 'lsblk'}",
            "FA_ASK_OUT_DIR": str(self.out),
            "FA_ASK_KMSG": str(self.dir / "kmsg"),
        }
        patch = mock.patch.dict(os.environ, self.env)
        patch.start()
        self.addCleanup(patch.stop)
        # gui.main() ends the process for these. Here they must not occur at all.
        self.errors = []
        patch = mock.patch.object(sys, "excepthook", lambda kind, value, trace: self.errors.append(value))
        patch.start()
        self.addCleanup(patch.stop)
        (APP / "ready").unlink(missing_ok=True)
        self.app = None

    def tearDown(self):
        if self.app and self.app.window:
            self.app.window.destroy()
            pump(0.05)
        self.assertEqual(self.errors, [])

    def disks(self, *lines):
        (self.dir / "lsblk").write_text("".join(line + "\n" for line in lines))

    def marks(self):
        path = self.dir / "kmsg"
        return [line.removeprefix("fa-ask: ") for line in path.read_text().splitlines()] if path.exists() else []

    def wait(self, condition, what, timeout=10):
        end = time.monotonic() + timeout
        while not condition():
            self.assertLess(time.monotonic(), end, f"timeout: {what}; markers {self.marks()}; errors {self.errors}")
            pump(0.01)

    def start(self):
        self.app = app = gui.Installer()
        app.register(None)
        app.activate()
        self.wait(lambda: "gui ready" in self.marks() and not app.scanning and app.host_result, "window")
        return app

    def keys(self, *arguments):
        """Real key events. The short sleep lets GTK read the keymap of wtype."""
        process = subprocess.Popen(["wtype", "-s", "100", *arguments])
        while process.poll() is None:
            pump(0.01)
        self.assertEqual(process.returncode, 0)
        pump(0.15)

    def key(self, name, ctrl=False):
        self.keys(*(["-M", "ctrl"] if ctrl else []), "-k", name, *(["-m", "ctrl"] if ctrl else []))

    def name_host(self, name):
        self.app.host.set_text(name)
        self.wait(lambda: self.app.host_result, "check-host")

    def select(self, name):
        self.app.rows[name].activate()
        pump()
        self.assertEqual(self.app.selected, name)

    def open_dialog(self, host="agent1", name="sda"):
        self.name_host(host)
        self.select(name)
        self.app.install.emit("clicked")
        self.wait(lambda: f"gui confirm host={host} disk={name}" in self.marks(), "confirm")
        return self.app.dialog

    def shot(self, name):
        if SHOTS:
            pump(0.6)  # the animations end
            subprocess.run(["grim", f"{SHOTS}/{name}.png"], check=True)

    def assert_nothing_written(self):
        self.assertEqual(list(self.out.iterdir()), [])
        self.assertNotIn("done", " ".join(self.marks()))
        self.assertEqual(self.app.status, 1)

    def assert_written(self, host, name):
        self.wait(lambda: self.app.status == 0, "write")
        network = f"network --bootproto=dhcp --activate --hostname={host}\n"
        self.assertEqual((self.out / "fa-network.ks").read_text(), network)
        self.assertEqual((self.out / "fa-disk.ks").read_text(), f"ignoredisk --only-use={name}\n")
        self.assertEqual(self.marks()[-1], f"done disk={name}")


class StartTests(GuiCase):
    def test_start_state(self):
        app = self.start()
        self.assertTrue((APP / "ready").exists())
        self.assertTrue(app.window.is_active())
        self.assertTrue(gui.has_focus(app.host))
        self.assertEqual(app.host.get_text(), "")
        self.assertIsNone(app.selected)
        self.assertFalse(app.install.get_sensitive())
        self.assertFalse(app.host_error.get_visible())
        self.assertFalse(app.disk_note.get_visible())
        self.assertEqual(list(app.rows), ["nvme0n1", "sda", "sdb"])
        self.assertEqual(
            app.rows["sda"].get_subtitle(), '3726 GiB · SATA HDD · WDC WD40EFRX · 1 partition: ext4 "backup"'
        )
        self.assertEqual(Adw.StyleManager.get_default().get_color_scheme(), Adw.ColorScheme.FORCE_DARK)
        self.assertEqual((app.window.get_width(), app.window.get_height()), (1024, 768))
        self.shot("start")

    def test_one_disk_is_not_selected(self):
        self.disks(NVME)
        app = self.start()
        self.name_host("agent1")
        self.assertIsNone(app.selected)
        self.assertFalse(app.install.get_sensitive())

    def test_values(self):
        os.environ.update(
            FA_ASK_SIGNED="0",
            FA_ASK_NETBIRD="1",
            FA_ASK_NETBIRD_URL="https://nb.example.org/<b>&",
            FA_ASK_TAILSCALE="1",
        )
        app = self.start()
        rows = [w for w in walk(app.window) if isinstance(w, Adw.ActionRow) and w.has_css_class("property")]
        values = {row.get_title(): row for row in rows}
        self.assertEqual(values["Signature"].get_subtitle(), "Signature NOT checked")
        self.assertTrue(values["Signature"].has_css_class("error"))
        self.assertEqual(values["Admin user"].get_subtitle(), "alice")
        self.assertEqual(values["NetBird"].get_subtitle(), "joins on first boot (https://nb.example.org/<b>&)")
        self.assertIn(values["NetBird"].get_subtitle(), [label.get_text() for label in labels(values["NetBird"])])
        self.assertEqual(values["Tailscale"].get_subtitle(), "joins on first boot")
        self.assertFalse(any(row.get_use_markup() for row in rows))

    def test_close_is_refused(self):
        app = self.start()
        app.window.close()
        pump(0.2)
        self.assertTrue(app.window.get_mapped())


class KeyboardTests(GuiCase):
    def test_whole_install_with_keys_only(self):
        app = self.start()

        # An empty and a bad name: the error shows and the focus stays.
        self.key("Return")
        self.wait(lambda: self.marks().count("gui host-error") == 1, "error for the empty name")
        self.assertEqual(app.host_error.get_label(), "Type a name. There is no default.")
        self.assertTrue(app.host.has_css_class("error"))
        self.assertTrue(gui.has_focus(app.host))
        self.keys("agent-")
        self.key("Return")
        self.wait(lambda: self.marks().count("gui host-error") == 2, "error for the bad name")
        self.assertEqual(app.host.get_text(), "agent-")
        self.assertTrue(gui.has_focus(app.host))
        self.key("Return", ctrl=True)
        self.wait(lambda: self.marks().count("gui host-error") == 3, "error for Ctrl+Enter")
        self.assertIsNone(app.dialog)

        # A good name: Enter goes to the first disk that can be used.
        self.keys("1")
        self.key("Return")
        self.wait(lambda: gui.has_focus(app.rows["nvme0n1"]), "focus on the first disk")
        self.assertEqual(app.host.get_text(), "agent-1")
        self.assertFalse(app.host_error.get_visible())
        self.assertFalse(app.host.has_css_class("error"))
        self.assertIsNone(app.selected)

        self.key("Down")
        self.assertTrue(gui.has_focus(app.rows["sda"]))
        self.key("Up")
        self.assertTrue(gui.has_focus(app.rows["nvme0n1"]))
        self.key("space")
        self.assertEqual(app.selected, "nvme0n1")
        self.key("Down")
        self.key("space")
        self.assertEqual(app.selected, "sda")
        self.assertEqual(self.marks()[-2:], ["gui disk=nvme0n1", "gui disk=sda"])
        self.assertTrue(app.install.get_sensitive())
        self.shot("selected")

        # The dialog: only "erase" starts, Escape goes back.
        self.key("Return", ctrl=True)
        self.wait(lambda: "gui confirm host=agent-1 disk=sda" in self.marks(), "confirm")
        dialog = app.dialog
        for text in ("Hostname: agent-1", "/dev/sda, 3726 GiB, SATA HDD, WDC WD40EFRX", 'ext4 "backup"'):
            self.assertIn(text, dialog.get_body())
        self.keys("eras")
        self.assertFalse(dialog.get_response_enabled("erase"))
        self.key("Return")
        self.assertIs(app.dialog, dialog)
        self.shot("dialog")
        self.key("Escape")
        self.wait(lambda: app.dialog is None, "dialog closed")
        self.assertEqual((app.host.get_text(), app.selected), ("agent-1", "sda"))
        self.assert_nothing_written()

        pump(0.4)  # the dialog goes away
        # Alt+H: the next text replaces the hostname. The disk stays selected.
        self.keys("-M", "alt", "-k", "h", "-m", "alt")
        self.assertTrue(gui.has_focus(app.host))
        self.keys("other")
        self.assertEqual((app.host.get_text(), app.selected), ("other", "sda"))
        self.keys("-M", "alt", "-k", "h", "-m", "alt")
        self.keys("agent-1")
        self.wait(lambda: app.host_result, "check-host")
        self.key("Return", ctrl=True)
        self.wait(lambda: self.marks().count("gui confirm host=agent-1 disk=sda") == 2, "confirm again")
        self.keys("Erase")
        self.assertFalse(app.dialog.get_response_enabled("erase"))
        self.key("a", ctrl=True)
        self.keys("erase")
        self.assertTrue(app.dialog.get_response_enabled("erase"))
        self.key("Return")
        self.assert_written("agent-1", "sda")

    def test_change_the_answers_after_escape(self):
        """The keys of the VM test: the unusable vdb is between the two usable disks."""
        self.disks(disk("vda", gib=60), disk("vdb", gib=1), disk("vdc", gib=60))
        app = self.start()
        self.keys("wrong-name", "-k", "Return")
        self.wait(lambda: gui.has_focus(app.rows["vda"]), "focus on the first disk")
        self.key("space")
        self.key("Return", ctrl=True)
        self.wait(lambda: "gui confirm host=wrong-name disk=vda" in self.marks(), "confirm")
        self.key("Escape")
        pump(1)
        self.keys("-M", "alt", "-k", "h", "-m", "alt")
        self.keys("iso-vm-7", "-k", "Return")
        self.wait(lambda: gui.has_focus(app.rows["vda"]), "focus on the selected disk")
        pump(1)
        self.assertTrue(gui.has_focus(app.rows["vda"]))
        self.key("Down")
        self.assertTrue(gui.has_focus(app.rows["vdc"]))
        self.key("Down")
        self.assertTrue(gui.has_focus(app.rows["vdc"]))
        self.key("Up")
        self.assertTrue(gui.has_focus(app.rows["vda"]))
        self.key("Down")
        self.key("space")
        self.assertEqual((app.host.get_text(), app.selected), ("iso-vm-7", "vdc"))

    def test_enter_before_the_answer(self):
        app = self.start()
        app.host.set_text("agent1")
        app.host.emit("entry-activated")
        self.assertIsNone(app.host_result)
        self.wait(lambda: gui.has_focus(app.rows["nvme0n1"]), "focus after the answer")

    def test_unusable_disk_is_skipped(self):
        self.disks(disk("sdb", "usb"), NVME, disk("vda", gib=20), SDA)
        app = self.start()
        usable = [name for name, value in app.disks.items() if value.usable]
        self.assertEqual(usable, ["nvme0n1", "sda"])
        for name in ("sdb", "vda"):
            self.assertFalse(app.rows[name].get_sensitive())
            self.assertIn("cannot be used:", app.rows[name].get_subtitle())
        self.name_host("agent1")
        app.host.emit("entry-activated")
        pump()
        self.assertTrue(gui.has_focus(app.rows["nvme0n1"]))
        self.key("Down")
        self.assertTrue(gui.has_focus(app.rows["sda"]))


class HostnameTests(GuiCase):
    def test_reason_of_ask_sh_is_shown(self):
        app = self.start()
        for name in ("a b", "a..b", "a" * 65, "-a"):
            self.name_host(name)
            answer = subprocess.run(
                ["bash", APP / "ask.sh", "check-host", name], capture_output=True, text=True, check=False
            )
            self.assertEqual(answer.returncode, 1)
            self.assertEqual(app.host_error.get_label(), answer.stdout.strip())
            self.assertTrue(app.host_error.get_wrap())
            self.assertFalse(app.install.get_sensitive())
        self.name_host("a..b")
        pump(0.3)
        self.assertTrue(app.host_error.get_mapped())
        self.assertFalse(app.host_error.get_layout().is_ellipsized())
        self.shot("host-error")
        self.name_host("agent1")
        self.assertFalse(app.host_error.get_visible())

    def test_old_answers_are_ignored(self):
        app = self.start()
        self.select("sda")
        calls = []
        with mock.patch.object(gui, "ask", lambda arguments, done: calls.append((arguments, done))):
            app.host.set_text("bad_")
            app.host.set_text("good")
            # A new text comes as two changes (delete and insert), so there are more calls.
            old, new = next(call for call in calls if call[0][1] == "bad_"), calls[-1]
            self.assertEqual(new[0], ["check-host", "good"])
            self.assertFalse(app.install.get_sensitive())
            new[1](0, "")
            self.assertTrue(app.install.get_sensitive())
            old[1](1, "Use only letters.\n")
            self.assertTrue(app.install.get_sensitive())
            self.assertFalse(app.host_error.get_visible())
            # A new text is not good before its own answer.
            app.host.set_text("goo_")
            self.assertFalse(app.install.get_sensitive())

    def test_a_failed_check_is_not_good(self):
        app = self.start()
        self.select("sda")
        with mock.patch.object(gui, "ask", lambda arguments, done: done(2, "usage: ask.sh\n")):
            app.host.set_text("agent1")
        self.assertFalse(app.install.get_sensitive())
        self.assertIn("ask.sh failed (exit code 2)", app.host_error.get_label())


class ScanTests(GuiCase):
    def test_no_usable_disk_then_scan_again(self):
        self.disks(USB)
        app = self.start()
        self.name_host("agent1")
        self.assertEqual(app.disk_note.get_label(), "No disk can be used. Nothing is erased.")
        self.assertTrue(app.disk_note.get_mapped())
        self.assertFalse(app.install.get_sensitive())
        app.host.emit("entry-activated")
        pump()
        self.assertTrue(gui.has_focus(app.scan_button))
        self.shot("no-disk")
        self.disks(USB, NVME)
        self.key("Return")
        self.wait(lambda: "nvme0n1" in app.rows and not app.scanning, "scan")
        self.assertFalse(app.disk_note.get_visible())
        self.assertIsNone(app.selected)

    def test_no_disk_at_all(self):
        self.disks()
        app = self.start()
        self.assertEqual(app.rows, {})
        self.assertEqual(app.disk_note.get_label(), "No disk can be used. Nothing is erased.")

    def test_selection_stays_only_for_the_same_usable_disk(self):
        app = self.start()
        self.name_host("agent1")
        self.select("sda")
        for lines, selected in (
            ([NVME, SDA], "sda"),
            ([NVME, disk("sda", "usb", 3726, "WDC WD40EFRX")], None),
            ([NVME, SDA], None),
        ):
            self.disks(*lines)
            app.scan_button.emit("clicked")
            self.assertFalse(app.install.get_sensitive(), "no install during a scan")
            self.wait(lambda: not app.scanning, "scan")
            self.assertEqual(app.selected, selected)
            self.assertEqual(app.install.get_sensitive(), selected is not None)
        # Another disk with the same name is not the selected disk.
        self.select("sda")
        self.disks(NVME, disk("sda", "sata", 500, "Other"))
        app.scan_button.emit("clicked")
        self.wait(lambda: not app.scanning, "scan")
        self.assertIsNone(app.selected)
        self.assertEqual(self.marks().count("gui disk=sda"), 2)

    def test_old_scan_is_ignored(self):
        app = self.start()
        calls = []
        with mock.patch.object(gui, "ask", lambda arguments, done: calls.append(done)):
            app.scan()
            app.scan()
            calls[1](0, "vdb\t1\t64\tvirtio\t\tempty\n")
            calls[0](0, "vda\t1\t64\tvirtio\t\tempty\n")
        self.assertEqual(list(app.rows), ["vdb"])

    def test_labels_are_plain_text(self):
        label = r"<b>x\x1b[2J\x09&amp;"
        self.disks(disk("vda", model="<i>m</i> &", fstype="ext4", label=label))
        app = self.start()
        row = app.rows["vda"]
        self.assertFalse(row.get_use_markup())
        for text in ("<i>m</i> &", '"<b>x?[2J?&amp;"'):
            self.assertIn(text, row.get_subtitle())
        self.assertIn(row.get_subtitle(), [child.get_text() for child in labels(row)])
        self.name_host("agent1")
        self.select("vda")
        app.install.emit("clicked")
        self.wait(lambda: app.dialog, "dialog")
        pump(0.5)
        self.assertFalse(app.dialog.get_body_use_markup())
        self.assertIn(app.dialog.get_body(), [child.get_text() for child in labels(app.dialog)])
        self.shot("markup")


class WriteTests(GuiCase):
    def test_refused_write(self):
        app = self.start()
        dialog = self.open_dialog()
        self.disks(NVME, disk("sda", "usb", 3726, "WDC WD40EFRX"))
        self.keys("erase")
        self.key("Return")
        self.wait(lambda: app.banner.get_revealed() and not app.scanning, "banner")
        self.assertEqual(app.banner.get_title(), "sda cannot be used: USB disk")
        self.assertFalse(app.banner.get_use_markup())
        self.assertIsNone(app.dialog)
        self.assertFalse(dialog.get_mapped() and app.window.get_visible_dialog() is dialog)
        self.assertFalse(app.rows["sda"].get_sensitive())
        self.assertIsNone(app.selected)
        self.assertFalse(app.install.get_sensitive())
        self.assertTrue(app.window.get_content().get_sensitive())
        self.wait(lambda: gui.has_focus(app.rows["nvme0n1"]), "focus")
        self.assertEqual(app.host.get_text(), "agent1")
        self.assert_nothing_written()
        self.shot("refused")

    def test_only_one_write(self):
        app = self.start()
        dialog = self.open_dialog()
        entry = dialog.get_extra_child()
        entry.set_text("erase")
        calls = []
        with mock.patch.object(gui, "ask", lambda arguments, done: calls.append(arguments)):
            dialog.emit("response", "erase")
            app.on_response(dialog, "erase", entry, "agent1", "sda")
            app.on_ctrl_enter()
            app.confirm()
        self.assertEqual(calls, [["write", "agent1", "sda"]])
        self.assertIsNone(app.dialog)
        self.assertFalse(app.install.get_sensitive())

    def test_response_without_the_word(self):
        app = self.start()
        dialog = self.open_dialog()
        dialog.emit("response", "erase")
        pump(0.3)
        self.assert_nothing_written()
        self.assertFalse(app.writing)


class BrokenAskTests(GuiCase):
    """ask.sh cannot run, or gives something else than the contract. Never a ready window."""

    def fake(self, text):
        folder = self.dir / "fake"
        folder.mkdir()
        if text is not None:
            (folder / "ask.sh").write_text(text)
        patch = mock.patch.object(gui, "HERE", folder)
        patch.start()
        self.addCleanup(patch.stop)

    def assert_not_ready(self, note):
        app = self.start()
        self.wait(lambda: app.host_result, "check-host")
        self.assertIn(note, app.disk_note.get_label())
        self.assertEqual(app.rows, {})
        self.assertFalse(app.install.get_sensitive())
        app.host.set_text("agent1")
        self.wait(lambda: app.host_result, "check-host")
        app.host.emit("entry-activated")
        pump()
        self.assertIsNone(app.dialog)
        return app

    def test_garbage(self):
        self.fake('[[ $1 != disks ]] || printf "\\377 not a disk <b>\\n"\n')
        self.assert_not_ready("cannot be read")

    def test_bad_fields(self):
        self.fake('[[ $1 != disks ]] || printf "vda\\t1\\t64\\tvirtio\\t\\tempty\\n../x\\t1\\t1\\t\\t\\t\\n"\n')
        self.assert_not_ready("cannot be read")

    def test_failure(self):
        self.fake("echo 'broken <script>'; exit 3\n")
        app = self.assert_not_ready("ask.sh failed (exit code 3). broken <script>")
        self.assertIn("exit code 3", app.host_error.get_label())
        self.shot("broken")

    def test_no_file(self):
        self.fake(None)
        self.assert_not_ready("ask.sh failed (exit code 127)")


class ProgramTests(GuiCase):
    """gui.py as launch.sh starts it: its own process, and the exit code."""

    def run_gui(self, code=None, env=None):
        command = [sys.executable, str(APP / "gui.py")]
        if code:
            command = [sys.executable, "-c", f"import sys; sys.path.insert(0, {str(APP)!r}); import gui; {code}"]
        process = subprocess.Popen(command, env=os.environ | (env or {}), stderr=subprocess.PIPE, text=True)
        self.addCleanup(process.kill)
        return process

    def test_success_is_exit_code_0(self):
        process = self.run_gui()
        self.wait(lambda: "gui ready" in self.marks(), "ready")
        # The first key after "ready" must arrive: press Enter on the empty name.
        self.key("Return")
        self.wait(lambda: "gui host-error" in self.marks(), "host-error")
        self.keys("agent1")
        self.key("Return")
        self.key("space")
        self.wait(lambda: "gui disk=nvme0n1" in self.marks(), "disk")
        self.key("Return", ctrl=True)
        self.wait(lambda: "gui confirm host=agent1 disk=nvme0n1" in self.marks(), "confirm")
        self.keys("erase")
        self.key("Return")
        self.assertEqual(process.wait(10), 0, process.stderr.read())
        self.assertEqual((self.out / "fa-disk.ks").read_text(), "ignoredisk --only-use=nvme0n1\n")

    def assert_crash(self, process, text):
        _, errors = process.communicate(timeout=20)
        self.assertEqual(process.returncode, 1, errors)
        self.assertIn(text, errors)

    def test_exception_in_a_callback(self):
        code = "gui.Installer.on_scanned = lambda *_: 1 / 0; sys.exit(gui.main())"
        self.assert_crash(self.run_gui(code), "ZeroDivisionError")

    def test_exception_at_the_start(self):
        code = "del __import__('os').environ['FA_ASK_ADMIN']; sys.exit(gui.main())"
        self.assert_crash(self.run_gui(code), "KeyError: 'FA_ASK_ADMIN'")

    def test_no_display(self):
        process = self.run_gui(env={"WAYLAND_DISPLAY": "none"})
        _, errors = process.communicate(timeout=20)
        self.assertNotEqual(process.returncode, 0, errors)
        self.assertFalse((APP / "ready").exists())


if __name__ == "__main__":
    unittest.main()
