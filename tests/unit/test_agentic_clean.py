"""The cleanup script, with a temporary home folder, a false podman and a false /proc.

No test reads or changes the real home folder, the real /etc or the real Podman storage.
"""

import fcntl
import importlib.machinery
import importlib.util
import io
import json
import os
import shutil
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True

SCRIPT = Path(__file__).resolve().parents[2] / "system_files/usr/bin/agentic-clean"
HOUR = 3600
DAY = 24 * HOUR

# It records each call. state.json holds the untagged images and what each prune does.
FAKE_PODMAN = """
import json, os, sys
folder = os.path.dirname(os.path.abspath(__file__))
with open(f"{folder}/calls", "a") as f:
    f.write(json.dumps(sys.argv[1:]) + "\\n")
with open(f"{folder}/state.json") as f:
    state = json.load(f)
if sys.argv[1] == "images":
    print("\\n".join(state["images"]))
elif sys.argv[1] == "unshare":
    print("removed 0 MiB from 0 cache folders")
else:
    step = state["prunes"].pop(0) if state["prunes"] else {}
    state["images"] = [i for i in state["images"] if i not in step.get("remove", [])] + step.get("add", [])
    with open(f"{folder}/state.json", "w") as f:
        json.dump(state, f)
    print(step.get("stderr", ""), file=sys.stderr)
    sys.exit(step.get("code", 0))
"""
IN_USE = "Error: image used by abc: image is in use by a container"


def load_clean():
    loader = importlib.machinery.SourceFileLoader("agentic_clean", str(SCRIPT))
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    loader.exec_module(module)
    return module


def age(path: Path, days: float = 0, hours: float = 0) -> None:
    """Sets both times of path and of all below it."""
    then = time.time() - days * DAY - hours * HOUR
    for folder, _, files in os.walk(path, topdown=False):
        for name in files:
            os.utime(os.path.join(folder, name), (then, then), follow_symlinks=False)
        os.utime(folder, (then, then))
    os.utime(path, (then, then), follow_symlinks=False)


def make(path: Path, size: int = 8192) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(os.urandom(size))
    return path


def disk_size(path: Path) -> int:
    return os.lstat(path).st_blocks * 512


def snapshot(folder: Path) -> list[str]:
    """All paths below folder. It does not change access times, which os.walk does."""
    found, stack = [], [str(folder)]
    while stack:
        current = stack.pop()
        fd = os.open(current, os.O_RDONLY | os.O_DIRECTORY | os.O_NOATIME)
        try:
            with os.scandir(fd) as entries:
                for entry in entries:
                    path = os.path.join(current, entry.name)
                    found.append(path)
                    if entry.is_dir(follow_symlinks=False):
                        stack.append(path)
        finally:
            os.close(fd)
    return sorted(found)


@unittest.skipUnless(sys.platform == "linux", "the script needs Linux")
class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="fa-clean-")
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(os.path.realpath(tmp.name))
        self.home = self.tmp / "home"
        self.bin = self.tmp / "bin"
        self.proc = self.tmp / "proc"
        self.var_tmp = self.tmp / "var-tmp"
        self.outside = self.tmp / "outside"
        for folder in (self.home, self.bin, self.proc / "self", self.var_tmp, self.outside, self.tmp / "run"):
            folder.mkdir(parents=True)
        podman = self.bin / "podman"
        podman.write_text(f"#!{sys.executable}\n{FAKE_PODMAN}")
        podman.chmod(0o755)
        self.podman_state([])
        env = mock.patch.dict(
            os.environ,
            HOME=str(self.home),
            XDG_CACHE_HOME=str(self.home / ".cache"),
            XDG_DATA_HOME=str(self.home / ".local/share"),
            XDG_CONFIG_HOME=str(self.home / ".config"),
            XDG_STATE_HOME=str(self.home / ".local/state"),
            XDG_RUNTIME_DIR=str(self.tmp / "run"),
            PATH=f"{self.bin}{os.pathsep}{os.environ['PATH']}",
        )
        env.start()
        self.addCleanup(env.stop)
        self.clean = load_clean()
        self.clean.PROC = str(self.proc)
        self.clean.VAR_TMP = str(self.var_tmp)
        self.clean.SYSTEM_CONFIG = str(self.tmp / "etc.toml")

    def podman_state(self, images, prunes=()):
        (self.bin / "state.json").write_text(json.dumps({"images": images, "prunes": list(prunes)}))

    def podman_calls(self) -> list[list[str]]:
        calls = self.bin / "calls"
        return [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []

    def storage(self) -> None:
        (self.home / ".local/share/containers/storage").mkdir(parents=True)

    def process(self, pid: int, *argv: str, cwd: Path | None = None, exe: Path | None = None) -> None:
        folder = self.proc / str(pid)
        folder.mkdir()
        (folder / "cmdline").write_bytes(b"".join(a.encode() + b"\0" for a in argv))
        for name, target in (("cwd", cwd), ("exe", exe)):
            if target:
                (folder / name).symlink_to(target)

    def main(self, *argv: str) -> tuple[int, str]:
        out = io.StringIO()
        with redirect_stdout(out), redirect_stderr(out):
            code = self.clean.main(list(argv))
        return code, out.getvalue()


class GoTests(Base):
    def setUp(self):
        super().setUp()
        self.cache = self.home / ".cache/go-build"

    def entry(self, name: str, hours: float) -> Path:
        path = make(self.cache / name[:2] / name)
        age(path, hours=hours)
        return path

    def run_go(self, keep: int, dry_run: bool = False) -> str:
        return self.clean.clean_go("go-build", keep / 2**30, dry_run)

    def test_oldest_entries_go_first_until_the_size_is_in_the_limit(self):
        old = self.entry("aa11-a", 100)
        middle = self.entry("bb22-d", 50)
        new = self.entry("cc33-a", 10)
        self.run_go(disk_size(middle) + disk_size(new))
        self.assertEqual([old.exists(), middle.exists(), new.exists()], [False, True, True])

    def test_an_entry_of_5_hours_stays_when_the_cache_is_too_large(self):
        old = self.entry("aa11-a", 7)
        recent = self.entry("bb22-a", 5)
        line = self.run_go(1)
        self.assertEqual([old.exists(), recent.exists()], [False, True])
        self.assertIn("left", line)

    def test_only_cache_entries_are_deleted(self):
        others = [make(self.cache / n) for n in ("fuzz/pkg/corpus-a", "trim.txt", "README", "aa/notes", "zz/x-a")]
        folder = self.cache / "ab/ab12-d"
        make(folder / "program")
        age(self.cache, days=3)
        self.run_go(1)
        self.assertFalse(folder.exists())
        self.assertTrue(all(p.exists() for p in others))

    def test_a_folder_entry_with_a_new_file_stays(self):
        folder = self.cache / "ab/ab12-d"
        make(folder / "program")
        age(folder, days=3)
        age(folder / "program", hours=1)
        self.run_go(1)
        self.assertTrue((folder / "program").exists())

    def test_symbolic_links_are_not_followed(self):
        target = make(self.outside / "ab12-a")
        link_entry = self.cache / "cd/cd12-a"
        link_entry.parent.mkdir(parents=True)
        link_entry.symlink_to(target)
        (self.cache / "ab").symlink_to(self.outside)
        age(self.outside, days=9)
        self.run_go(0)
        self.assertTrue(target.exists())
        self.assertTrue(link_entry.is_symlink())


class CargoTests(Base):
    def project(self, name: str = "app", files=("deps/a.rlib", ".fingerprint/a", "build/b/out", "incremental/c")):
        target = self.home / "src" / name / "target"
        profile = target / "debug"
        for file in (*files, "examples/e", ".cargo-lock", "program"):
            make(profile / file)
        (target / "CACHEDIR.TAG").write_text("Signature: x\n# This file is a cache directory tag created by cargo.\n")
        make(target / ".rustc_info.json")
        age(target, days=30)
        return target, profile

    def left(self, profile: Path) -> list[str]:
        return sorted(os.listdir(profile))

    def run_cargo(self, dry_run: bool = False) -> str:
        return self.clean.clean_cargo(21, dry_run)

    def test_both_layouts_keep_the_finished_programs(self):
        _, old = self.project("old")
        _, new = self.project("new", files=("build/pkg/hash/deps/a.rlib", "build/pkg/hash/fingerprint/f"))
        cross = self.home / "src/old/target/x86_64-unknown-linux-musl/release"
        make(cross / ".cargo-lock")
        make(cross / "deps/d")
        make(cross / "program")
        age(cross.parent, days=30)
        line = self.run_cargo()
        for profile in (old, new, cross):
            self.assertEqual(self.left(profile), [".cargo-lock", "program"])
        self.assertIn("from 3 build folders", line)

    def test_a_taken_lock_stops_the_deletion(self):
        _, profile = self.project()
        before = snapshot(profile)
        with open(profile / ".cargo-lock") as f:
            fcntl.flock(f, fcntl.LOCK_SH)  # Cargo 1.100 takes a shared lock
            self.assertIn("Cargo has the lock", self.run_cargo())
        self.assertEqual(snapshot(profile), before)

    def test_without_the_cargo_tag_nothing_is_deleted(self):
        target, profile = self.project()
        before = snapshot(profile)
        (target / "CACHEDIR.TAG").write_text("Signature: x\n# created by something else\n")
        self.run_cargo()
        (target / "CACHEDIR.TAG").unlink()
        self.run_cargo()
        self.assertEqual(snapshot(profile), before)

    def test_recent_use_keeps_the_folder(self):
        for recent in ("../.rustc_info.json", ".", "deps"):
            with self.subTest(recent):
                shutil.rmtree(self.home / "src", ignore_errors=True)
                _, profile = self.project()
                then = time.time() - 20 * DAY
                os.utime(profile / recent, (then, time.time() - 30 * DAY))  # only the access time
                self.run_cargo()
                self.assertIn("deps", self.left(profile))

    def test_a_process_that_runs_from_the_folder_keeps_it(self):
        _, profile = self.project()
        self.process(100, "program", exe=profile / "program")
        self.assertIn("a process runs from it", self.run_cargo())
        self.assertIn("deps", self.left(profile))

    def test_a_command_line_through_a_linked_home_folder_keeps_it(self):
        self.project()
        link = self.tmp / "linked-home"
        link.symlink_to(self.home)
        self.clean.HOME = str(link)
        self.process(100, f"{link}/src/app/target/debug/program")
        self.assertIn("a process runs from it", self.run_cargo())

    def test_hidden_places_and_links_are_not_searched(self):
        profiles = []
        for place in (".git", "node_modules", ".cargo", ".npm", ".local/share/containers", ".cache/go-build"):
            _, profile = self.project()
            moved = self.home / place / "app"
            moved.parent.mkdir(parents=True, exist_ok=True)
            os.rename(self.home / "src/app", moved)
            profiles.append(moved / "target/debug")
        _, profile = self.project()
        shutil.move(self.home / "src/app", self.outside / "app")
        (self.home / "src/linked").symlink_to(self.outside / "app")
        profiles.append(self.outside / "app/target/debug")
        self.run_cargo()
        for profile in profiles:
            self.assertIn("deps", self.left(profile), profile)

    def test_a_linked_subfolder_is_not_followed(self):
        _, profile = self.project()
        make(self.outside / "keep")
        shutil.rmtree(profile / "deps")
        (profile / "deps").symlink_to(self.outside)
        age(profile.parent, days=30)
        self.run_cargo()
        self.assertEqual(os.listdir(self.outside), ["keep"])
        self.assertNotIn("build", self.left(profile))

    def test_our_own_reading_does_not_change_access_times(self):
        target, profile = self.project()
        watched = [profile, profile / "deps", profile / "build", target]
        self.main("status")
        self.clean.clean_cargo(40, False)  # looks, and deletes nothing
        for path in watched:
            self.assertLess(os.lstat(path).st_atime, time.time() - 29 * DAY, path)


class NpmTests(Base):
    def setUp(self):
        super().setUp()
        self.npm = self.home / ".npm"
        self.cache = self.npm / "_cacache"
        for name in ("tmp/t", "content-v2/sha512/aa/bb", "index-v5/aa/bb"):
            make(self.cache / name)
        age(self.npm, days=2)

    def test_the_cache_above_the_limit_is_deleted(self):
        self.assertIn("removed", self.clean.clean_npm(0.000001, False))
        self.assertEqual(os.listdir(self.npm), [])

    def test_the_cache_below_the_limit_stays(self):
        self.assertIn("kept", self.clean.clean_npm(1, False))
        self.assertTrue(self.cache.exists())

    def test_activity_in_the_last_hour_keeps_the_cache(self):
        for name in ("tmp", "content-v2/sha512/aa/bb", "index-v5/aa"):
            with self.subTest(name):
                age(self.npm, days=2)
                os.utime(self.cache / name)
                with self.assertRaisesRegex(self.clean.Skip, "last hour"):
                    self.clean.clean_npm(0.000001, False)
                self.assertTrue((self.cache / "index-v5/aa/bb").exists())

    def test_the_rest_of_an_interrupted_run_is_removed(self):
        make(self.npm / "_cacache.agentic-clean-123/x")
        make(self.npm / "_cacache.backup/x")
        self.clean.clean_npm(1, False)
        self.assertEqual(sorted(os.listdir(self.npm)), ["_cacache", "_cacache.backup"])

    def test_a_dry_run_renames_and_deletes_nothing(self):
        make(self.npm / "_cacache.agentic-clean-123/x")
        age(self.npm, days=2)
        before = snapshot(self.npm)
        self.assertIn("would remove", self.clean.clean_npm(0.000001, True))
        self.assertEqual(snapshot(self.npm), before)


class NpxTests(Base):
    def setUp(self):
        super().setUp()
        self.npx = self.home / ".npm/_npx"

    def package(self, name: str, days: float = 30) -> Path:
        folder = self.npx / name
        make(folder / "package.json")
        make(folder / "node_modules/.package-lock.json")
        age(folder, days=days)
        return folder

    def test_only_old_and_unused_packages_go(self):
        in_cmdline = self.package("aaaa")
        in_cwd = self.package("bbbb")
        recent = self.package("cccc", days=13)
        read = self.package("dddd")
        os.utime(read / "node_modules/.package-lock.json", (time.time(), time.time() - 30 * DAY))
        old = self.package("eeee")
        longer_name = self.package("ffff")
        self.process(100, "node", f"{in_cmdline}/node_modules/.bin/server", "--stdio")
        self.process(101, "sh", cwd=in_cwd / "node_modules")
        self.process(102, "node", f"{longer_name}0/index.js")
        line = self.clean.clean_npx(14, False)
        self.assertEqual(sorted(os.listdir(self.npx)), ["aaaa", "bbbb", "cccc", "dddd"])
        self.assertFalse(old.exists() or longer_name.exists())
        self.assertTrue(recent.exists())
        self.assertIn("skipped 2", line)

    def test_our_own_reading_does_not_change_access_times(self):
        folder = self.package("aaaa")
        self.main("status")
        self.main("run", "--dry-run")
        for path in (folder, folder / "node_modules"):
            self.assertLess(os.lstat(path).st_atime, time.time() - 29 * DAY, path)

    def test_a_folder_that_is_not_safe_does_not_stop_the_others(self):
        self.package("aaaa")
        self.package("bbbb")
        check = self.clean.check_tree

        def refuse(path, *args, **kwargs):
            if path.endswith("aaaa"):
                raise self.clean.Skip("another user")
            check(path, *args, **kwargs)

        with mock.patch.object(self.clean, "check_tree", refuse):
            line = self.clean.clean_npx(14, False)
        self.assertEqual(os.listdir(self.npx), ["aaaa"])
        self.assertIn("from 1 packages, skipped aaaa (another user)", line)

    def test_read_only_folders_are_removed(self):
        folder = self.package("aaaa")
        (folder / "node_modules").chmod(0o500)
        self.addCleanup(lambda: folder.exists() and (folder / "node_modules").chmod(0o700))
        age(folder, days=30)
        self.clean.clean_npx(14, False)
        self.assertFalse(folder.exists())


class GrypeTests(Base):
    def test_only_an_old_database_is_removed(self):
        db = self.home / ".cache/grype/db"
        make(db / "6/vulnerability.db")
        age(db, days=6)
        self.assertIn("kept", self.clean.clean_grype(7, False))
        age(db, days=8)
        self.clean.clean_grype(7, False)
        self.assertEqual(os.listdir(db), [])


class PodmanTests(Base):
    LIST = ("images", "--filter", "dangling=true", "--filter", "until=168h", "--quiet")
    PRUNE = ("image", "prune", "--force", "--filter", "until=168h")

    def setUp(self):
        super().setUp()
        self.storage()

    def test_the_exact_commands(self):
        self.podman_state(["a", "b"], [{"remove": ["a", "b"]}])
        self.assertIn("removed 2 untagged images", self.clean.clean_podman(7, False))
        self.assertEqual(self.podman_calls(), [list(self.LIST), list(self.PRUNE), list(self.LIST)])

    def test_error_125_with_progress_repeats(self):
        steps = [{"code": 125, "stderr": IN_USE, "remove": ["a"]}, {"code": 125, "stderr": IN_USE, "remove": ["b"]}]
        self.podman_state(["a", "b", "used"], steps)
        line = self.clean.clean_podman(7, False)
        self.assertIn("removed 2 untagged images", line)
        self.assertIn("in use by a container", line)
        self.assertEqual(self.podman_calls().count(list(self.PRUNE)), 3)

    def test_a_parent_that_shows_up_is_progress(self):
        steps = [{"code": 125, "stderr": IN_USE, "remove": ["a"], "add": ["parent"]}, {"remove": ["parent"]}]
        self.podman_state(["a"], steps)
        self.clean.clean_podman(7, False)
        self.assertEqual(self.podman_calls().count(list(self.PRUNE)), 2)

    def test_no_more_than_10_passes(self):
        steps = [{"code": 125, "stderr": IN_USE, "remove": [str(n)]} for n in range(20)]
        self.podman_state([str(n) for n in range(20)], steps)
        self.clean.clean_podman(7, False)
        self.assertEqual(self.podman_calls().count(list(self.PRUNE)), 10)

    def test_error_125_without_progress_for_a_used_image_is_a_success(self):
        self.podman_state(["used"], [{"code": 125, "stderr": IN_USE}])
        code, out = self.main("run", "--only", "podman")
        self.assertEqual(code, 0)
        self.assertIn("removed 0 untagged images", out)
        self.assertEqual(self.podman_calls().count(list(self.PRUNE)), 1)

    def test_another_error_fails_the_item_and_the_others_still_run(self):
        self.podman_state(["a"], [{"code": 125, "stderr": "Error: layer not known"}])
        make(self.home / ".npm/_npx/aaaa/package.json")
        age(self.home / ".npm", days=30)
        code, out = self.main("run")
        self.assertEqual(code, 1)
        self.assertIn("podman: failed, Error: layer not known", out)
        self.assertFalse((self.home / ".npm/_npx/aaaa").exists())

    def test_a_running_build_stops_the_item(self):
        self.process(100, "/usr/bin/podman", "--log-level=debug", "build", ".")
        code, out = self.main("run", "--only", "podman")
        self.assertEqual((code, out), (0, "podman: skipped, a build is running\n"))
        self.assertEqual(self.podman_calls(), [])

    def test_which_processes_are_builds(self):
        builds = [
            ["podman", "build", "."],
            ["/usr/bin/podman", "--root", "/x", "build"],
            ["podman", "--remote", "image", "build"],
            ["podman", "buildx", "build", "-t", "a", "."],
            ["buildah", "bud"],
            ["/usr/bin/buildah", "from", "alpine"],
        ]
        others = [
            ["bash", "-c", "podman build ."],
            ["vim", "podman", "build"],
            ["podman", "run", "img", "make", "build"],
            ["podman", "ps"],
            ["podman", "image", "prune"],
            [""],
        ]
        for pid, argv in enumerate(builds + others, 100):
            with self.subTest(argv=argv):
                self.process(pid, *argv)
                if argv in builds:
                    self.assertRaises(self.clean.Skip, self.clean.skip_if_building)
                else:
                    self.clean.skip_if_building()
                shutil.rmtree(self.proc / str(pid))

    def test_a_dry_run_only_counts(self):
        self.podman_state(["a", "b"])
        self.assertEqual(self.clean.clean_podman(1, True), "would remove 2 untagged images")
        self.assertEqual(self.podman_calls(), [[*self.LIST[:4], "until=24h", "--quiet"]])

    def test_without_storage_podman_does_not_start(self):
        shutil.rmtree(self.home / ".local/share/containers")
        (self.var_tmp / f"buildah-cache-{os.getuid()}").mkdir()
        self.main("run")
        self.main("status")
        self.assertEqual(self.podman_calls(), [])


class BuildahCacheTests(Base):
    def setUp(self):
        super().setUp()
        self.storage()
        self.cache = self.var_tmp / f"buildah-cache-{os.getuid()}"
        for name in ("old/a/f", "written/a/f", "read/a/f", "buildah-cache-lockfiles/l"):
            make(self.cache / name)
        age(self.cache, days=20)
        os.utime(self.cache / "written/a/f", (time.time() - 20 * DAY, time.time()))
        os.utime(self.cache / "read/a/f", (time.time(), time.time() - 20 * DAY))

    def prune(self, uid_map: str, *args: str) -> tuple[int, str]:
        (self.proc / "self/uid_map").write_text(uid_map)
        with mock.patch.object(self.clean.os, "geteuid", return_value=os.getuid()):
            # In the namespace the user is UID 0. Here the tests stay the user.
            return self.main("_prune-buildah-cache", "--days", "14", *args)

    def test_it_runs_the_script_in_podman_unshare(self):
        self.clean.clean_buildah_cache(14, True)
        self.assertEqual(
            self.podman_calls(), [["unshare", str(SCRIPT), "_prune-buildah-cache", "--days", "14", "--dry-run"]]
        )

    def test_a_running_build_stops_it(self):
        self.process(100, "buildah", "bud")
        with self.assertRaisesRegex(self.clean.Skip, "build is running"):
            self.clean.clean_buildah_cache(14, False)
        self.assertEqual(self.podman_calls(), [])

    def in_namespace(self, *args: str) -> tuple[int, str]:
        """uid_map of podman unshare: 0 inside is this user outside."""
        with (
            mock.patch.object(self.clean, "namespace_owner", return_value=os.getuid()),
            mock.patch.object(self.clean.os, "geteuid", side_effect=[0, os.getuid()]),
        ):
            return self.main("_prune-buildah-cache", "--days", "14", *args)

    def test_only_folders_without_recent_use_are_removed(self):
        before = snapshot(self.cache)
        code, out = self.in_namespace("--dry-run")
        self.assertEqual((code, snapshot(self.cache)), (0, before))
        self.assertIn("would remove", out)
        code, out = self.in_namespace()
        self.assertEqual(code, 0, out)
        self.assertEqual(sorted(os.listdir(self.cache)), ["buildah-cache-lockfiles", "read", "written"])

    def test_it_refuses_the_real_root_and_a_run_outside_the_namespace(self):
        before = snapshot(self.cache)
        for uid_map in ("         0          0 4294967295\n", "         0          0          1\n", "1000 1000 1\n"):
            with self.subTest(uid_map), mock.patch.object(self.clean.os, "geteuid", return_value=0):
                (self.proc / "self/uid_map").write_text(uid_map)
                self.assertEqual(self.main("_prune-buildah-cache", "--days", "14")[0], 1)
        self.assertEqual(self.prune(f"0 {os.getuid()} 1\n")[0], 1)  # not UID 0 inside
        self.assertEqual(snapshot(self.cache), before)

    def test_namespace_owner(self):
        (self.proc / "self/uid_map").write_text("         0       1000          1\n         1     524288      65536\n")
        self.assertEqual(self.clean.namespace_owner(), 1000)

    def test_a_linked_cache_folder_is_refused(self):
        os.rename(self.cache, self.outside / "real")
        self.cache.symlink_to(self.outside / "real")
        with self.assertRaises(self.clean.Skip):
            self.clean.clean_buildah_cache(14, False)
        self.assertEqual(self.in_namespace()[0], 1)
        self.assertEqual(len(os.listdir(self.outside / "real")), 4)


class AutoTests(Base):
    def state(self, hours_ago: float | None = None, text: str | None = None) -> None:
        path = self.home / ".local/state/fedora-agentic/cleanup.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text or json.dumps({"last_run": time.time() - hours_ago * HOUR, "result": "ok"}))

    def auto(self, *disk: int, args=()) -> list[bool]:
        """Runs --auto. `disk`: each value that disk_percent gives, the last one stays. Returns the strict flags."""
        values = list(disk)
        with (
            mock.patch.object(self.clean, "clean", return_value=True) as clean,
            mock.patch.object(
                self.clean, "disk_percent", side_effect=lambda: values.pop(0) if len(values) > 1 else values[0]
            ),
        ):
            self.code, self.out = self.main("run", "--auto", *args)
        return [call.args[2] for call in clean.call_args_list]

    def last_run(self) -> float:
        return self.clean.read_state()[0]

    def warning(self) -> Path:
        return self.home / ".local/state/fedora-agentic/disk-warning"

    def test_the_first_call_cleans(self):
        self.assertEqual(self.auto(40), [False])
        self.assertAlmostEqual(self.last_run(), time.time(), delta=60)

    def test_the_interval(self):
        for hours, disk, runs in ((23, 40, []), (25, 40, [False]), (5, 86, []), (7, 40, []), (7, 85, [False, True])):
            with self.subTest(hours=hours, disk=disk):
                self.state(hours)
                self.assertEqual(self.auto(disk), runs)

    def test_a_broken_or_future_state_counts_as_never(self):
        for text in (
            "{",
            "[]",
            '{"last_run": "x"}',
            '{"last_run": true}',
            json.dumps({"last_run": time.time() + DAY}),
        ):
            with self.subTest(text):
                self.state(text=text)
                self.assertEqual(self.auto(40), [False])

    def test_the_normal_rules_are_enough(self):
        self.assertEqual(self.auto(90, 60), [False])
        self.assertFalse(self.warning().exists())

    def test_the_strict_rules_are_enough(self):
        self.assertEqual(self.auto(90, 88, 60), [False, True])
        self.assertFalse(self.warning().exists())

    def test_a_full_disk_writes_a_warning_and_a_free_disk_removes_it(self):
        self.auto(93)
        self.assertEqual(
            self.warning().read_text(),
            "fedora-agentic: the disk is 93% full after a cleanup. Run 'agentic-clean status'.\n",
        )
        self.assertIn("<4>fedora-agentic", self.out)
        self.assertEqual(self.auto(91), [])  # no cleanup: the file stays
        self.assertTrue(self.warning().exists())
        self.assertEqual(self.auto(70), [])
        self.assertFalse(self.warning().exists())

    def test_off_stops_only_the_automatic_runs(self):
        (self.tmp / "etc.toml").write_text("enabled = false\n")
        self.assertEqual(self.auto(99), [])
        self.assertFalse(self.warning().exists())
        with mock.patch.object(self.clean, "clean", return_value=True) as clean:
            self.main("run")
        clean.assert_called_once()

    def test_a_dry_run_and_one_item_are_not_the_last_run(self):
        self.assertEqual(self.auto(99, args=["--dry-run"]), [False, True])
        self.assertIsNone(self.clean.read_state())
        self.assertFalse(self.warning().exists())
        for args in (["run", "--only", "go"], ["run", "--dry-run"]):
            self.main(*args)
            self.assertIsNone(self.clean.read_state())
        self.main("run")
        self.assertIsNotNone(self.clean.read_state())

    def test_a_second_run_at_the_same_time_does_nothing(self):
        with open(self.tmp / "run/agentic-clean.lock", "w") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            self.assertEqual(self.auto(40), [])
        self.assertEqual(self.code, 0)


class SettingsTests(Base):
    def write(self, system: str = "", user: str = "") -> None:
        (self.tmp / "etc.toml").write_text(system)
        path = self.home / ".config/fedora-agentic/cleanup.toml"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(user)

    def test_the_user_file_has_priority_for_each_key(self):
        self.write("strict_percent = 70\n[go]\nmax_gib = 5\nstrict_max_gib = 3\n", "[go]\nmax_gib = 7.5\n")
        settings = self.clean.load_settings()
        self.assertEqual(settings["strict_percent"], 70)
        self.assertEqual(settings["go"], {"enabled": True, "max_gib": 7.5, "strict_max_gib": 3})
        self.assertEqual(settings["warn_percent"], 90)

    def test_a_wrong_file_deletes_nothing(self):
        make(self.home / ".npm/_npx/aaaa/package.json")
        age(self.home / ".npm", days=30)
        wrong = [
            "max_gib = 1",
            "[go]\nmax_age_days = 1",
            "[rust]\nenabled = false",
            "go = 3",
            "[go]\nmax_gib = 0",
            "[go]\nmax_gib = -1",
            "[go]\nmax_gib = inf",
            "[go]\nmax_gib = nan",
            "[go]\nmax_gib = true",
            '[go]\nmax_gib = "1"',
            "strict_percent = 101",
            "warn_percent = 0.5",
            "enabled = 1",
            "[go",
        ]
        for text in wrong:
            for where in ("system", "user"):
                with self.subTest(text=text, where=where):
                    self.write(**{where: text})
                    code, out = self.main("run")
                    self.assertEqual(code, 1)
                    self.assertIn("Nothing was deleted", out)
        self.assertTrue((self.home / ".npm/_npx/aaaa").exists())

    def test_an_item_that_is_off_stays(self):
        self.write("[npx]\nenabled = false\n")
        make(self.home / ".npm/_npx/aaaa/package.json")
        age(self.home / ".npm", days=30)
        _, out = self.main("run")
        self.assertIn("npx: off in the settings", out)
        self.assertTrue((self.home / ".npm/_npx/aaaa").exists())

    def test_strict_uses_the_strict_values(self):
        limits = {}
        items = {n: lambda limit, dry_run, n=n: limits.__setitem__(n, limit) for n in self.clean.ITEMS}
        with mock.patch.dict(self.clean.ITEMS, items):
            self.main("run", "--strict")
        self.assertEqual(list(limits.values()), [1, 10, 1, 21, 1, 7, 7, 14])


class SafetyTests(Base):
    def everything(self) -> None:
        """Old data for every item."""
        self.storage()
        self.podman_state(["a"])
        for name in (
            ".cache/go-build/ab/ab12-a",
            ".cache/golangci-lint/ab/ab12-d",
            ".npm/_cacache/index-v5/aa",
            ".npm/_npx/aaaa/package.json",
            ".cache/grype/db/6/vulnerability.db",
            "src/target/debug/deps/a",
            "src/target/debug/.cargo-lock",
        ):
            make(self.home / name)
        (self.home / "src/target/CACHEDIR.TAG").write_text("created by cargo")
        age(self.home, days=60)
        config = self.home / ".config/fedora-agentic/cleanup.toml"
        make(config)
        limits = "".join(f"[{n}]\nmax_gib = 0.000001\nstrict_max_gib = 0.000001\n" for n in ("go", "golangci-lint"))
        config.write_text(limits + "[npm]\nmax_gib = 0.000001\n")

    def test_a_run_removes_and_a_dry_run_does_not(self):
        self.everything()
        before = snapshot(self.home)
        code, out = self.main("run", "--dry-run")
        self.assertEqual(code, 0, out)
        self.assertEqual(snapshot(self.home), before)
        self.assertFalse(any(call[:2] == ["image", "prune"] for call in self.podman_calls()))
        code, out = self.main("run")
        self.assertEqual(code, 0, out)
        left = snapshot(self.home)
        for gone in ("ab12-a", "ab12-d", "_cacache", "aaaa", "vulnerability.db", "deps"):
            self.assertFalse(any(path.endswith(gone) for path in left), gone)
        for line in out.splitlines():
            self.assertNotIn("failed", line)

    def test_a_cache_folder_that_is_a_link_to_outside_is_skipped(self):
        for link in (".npm", ".npm/_cacache", ".npm/_npx", ".cache", ".cache/go-build", ".cache/grype/db"):
            with self.subTest(link):
                shutil.rmtree(self.home)
                shutil.rmtree(self.outside)
                self.home.mkdir()
                self.outside.mkdir()
                path = self.home / link
                path.parent.mkdir(parents=True, exist_ok=True)
                path.symlink_to(self.outside)
                for name in ("_cacache/index-v5/a", "_npx/aaaa/package.json", "index-v5/a", "aaaa/package.json"):
                    make(self.outside / name)
                for name in ("go-build/ab/ab12-a", "ab/ab12-a", "grype/db/f", "f"):
                    make(self.outside / name)
                age(self.outside, days=60)
                before = snapshot(self.outside)
                (self.tmp / "etc.toml").write_text("[go]\nmax_gib = 0.000001\n[npm]\nmax_gib = 0.000001\n")
                code, out = self.main("run")
                self.assertEqual(snapshot(self.outside), before, out)
                self.assertEqual(code, 0, out)
                self.assertIn("symbolic link", out)

    def test_a_link_inside_the_home_folder_is_followed(self):
        real = self.home / "data/cache"
        make(real / "grype/db/f")
        age(real, days=60)
        (self.home / ".cache").symlink_to(real)
        self.clean.clean_grype(7, False)
        self.assertEqual(os.listdir(real / "grype/db"), [])

    def test_links_in_a_deleted_folder_are_not_followed(self):
        make(self.outside / "keep")
        folder = self.home / ".npm/_npx/aaaa"
        folder.mkdir(parents=True)
        (folder / "link").symlink_to(self.outside)
        age(folder, days=30)
        self.clean.clean_npx(14, False)
        self.assertFalse(folder.exists())
        self.assertEqual(os.listdir(self.outside), ["keep"])
        self.assertTrue(shutil.rmtree.avoids_symlink_attacks)

    def test_only_paths_below_the_known_folder(self):
        root = self.home / "cache"
        root.mkdir()
        other = make(self.home / "cache-other/f")
        (root / "link").symlink_to(self.home / "cache-other")
        for path in (other, root, root / "link/f", root / "../cache-other/f"):
            with self.subTest(path=path), self.assertRaises(self.clean.Skip):
                self.clean.remove(str(path), str(root), False)
        self.assertTrue(other.exists())

    def test_another_owner_or_file_system_stops_the_deletion(self):
        root = self.home / "cache"
        inner = make(root / "a/f")
        with mock.patch.object(self.clean.os, "getuid", return_value=os.getuid() + 1):
            self.assertRaisesRegex(
                self.clean.Skip, "another user", self.clean.remove, str(root / "a"), str(root), False
            )
        real = os.lstat

        def other_device(path):
            values = list(real(path))
            if str(path) == str(inner):
                values[2] += 1  # st_dev
            return os.stat_result(values, {"st_blocks": 8})

        with mock.patch.object(self.clean.os, "lstat", other_device):
            self.assertRaisesRegex(self.clean.Skip, "file system", self.clean.remove, str(root / "a"), str(root), False)
        self.assertTrue(inner.exists())

    def test_it_refuses_root(self):
        with mock.patch.object(self.clean.os, "geteuid", return_value=0):
            code, out = self.main("run")
        self.assertEqual(code, 1)
        self.assertIn("root", out)

    def test_forbidden_commands_are_not_in_the_source(self):
        source = SCRIPT.read_text()
        for text in ("system prune", "container prune", "volume prune", "--all", "--external"):
            self.assertNotIn(text, source)

    def test_status_needs_no_podman(self):
        self.everything()
        (self.bin / "podman").unlink()
        with mock.patch.dict(os.environ, PATH=str(self.bin)):
            code, out = self.main("status")
        self.assertEqual(code, 0, out)
        for name in self.clean.ITEMS:
            self.assertIn(f"\n{name} ", out)
        self.assertIn("last run: never", out)


if __name__ == "__main__":
    unittest.main()
