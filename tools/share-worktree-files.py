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

The reference checkouts are the main checkout, then the three newest other
worktrees in the same directory, then the worktrees named earlier in the same
run. The neighbours matter because the main checkout's nested repositories
are often on other commits than a new worktree's.

A file that matches none of them is left alone. Files under .git and build
output are never touched. Running it again only touches files that are not
shared yet. It does nothing on a system other than macOS.

T3 Code runs it for each new worktree, as the project script "Worktree
setup". To run it by hand over worktrees that already exist:

    tools/share-worktree-files.py ~/.t3/worktrees/6net/t3-*

Leave out a worktree that a running session is using: a file that changes
while this runs is skipped, but the session's next `git status` has to read
every replaced file again.

Usage: share-worktree-files.py [--main DIR] WORKTREE...
  --main DIR  the main checkout (default: $T3CODE_PROJECT_ROOT, or found
              from the first worktree's git directory)
"""
import ctypes
import fcntl
import filecmp
import os
import stat
import struct
import subprocess
import sys

SKIP_DIRS = {".git", "_build", "deps", "node_modules", "target"}
TMP_PREFIX = ".share-tmp-"
F_LOG2PHYS = 49  # <sys/fcntl.h>


def device_offset(path):
    """Where the file's first block is on the device. Clones have it in common."""
    fd = os.open(path, os.O_RDONLY)
    try:
        return struct.unpack("=Iqq", fcntl.fcntl(fd, F_LOG2PHYS, bytes(20)))[2]
    finally:
        os.close(fd)


def main_checkout(worktree):
    common = subprocess.run(
        ["git", "-C", worktree, "rev-parse", "--path-format=absolute", "--git-common-dir"],
        check=True, capture_output=True, text=True,
    ).stdout.strip()
    return os.path.dirname(common)


def files_under(root):
    """Relative paths of the regular files a checkout holds."""
    for directory, subdirs, names in os.walk(root):
        subdirs[:] = [d for d in subdirs if d not in SKIP_DIRS]
        for name in names:
            path = os.path.join(directory, name)
            if name == ".git" or name.startswith(TMP_PREFIX) or os.path.islink(path):
                continue
            yield os.path.relpath(path, root)


def neighbours(worktree, exclude, limit=3):
    """The newest other worktrees in the same directory."""
    parent = os.path.dirname(worktree)
    found = []
    for name in os.listdir(parent):
        path = os.path.join(parent, name)
        if path not in exclude and os.path.exists(os.path.join(path, ".git")):
            found.append((os.stat(path).st_birthtime, path))
    return [path for _, path in sorted(found, reverse=True)[:limit]]


def share(original, path, before):
    """Put a clone of `original` in place of `path` if the two are identical.

    Returns "shared", "differs", or "raced" when `path` changed meanwhile.
    The clone is compared, not `original`, which may be changing too.
    """
    tmp = os.path.join(os.path.dirname(path), "%s%d-%s" % (TMP_PREFIX, os.getpid(), os.path.basename(path)))
    try:
        if clonefile(original.encode(), tmp.encode(), 0) != 0:
            raise OSError(ctypes.get_errno(), "clonefile failed", path)
        if not filecmp.cmp(tmp, path, shallow=False):
            return "differs"
        os.chmod(tmp, before.st_mode & 0o7777)
        os.utime(tmp, ns=(before.st_atime_ns, before.st_mtime_ns))
        now = os.lstat(path)
        if (now.st_ino, now.st_size, now.st_mtime_ns) != (before.st_ino, before.st_size, before.st_mtime_ns):
            return "raced"
        os.rename(tmp, path)
        return "shared"
    finally:
        if os.path.lexists(tmp):
            os.unlink(tmp)


def main(argv):
    args = argv[1:]
    main_dir = os.environ.get("T3CODE_PROJECT_ROOT")
    if args[:1] == ["--main"]:
        main_dir, args = args[1], args[2:]
    if not args or args[0].startswith("-"):
        sys.exit(__doc__)
    if sys.platform != "darwin":
        print("share-worktree-files: nothing to do on %s" % sys.platform)
        return
    main_dir = os.path.realpath(main_dir or main_checkout(args[0]))

    worktrees = [os.path.realpath(w) for w in args]
    worktrees = [w for w in worktrees if w != main_dir and os.path.isdir(w)]
    shared = already = own = raced = 0
    saved = 0
    for index, worktree in enumerate(worktrees):
        references = [main_dir] + neighbours(worktree, set(worktrees) | {main_dir}) + worktrees[:index]
        count = size = 0
        for rel in files_under(worktree):
            path = os.path.join(worktree, rel)
            try:
                before = os.lstat(path)
                if not stat.S_ISREG(before.st_mode) or before.st_nlink != 1 or before.st_size == 0:
                    continue
                offset = device_offset(path)
                result = "differs"
                for reference in references:
                    original = os.path.join(reference, rel)
                    try:
                        there = os.lstat(original)
                        if not stat.S_ISREG(there.st_mode) or there.st_size != before.st_size:
                            continue
                        if device_offset(original) == offset:
                            result = "already"
                        else:
                            result = share(original, path, before)
                    except OSError:
                        continue  # the reference lacks the file, or lost it just now
                    if result != "differs":
                        break
                if result == "shared":
                    count += 1
                    size += before.st_size
                elif result == "already":
                    already += 1
                elif result == "raced":
                    raced += 1
                else:
                    own += 1
            except FileNotFoundError:
                raced += 1  # deleted while this ran
            except OSError:
                own += 1  # a file this account may not read
        shared += count
        saved += size
        if count and len(worktrees) > 1:
            print("%s: shared %d files, %.0f MB" % (os.path.basename(worktree), count, size / 2**20), flush=True)

    print(
        "share-worktree-files: shared %d files (%.0f MB), %d already shared, "
        "%d with content of their own, %d changed while running"
        % (shared, saved / 2**20, already, own, raced)
    )


if sys.platform == "darwin":
    clonefile = ctypes.CDLL("libc.dylib", use_errno=True).clonefile
    clonefile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int]

if __name__ == "__main__":
    main(sys.argv)
