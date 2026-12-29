# shellcheck shell=bash
# The processes a run starts, and how they are stopped: by the pids recorded
# here and never by what a command line looks like, so that another stack on
# this machine, or anything else that names this run's directory, is left
# alone. Sourced by run and by selftest, with $RUN set.
#
# $RUN/started has a line for each process: its pid and when it began. A pid
# is given out again once its process is gone, so nothing is signalled unless
# the process that has the pid now began when the recorded one did.
# $RUN/pids/NAME has the pid of the process that is NAME now.

# began PID: when that process began, in whatever form this system says it. On
# Linux that is its start time in clock ticks, because the date ps works out
# from it can differ by a second between two readings.
began() {
  if [ -d /proc/self ]; then
    awk '{ sub(/^.*\) /, ""); print $20 }' "/proc/$1/stat" 2> /dev/null
  else
    LC_ALL=C TZ=UTC0 ps -o lstart= -p "$1" 2> /dev/null
  fi
}

record() { # PID: a process this run started
  local at
  at=$(began "$1") || at=
  [ -z "$at" ] || echo "$1 $at" >> "$RUN/started"
}

started() { # NAME PID: the same, and it is NAME from now on
  echo "$2" > "$RUN/pids/$1"
  record "$2"
}

ours() { # PID: the process that has the pid now is one this run started
  local at
  at=$(began "$1") || return 1
  [ -n "$at" ] && grep -qxF -- "$1 $at" "$RUN/started" 2> /dev/null
}

signal() { # SIGNAL PID...: sent to each that is ours, and to no other
  local sig=$1 pid
  shift
  for pid in "$@"; do
    ! ours "$pid" || kill "-$sig" "$pid" 2> /dev/null || true
  done
}

under() { # PID...: every process below those, by who started whom
  ps -axo pid=,ppid= | awk -v tops="$*" '
    { below[$2] = below[$2] " " $1 }
    function walk(pid, n, i, list) {
      n = split(below[pid], list, " ")
      for (i = 1; i <= n; i++) { print list[i]; walk(list[i]) }
    }
    END { n = split(tops, top, " "); for (i = 1; i <= n; i++) walk(top[i]) }'
}

# stop_started: stops every process of the run that still runs, and those they
# started. Devices, gateway, head and relay first: the control plane stops
# sooner once nothing holds a long poll open on it. What has not stopped in
# five seconds is killed. PostgreSQL is stopped last, by its own command. It
# answers 1, and says which, if one would not stop.
stop_started() {
  local pid control postgres live='' left waited=0
  control=$(cat "$RUN/pids/control" 2> /dev/null) || control=
  postgres=$(cat "$RUN/pids/postgres" 2> /dev/null) || postgres=
  for pid in $(cut -d ' ' -f 1 "$RUN/started" | sort -un); do
    [ "$pid" = "$postgres" ] || ! ours "$pid" || live="$live $pid"
  done
  # shellcheck disable=SC2086
  for pid in $(under $live); do
    record "$pid"
    live="$live $pid"
  done

  for pid in $live; do [ "$pid" = "$control" ] || signal TERM "$pid"; done
  sleep 1
  [ -z "$control" ] || signal TERM "$control"
  while :; do
    left=
    for pid in $live; do ! ours "$pid" || left="$left $pid"; done
    [ -n "$left" ] && [ "$waited" -lt 20 ] || break
    sleep 0.25
    waited=$((waited + 1))
  done
  # shellcheck disable=SC2086
  signal KILL $left

  # A cluster that did not start as it should has no pid recorded, and is
  # known by its directory, which is this run's.
  if [ -s "$RUN/pg/postmaster.pid" ] && { [ -z "$postgres" ] || ours "$postgres"; }; then
    "$(cat "$RUN/pg-bin")/pg_ctl" -D "$RUN/pg" -m immediate -w stop > /dev/null 2>&1 || true
  fi

  sleep 0.2
  waited=
  for pid in $left $postgres; do
    ! ours "$pid" || waited="$waited $pid"
  done
  [ -n "$waited" ] || return 0
  say "stack: these processes of this run would not stop:"
  for pid in $waited; do ps -o pid=,command= -p "$pid" | cut -c1-200; done
  return 1
}
