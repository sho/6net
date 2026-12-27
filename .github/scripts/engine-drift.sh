#!/usr/bin/env bash
#
# Says, in one issue, how far the client's engine is behind upstream Tailscale.
#
# The engine is genscale, a fork of tailscale/tailscale. client/go.mod names
# the upstream tag the fork is cut from on its `tailscale.com` require line,
# and the fork's own version on its `replace` line. This compares the first
# with upstream's newest stable tag and keeps one issue saying so:
#
#   behind      open it, or rewrite it if it is already open
#   not behind  close it if it is open
#
# The issue is found by its title, "Engine is N releases behind upstream".
#
# Needs git, gh and awk, and GH_TOKEN allowed to write issues. With DRY_RUN=1
# it prints what it would do to the issue and changes nothing.

set -euo pipefail

go_mod="${GO_MOD:-client/go.mod}"
upstream="${UPSTREAM:-https://github.com/tailscale/tailscale}"
dry_run="${DRY_RUN:-}"

version='v[0-9]+[.][0-9]+[.][0-9]+(-[0-9A-Za-z.-]+)?'

# The upstream tag go.mod requires: a line in a require block, or a
# single-line require.
pinned="$(awk -v re="^${version}\$" '
  $1 == "tailscale.com" && $2 ~ re { print $2; exit }
  $1 == "require" && $2 == "tailscale.com" && $3 ~ re { print $3; exit }
' "$go_mod")"
if [ -z "$pinned" ]; then
  echo "no tailscale.com require line in $go_mod" >&2
  exit 1
fi

# The fork's version, for the issue's text only.
fork="$(awk -v re="^${version}\$" '
  $1 == "replace" && $2 == "tailscale.com" && $3 == "=>" && $5 ~ re { print $5; exit }
' "$go_mod")"

# Upstream's stable releases, oldest first: a plain vX.Y.Z tag with an even
# minor. Odd minors are upstream's unstable track and carry -pre tags.
# TAGS_FILE, one tag a line, stands in for upstream when testing.
if [ -n "${TAGS_FILE:-}" ]; then
  all_tags="$(cat "$TAGS_FILE")"
else
  all_tags="$(git ls-remote --tags --refs "$upstream" 'v*' | sed 's#.*refs/tags/##')"
fi
stable="$(printf '%s\n' "$all_tags" \
  | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
  | awk -F. '$2 % 2 == 0' \
  | sort -t. -k1.2,1n -k2,2n -k3,3n || true)"
if [ -z "$stable" ]; then
  echo "no stable tag found at $upstream" >&2
  exit 1
fi
latest="$(printf '%s\n' "$stable" | tail -n 1)"

# The stable releases newer than the pinned tag. A pre-release of X.Y.Z is
# older than X.Y.Z.
newer="$(printf '%s\n' "$stable" | awk -F'[v.]' -v pin="$pinned" '
  BEGIN { split(pin, p, /[v.-]/); pre = (pin ~ /-/) }
  {
    a = $2 + 0; b = $3 + 0; c = $4 + 0
    x = p[2] + 0; y = p[3] + 0; z = p[4] + 0
    if (a > x || (a == x && (b > y || (b == y && (c > z || (c == z && pre)))))) print
  }')"
count=0
minors=0
if [ -n "$newer" ]; then
  count="$(printf '%s\n' "$newer" | wc -l | tr -d ' ')"
  minors="$(printf '%s\n' "$newer" | awk -F. '{ print $1 "." $2 }' | sort -u | wc -l | tr -d ' ')"
fi

echo "pinned $pinned, fork ${fork:-unknown}, newest stable $latest, behind by $count"

existing="$(gh issue list --state open --limit 1000 --json number,title --jq '
  [.[] | select(.title | test("^Engine is [0-9]+ releases? behind upstream$"))]
  | sort_by(.number) | .[0].number // empty')"

if [ "$count" -eq 0 ]; then
  if [ -z "$existing" ]; then
    echo "level with upstream, and no issue is open"
    exit 0
  fi
  note="The engine is level with upstream: \`$go_mod\` requires \`$pinned\` and the newest stable release is \`$latest\`. Closed by the engine-drift workflow."
  if [ -n "$dry_run" ]; then
    printf 'would close #%s with:\n%s\n' "$existing" "$note"
  else
    gh issue close "$existing" --comment "$note"
  fi
  exit 0
fi

releases="releases"
[ "$count" -eq 1 ] && releases="release"
versions="minor versions"
[ "$minors" -eq 1 ] && versions="minor version"
title="Engine is $count $releases behind upstream"
body="$(cat <<EOF
The client's engine is genscale, a fork of tailscale/tailscale. \`$go_mod\` pins it at upstream **$pinned** (fork version \`${fork:-unknown}\`). The newest stable upstream release is **$latest**.

Stable releases since the pinned one: $count, across $minors $versions.

$(printf '%s\n' "$newer" | paste -sd ' ' -)

What upstream changed: $upstream/compare/$pinned...$latest

To bring it level: carry the fork's commits onto the newest stable tag, point \`$go_mod\` at the result, and compare \`client/internal/tsnode/engine.go\` with upstream's \`cmd/tailscaled/tailscaled.go\`.

The engine-drift workflow keeps this issue. It runs monthly, rewrites this text when the numbers change, and closes the issue once the pin matches the newest stable release. Last checked $(date -u +%Y-%m-%d).
EOF
)"

if [ -n "$dry_run" ]; then
  if [ -n "$existing" ]; then echo "would rewrite #$existing as:"; else echo "would open:"; fi
  printf '%s\n\n%s\n' "$title" "$body"
elif [ -n "$existing" ]; then
  gh issue edit "$existing" --title "$title" --body "$body"
else
  gh issue create --title "$title" --body "$body"
fi
