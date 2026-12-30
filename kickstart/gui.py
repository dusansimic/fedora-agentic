#!/usr/bin/env python3
"""The graphical install screen. launch.sh starts it.

All rules are in ask.sh: this window asks ask.sh and shows the answers.
The exit code is 0 only after "ask.sh write" succeeded.
"""

import os
import re
import sys
import traceback
from pathlib import Path
from typing import NamedTuple

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gdk, Gio, GLib, Gtk

HERE = Path(__file__).resolve().parent

# The accent of the project icon, with dark text on it for contrast.
CSS = ":root { --accent-bg-color: #34d399; --accent-fg-color: #04231a; --accent-color: #34d399; }"


class Disk(NamedTuple):
    name: str
    usable: bool
    gib: str
    kind: str
    model: str
    detail: str


def parse_disks(text):
    """Read the lines of "ask.sh disks". Raise ValueError for a line that is not one of them."""
    disks = []
    for line in text.splitlines():
        name, usable, gib, kind, model, detail = line.split("\t")
        if not re.fullmatch(r"[A-Za-z0-9._-]+", name) or usable not in ("0", "1") or not re.fullmatch(r"[0-9]+", gib):
            raise ValueError(line)
        disks.append(Disk(name, usable == "1", gib, kind, model, detail))
    return disks


def mark(text):
    """Write a marker. The VM test waits for these lines before it types."""
    try:
        fd = os.open(os.environ.get("FA_ASK_KMSG", "/dev/kmsg"), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        try:
            os.write(fd, f"fa-ask: {text}\n".encode())
        finally:
            os.close(fd)
    except OSError:
        pass


def ask(arguments, done):
    """Run ask.sh. Call done(exit code, output) from the main loop."""

    def finish(process, result):
        _, out, _ = process.communicate_finish(result)
        data = (out.get_data() if out else None) or b""
        done(process.get_exit_status() if process.get_if_exited() else -1, data.decode("utf-8", "replace"))

    try:
        process = Gio.Subprocess.new(["bash", str(HERE / "ask.sh"), *arguments], Gio.SubprocessFlags.STDOUT_PIPE)
    except GLib.Error as error:
        done(-1, error.message)
        return
    process.communicate_async(None, None, finish)


def reason(code, output):
    """The text for a failed ask.sh call."""
    line = output.strip().partition("\n")[0]
    # Exit code 1 comes with a reason. Other codes mean that ask.sh itself failed.
    return line if code == 1 and line else f"ask.sh failed (exit code {code}). {line}".strip()


def plain_row(title, subtitle):
    # Markup must be off before the text: disk labels are not trusted.
    row = Adw.ActionRow(use_markup=False)
    row.set_title(title)
    row.set_subtitle(subtitle)
    return row


def has_focus(widget):
    focus = widget.get_root().get_focus() if widget.get_root() else None
    return focus is not None and (focus == widget or focus.is_ancestor(widget))


class Installer(Adw.Application):
    def __init__(self):
        # No application ID: there is no D-Bus name to get, and no second instance to talk to.
        super().__init__(flags=Gio.ApplicationFlags.NON_UNIQUE)
        self.status = 1
        self.window = None
        self.host_result = None  # (exit code, reason) for the current text, None while ask.sh runs
        self.host_request = 0
        self.host_actions = []  # Enter and Install that wait for the answer
        self.scan_request = 0
        self.scanning = False
        self.focus_after_scan = False
        self.disks = {}
        self.rows = {}
        self.selected = None
        # Not on the screen. With it, one disk alone also looks like a choice, not like a check box.
        self.radio_group = Gtk.CheckButton()
        self.dialog = None
        self.writing = False

    def do_activate(self):
        if self.window:
            return
        Adw.StyleManager.get_default().set_color_scheme(Adw.ColorScheme.FORCE_DARK)
        css = Gtk.CssProvider()
        css.load_from_string(CSS)
        Gtk.StyleContext.add_provider_for_display(
            Gdk.Display.get_default(), css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
        )
        self.window = window = Adw.ApplicationWindow(application=self, title="Fedora Agentic")
        window.connect("close-request", lambda *_: True)
        page = Adw.PreferencesPage()

        group = Adw.PreferencesGroup(title="This machine")
        self.host = Adw.EntryRow(title="Hostname")
        self.host.connect("changed", self.on_host_changed)
        self.host.connect("entry-activated", lambda *_: self.when_checked("enter"))
        group.add(self.host)
        self.host_error = Gtk.Label(xalign=0, wrap=True, visible=False, margin_top=8)
        self.host_error.add_css_class("error")
        group.add(self.host_error)
        page.add(group)

        self.disk_group = Adw.PreferencesGroup(
            title="Disk", description="All data on the selected disk is erased. Other disks are not changed."
        )
        self.scan_button = Gtk.Button(label="Scan again", valign=Gtk.Align.CENTER)
        self.scan_button.connect("clicked", lambda *_: self.scan())
        self.disk_group.set_header_suffix(self.scan_button)
        self.disk_note = Gtk.Label(xalign=0, wrap=True, margin_top=8)
        self.disk_group.add(self.disk_note)
        page.add(self.disk_group)
        page.add(self.build_values())

        self.install = Gtk.Button(label="Install…", sensitive=False)
        self.install.add_css_class("suggested-action")
        self.install.connect("clicked", lambda *_: self.when_checked("install"))
        header = Adw.HeaderBar(show_start_title_buttons=False, show_end_title_buttons=False)
        header.pack_end(self.install)
        self.banner = Adw.Banner(use_markup=False)
        view = Adw.ToolbarView()
        view.add_top_bar(header)
        view.add_top_bar(self.banner)
        view.set_content(page)
        window.set_content(view)

        # Capture phase: the hostname row must not take Ctrl+Enter as Enter.
        shortcuts = Gtk.ShortcutController(propagation_phase=Gtk.PropagationPhase.CAPTURE)
        trigger = Gtk.ShortcutTrigger.parse_string("<Control>Return|<Control>KP_Enter")
        shortcuts.add_shortcut(Gtk.Shortcut(trigger=trigger, action=Gtk.CallbackAction.new(self.on_ctrl_enter)))
        trigger = Gtk.ShortcutTrigger.parse_string("<Alt>h")
        shortcuts.add_shortcut(Gtk.Shortcut(trigger=trigger, action=Gtk.CallbackAction.new(self.on_alt_h)))
        for key, step in (("Up", -1), ("Down", 1)):
            trigger = Gtk.ShortcutTrigger.parse_string(f"{key}|KP_{key}")
            action = Gtk.CallbackAction.new(lambda *_, step=step: self.on_arrow(step))
            shortcuts.add_shortcut(Gtk.Shortcut(trigger=trigger, action=action))
        window.add_controller(shortcuts)

        window.fullscreen()
        window.present()
        self.focus_host()
        self.check_host()
        self.scan()
        window.add_tick_callback(self.on_first_frames, [])

    def build_values(self):
        """The values of this ISO, only to read."""
        env = os.environ
        signed = env["FA_ASK_SIGNED"] == "1"
        netbird = "not configured"
        if env["FA_ASK_NETBIRD"] == "1":
            netbird = f"joins on first boot ({env['FA_ASK_NETBIRD_URL'] or 'NetBird cloud'})"
        group = Adw.PreferencesGroup(title="Included in this installer")
        for title, value in (
            ("Image", env["FA_ASK_IMAGE"]),
            ("Signature", "checked" if signed else "Signature NOT checked"),
            ("Admin user", env["FA_ASK_ADMIN"]),
            ("NetBird", netbird),
            ("Tailscale", "joins on first boot" if env["FA_ASK_TAILSCALE"] == "1" else "not configured"),
        ):
            row = plain_row(title, value)
            row.add_css_class("property")
            if title == "Signature" and not signed:
                row.add_css_class("error")
            group.add(row)
        return group

    def on_first_frames(self, window, clock, seen):
        """Tell launch.sh and the VM test that the window can take keys."""
        seen.append(clock.get_frame_time())
        # The second tick comes after the first frame. Keys are lost before the window
        # is active, but do not wait more than 5 s for a compositor that does not tell.
        if len(seen) < 2 or not (window.is_active() or seen[-1] - seen[0] > 5_000_000):
            return GLib.SOURCE_CONTINUE
        self.focus_host()
        (HERE / "ready").touch()
        mark("gui ready")
        return GLib.SOURCE_REMOVE

    def focus_host(self):
        # A second grab selects all the text, and the next key replaces it.
        if not has_focus(self.host):
            self.host.grab_focus()

    def focus_disks(self):
        if self.scanning:
            self.focus_after_scan = True
            return
        names = [name for name, disk in self.disks.items() if disk.usable]
        if self.selected in names:
            names = [self.selected]
        (self.rows[names[0]] if names else self.scan_button).grab_focus()

    def update(self):
        host_ok = self.host_result is not None and self.host_result[0] == 0
        ready = host_ok and self.selected is not None and not self.scanning and not self.writing
        self.install.set_sensitive(ready)

    # --- Hostname

    def on_host_changed(self, *_):
        self.host_actions.clear()
        self.focus_after_scan = False  # The user is here again: no jump to the disks.
        self.check_host()

    def check_host(self):
        self.host_request += 1
        request, name = self.host_request, self.host.get_text()
        self.host_result = None
        self.update()
        ask(["check-host", name], lambda code, out: self.on_host_checked(request, name, code, out))

    def on_host_checked(self, request, name, code, output):
        if request != self.host_request:
            return  # The answer for an older text.
        self.host_result = (code, "" if code == 0 else reason(code, output))
        # An empty name is an error only after Enter or Install.
        self.show_host_error(code != 0 and name != "")
        actions, self.host_actions = self.host_actions, []
        for action in actions:
            self.act(action)
        self.update()

    def show_host_error(self, show):
        self.host_error.set_label(self.host_result[1] if show else "")
        self.host_error.set_visible(show)
        if show:
            self.host.add_css_class("error")
        else:
            self.host.remove_css_class("error")

    def when_checked(self, action):
        """Enter in the hostname, or Install. Both need the answer for the current text."""
        if self.host_result is None:
            self.host_actions.append(action)
        else:
            self.act(action)

    def act(self, action):
        if self.host_result[0] != 0:
            self.show_host_error(True)
            self.focus_host()
            mark("gui host-error")
        elif action == "enter" or self.selected is None:
            self.focus_disks()
        else:
            self.confirm()

    def on_ctrl_enter(self, *_):
        if self.dialog:
            return False
        self.when_checked("install")
        return True

    def on_alt_h(self, *_):
        """Go to the hostname from each place. The next key replaces the text."""
        if self.dialog:
            return False
        self.focus_host()
        self.host.select_region(0, -1)
        return True

    def on_arrow(self, step):
        """Move between the usable disks. GTK stops at a row that is not sensitive."""
        rows = [row for name, row in self.rows.items() if self.disks[name].usable]
        focus = next((index for index, row in enumerate(rows) if has_focus(row)), None)
        if self.dialog or focus is None:
            return False
        if 0 <= focus + step < len(rows):
            rows[focus + step].grab_focus()
        return True

    # --- Disks

    def scan(self):
        self.scan_request += 1
        request = self.scan_request
        self.scanning = True
        self.disk_note.remove_css_class("error")
        self.disk_note.set_label("Looking for disks…")
        self.disk_note.set_visible(True)
        self.update()
        ask(["disks"], lambda code, out: self.on_scanned(request, code, out))

    def on_scanned(self, request, code, output):
        if request != self.scan_request:
            return  # The answer of an older scan.
        self.scanning = False
        disks, problem = [], ""
        if code != 0:
            problem = f"The disks cannot be read: {reason(code, output)}"
        else:
            try:
                disks = parse_disks(output)
            except ValueError:
                problem = "The disk list of ask.sh cannot be read."
            else:
                if not any(disk.usable for disk in disks):
                    problem = "No disk can be used. Nothing is erased."
        self.show_disks(disks)
        self.disk_note.add_css_class("error")
        self.disk_note.set_label(problem)
        self.disk_note.set_visible(bool(problem))
        self.update()

    def show_disks(self, disks):
        old = self.disks.get(self.selected)
        refocus = self.focus_after_scan or any(has_focus(row) for row in self.rows.values())
        self.focus_after_scan = False
        for row in self.rows.values():
            self.disk_group.remove(row)
        self.disks = {disk.name: disk for disk in disks}
        self.rows, self.selected = {}, None
        for disk in disks:
            parts = (f"{disk.gib} GiB", disk.kind, disk.model, disk.detail)
            row = plain_row(disk.name, " · ".join(part for part in parts if part))
            check = Gtk.CheckButton(valign=Gtk.Align.CENTER, focusable=False)
            check.set_group(self.radio_group)
            # Keep the selection only for the same disk, and only if it is still usable.
            if old and disk.usable and (disk.name, disk.gib, disk.model) == (old.name, old.gib, old.model):
                check.set_active(True)
                self.selected = disk.name
            check.connect("toggled", self.on_disk_toggled, disk.name)
            row.add_prefix(check)
            row.set_activatable_widget(check)
            row.set_sensitive(disk.usable)
            self.disk_group.add(row)
            self.rows[disk.name] = row
        if refocus:
            self.focus_disks()

    def on_disk_toggled(self, check, name):
        if check.get_active():
            self.selected = name
            mark(f"gui disk={name}")
            self.update()

    # --- Confirmation and write

    def confirm(self):
        disk = self.disks.get(self.selected)
        if self.dialog or self.writing or self.scanning or not disk or not disk.usable:
            return
        host = self.host.get_text()
        self.banner.set_revealed(False)
        model = f", {disk.model}" if disk.model else ""
        dialog = Adw.AlertDialog(heading_use_markup=False, body_use_markup=False)
        dialog.set_heading(f"Erase {disk.name}?")
        dialog.set_body(
            f"Hostname: {host}\n"
            f"Disk: /dev/{disk.name}, {disk.gib} GiB, {disk.kind}{model}\n"
            f"Content: {disk.detail}\n\n"
            f"All data on {disk.name} will be erased. Other disks are not changed.\n"
            "Type erase to start."
        )
        entry = Gtk.Entry(activates_default=True)
        dialog.set_extra_child(entry)
        dialog.add_response("back", "Back")
        dialog.add_response("erase", "Erase and install")
        dialog.set_response_appearance("erase", Adw.ResponseAppearance.DESTRUCTIVE)
        dialog.set_response_enabled("erase", False)
        dialog.set_default_response("erase")
        dialog.set_close_response("back")
        dialog.set_focus(entry)
        entry.connect("changed", lambda *_: dialog.set_response_enabled("erase", entry.get_text() == "erase"))
        dialog.connect("response", self.on_response, entry, host, disk.name)
        self.dialog = dialog
        dialog.present(self.window)
        entry.add_tick_callback(self.on_dialog_frame, dialog, host, disk.name)

    def on_dialog_frame(self, entry, _clock, dialog, host, disk):
        """Write the marker when the keys go into the entry of the dialog."""
        if self.dialog is not dialog:
            return GLib.SOURCE_REMOVE
        if not has_focus(entry):
            entry.grab_focus()
            return GLib.SOURCE_CONTINUE
        mark(f"gui confirm host={host} disk={disk}")
        return GLib.SOURCE_REMOVE

    def on_response(self, _dialog, response, entry, host, disk):
        self.dialog = None
        if response != "erase" or entry.get_text() != "erase" or self.writing:
            return
        self.writing = True
        self.window.get_content().set_sensitive(False)
        self.update()
        ask(["write", host, disk], self.on_written)

    def on_written(self, code, output):
        if code == 0:
            self.status = 0
            self.quit()
            return
        self.writing = False
        self.window.get_content().set_sensitive(True)
        self.banner.set_title(reason(code, output))
        self.banner.set_revealed(True)
        self.focus_after_scan = True
        self.scan()


def crash(kind, value, trace):
    traceback.print_exception(kind, value, trace)
    sys.stderr.flush()
    os._exit(1)


def main():
    # PyGObject only prints the exception of a callback. End the app instead:
    # then launch.sh opens the text screen.
    sys.excepthook = crash
    app = Installer()
    app.run(None)
    return app.status


if __name__ == "__main__":
    sys.exit(main())
