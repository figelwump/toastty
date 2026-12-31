"""One Mac mini run's disk ownership, evidence acknowledgement and cache policy."""
from __future__ import annotations

import fcntl
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from contextlib import contextmanager
from enum import Enum
from pathlib import Path

RECORD = "run-cleanup.json"
OWNERS = {"test-runs": "toastty-test", "runs": "toastty-gui", "outfit-runs": "outfit",
          "ghostty-verification": "ghostty"}
DERIVED = tuple(f"{base}/{item}" for base in ("Derived", "run/Derived", "paired-host/Derived")
                for item in ("Build/Intermediates.noindex", "Build/Products", "Index.noindex",
                             "ModuleCache.noindex", "SourcePackages", "SDKStatCaches.noindex",
                             "SDKExplicitPrecompiledModules", "CompilationCache.noindex"))
WORKTREE = ("Tuist/.build", "ios/Tuist/.build", ".build", "ios/.build", "node_modules",
            "WebPanels/LocalDocumentApp/node_modules", "WebPanels/ScratchpadApp/node_modules",
            "Dependencies/GhosttyKit.Debug.xcframework", "Dependencies/GhosttyKit.Release.xcframework")


class State(str, Enum):
    RUNNING = "running"
    VERIFIED = "verified"
    KEPT = "kept"


class Retain(Exception):
    """The folder is recognized but must stay."""


def require(condition, reason="invalid-run-ownership"):
    if not condition:
        raise ValueError(reason)


def identity(path):
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and path.resolve(strict=True) == path)
    return info.st_dev, info.st_ino


def read(path):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & 0o022 and info.st_size < 65536)
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW)) as stream:
        data = json.load(stream)
    require(isinstance(data, dict))
    return data


def write(run, record):
    with tempfile.NamedTemporaryFile(dir=run, prefix=".run-cleanup-", mode="w", delete=False) as stream:
        json.dump(record, stream)
    os.replace(stream.name, run / RECORD)


def worktree(run):
    return run.parents[1] / "worktrees" / run.name


def start(run, keep):
    require(not os.path.lexists(run / RECORD))
    dev, ino = identity(run)
    data = dict(schemaVersion=1, owner=OWNERS[run.parent.name], runLabel=run.name,
                remoteRunRoot=str(run), runID=uuid.uuid4().hex, device=dev, inode=ino,
                state=State.KEPT if keep else State.RUNNING)
    if data["owner"].startswith("toastty-"):
        data["worktreeDevice"], data["worktreeInode"] = identity(worktree(run))
    write(run, data)


def ownership(run):
    data = read(run / RECORD)
    require(isinstance(data.get("runID"), str) and type(data.get("schemaVersion")) is int and data["schemaVersion"] == 1
            and data.get("owner") == OWNERS[run.parent.name]
            and data.get("runLabel") == run.name and data.get("remoteRunRoot") == str(run)
            and re.fullmatch("[0-9a-f]{32}", data["runID"]))
    directories = [(run, "device", "inode")]
    if data["owner"].startswith("toastty-"):
        directories.append((worktree(run), "worktreeDevice", "worktreeInode"))
    for path, device, inode in directories:
        require(type(data.get(device)) is int and type(data.get(inode)) is int
                and identity(path) == (data[device], data[inode]), "directory-identity-changed")
        if os.path.lexists(path / ".keep"):
            raise Retain("keep-marker")
    return data


@contextmanager
def locked(run, *, wait=False):
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}", run.name))
    fd = os.open(run, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX if wait else fcntl.LOCK_EX | fcntl.LOCK_NB)
        info = os.fstat(fd)
        require(identity(run) == (info.st_dev, info.st_ino))
        yield
    finally:
        os.close(fd)


def ended(run, data, *, pressure=False):
    if os.path.lexists(run / "desktop-active"):
        raise Retain("desktop-active")
    if os.path.lexists(run / "detached.json"):
        if not os.path.lexists(run / "detached-exit.json"):
            raise Retain("detached-run-active")
        require(type(read(run / "detached-exit.json").get("exitCode")) is int)
    if os.path.lexists(run / "admission.json"):
        admission = read(run / "admission.json")
        require(admission.get("label", None if pressure else run.name) == run.name, "different-admission")
        if admission.get("state") != "finished":
            raise Retain("admission-not-released")
        if pressure:
            require(type(admission.get("exitCode")) is int
                    and type(admission.get("endedAt")) in (int, float)
                    and 0 < admission["endedAt"] <= time.time(), "invalid-finished-admission")
    elif pressure:
        raise Retain("no-end-record")
    elif data["owner"] != "ghostty" and not (run / "detached.json").exists():
        raise Retain("no-end-record")


def idle(run, data, wait=0):
    deadline = time.monotonic() + wait
    while True:
        try:
            check_processes(run, data)
            return
        except Retain:
            if time.monotonic() >= deadline:
                raise
            time.sleep(0.5)


def process_inventory():
    result = subprocess.run(["ps", "-axww", "-o", "pid=,command="], stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, text=True, errors="replace")
    rows = [line.split(None, 1) for line in result.stdout.splitlines()]
    require(result.returncode == 0 and rows and any(row and row[0].isdigit() for row in rows),
            "process-inventory-failed")
    # A command can use a relative path or just hold an open file. Include
    # working directories and executable images, excluding our directory lock.
    lsof = shutil.which("lsof", path="/usr/sbin:/usr/bin")
    require(lsof is not None, "open-file-inventory-unavailable: lsof not found")
    files = subprocess.run([lsof, "-w", "-nP", "-a", "-u", str(os.getuid()), "-F0pn"],
                           capture_output=True, text=True, errors="replace", timeout=15)
    require(files.returncode == 0 and not files.stderr and files.stdout.startswith("p"),
            "open-file-inventory-failed")
    return rows, files.stdout.split("\0")


def check_processes(run, data, inventory=None):
    rows, files = process_inventory() if inventory is None else inventory
    paths = [run]
    if data["owner"].startswith("toastty-"):
        paths.append(worktree(run))
    patterns = []
    for path in paths:
        # macOS reports both logical and physical spellings for /tmp and /var.
        text = str(path)
        if text.startswith(("/private/var/", "/private/tmp/")):
            text = text[len("/private"):]
        patterns.append(re.compile(re.escape(text) + r"(?=/|\s|$)"))
    for row in rows:
        if len(row) == 2 and row[0].isdigit() and int(row[0]) != os.getpid():
            if any(pattern.search(row[1]) for pattern in patterns):
                raise Retain(f"a process still refers to {run}; its build caches stay (pid={row[0]})")

    pid = None
    for field in files:
        line = field.lstrip("\n")
        if line.startswith("p"):
            pid = line[1:]
        elif line.startswith("n") and pid != str(os.getpid()):
            if any(line[1:] == str(path) or line.startswith(f"n{path}/") for path in paths):
                raise Retain(f"open file in {run} (pid={pid})")


def caches(run, data):
    if data["owner"] == "outfit":
        groups = [(run, ("src/node_modules", "src/packages/desktop/out"))]
    elif data["owner"] == "ghostty":
        groups = [(run, ("source/.zig-cache", "zig-global-cache"))]
    else:
        groups = [(run, DERIVED), (worktree(run), WORKTREE)]
    for base, names in groups:
        for name in names:
            path = base / name
            # Bootstrap normally links the shared Ghostty frameworks. Never
            # follow a link, including a link at an intermediate component.
            if path.is_symlink() or not path.exists():
                continue
            current = path
            while current != base:
                require(not current.is_symlink() and not current.is_mount(), "unsafe-cache-path")
                current = current.parent
            require(path.is_dir(), "unsafe-cache-path")
            if data["owner"] == "outfit":
                if any(has_keep(parent) for parent in path.parents if parent.is_relative_to(run)):
                    continue
                yield from unprotected_cache(path)
            else:
                yield path


def has_keep(path):
    return any(os.path.lexists(path / name) for name in (".keep", "desktop-active"))


def unprotected_cache(cache):
    """Return whole subtrees outside protected folders and their ancestors."""
    protected = set()
    ancestors = set()
    device = cache.stat().st_dev

    def fail(error):
        raise error

    for name, directories, files in os.walk(cache, onerror=fail):
        path = Path(name)
        require(path.stat().st_dev == device, "cache-crosses-mount")
        if {".keep", "desktop-active"}.intersection(directories + files):
            protected.add(path)
            ancestors.update(parent for parent in path.parents if parent.is_relative_to(cache))
            directories.clear()
    remaining = [cache]
    while remaining:
        path = remaining.pop()
        if path in protected:
            continue
        if path in ancestors:
            remaining.extend(sorted(path.iterdir(), reverse=True))
        else:
            yield path


def simulator(run, data):
    path = run / "simulator-ownership.json"
    if data["owner"] != "toastty-test" or not os.path.lexists(path):
        return None
    record = read(path)
    device = record.get("simulator")
    require(record.get("schemaVersion") == 1 and record.get("ownership") == "toastty-remote-test"
            and record.get("remoteRunRoot") == str(run) and record.get("runLabel") == run.name
            and record.get("remoteWorktreePath") == str(worktree(run))
            and isinstance(device, dict) and isinstance(device.get("name"), str)
            and device["name"].startswith("Toastty Remote test-")
            and isinstance(device.get("udid"), str)
            and re.fullmatch("[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}", device["udid"]),
            "ambiguous-simulator")
    inventory = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "--json"]))
    require(isinstance(inventory, dict) and isinstance(inventory.get("devices"), dict))
    matches = [item for group in inventory["devices"].values() for item in group
               if isinstance(item, dict) and item.get("udid") == device["udid"]]
    if not matches:
        return None
    require(len(matches) == 1 and matches[0].get("name") == device["name"]
            and matches[0].get("state") == "Shutdown", "ambiguous-simulator")
    return device["udid"]


@contextmanager
def inside(base, expected, parents=()):
    # The mini's system Python lacks rmtree(dir_fd=...). Anchor relative
    # operations on the recorded directory, even if its name is reused.
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    original = os.open(".", flags)
    try:
        fd = os.open(base, flags)
        try:
            info = os.fstat(fd)
            require((info.st_dev, info.st_ino) == expected, "directory-identity-changed")
            for name in parents:
                child = os.open(name, flags, dir_fd=fd)
                os.close(fd)
                fd = child
                require(os.fstat(fd).st_dev == info.st_dev, "cache-crosses-mount")
            os.fchdir(fd)
            yield
        finally:
            os.fchdir(original)
            os.close(fd)
    finally:
        os.close(original)


def prune(run, data, paths, device=None, wait=0, *, pressure=False):
    idle(run, data, wait)
    require(ownership(run) == data)
    require(data["state"] == State.VERIFIED or
            (pressure and data["owner"] == "outfit" and data["state"] == State.RUNNING))
    ended(run, data, pressure=pressure)
    require(list(caches(run, data)) == paths, "cache-paths-changed")
    if device:
        require(simulator(run, data) == device, "simulator-changed")
        subprocess.run(["xcrun", "simctl", "delete", device], check=True)
    for path in paths:
        if path.is_relative_to(run):
            base, expected = run, (data["device"], data["inode"])
        else:
            base, expected = worktree(run), (data["worktreeDevice"], data["worktreeInode"])
        with inside(base, expected, path.relative_to(base).parts[:-1]):
            require(not os.path.ismount(path.name), "cache-crosses-mount")
            if data["owner"] == "outfit" and not stat.S_ISDIR(os.lstat(path.name).st_mode):
                os.unlink(path.name)
            else:
                shutil.rmtree(path.name)


def finish(run, token, repo):
    with locked(run, wait=True):
        data = ownership(run)
        require(token == data["runID"], "different-run")
        ended(run, data)
        state = State(data["state"])
        if state == State.KEPT:
            raise Retain("keep-remote")
        # Only a caller holding the verified copy can make this transition.
        # Publish it before deletion so the scheduler can retry a partial prune.
        if state == State.RUNNING:
            data["state"] = State.VERIFIED
            with inside(run, (data["device"], data["inode"])):
                write(Path("."), data)
        if repo:
            require(data["owner"].startswith("toastty-"))
            idle(run, data, 5)
            require(ownership(run) == data)
            ended(run, data)
            subprocess.run(["git", "-C", repo, "worktree", "remove", "--force", str(worktree(run))],
                           check=True)
            expected = (data["device"], data["inode"])
            with inside(run, expected):
                require(read(Path(RECORD)) == data)
                for item in Path(".").iterdir():
                    if item.is_dir() and not item.is_symlink():
                        shutil.rmtree(item)
                    else:
                        item.unlink()
            require(identity(run) == expected)
            run.rmdir()
        else:
            prune(run, data, list(caches(run, data)), wait=15)


def size(paths):
    total = 0
    for start in range(0, len(paths), 128):
        output = subprocess.check_output(["du", "-sk", *map(str, paths[start:start + 128])], text=True)
        total += sum(int(line.split()[0]) for line in output.splitlines()) * 1024
    return total


def hold_pressure_lock(root, fd):
    # The supervisor passes its permanent lock, including when no new
    # directory entry can be written. Keep the per-run lock for all pruning.
    named = (root / ".cleanup-service/run.lock").lstat()
    inherited = os.fstat(fd)
    require(stat.S_ISREG(named.st_mode) and named.st_uid == os.getuid()
            and not named.st_mode & 0o022 and os.path.samestat(named, inherited),
            "invalid-cleanup-service-lock")
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)


def sweep(root, mode, cutoff, limit, reserve=0):
    pressure = reserve > 0
    candidates = []
    groups = ("outfit-runs",) if pressure else OWNERS
    if pressure and shutil.disk_usage(root).free >= reserve:
        groups = ()
    for name in groups:
        parent = (root.parent if name == "ghostty-verification" else root) / name
        if os.path.lexists(parent):
            identity(parent)
            candidates.extend(parent.iterdir())
    eligible = deleted = retained = manual = failures = reclaimed = total = 0
    plans = []
    inventory = process_inventory() if pressure and candidates else None
    for run in candidates:
        try:
            with locked(run):
                data = ownership(run)
                state = State(data.get("state"))
                if state == State.KEPT or (not pressure and state != State.VERIFIED):
                    raise Retain(state.value)
                ended(run, data, pressure=pressure)
                if not pressure and max(run.stat().st_mtime, (run / RECORD).stat().st_mtime) > cutoff:
                    raise Retain("recent-modification")
                paths = list(caches(run, data))
                device = simulator(run, data)
                if not paths and not device:
                    raise Retain("no-caches")
                check_processes(run, data, inventory)
                count = size(paths)
                total += count
                eligible += 1
                print(f"eligible bytes={count} run={run}")
                if mode == "apply" and pressure:
                    plans.append((count, run, data, paths))
                elif mode == "apply":
                    if deleted >= limit:
                        raise Retain("deletion-cap")
                    try:
                        prune(run, data, paths, device)
                        deleted += 1
                        reclaimed += count
                    except (ValueError, OSError, Retain, subprocess.SubprocessError) as error:
                        failures += 1
                        print(f"failed safety recheck or deletion: {error} run={run}", file=sys.stderr)
        except (Retain, BlockingIOError) as reason:
            retained += 1
            print(f"retained reason={reason} run={run}")
        except (ValueError, OSError, subprocess.SubprocessError) as error:
            # The service has a bounded preview. Do not recursively size
            # unidentified trees on every pass before it can apply cleanup.
            manual += 1
            print(f"manual review: reason={error} run={run}", file=sys.stderr)
    for count, run, data, paths in sorted(plans, key=lambda plan: (-plan[0], plan[1])):
        if deleted >= limit or shutil.disk_usage(root).free >= reserve:
            break
        try:
            with locked(run):
                prune(run, data, paths, pressure=True)
            deleted += 1
            reclaimed += count
        except (ValueError, OSError, Retain, subprocess.SubprocessError) as error:
            failures += 1
            print(f"failed safety recheck or deletion: {error} run={run}", file=sys.stderr)
    if pressure:
        print(f"disk reserve bytes={reserve} free_bytes={shutil.disk_usage(root).free}")
    print(f"[remote-run-cleanup] mode={mode} eligible={eligible} deleted={deleted} retained={retained} "
          f"eligible_bytes={total} reclaimed_bytes={reclaimed} manual_review={manual} "
          f"delete_failures={failures}")
    return int(bool(failures))


def main(action, *args):
    if action == "paths":
        print(*DERIVED, sep="\n")
    elif action == "sweep":
        root, mode, cutoff, limit, *pressure = args
        reserve, fd = pressure or ("0", "")
        if int(reserve) > 0:
            hold_pressure_lock(Path(root), int(fd))
        return sweep(Path(root), mode, int(cutoff), int(limit), int(reserve))
    else:
        run = Path(args[0]).absolute()
        run = run.parent.parent.resolve(strict=True) / run.parent.name / run.name
        if action == "start":
            start(run, args[1] == "1")
        elif action == "finish":
            finish(run, args[1], args[2] if len(args) > 2 else None)
        else:
            raise ValueError("unknown action")


if __name__ == "__main__":
    try:
        sys.exit(main(*sys.argv[1:]))
    except (OSError, ValueError, Retain, subprocess.SubprocessError) as error:
        sys.exit(f"run cleanup refused: {error}")
