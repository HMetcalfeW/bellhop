#!/usr/bin/env python3
"""Queue for one of the two build slots that every session on this machine shares.

    python3 -I scripts/build-slot.py take --for PID [--command TEXT]

PID is the caller itself: the process that needs the slot starts `take` directly. `take` blocks until a
slot is free, starts a holder that keeps it until PID is gone, prints the holder's pid and exits 0. While
it waits, stderr says who holds the slots. Runs that wait are served in no particular order. It takes
nothing and prints no pid, with status 0, when no slot is wanted or when the lock directory cannot be used,
which one line on stderr says. Status 1: PID is gone. Status 2: a usage error.

Environment:
  GITHUB_ACTIONS=true                 never queue
  BELLHOP_BUILD_SLOTS=off             never queue
  BELLHOP_BUILD_SLOT_HELD             set by a caller that has a slot, so that what it runs does not queue
  BELLHOP_BUILD_SLOTS_DIR             lock directory (default /tmp/bellhop-build-slots-<uid>)
  Test seams: BELLHOP_BUILD_SLOTS_REPORT_SECONDS and _NO_KQUEUE
"""
import fcntl
import json
import os
import select
import signal
import stat
import sys
import time

SLOTS = ("slot-1", "slot-2")
POLL_SECONDS = 0.5
REPORT_SECONDS = 60.0
USAGE = "Usage: python3 -I scripts/build-slot.py take --for PID [--command TEXT]"


class Unusable(Exception):
    pass


def say(text):
    try:
        os.write(2, ("build slots: %s\n" % text).encode("utf-8", "replace"))
    except OSError:
        pass


def lock_directory():
    path = os.environ.get("BELLHOP_BUILD_SLOTS_DIR") or "/tmp/bellhop-build-slots-%d" % os.getuid()
    try:
        os.mkdir(path, 0o700)
    except FileExistsError:
        pass
    info = os.lstat(path)
    # /tmp is shared, so another user could have made this name first.
    if stat.S_ISLNK(info.st_mode):
        raise Unusable("%s is a symlink" % path)
    if not stat.S_ISDIR(info.st_mode):
        raise Unusable("%s is not a directory" % path)
    if info.st_uid != os.getuid():
        raise Unusable("%s belongs to another user" % path)
    if stat.S_IMODE(info.st_mode) != 0o700:
        os.chmod(path, 0o700)
    return path


def open_lock(directory, name):
    return os.open(os.path.join(directory, name), os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)


def take_free_slot(directory):
    """Returns the descriptor of a slot that is now locked, or None when both are held."""
    for name in SLOTS:
        fd = open_lock(directory, name)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fd
        except BlockingIOError:
            os.close(fd)
    return None


def holders(directory):
    # Read without a lock: any lock taken here could make a free slot look held to another run.
    found = []
    for name in SLOTS:
        fd = open_lock(directory, name)
        try:
            info = json.loads(os.pread(fd, 8192, 0).decode("utf-8"))
            found.append("pid %d (%s) in %s since %s" % (info["pid"], info["command"], info["cwd"], info["since"]))
        except (ValueError, KeyError, TypeError):
            found.append("a run that has not written its details")
        finally:
            os.close(fd)
    return found


def wait_for_slot(directory, owner):
    every = float(os.environ.get("BELLHOP_BUILD_SLOTS_REPORT_SECONDS") or REPORT_SECONDS)
    next_report = time.monotonic()
    while True:
        # A caller killed outright cannot stop this wait, which would then take a slot for nobody.
        if os.getppid() != owner:
            sys.exit(1)
        slot = take_free_slot(directory)
        if slot is not None:
            return slot
        if time.monotonic() >= next_report:
            next_report = time.monotonic() + every
            say("waiting for a slot; held by " + "; ".join(holders(directory)))
        time.sleep(POLL_SECONDS)


def exit_watch(owner):
    """Returns a function that blocks until the process `owner` has exited. Neither way signals it."""
    if not os.environ.get("BELLHOP_BUILD_SLOTS_NO_KQUEUE"):
        try:
            events = select.kqueue()
            events.control([select.kevent(owner, select.KQ_FILTER_PROC, select.KQ_EV_ADD, select.KQ_NOTE_EXIT)], 0)
            return lambda: events.control(None, 1)
        except ProcessLookupError:
            return lambda: None
        except (AttributeError, OSError):
            pass

    def poll():
        while True:
            try:
                os.getpgid(owner)
            except ProcessLookupError:
                return
            except OSError:
                pass
            time.sleep(POLL_SECONDS)

    return poll


def close_all_but(keep):
    try:
        open_fds = [int(name) for name in os.listdir("/dev/fd")]
    except (OSError, ValueError):
        open_fds = range(4096)
    for fd in open_fds:
        if fd not in keep:
            try:
                os.close(fd)
            except OSError:
                pass


def hold(slot, ready, go, owner):
    # Its own session: a signal to the caller's process group must not free the slot while the caller,
    # which may still be stopping its build, is alive.
    os.setsid()
    null = os.open(os.devnull, os.O_RDWR)
    for fd in (0, 1, 2):
        os.dup2(null, fd)
    # Anything else inherited, a pipe above all, would keep its reader waiting for as long as this runs.
    close_all_but({0, 1, 2, slot, ready, go})
    os.chdir("/")
    wait_for_exit = exit_watch(owner)
    os.write(ready, b"1")
    if os.read(go, 1) != b"1":
        return
    os.close(ready)
    os.close(go)
    wait_for_exit()


def start_holder(slot, owner):
    ready_read, ready_write = os.pipe()
    go_read, go_write = os.pipe()
    # The holder inherits the whole environment on purpose: it is a fork that starts no program, and of the
    # environment it reads only the kqueue seam.
    pid = os.fork()
    if pid == 0:
        try:
            os.close(ready_read)
            os.close(go_write)
            hold(slot, ready_write, go_read, owner)
        finally:
            os._exit(0)
    os.close(ready_write)
    os.close(go_read)
    if os.read(ready_read, 1) != b"1":
        raise Unusable("the holder could not start")
    # Still our parent once the watch is on, so the watch is on the caller and not on a reused pid.
    if os.getppid() != owner:
        sys.exit(1)
    os.write(go_write, b"1")
    return pid


def take(owner, command):
    # Inherited as ignored, TERM would not end a wait, and the caller sends it until this process is gone.
    signal.signal(signal.SIGTERM, signal.SIG_DFL)
    if (os.environ.get("GITHUB_ACTIONS") == "true" or os.environ.get("BELLHOP_BUILD_SLOTS") == "off"
            or os.environ.get("BELLHOP_BUILD_SLOT_HELD")):
        return 0
    if os.getppid() != owner:
        say("PID %d is not the process that started take" % owner)
        return 2
    # With a standard descriptor closed, a lock would land on it and the holder would overwrite it.
    while True:
        null = os.open(os.devnull, os.O_RDWR)
        if null > 2:
            os.close(null)
            break
    directory = lock_directory()
    slot = wait_for_slot(directory, owner)
    details = {
        "pid": owner,
        "command": " ".join(command.split())[:200],
        "cwd": " ".join(os.getcwd().split()),
        "since": time.strftime("%Y-%m-%d %H:%M:%S"),
    }
    os.ftruncate(slot, 0)
    os.pwrite(slot, json.dumps(details).encode("utf-8"), 0)
    print(start_holder(slot, owner))
    return 0


def main(argv):
    if len(argv) not in (3, 5) or argv[:2] != ["take", "--for"] or not argv[2].isdigit():
        say(USAGE)
        return 2
    if len(argv) == 5 and argv[3] != "--command":
        say(USAGE)
        return 2
    try:
        return take(int(argv[2]), argv[4] if len(argv) == 5 else "")
    except (Unusable, OSError) as error:
        # The queue is a courtesy to other sessions and never fails a run.
        say("not queueing, %s" % " ".join(str(error).split()))
        return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
