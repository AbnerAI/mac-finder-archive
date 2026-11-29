"""Serialize individual macOS Baidu CLI operations across archive clients."""
import fcntl
import os
from pathlib import Path
import re
import stat
import sys
import time


QUEUE_NAME = "com.localtest.BaiduTransferQueue"
TICKET_PATTERN = re.compile(r"ticket-[0-9]{20}\Z")
PRIVATE_FILE = os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK


def queue_directory():
    return Path.home() / "Library" / "Application Support" / QUEUE_NAME


def check_private(fd, directory=False):
    info = os.fstat(fd)
    expected = 0o700 if directory else 0o600
    correct_type = stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode) and info.st_nlink == 1
    if not correct_type or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != expected:
        raise ValueError("归档队列目录或锁文件的所有者、权限异常。")


def live_before(directory, own):
    """Find an earlier live ticket; clean orphan tickets under the admission lock."""
    for name in sorted(os.listdir(directory)):
        if not TICKET_PATTERN.fullmatch(name):
            continue
        if name >= own:
            break
        fd = os.open(name, PRIVATE_FILE, dir_fd=directory)
        try:
            check_private(fd)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return True
            os.unlink(name, dir_fd=directory)
        finally:
            os.close(fd)
    return False


def acquire(queue):
    """Return a locked inheritable file descriptor. All queue clients share this protocol."""
    queue.mkdir(parents=True, mode=0o700, exist_ok=True)
    directory = os.open(queue, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    gate = None
    ticket = None
    try:
        check_private(directory, directory=True)
        gate = os.open("admission.lock", PRIVATE_FILE | os.O_CREAT, 0o600, dir_fd=directory)
        check_private(gate)
        fcntl.flock(gate, fcntl.LOCK_EX)
        names = [name for name in os.listdir(directory) if TICKET_PATTERN.fullmatch(name)]
        seq = int(max(names)[7:]) + 1 if names else 1
        name = "ticket-" + format(seq, "020d")
        if not TICKET_PATTERN.fullmatch(name):
            raise ValueError("归档队列序号超出范围。")
        ticket = os.open(name, PRIVATE_FILE | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=directory)
        fcntl.flock(ticket, fcntl.LOCK_EX)
        while live_before(directory, name):
            fcntl.flock(gate, fcntl.LOCK_UN)
            time.sleep(0.12)
            fcntl.flock(gate, fcntl.LOCK_EX)
        # The vendor process owns the slot until it exits. A cancelled or
        # crashed waiter/owner releases its lock in the kernel, even on reboot.
        os.set_inheritable(ticket, True)
        ready = ticket
        ticket = None
        return ready
    finally:
        if ticket is not None:
            os.close(ticket)
        if gate is not None:
            os.close(gate)
        os.close(directory)


def launch(queue, argv):
    if not argv or not os.path.isabs(argv[0]):
        raise ValueError("归档队列需要可执行文件的绝对路径。")
    ticket = acquire(queue)
    try:
        os.execv(argv[0], argv)
    finally:
        os.close(ticket)


if __name__ == "__main__":
    if sys.argv[1:2] != ["--"]:
        sys.exit("用法：bdpan_queue.py -- /path/to/bdpan [参数]")
    try:
        launch(queue_directory(), sys.argv[2:])
    except (OSError, ValueError):
        sys.exit("无法进入或启动本机百度传输队列，请检查本机队列目录权限和百度工具。")
