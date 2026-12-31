#!/usr/bin/env bash
# Writes the licence notices of everything compiled into one of 6net's binaries.
#
#   release/notices.sh BINARY OUT        (run from client/, as `make release-binary`
#                                     and Dockerfile.gateway do)
#
# The binary says which modules it was built from (`go version -m`), and each
# module's licence files are read from the module cache at exactly that
# version, so the notices follow go.mod's pins and nothing here is a copy that
# could fall behind. genscale comes first: it is the fork of Tailscale that
# go.mod replaces tailscale.com with, and BSD-3-Clause asks that its notice
# travels with every binary. A module with no licence file fails the build.
set -euo pipefail

binary=${1:?usage: notices.sh BINARY OUT}
out=${2:?usage: notices.sh BINARY OUT}

rule() { printf '%s\n' "================================================================================"; }

# The licence files at the top of a directory, whole and in a stable order. A
# module's NOTICE is one of them: Apache-2.0 asks that it travels with the
# licence. A Go source file with such a name is not.
licences() {
  find "$1" -maxdepth 1 -type f ! -name '*.go' \( -iname 'LICEN[SC]E*' -o -iname 'COPYING*' \
    -o -iname 'NOTICE*' -o -iname 'PATENTS*' -o -iname 'UNLICENSE*' \) | LC_ALL=C sort
}

section() { # title, directory
  local files
  files=$(licences "$2")
  if [ -z "$files" ]; then
    echo "notices: no licence file in $1 ($2)" >&2
    return 1
  fi
  rule
  printf '%s\n' "$1"
  rule
  local file
  while IFS= read -r file; do
    printf '\n--- %s ---\n\n' "$(basename "$file")"
    cat "$file"
  done <<<"$files"
  printf '\n'
}

# name, source and version of each module: the source is the replacement
# where go.mod names one.
modules=$(go version -m "$binary" | awk -F'\t' '
  function emit() { if (name != "") print name "\t" src "\t" version }
  $2 == "dep" { emit(); name = $3; src = $3; version = $4 }
  $2 == "=>"  { src = $3; version = $4 }
  END { emit() }')
go_version=$(go version -m "$binary" | sed -n '1s/.*: //p')

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

{
  cat <<EOF
Third-party notices for 6net

6net's own source is MIT: see the LICENSE file beside this one. The $(basename "$binary")
binary is that source compiled together with the software below. Each part
keeps its own licence, and its copyright notice and licence text follow.
EOF
  printf '\n'

  for pass in fork others; do
    while IFS=$'\t' read -r name src version; do
      # genscale first, then Go, then everything else as the binary lists it.
      if [ "$pass" = fork ] && [ "$name" != tailscale.com ]; then continue; fi
      if [ "$pass" = others ] && [ "$name" = tailscale.com ]; then continue; fi
      dir=$(go mod download -json "$src@$version" | sed -n 's/^[[:space:]]*"Dir": "\(.*\)",\{0,1\}$/\1/p')
      if [ -z "$dir" ]; then
        echo "notices: cannot find $src@$version in the module cache" >&2
        exit 1
      fi
      title="$name $version"
      if [ "$src" != "$name" ]; then title="$name, replaced by $src $version"; fi
      section "$title" "$dir"
    done <<<"$modules"
    if [ "$pass" = fork ]; then
      section "The Go standard library and runtime ($go_version)" "$(go env GOROOT)"
    fi
  done
} >"$tmp"

mv "$tmp" "$out"
chmod 0644 "$out"
