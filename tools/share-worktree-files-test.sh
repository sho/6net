#!/bin/bash
# Checks share-worktree-files.py in a scratch directory under $TMPDIR, which it
# removes. macOS and APFS only. Exits 1 if a check fails.
#
# Usage: tools/share-worktree-files-test.sh [PYTHON]
SCRIPT="$(cd "$(dirname "$0")" && pwd)/share-worktree-files.py"; PY=${1:-python3}; T=$(mktemp -d "${TMPDIR:-/tmp}/share-edge.XXXXXX"); fail=0
ok() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
rnd() { head -c "$1" /dev/urandom; }
mk() { rm -rf "$T"/*; mkdir -p "$T/main/sub" "$T/wts/a/sub" "$T/wts/b/sub" "$T/wts/gap"; : > "$T/wts/a/.git"; : > "$T/wts/b/.git"; : > "$T/wts/gap/.git"; }
run() { "$PY" "$SCRIPT" --main "$T/main" "$@"; }
sha() { (cd "$1" && find . -type f -perm +400 -exec shasum {} + | sort -k2); }
off() { "$PY" -c "
import fcntl,struct,os,sys
fd=os.open(sys.argv[1],os.O_RDONLY); print(struct.unpack('=Iqq',fcntl.fcntl(fd,49,bytes(20)))[2])" "$1"; }

# Identical files are shared; content, mode and mtime are kept; other kinds of file are left.
mk; rnd 200000 > "$T/main/same.bin"; cp "$T/main/same.bin" "$T/wts/a/same.bin"; cp "$T/main/same.bin" "$T/wts/b/same.bin"
rnd 5000 > "$T/wts/a/sub/only-in-worktrees"; cp "$T/wts/a/sub/only-in-worktrees" "$T/wts/b/sub/only-in-worktrees"
rnd 5000 > "$T/main/differs-same-size"; rnd 5000 > "$T/wts/a/differs-same-size"
cp "$T/main/same.bin" "$T/main/exec.sh"; cp "$T/main/same.bin" "$T/wts/a/exec.sh"; chmod 755 "$T/wts/a/exec.sh"; touch -t 202601010101 "$T/wts/a/exec.sh"
mkfifo "$T/wts/a/pipe"; mkdir "$T/main/dir-here-file-there"; rnd 64 > "$T/wts/a/dir-here-file-there"
rnd 300 > "$T/main/secret"; cp "$T/main/secret" "$T/wts/a/secret"; chmod 000 "$T/wts/a/secret"
ln -s same.bin "$T/wts/a/link"; : > "$T/wts/a/empty"; : > "$T/main/empty"
rnd 900 > "$T/main/hard"; cp "$T/main/hard" "$T/wts/a/hard"; ln "$T/wts/a/hard" "$T/wts/a/hard2"
sha "$T/wts" > "$T/../before.$$"; out=$(run "$T/wts/a" "$T/wts/b"); echo "     $out" | tail -1
sha "$T/wts" > "$T/../after.$$"; ok "content identical" 'cmp -s "$T/../before.$$" "$T/../after.$$"'
ok "same.bin shares blocks with main" '[ "$(off "$T/wts/a/same.bin")" = "$(off "$T/main/same.bin")" ]'
ok "b shares the worktree-only file with a" '[ "$(off "$T/wts/b/sub/only-in-worktrees")" = "$(off "$T/wts/a/sub/only-in-worktrees")" ]'
ok "mode kept" '[ "$(stat -f %Lp "$T/wts/a/exec.sh")" = 755 ]'
ok "mtime kept" '[ "$(stat -f %Sm -t %Y%m%d%H%M "$T/wts/a/exec.sh")" = 202601010101 ]'
ok "pipe, link, unreadable, hard link left" '[ -p "$T/wts/a/pipe" ] && [ -L "$T/wts/a/link" ] && [ "$(stat -f %Lp "$T/wts/a/secret")" = 0 ] && [ "$(stat -f %l "$T/wts/a/hard")" = 2 ]'
ok "nothing staged in the checkouts" '[ -z "$(find "$T" -name ".share-*")" ]'
out2=$(run "$T/wts/a" "$T/wts/b" | tail -1); ok "second run shares nothing" 'case "$out2" in *"shared 0 files"*) true;; *) false;; esac'
chmod 600 "$T/wts/a/secret"

# A worktree named twice, and the reference edited between the passes with its size and mtime kept.
mk; printf 'orig' > "$T/main/f"; cp -p "$T/main/f" "$T/wts/a/f"; for i in $(seq 1 300); do rnd 4096 > "$T/wts/gap/g$i"; done
( sleep 0.05; m=$(stat -f %m "$T/main/f"); printf 'edit' > "$T/main/f"; touch -t "$(date -r "$m" +%Y%m%d%H%M.%S)" "$T/main/f" ) &
run "$T/wts/a" "$T/wts/gap" "$T/wts/a" > /dev/null; wait
ok "edited reference never installed" '[ "$(cat "$T/wts/a/f")" = orig ]'

# Files with the names the script stages clones under are not its own to delete.
mk; rnd 5000 > "$T/main/f"; cp "$T/main/f" "$T/wts/a/f"; echo keep > "$T/wts/a/.share-tmp-$$-f"; echo keep > "$T/wts/a/1"
run "$T/wts/a" > /dev/null; ok "look-alike temporaries kept" '[ "$(cat "$T/wts/a/.share-tmp-$$-f")" = keep ] && [ "$(cat "$T/wts/a/1")" = keep ]'

# An extended attribute, an ACL or a file flag on either side keeps a file out.
mk; for n in xa acl flag refxa refflag; do rnd 5000 > "$T/main/$n"; cp "$T/main/$n" "$T/wts/a/$n"; done
xattr -w user.note mine "$T/wts/a/xa"; chmod +a "everyone deny execute" "$T/wts/a/acl"; chflags hidden "$T/wts/a/flag"
xattr -w user.note theirs "$T/main/refxa"; chflags nodump "$T/main/refflag"
run "$T/wts/a" > /dev/null
ok "attribute kept, file not shared" '[ "$(xattr -p user.note "$T/wts/a/xa")" = mine ] && [ "$(off "$T/wts/a/xa")" != "$(off "$T/main/xa")" ]'
ok "ACL kept" 'ls -le "$T/wts/a/acl" | grep -q "deny execute"'
ok "flag kept" '[ "$(stat -f %Sf "$T/wts/a/flag")" = hidden ]'
ok "reference attribute not imported" '! xattr "$T/wts/a/refxa" | grep -q user.note'
ok "reference flag not imported" '[ "$(stat -f %Sf "$T/wts/a/refflag")" = - ]'
chflags nohidden "$T/wts/a/flag"; chflags dump "$T/main/refflag"

# Reserved names are matched whatever their case, and so is the main checkout.
mk; rm "$T/wts/a/.git"; for d in .GIT Target DEPS _BUILD Node_Modules; do mkdir -p "$T/main/$d" "$T/wts/a/$d"; rnd 5000 > "$T/main/$d/f"; cp "$T/main/$d/f" "$T/wts/a/$d/f"; done
before=$(for d in .GIT Target DEPS _BUILD Node_Modules; do stat -f %i "$T/wts/a/$d/f"; done); run "$T/wts/a" > /dev/null
after=$(for d in .GIT Target DEPS _BUILD Node_Modules; do stat -f %i "$T/wts/a/$d/f"; done); ok "reserved names skipped in any case" '[ "$before" = "$after" ]'
mk; rnd 5000 > "$T/main/f"; i=$(stat -f %i "$T/main/f"); up=$(echo "$T/main" | sed 's|/main$|/MAIN|'); "$PY" "$SCRIPT" --main "$T/main" "$up" > /dev/null 2>&1; ok "main checkout under another case left alone" '[ "$(stat -f %i "$T/main/f")" = "$i" ]'

# Arguments.
mk; "$PY" "$SCRIPT" --main > /dev/null 2>&1; ok "bare --main is a usage error" '[ $? = 2 ]'
"$PY" "$SCRIPT" --main "$T/main" "$T/nope" > /dev/null 2>&1; ok "missing worktree is a usage error" '[ $? = 2 ]'
rnd 5000 > "$T/wts/a/f"; cp "$T/wts/a/f" "$T/wts/b/f"; run "$T/wts/a" "$T/wts/b" > /dev/null
ok "a later-named worktree can be the reference" '[ "$(off "$T/wts/a/f")" = "$(off "$T/wts/b/f")" ]'

# SIGTERM part-way ends the run with nothing staged and nothing half replaced.
mk; rnd 300000 > "$T/main/big1"; for i in $(seq 2 4000); do cp "$T/main/big1" "$T/main/big$i"; done; cp "$T"/main/big* "$T/wts/a/"
n0=$(ls -d "${TMPDIR:-/tmp}"/share-worktree-files-* 2>/dev/null | wc -l); "$PY" "$SCRIPT" --main "$T/main" "$T/wts/a" > "$T/../term.$$" & pid=$!; sleep 0.5; kill -TERM $pid; wait $pid; code=$?
ok "ended by SIGTERM part-way (exit $code, $(grep -o 'shared [0-9]* files' "$T/../term.$$"))" '[ $code = 143 ] && ! grep -q "shared 4000 files" "$T/../term.$$"'
ok "no staging directory left after SIGTERM" '[ "$(ls -d "${TMPDIR:-/tmp}"/share-worktree-files-* 2>/dev/null | wc -l)" = "$n0" ]'
ok "checkout intact after SIGTERM" 'for i in $(seq 1 4000); do cmp -s "$T/main/big1" "$T/wts/a/big$i" || exit 1; done'

rm -rf "$T" "$T/../before.$$" "$T/../after.$$" "$T/../term.$$"; exit $fail
