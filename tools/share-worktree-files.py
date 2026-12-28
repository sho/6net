#!/usr/bin/env python3
"""Store a worktree's files once, by sharing disk blocks with the main checkout.

A worktree of this project checks out the top repository and the nested ones
(headscale, genscale, derpex). Git writes every file again for each worktree,
and headscale alone carries 362 MB of policy test data, so a new worktree
costs about 425 MB before anything is built.

This replaces each file that is byte-identical to the file at the same path
in a reference checkout with an APFS clone of it. The file keeps its content,
mode and modification time, and git still reads the checkout as unmodified,
but the blocks are stored once. Editing either copy later changes only that
copy.

Run it only on a worktree that nothing else is using. A file is replaced by
renaming a clone over it. A process that has the old file open for writing,
or that saves the file in the instant before the rename, loses what it
wrote, and nothing here can see that happen. T3 Code runs it as the project
script "Worktree setup" with `async` off, which holds the session back until
it has finished, so a new worktree is the script's alone. Run by hand, it is
for worktrees no session is using:

    tools/share-worktree-files.py ~/.t3/worktrees/6net/t3-*

The reference checkouts are the main checkout, then the three newest other
worktrees in the same directory, then the worktrees named earlier in the same
run. The neighbours matter because the main checkout's nested repositories
are often on other commits than a new worktree's.

What is left alone: a file that matches no reference; anything that is not a
regular file; a file with more than one link; a file, or a reference, with
file flags, an access control list, or an extended attribute other than
macOS's own com.apple.provenance; everything under .git, _build, deps,
node_modules and target. A replaced file takes the reference's creation time
and its com.apple.provenance value. Clones are staged in a private directory
outside the checkout and compared there before they are moved in. Running it
again only touches files that are not shared yet. It does nothing on a
system other than macOS.

Checks: tools/share-worktree-files-test.sh

Usage: share-worktree-files.py [--main DIR] WORKTREE...
  --main DIR  the main checkout (default: $T3CODE_PROJECT_ROOT, or found
              from the first worktree's git directory)
"""
import collections
import ctypes
import errno
import fcntl
import os
import resource
import signal
import stat
import struct
import subprocess
import sys
import tempfile

SKIP_NAMES = {".git", "_build", "deps", "node_modules", "target"}
ALLOWED_XATTRS = {b"com.apple.provenance"}
OPEN_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
F_LOG2PHYS = 49  # <sys/fcntl.h>
ACL_TYPE_EXTENDED = 0x100  # <sys/acl.h>
CHUNK = 1 << 20

libc = None


def load_libc():
    global libc
    libc = ctypes.CDLL("libc.dylib", use_errno=True)
    libc.fclonefileat.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32]
    libc.fclonefileat.restype = ctypes.c_int
    libc.flistxattr.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_int]
    libc.flistxattr.restype = ctypes.c_ssize_t
    libc.acl_get_fd_np.argtypes = [ctypes.c_int, ctypes.c_int]
    libc.acl_get_fd_np.restype = ctypes.c_void_p
    libc.acl_free.argtypes = [ctypes.c_void_p]
    libc.fchflags.argtypes = [ctypes.c_int, ctypes.c_uint]


def device_offset(fd):
    """Where the file's first block is on the device. Clones have it in common."""
    # struct log2phys { uint32_t flags; off_t contigbytes; off_t devoffset; }, packed
    return struct.unpack("=Iqq", fcntl.fcntl(fd, F_LOG2PHYS, bytes(20)))[2]


def has_other_metadata(fd, info):
    """True for a file whose flags, attributes or access list a clone would not carry over."""
    if info.st_flags != 0:
        return True
    size = libc.flistxattr(fd, None, 0, 0)
    if size < 0:
        return True
    if size > 0:
        buffer = ctypes.create_string_buffer(size)
        size = libc.flistxattr(fd, buffer, size, 0)
        if size < 0:
            return True
        names = {name for name in buffer.raw[:size].split(b"\0") if name}
        if not names <= ALLOWED_XATTRS:
            return True
    ctypes.set_errno(0)
    acl = libc.acl_get_fd_np(fd, ACL_TYPE_EXTENDED)
    if acl:
        libc.acl_free(acl)
        return True
    # No list is ENOENT. Any other answer means the list could not be read.
    return ctypes.get_errno() != errno.ENOENT


def same_bytes(fd_a, fd_b, size):
    offset = 0
    while offset < size:
        a = os.pread(fd_a, CHUNK, offset)
        b = os.pread(fd_b, CHUNK, offset)
        if a != b or not a:
            return False
        offset += len(a)
    return os.fstat(fd_a).st_size == size and os.fstat(fd_b).st_size == size


def identity(info):
    """What must not have changed about a file between reading it and replacing it."""
    return (
        info.st_dev, info.st_ino, info.st_mode, info.st_nlink, info.st_uid, info.st_gid,
        info.st_size, info.st_mtime_ns, info.st_ctime_ns, info.st_flags,
    )


def open_regular(path, dir_fd=None):
    """An open descriptor and its stat for a regular file, or (None, None)."""
    try:
        before = os.lstat(path, dir_fd=dir_fd)
        if not stat.S_ISREG(before.st_mode):
            return None, None
        fd = os.open(path, OPEN_FLAGS, dir_fd=dir_fd)
    except OSError:
        return None, None
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or (info.st_dev, info.st_ino) != (before.st_dev, before.st_ino):
        os.close(fd)
        return None, None
    return fd, info


def main_checkout(worktree):
    common = subprocess.run(
        ["git", "-C", worktree, "rev-parse", "--path-format=absolute", "--git-common-dir"],
        check=True, capture_output=True, text=True,
    ).stdout.strip()
    return os.path.dirname(common)


def neighbours(worktree, main_dir, limit=3):
    """The newest other worktrees in the same directory."""
    parent = os.path.dirname(worktree)
    found = []
    for name in os.listdir(parent):
        path = os.path.join(parent, name)
        try:
            if os.path.samefile(path, worktree) or os.path.samefile(path, main_dir):
                continue
            if os.path.lexists(os.path.join(path, ".git")):
                found.append((os.stat(path).st_birthtime, path))
        except OSError:
            continue
    return [path for _, path in sorted(found, reverse=True)[:limit]]


class Sharer:
    def __init__(self, staging, stopped):
        self.staging = staging
        self.staging_fd = os.open(staging, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        self.staged = 0
        self.stopped = stopped  # the signals that asked the run to end
        self.counts = collections.Counter()
        self.saved = 0

    def close(self):
        """Remove what is still staged, and the directory if it is still the one made."""
        try:
            for name in os.listdir(self.staging_fd):
                try:
                    self.discard(name)
                except OSError:
                    pass
            if os.path.samestat(os.fstat(self.staging_fd), os.lstat(self.staging)):
                os.rmdir(self.staging)
        except OSError:
            print("share-worktree-files: could not remove %s" % self.staging, file=sys.stderr)
        finally:
            os.close(self.staging_fd)

    def worktree(self, worktree, references):
        """Share what can be shared in one worktree. Returns (files, bytes) shared."""
        count = size = 0
        for directory, subdirs, names, dir_fd in os.fwalk(worktree):
            subdirs[:] = [d for d in subdirs if d.casefold() not in SKIP_NAMES]
            rel_dir = os.path.relpath(directory, worktree)
            for name in names:
                if self.stopped:
                    return count, size
                if name.casefold() in SKIP_NAMES:
                    continue
                result, file_size = self.file(dir_fd, name, os.path.normpath(os.path.join(rel_dir, name)), references)
                self.counts[result] += 1
                if result == "shared":
                    count += 1
                    size += file_size
        self.saved += size
        return count, size

    def file(self, dir_fd, name, rel, references):
        fd, before = open_regular(name, dir_fd=dir_fd)
        if fd is None:
            return "skipped", 0
        try:
            if before.st_nlink != 1 or before.st_size == 0 or has_other_metadata(fd, before):
                return "skipped", 0
            offset = device_offset(fd)
            for reference in references:
                result = self.from_reference(os.path.join(reference, rel), dir_fd, name, fd, before, offset)
                if result != "differs":
                    return result, before.st_size
            return "own", 0
        except OSError:
            return "skipped", 0
        finally:
            os.close(fd)

    def discard(self, staged_name):
        """Remove a staged clone, one that took an immutable flag from its original too."""
        try:
            os.unlink(staged_name, dir_fd=self.staging_fd)
        except PermissionError:
            fd = os.open(staged_name, OPEN_FLAGS, dir_fd=self.staging_fd)
            try:
                libc.fchflags(fd, 0)
            finally:
                os.close(fd)
            os.unlink(staged_name, dir_fd=self.staging_fd)

    def from_reference(self, original, dir_fd, name, fd, before, offset):
        """Replace the file with a clone of `original` if the two are identical."""
        source, there = open_regular(original)
        if source is None:
            return "differs"
        staged_name = None
        clone = None
        try:
            if (
                there.st_size != before.st_size or there.st_dev != before.st_dev
                or (there.st_uid, there.st_gid) != (before.st_uid, before.st_gid)
                or has_other_metadata(source, there)
            ):
                return "differs"
            if device_offset(source) == offset:
                return "already"
            self.staged += 1
            candidate = "%d" % self.staged
            if libc.fclonefileat(source, self.staging_fd, candidate.encode(), 0) != 0:
                return "differs"
            staged_name = candidate
            clone = os.open(staged_name, OPEN_FLAGS, dir_fd=self.staging_fd)
            # Everything is checked on the clone, which nothing else can reach.
            # `original` may have changed since it was looked at above.
            cloned = os.fstat(clone)
            if (
                not stat.S_ISREG(cloned.st_mode) or cloned.st_size != before.st_size
                or (cloned.st_uid, cloned.st_gid) != (before.st_uid, before.st_gid)
                or has_other_metadata(clone, cloned)
                or not same_bytes(clone, fd, before.st_size)
            ):
                return "differs"
            os.fchmod(clone, stat.S_IMODE(before.st_mode))
            os.utime(clone, ns=(before.st_atime_ns, before.st_mtime_ns))
            try:
                now = os.lstat(name, dir_fd=dir_fd)
            except FileNotFoundError:
                return "raced"
            if identity(now) != identity(before) or identity(os.fstat(fd)) != identity(before):
                return "raced"
            staged = os.lstat(staged_name, dir_fd=self.staging_fd)
            if (staged.st_dev, staged.st_ino) != (cloned.st_dev, cloned.st_ino):
                return "differs"  # not the clone that was checked
            os.rename(staged_name, name, src_dir_fd=self.staging_fd, dst_dir_fd=dir_fd)
            staged_name = None
            return "shared"
        finally:
            if clone is not None:
                os.close(clone)
            os.close(source)
            if staged_name is not None:
                self.discard(staged_name)


def inside(path, checkout):
    """True if `path` is `checkout` or lies under it."""
    while True:
        try:
            if os.path.samefile(path, checkout):
                return True
        except OSError:
            pass
        parent = os.path.dirname(path)
        if parent == path:
            return False
        path = parent


def staging_directory(worktrees, main_dir):
    """A private directory on the worktrees' volume and outside every checkout, or None."""
    device = os.stat(worktrees[0]).st_dev
    places = [
        (os.path.realpath(tempfile.gettempdir()), "share-worktree-files-"),
        (os.path.dirname(worktrees[0]), ".share-worktree-files-"),
    ]
    for parent, prefix in places:
        if os.stat(parent).st_dev != device:
            continue
        if any(inside(parent, checkout) for checkout in worktrees + [main_dir]):
            continue
        return tempfile.mkdtemp(prefix=prefix, dir=parent)
    return None


def same_checkout(a, b):
    try:
        return os.path.samefile(a, b)
    except OSError:
        return False  # one of them has gone


def usage(message):
    print("share-worktree-files: %s\n\n%s" % (message, __doc__), file=sys.stderr)
    sys.exit(2)


def main(argv):
    args = argv[1:]
    main_dir = os.environ.get("T3CODE_PROJECT_ROOT")
    if args[:1] == ["--main"]:
        if len(args) < 2:
            usage("--main needs a directory")
        main_dir, args = args[1], args[2:]
    if not args or any(a.startswith("-") for a in args):
        usage("name the worktrees to share")
    missing = [a for a in args if not os.path.isdir(a)]
    if missing:
        usage("not a directory: %s" % ", ".join(missing))
    if sys.platform != "darwin":
        print("share-worktree-files: nothing to do on %s" % sys.platform)
        return
    load_libc()

    main_dir = os.path.realpath(main_dir or main_checkout(args[0]))
    if not os.path.isdir(main_dir):
        usage("the main checkout is not a directory: %s" % main_dir)
    worktrees = []
    for arg in args:
        path = os.path.realpath(arg)
        if not os.path.samefile(path, main_dir) and not any(os.path.samefile(path, w) for w in worktrees):
            worktrees.append(path)
    if not worktrees:
        return

    try:
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        wanted = 4096 if hard == resource.RLIM_INFINITY else min(hard, 4096)
        if soft < wanted:
            resource.setrlimit(resource.RLIMIT_NOFILE, (wanted, hard))
    except (ValueError, OSError):
        pass

    stopped = []

    def stop(signum, frame):
        # Finish the file in hand, then leave: nothing is half replaced.
        stopped.append(signum)

    for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(signum, stop)

    staging = staging_directory(worktrees, main_dir)
    if staging is None:
        print("share-worktree-files: no place on the worktree's volume to stage clones outside the checkouts", file=sys.stderr)
        sys.exit(1)
    sharer = Sharer(staging, stopped)
    failed = False
    try:
        for index, worktree in enumerate(worktrees):
            if stopped:
                break
            references = [main_dir]
            for other in neighbours(worktree, main_dir) + worktrees[:index]:
                if not any(same_checkout(other, r) for r in references):
                    references.append(other)
            try:
                count, size = sharer.worktree(worktree, references)
            except OSError as error:
                print("share-worktree-files: stopped part-way through %s: %s" % (worktree, error), file=sys.stderr)
                failed = True
                continue
            if count and len(worktrees) > 1:
                print("%s: shared %d files, %.0f MB" % (os.path.basename(worktree), count, size / 2**20), flush=True)
    finally:
        sharer.close()

    print(
        "share-worktree-files: shared %d files (%.0f MB), %d already sharing blocks, "
        "%d matching no reference, %d left alone, %d changed while running"
        % (
            sharer.counts["shared"], sharer.saved / 2**20, sharer.counts["already"],
            sharer.counts["own"], sharer.counts["skipped"], sharer.counts["raced"],
        )
    )
    if stopped:
        sys.exit(128 + stopped[0])
    if failed:
        sys.exit(1)


if __name__ == "__main__":
    main(sys.argv)
