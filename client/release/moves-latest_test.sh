#!/usr/bin/env bash
# Tests release/moves-latest.sh. Run it from anywhere; it exits 1 on a failure.
set -euo pipefail

cd "$(dirname "$0")"
failures=0

# name, the answer's first word, VERSION, PRERELEASE, then the published versions.
check() {
  local name=$1 want=$2 version=$3 prerelease=$4 got
  shift 4
  got=$(printf '%s\n' "$@" | ./moves-latest.sh "$version" "$prerelease")
  if [ "${got%%:*}" = "$want" ]; then
    echo "ok    $name: $got"
  else
    echo "FAIL  $name: wanted $want, got '$got'"
    failures=$((failures + 1))
  fi
}

check "the first release"                       yes 0.3.4      false
check "the first release, itself listed"        yes 0.3.4      false 0.3.4
check "the next patch"                          yes 0.3.5      false 0.3.4 0.3.5
check "0.3.10 after 0.3.9, not string order"    yes 0.3.10     false 0.3.9 0.3.10 0.3.2
check "0.10.0 after 0.9.0"                      yes 0.10.0     false 0.9.0 0.9.12
check "1.0.0 after 0.99.99"                     yes 1.0.0      false 0.99.99
check "0.3.4 published after 0.4.0"             no  0.3.4      false 0.4.0 0.3.3 0.3.4
check "0.3.9 published after 0.3.10"            no  0.3.9      false 0.3.10
check "an older minor after a newer major"      no  0.9.9      false 1.0.0
check "flagged a pre-release"                   no  0.4.0      true  0.3.4
check "a pre-release version, not flagged"      no  0.4.0-rc.1 false 0.3.4
check "a newer pre-release version is not counted" yes 0.4.1   false 0.5.0-rc.1 0.4.0
check "what is not a version is not counted"    yes 0.4.1      false next v0.9.0 0.4 ""
check "a leading zero is not octal"             yes 0.3.10     false 0.3.08 0.3.09

# A question it cannot answer is an error, not a "no".
for bad in "v0.3.4 false" "0.3 false" "0.3.4 maybe" "0.3.4"; do
  status=0
  # shellcheck disable=SC2086
  ./moves-latest.sh $bad </dev/null >/dev/null 2>&1 || status=$?
  if [ "$status" = 2 ]; then
    echo "ok    refuses '$bad'"
  else
    echo "FAIL  '$bad' exited $status, wanted 2"
    failures=$((failures + 1))
  fi
done

# A last line with no newline still counts.
got=$(printf '0.3.4\n0.4.0' | ./moves-latest.sh 0.3.4 false)
if [ "${got%%:*}" = no ]; then
  echo "ok    a last line without a newline: $got"
else
  echo "FAIL  a last line without a newline: got '$got'"
  failures=$((failures + 1))
fi

[ "$failures" = 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
