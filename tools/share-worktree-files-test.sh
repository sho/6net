#!/bin/bash
# Checks share-worktree-files.py in a scratch directory under $TMPDIR, which it
# removes when it ends, however it ends. macOS and APFS only. Takes about a
# minute. Exits 1 if a check fails.
#
# Usage: tools/share-worktree-files-test.sh [PYTHON]
set -u
SCRIPT="$(cd "$(dirname "$0")" && pwd)/share-worktree-files.py"
PY=${1:-python3}
T=$(mktemp -d "${TMPDIR:-/tmp}/share-test.XXXXXX") || exit 1
case "$T" in */share-test.*) ;; *) echo "unexpected scratch directory: $T" >&2; exit 1 ;; esac
toggler=
cleanup() {
  [ -n "$toggler" ] && kill "$toggler" 2>/dev/null
  chflags -R nouchg,nohidden "${T:?}" 2>/dev/null
  rm -rf "${T:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# The script stages its clones under $TMPDIR. Giving it one of its own keeps
# these checks apart from any other run on the machine.
export TMPDIR="$T/tmp"
AUX="$T/aux"
fail=0

ok() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
rnd() { head -c "$1" /dev/urandom; }
# A fresh main checkout and worktrees a, b and gap beside each other.
mk() {
  rm -rf "${T:?}/main" "${T:?}/wts" "${T:?}/other" "${T:?}/tmp" "${T:?}/aux"
  mkdir -p "$T/main/sub" "$T/wts/a/sub" "$T/wts/b/sub" "$T/wts/gap" "$T/tmp" "$T/aux"
  : > "$T/wts/a/.git"; : > "$T/wts/b/.git"; : > "$T/wts/gap/.git"
}
run() { "$PY" "$SCRIPT" --main "$T/main" "$@"; }
sha() { (cd "$1" && find . -type f -perm +400 -exec shasum {} + | sort -k2); }
names() { (cd "$1" && find . | sort); }
ino() { stat -f %i "$1"; }
off() { "$PY" -c '
import fcntl, os, struct, sys
fd = os.open(sys.argv[1], os.O_RDONLY)
print(struct.unpack("=Iqq", fcntl.fcntl(fd, 49, bytes(20)))[2])' "$1"; }
shares() { [ "$(off "$1")" = "$(off "$2")" ]; }
staged() { ls -d "$TMPDIR"/share-worktree-files-* "$T"/wts/.share-* 2>/dev/null | wc -l | tr -d ' '; }
shared_count() { echo "$1" | sed 's/.*shared \([0-9]*\) files.*/\1/'; }

# Identical files are shared; content, mode and times are kept; other kinds of file are left.
mk
rnd 200000 > "$T/main/same.bin"; cp -X "$T/main/same.bin" "$T/wts/a/same.bin"; cp -X "$T/main/same.bin" "$T/wts/b/same.bin"
rnd 5000 > "$T/wts/a/sub/only-in-worktrees"; cp -X "$T/wts/a/sub/only-in-worktrees" "$T/wts/b/sub/only-in-worktrees"
rnd 5000 > "$T/main/differs-same-size"; rnd 5000 > "$T/wts/a/differs-same-size"
cp -X "$T/main/same.bin" "$T/main/exec.sh"; cp -X "$T/main/same.bin" "$T/wts/a/exec.sh"; chmod 755 "$T/wts/a/exec.sh"
"$PY" -c 'import os, sys; os.utime(sys.argv[1], ns=(1700000000123456789, 1700000000123456789))' "$T/wts/a/exec.sh"
rnd 3200000 > "$T/main/large"; cp -X "$T/main/large" "$T/wts/a/large"
cp -X "$T/main/large" "$T/main/large-tail"; { head -c 3199999 "$T/main/large"; printf 'X'; } > "$T/wts/a/large-tail"
mkfifo "$T/wts/a/pipe"; mkdir "$T/main/dir-here-file-there"; rnd 64 > "$T/wts/a/dir-here-file-there"
rnd 300 > "$T/main/secret"; cp -X "$T/main/secret" "$T/wts/a/secret"; chmod 000 "$T/wts/a/secret"
ln -s same.bin "$T/wts/a/link"; : > "$T/wts/a/empty"; : > "$T/main/empty"
rnd 900 > "$T/main/hard"; cp -X "$T/main/hard" "$T/wts/a/hard"; ln "$T/wts/a/hard" "$T/wts/a/hard2"
rnd 900 > "$T/main/target"; cp -X "$T/main/target" "$T/wts/a/target"; reserved=$(ino "$T/wts/a/target")
tail_ino=$(ino "$T/wts/a/large-tail"); dir_time=$(stat -f %Fm "$T/wts/a")
sha "$T/wts" > "$AUX/before"; names "$T/wts" > "$AUX/names-before"
out=$(run "$T/wts/a" "$T/wts/b" | tail -1); echo "     $out"
sha "$T/wts" > "$AUX/after"; names "$T/wts" > "$AUX/names-after"
ok "content identical" 'cmp -s "$AUX/before" "$AUX/after"'
ok "no file added or removed in the worktrees" 'cmp -s "$AUX/names-before" "$AUX/names-after"'
ok "same.bin shares blocks with main" 'shares "$T/wts/a/same.bin" "$T/main/same.bin"'
ok "a file of several chunks is shared" 'shares "$T/wts/a/large" "$T/main/large"'
ok "a file that differs in its last byte is left" '[ "$(ino "$T/wts/a/large-tail")" = "$tail_ino" ]'
ok "b shares the worktree-only file with a" 'shares "$T/wts/b/sub/only-in-worktrees" "$T/wts/a/sub/only-in-worktrees"'
ok "mode kept" '[ "$(stat -f %Lp "$T/wts/a/exec.sh")" = 755 ]'
ok "modification time kept to the nanosecond" '[ "$("$PY" -c "import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)" "$T/wts/a/exec.sh")" = 1700000000123456789 ]'
ok "directory's modification time kept" '[ "$(stat -f %Fm "$T/wts/a")" = "$dir_time" ]'
ok "pipe, link, unreadable, hard link left" '[ -p "$T/wts/a/pipe" ] && [ -L "$T/wts/a/link" ] && [ "$(stat -f %Lp "$T/wts/a/secret")" = 0 ] && [ "$(stat -f %l "$T/wts/a/hard")" = 2 ]'
ok "a file with a reserved name left" '[ "$(ino "$T/wts/a/target")" = "$reserved" ]'
ok "nothing left staged" '[ "$(staged)" = 0 ]'
out2=$(run "$T/wts/a" "$T/wts/b" | tail -1); ok "second run shares nothing" '[ "$(shared_count "$out2")" = 0 ]'
chmod 600 "$T/wts/a/secret"

# A file that starts with a hole has no first block to compare, and is still shared.
mk; for d in main wts/a; do "$PY" -c '
import sys
with open(sys.argv[1], "wb") as f:
    f.seek(64 << 20); f.write(b"end")' "$T/$d/sparse"; done
i=$(ino "$T/wts/a/sparse"); run "$T/wts/a" > /dev/null
ok "a file that starts with a hole is shared" '[ "$(ino "$T/wts/a/sparse")" != "$i" ] && cmp -s "$T/main/sparse" "$T/wts/a/sparse"'

# In a git repository, git sees nothing changed afterwards, without being let write the index.
mk; rm "$T/wts/a/.git"; g() { git -C "$T/wts/a" -c user.name=t -c user.email=t@localhost -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"; }
g init -q; for i in 1 2 3 4 5; do rnd 20000 > "$T/wts/a/f$i"; cp -X "$T/wts/a/f$i" "$T/main/f$i"; done; g add -A; g commit -qm base
run "$T/wts/a" > /dev/null
ok "files in the repository are shared" 'shares "$T/wts/a/f1" "$T/main/f1"'
ok "git status clean without writing the index" '[ -z "$(g --no-optional-locks status --porcelain)" ]'
ok "git diff-files finds nothing to read again" 'g diff-files --quiet'

# An extended attribute, an ACL or a file flag on either side keeps a file out.
mk; for n in xa acl flag refxa refflag; do rnd 5000 > "$T/main/$n"; cp -X "$T/main/$n" "$T/wts/a/$n"; done
xattr -w user.note mine "$T/wts/a/xa"; chmod +a "everyone deny execute" "$T/wts/a/acl"; chflags hidden "$T/wts/a/flag"
xattr -w user.note theirs "$T/main/refxa"; chflags nodump "$T/main/refflag"
run "$T/wts/a" > /dev/null
ok "attribute kept, file not shared" '[ "$(xattr -p user.note "$T/wts/a/xa")" = mine ] && ! shares "$T/wts/a/xa" "$T/main/xa"'
ok "ACL kept" 'ls -le "$T/wts/a/acl" | grep -q "deny execute"'
ok "flag kept" '[ "$(stat -f %Sf "$T/wts/a/flag")" = hidden ]'
ok "reference attribute not taken" '! xattr "$T/wts/a/refxa" | grep -q user.note'
ok "reference flag not taken" '[ "$(stat -f %Sf "$T/wts/a/refflag")" = - ]'
chflags nohidden "$T/wts/a/flag"; chflags dump "$T/main/refflag"

# A staging place that gives new files an access list passes none on.
mk; rnd 5000 > "$T/main/f"; cp -X "$T/main/f" "$T/wts/a/f"; i=$(ino "$T/wts/a/f")
chmod +a "everyone allow read,file_inherit,directory_inherit" "$T/tmp"
run "$T/wts/a" > /dev/null
ok "no inherited ACL on the file" '[ "$(ino "$T/wts/a/f")" = "$i" ] && ! ls -le "$T/wts/a/f" | grep -q "everyone"'
chmod -N "$T/tmp"

# A reference, or a staging place, of another group: the file is shared and keeps its group.
other_group=$(id -G | tr ' ' '\n' | grep -v -x "$(stat -f %g "$T")" | head -1)
if [ -n "$other_group" ]; then
  mk; rnd 5000 > "$T/main/f"; cp -X "$T/main/f" "$T/wts/a/f"; own=$(stat -f %g "$T/wts/a/f"); chgrp "$other_group" "$T/main/f"
  run "$T/wts/a" > /dev/null
  ok "shared with a reference of another group, group kept" 'shares "$T/wts/a/f" "$T/main/f" && [ "$(stat -f %g "$T/wts/a/f")" = "$own" ]'
  mk; rnd 5000 > "$T/main/f"; cp -X "$T/main/f" "$T/wts/a/f"; chgrp "$other_group" "$T/tmp"
  run "$T/wts/a" > /dev/null
  ok "shared when staged under another group, group kept" 'shares "$T/wts/a/f" "$T/main/f" && [ "$(stat -f %g "$T/wts/a/f")" = "$own" ]'
else
  echo "skip another group: this account is in one group only"
fi

# An access list that cannot be read is not taken for no access list. While it is
# in place the file cannot be looked at, so the inode is compared once it is off.
mk; rnd 5000 > "$T/main/f"; cp -X "$T/main/f" "$T/wts/a/f"; i=$(ino "$T/wts/a/f"); chmod +a "everyone deny readsecurity" "$T/wts/a/f"
run "$T/wts/a" > /dev/null; chmod -N "$T/wts/a/f"
ok "file with an unreadable ACL left alone" '[ "$(ino "$T/wts/a/f")" = "$i" ]'

# Reserved names are matched whatever their case, and the main checkout is never a worktree.
mk; rm "$T/wts/a/.git"; for d in .GIT Target DEPS _BUILD Node_Modules; do mkdir -p "$T/main/$d" "$T/wts/a/$d"; rnd 5000 > "$T/main/$d/f"; cp -X "$T/main/$d/f" "$T/wts/a/$d/f"; done
before=$(for d in .GIT Target DEPS _BUILD Node_Modules; do ino "$T/wts/a/$d/f"; done); run "$T/wts/a" > /dev/null
after=$(for d in .GIT Target DEPS _BUILD Node_Modules; do ino "$T/wts/a/$d/f"; done); ok "reserved names skipped in any case" '[ "$before" = "$after" ]'
mk; rnd 5000 > "$T/main/f"; out=$("$PY" "$SCRIPT" --main "$T/main" "$T/MAIN" 2>&1)
ok "main checkout under another case is not taken for a worktree" '[ -z "$out" ]'

# Arguments.
mk; "$PY" "$SCRIPT" --main > /dev/null 2>&1; ok "bare --main is a usage error" '[ $? = 2 ]'
"$PY" "$SCRIPT" --main "$T/main" "$T/nope" > /dev/null 2>&1; ok "missing worktree is a usage error" '[ $? = 2 ]'

# References: a neighbour, and a worktree named earlier that is not a neighbour.
mk; rnd 5000 > "$T/wts/a/f"; cp -X "$T/wts/a/f" "$T/wts/b/f"; run "$T/wts/b" > /dev/null
ok "a neighbour is a reference" 'shares "$T/wts/a/f" "$T/wts/b/f"'
mk; mkdir -p "$T/other/c"; : > "$T/other/c/.git"; rnd 5000 > "$T/wts/a/f"; cp -X "$T/wts/a/f" "$T/other/c/f"; run "$T/wts/a" "$T/other/c" > /dev/null
ok "a worktree named earlier is a reference" 'shares "$T/wts/a/f" "$T/other/c/f"'

# A reference that gains and loses an attribute while the script runs never passes it on.
mk; for i in $(seq 1 30); do rnd 20000 > "$T/main/r$i"; done
"$PY" -c '
import ctypes, sys
libc = ctypes.CDLL("libc.dylib")
files = [f.encode() for f in sys.argv[1:]]
while True:
    for f in files: libc.setxattr(f, b"user.note", b"x", 1, 0, 0)
    for f in files: libc.removexattr(f, b"user.note", 0)
' "$T"/main/r* & toggler=$!
taken=0; sharedn=0
for round in $(seq 1 60); do
  cp -X "$T"/main/r* "$T/wts/a/"; out=$(run "$T/wts/a" | tail -1); sharedn=$((sharedn + $(shared_count "$out")))
  taken=$((taken + $(xattr "$T"/wts/a/r* | grep -c user.note))); rm "$T"/wts/a/r*
done
kill $toggler; wait $toggler 2>/dev/null; toggler=
ok "attribute never taken from a changing reference ($taken in $sharedn files shared)" '[ $taken = 0 ] && [ $sharedn -gt 100 ]'

# The same with an immutable flag, which would also make the staged clone hard to remove.
mk; for i in $(seq 1 30); do rnd 20000 > "$T/main/r$i"; done
"$PY" -c '
import os, stat, sys
while True:
    for f in sys.argv[1:]: os.chflags(f, stat.UF_IMMUTABLE)
    for f in sys.argv[1:]: os.chflags(f, 0)
' "$T"/main/r* & toggler=$!
taken=0; sharedn=0
for round in $(seq 1 60); do
  cp -X "$T"/main/r* "$T/wts/a/"; chflags nouchg "$T"/wts/a/r*; out=$(run "$T/wts/a" | tail -1); sharedn=$((sharedn + $(shared_count "$out")))
  taken=$((taken + $(stat -f %f "$T"/wts/a/r* | grep -c -v '^0$'))); chflags nouchg "$T"/wts/a/r*; rm "$T"/wts/a/r*
done
kill $toggler; wait $toggler 2>/dev/null; toggler=; chflags nouchg "$T"/main/r*
ok "flag never taken from a changing reference ($taken in $sharedn files shared)" '[ $taken = 0 ] && [ $sharedn -gt 100 ]'
ok "nothing left staged after those" '[ "$(staged)" = 0 ]'

# With $TMPDIR inside the worktree, clones are staged beside the worktree instead.
mk; rnd 5000 > "$T/main/f"; cp -X "$T/main/f" "$T/wts/a/f"; mkdir "$T/wts/a/tmp"
TMPDIR="$T/wts/a/tmp" run "$T/wts/a" > /dev/null
ok "shared with TMPDIR inside the worktree" 'shares "$T/wts/a/f" "$T/main/f"'
ok "nothing left in or beside the worktree" '[ -z "$(ls -A "$T/wts/a/tmp")" ] && [ "$(staged)" = 0 ]'

# Few descriptors and deep directories: no crash, nothing harmed.
mk; d="$T/wts/a"; m="$T/main"; for i in $(seq 1 48); do d="$d/d"; m="$m/d"; done; mkdir -p "$d" "$m"; rnd 5000 > "$m/f"; cp -X "$m/f" "$d/f"; rnd 5000 > "$T/main/top"; cp -X "$T/main/top" "$T/wts/a/top"
( ulimit -n 32; run "$T/wts/a" > "$AUX/few" 2>&1 ); code=$?
ok "few descriptors (exit $code)" '[ $code -le 1 ] && cmp -s "$m/f" "$d/f" && cmp -s "$T/main/top" "$T/wts/a/top" && ! grep -q Traceback "$AUX/few"'

# SIGTERM part-way ends the run with nothing staged and nothing half replaced.
mk; rnd 300000 > "$T/main/big1"; for i in $(seq 2 4000); do cp -X "$T/main/big1" "$T/main/big$i"; done; cp -X "$T"/main/big* "$T/wts/a/"
"$PY" "$SCRIPT" --main "$T/main" "$T/wts/a" > "$AUX/term" & pid=$!; sleep 0.5; kill -TERM $pid; wait $pid; code=$?
ok "ended by SIGTERM part-way (exit $code, $(grep -o 'shared [0-9]* files ([0-9]* MB)' "$AUX/term"))" '[ $code = 143 ] && ! grep -q "shared 4000 files" "$AUX/term" && ! grep -q "shared [1-9][0-9]* files (0 MB)" "$AUX/term"'
ok "nothing left staged after SIGTERM" '[ "$(staged)" = 0 ]'
ok "worktree intact after SIGTERM" '( for i in $(seq 1 4000); do cmp -s "$T/main/big1" "$T/wts/a/big$i" || exit 1; done )'

exit $fail
