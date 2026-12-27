#!/bin/sh
# Entrypoint of the 6net client image: join once, then serve, in userspace.
#
# With arguments it is `6net` itself: `docker run IMAGE version`. With none it
# asks `6net status` where this state directory stands and runs the command
# that fits. A node that was never enrolled is joined with `6net join
# --userspace`, which needs the trusted control origin and an enrollment:
#
#   SIXNET_ORIGIN            the control plane's origin. Required for the join.
#   SIXNET_ENROLLMENT        the enrollment document itself, or
#   SIXNET_ENROLLMENT_FILE   a private (chmod 600) file holding it, or
#   stdin                    the document piped in (`docker run -i`).
#
# Every later start finds the identity in the state directory and runs
# `6net serve --userspace`; the three settings above are then ignored.
set -eu

if [ "$#" -gt 0 ]; then
  exec 6net "$@"
fi

state=$(6net status --json | sed -n 's/.*"state":"\([a-z_]*\)".*/\1/p')

if [ "$state" != not_enrolled ]; then
  # Enrolled, joined, live, or revoked: serve resumes it, or says why it cannot.
  unset SIXNET_ENROLLMENT
  exec 6net serve --userspace
fi

if [ -z "${SIXNET_ORIGIN:-}" ]; then
  echo "6net: not enrolled: set SIXNET_ORIGIN to the control plane's origin, and give an enrollment in SIXNET_ENROLLMENT, in SIXNET_ENROLLMENT_FILE, or on stdin" >&2
  exit 2
fi

if [ -n "${SIXNET_ENROLLMENT:-}" ]; then
  # Out of the environment before the long-running process starts.
  document=$SIXNET_ENROLLMENT
  unset SIXNET_ENROLLMENT
  exec 6net join --userspace --origin "$SIXNET_ORIGIN" - <<EOF
$document
EOF
fi

if [ -n "${SIXNET_ENROLLMENT_FILE:-}" ]; then
  exec 6net join --userspace --origin "$SIXNET_ORIGIN" --file "$SIXNET_ENROLLMENT_FILE"
fi

exec 6net join --userspace --origin "$SIXNET_ORIGIN" -
