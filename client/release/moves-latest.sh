#!/usr/bin/env bash
# Says whether publishing a release moves the image's :latest tag.
#
#   release/moves-latest.sh VERSION PRERELEASE < published-versions
#
# VERSION is the release being published (0.3.4). PRERELEASE is the release's
# own flag, true or false. Stdin lists the versions of the repository's
# published releases that are not flagged pre-release, one a line, and may
# include VERSION itself.
#
# :latest only ever moves forward. It moves when this release is not a
# pre-release, by its flag and by its version, and no listed version is higher.
# Versions are compared as semver, number by number, so 0.3.10 is after 0.3.9.
# A listed version with a pre-release part, or one that is not a version at
# all, never held :latest and is not counted.
#
# Prints "yes", or "no: " and the reason. Exits 0 for either answer and 2 when
# it was not asked a proper question.
set -euo pipefail

version=${1:-}
prerelease=${2:-}
stable='^([0-9]+)\.([0-9]+)\.([0-9]+)$'

if ! [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || { [ "$prerelease" != true ] && [ "$prerelease" != false ]; }; then
  echo "usage: moves-latest.sh VERSION true|false < published-versions" >&2
  exit 2
fi

if [ "$prerelease" = true ]; then
  echo "no: $version is published as a pre-release"
  exit 0
fi
if ! [[ $version =~ $stable ]]; then
  echo "no: $version is a pre-release version"
  exit 0
fi
# 10# so that a leading zero is not read as octal.
mine=("$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))" "$((10#${BASH_REMATCH[3]}))")

while IFS= read -r other || [ -n "$other" ]; do
  [[ $other =~ $stable ]] || continue
  theirs=("$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))" "$((10#${BASH_REMATCH[3]}))")
  for i in 0 1 2; do
    if [ "${theirs[$i]}" -gt "${mine[$i]}" ]; then
      echo "no: $other is already published and is newer than $version"
      exit 0
    fi
    [ "${theirs[$i]}" -eq "${mine[$i]}" ] || break
  done
done

echo yes
