#!/usr/bin/env bash
# Fails unless every binary named holds the engine and not the engine's web
# page for managing a node.
#
#   release/without-web-page.sh BINARY...
#
# The page is in a module of its own, and ts_omit_webclient leaves it out. A
# Go binary lists the modules it was built from, so a build without the tag is
# told by its list, and so is a tag the engine no longer honours. A binary
# that does not list the engine either is one this cannot answer for.
set -euo pipefail

[ $# -gt 0 ] || { echo "usage: without-web-page.sh BINARY..." >&2; exit 2; }

for binary in "$@"; do
  modules=$(go version -m "$binary")
  if ! grep -F 'tailscale.com' <<<"$modules" >/dev/null; then
    echo "$binary does not list the engine among its modules" >&2
    exit 1
  fi
  if grep -F 'web-client-prebuilt' <<<"$modules" >&2; then
    echo "$binary holds the engine's web page: is ts_omit_webclient still among its build tags, and still what leaves it out?" >&2
    exit 1
  fi
done
