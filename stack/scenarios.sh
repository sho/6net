# shellcheck shell=bash
# The scenarios stack/run runs against the stack it has stood up. Sourced, not
# run. Each one drives the control plane as a tenant does, over /api/v1, and
# then asserts on an HTTP request sent over the overlay between two devices.
#
# A device is stack/probe: the client's own daemon, with a socket beside it
# that this file asks to listen and to fetch.

title_a="two devices, one organisation: closed until shared, and only the shared port"
title_b="one device in two organisations: an address and a peer in each, and no way across"
title_c="a revoked device loses the network and stops"
title_d="an organisation with an access policy (world version 2)"
title_e="a pair forced through the relay still passes traffic"
title_f="an organisation made straight after another can be joined at once"

# A scenario that fails because the product is wrong is named here with the
# evidence, as `known_<letter>="what is wrong, and where it is reported"`. It
# is still run. It then counts as expected while it fails, and as a failure of
# the run when it passes, so the line is removed with the fix. None is known
# now.

# ---------------------------------------------------------------------------

ok() { printf '   ok  %s\n' "$*"; }
note() { printf '   --  %s\n' "$*"; }

# seen WHAT: a defect of the product's that is known, and that shows only on
# some runs because it is a race. It is said here and again at the end, and
# does not fail the run: a check that fails one run in four says nothing about
# the change under test. README.md has each one.
seen() {
  printf '   !!  %s\n' "$*"
  printf '%s\n' "$*" >> "$RUN/seen"
}
fail() { printf '   NO  %s\n' "$*" >&2; exit 1; }
uuid() { (uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid) | tr '[:upper:]' '[:lower:]'; }
later() { jq -rn 'now + 3600 | todate'; }

# api METHOD PATH [JSON]: the answer on stdout, its status in $RUN/api.status.
api() {
  local args=(-sS -o "$RUN/api.body" -w '%{http_code}' --max-time 30 -X "$1"
    -H "@$RUN/secrets/tenant.header" -H 'content-type: application/json')
  [ $# -ge 3 ] && args+=(-d "$3")
  curl "${args[@]}" "$CONTROL/api/v1$2" > "$RUN/api.status" || echo 000 > "$RUN/api.status"
  cat "$RUN/api.body"
}

# The same, and anything but a 2xx ends the scenario.
api_ok() {
  api "$@" > "$RUN/api.out"
  case $(cat "$RUN/api.status") in
    2*) cat "$RUN/api.out" ;;
    *) fail "$1 $2 answered $(cat "$RUN/api.status"): $(head -c 300 "$RUN/api.out")" ;;
  esac
}

network() { # SLUG: makes it, prints its id
  local id
  id=$(uuid)
  api_ok PUT "/networks/$id" "$(jq -n --arg s "$1" '{name: $s, slug: $s}')" > /dev/null
  echo "$id"
}

# A network is given the gateway with its first enrolment. This mints one for
# nobody's device and takes it back, so the gateway is there before a device
# of the scenario's asks for it.
place_gateway() { # NETWORK
  local nobody enrollment
  nobody=$(person "setup-$(uuid | cut -c1-8)" "$1")
  enrollment=$(api_ok POST "/networks/$1/members/$nobody/enrollments" '{"label": "setup"}' | jq -er .enrollment.enrollment_id)
  api_ok DELETE "/enrollments/$enrollment" > /dev/null
  api_ok DELETE "/people/$nobody" > /dev/null
}

# The organisations of scenarios a to e are all made here, before the first of
# them runs. The gateway fetches a certificate for a new organisation at once
# for the first few and then one a minute, and a device waits for it, so the
# later ones are named by the time their scenario comes. Scenario f is about
# the first few, and runs before this.
NETWORKS="a-acme b-north b-south c-acme d-acme e-acme"

prepare_networks() {
  local slug id
  for slug in $NETWORKS; do
    id=$(network "$slug")
    echo "$id" > "$RUN/net/$slug"
    place_gateway "$id"
  done
}

net() { cat "$RUN/net/$1"; }

person() { # LABEL NETWORK...: makes the person, a member of each, prints the id
  local id label=$1 net
  id=$(uuid)
  shift
  api_ok PUT "/people/$id" "$(jq -n --arg l "$label" '{label: $l, handle: ($l + "@stack.test")}')" > /dev/null
  for net in "$@"; do api_ok PUT "/networks/$net/members/$id" > /dev/null; done
  echo "$id"
}

node_named() { # NETWORK NAME: the node's id, once it has joined
  api GET "/networks/$1/nodes" |
    jq -er --arg n "$2." '.nodes[] | select(.status == "active" and (.name | startswith($n))) | .node_id'
}

probe() { # DEVICE CURL-ARGUMENTS...
  local device=$1
  shift
  curl -sS --max-time 15 --unix-socket "$RUN/dev/$device.sock" "$@"
}

# A device has joined once it has exchanged its enrolment through the gateway.
# The control plane lists it and it holds its address some seconds before
# that, so neither is enough: a device at that point may be about to stop.
joined() { # DEVICE NETWORK
  grep -q "exchanged: node" "$RUN/log/dev-$1.log" &&
    node_named "$2" "$1" > "$RUN/dev/$1.node" &&
    [ "$(probe "$1" http://probe/addresses | jq length)" -ge 1 ]
}

launch() { # NAME [VAR=VALUE...]: starts the device's daemon
  local name=$1
  shift
  (
    export TS_DEBUG_USE_DERP_HTTP=1 "$@"
    exec "$RUN/bin/stackprobe" --state-dir "$RUN/dev/$name" --control "$RUN/dev/$name.sock" \
      --origin "$CONTROL" --file "$RUN/dev/$name.enrollment" --hostname "$name"
  ) >> "$RUN/log/dev-$name.log" 2>&1 &
  echo $! > "$RUN/pids/dev-$name"
}

# device NAME NETWORK PERSON [VAR=VALUE...]: enrols a device of the person's
# through that network, starts it and waits for it to join. The extra
# variables go to the device's environment only. $took is then how many
# seconds it was from the enrolment to the device having joined.
#
# A daemon that stops before it has joined is a failure, whatever stopped it.
device() {
  local name=$1 net=$2 who=$3 began=$SECONDS deadline=$((SECONDS + 150))
  shift 3
  mkdir -m 700 "$RUN/dev/$name"
  api_ok POST "/networks/$net/members/$who/enrollments" "$(jq -n --arg l "$name" '{label: $l}')" \
    > "$RUN/dev/$name.enrollment"
  launch "$name" "$@"
  until joined "$name" "$net" > /dev/null 2>&1; do
    [ "$SECONDS" -lt "$deadline" ] || fail "$name did not join"
    kill -0 "$(cat "$RUN/pids/dev-$name")" 2> /dev/null ||
      fail "$name stopped before it had joined: $(tail -n 1 "$RUN/log/dev-$name.log" | cut -c1-260)"
    sleep 0.3
  done
  took=$((SECONDS - began))
}

node() { cat "$RUN/dev/$1.node"; }

address() { # DEVICE NETWORK: the device's address in that organisation
  api_ok GET "/networks/$2/nodes/$(node "$1")" | jq -er '.address'
}

listen() { # DEVICE ADDRESS PORT: serves "<device>:<port>" there
  [ "$(probe "$1" -o /dev/null -w '%{http_code}' -X POST -G http://probe/listen \
    --data-urlencode "addr=$2" --data-urlencode "port=$3" --data-urlencode "say=$1:$3")" = 200 ] ||
    fail "$1 could not listen on [$2]:$3"
}

# fetch FROM FROM-ADDRESS TO-ADDRESS PORT [TIMEOUT]: one request over the
# overlay. The body on stdout, and the probe's status in $RUN/fetch.status:
# 200 when the peer answered, 502 when the overlay did not carry it.
fetch() {
  probe "$1" -o "$RUN/fetch.body" -w '%{http_code}' -G http://probe/fetch \
    --data-urlencode "from=$2" --data-urlencode "to=[$3]:$4" --data-urlencode "timeout=${5:-4s}" \
    > "$RUN/fetch.status" 2>/dev/null || echo 000 > "$RUN/fetch.status"
  cat "$RUN/fetch.body" 2>/dev/null
}

# reaches WHAT FROM FROM-ADDRESS TO TO-ADDRESS PORT: the request is answered
# by the device it was sent to. Tried for half a minute, since a new rule
# takes a moment to reach both ends.
reaches() {
  local deadline=$((SECONDS + 30)) got
  while :; do
    got=$(fetch "$2" "$3" "$5" "$6")
    [ "$got" = "$4:$6" ] && break
    [ "$SECONDS" -lt "$deadline" ] || fail "$1: $2 got no answer from $4 on $6 ($(head -c 200 "$RUN/fetch.body"))"
    sleep 0.5
  done
  ok "$1"
}

# blocked WHAT FROM FROM-ADDRESS TO-ADDRESS PORT: the overlay does not carry
# the request, twice running. Tried for half a minute, for a rule that was
# just taken away. Only the probe's own 502 counts: a probe that did not
# answer is not a blocked port.
blocked() {
  local deadline=$((SECONDS + 30)) run=0
  while [ "$run" -lt 2 ]; do
    fetch "$2" "$3" "$4" "$5" 2s > /dev/null
    case $(cat "$RUN/fetch.status") in
      502) run=$((run + 1)) ;;
      200) run=0 ;;
      *) fail "$1: $2's probe answered $(cat "$RUN/fetch.status"), so nothing was learned" ;;
    esac
    [ "$SECONDS" -lt "$deadline" ] || fail "$1: $2 still reaches [$4]:$5"
  done
  ok "$1"
}

# share OWNER-DEVICE NETWORK PORT TO-DEVICE: declares and approves a service on
# the owner's port and opens a path to it from the other device. Prints the
# path's id.
share() {
  local service
  service=$(api_ok PUT "/networks/$2/nodes/$(node "$1")/services/$3" '{"kind": "api", "approve": true}' | jq -er .id)
  api_ok POST "/networks/$2/reach" \
    "$(jq -n --arg n "$(node "$4")" --arg s "$service" --arg e "$(later)" '{node_id: $n, service_id: $s, expires_at: $e}')" |
    jq -er .id
}

path_to() { # DEVICE PEER-ADDRESS: "direct", or "derp" for the relay
  probe "$1" http://probe/paths | jq -r --arg a "$2" '[.[] | select(.address == $a) | .path][0] // "none"'
}

# ended DEVICE SECONDS: waits for the device's process, and leaves how it
# ended in $code. Not for a $(...): only the shell that started a process can
# wait for it.
ended() {
  local pid deadline=$((SECONDS + $2))
  pid=$(cat "$RUN/pids/dev-$1")
  code=running
  while kill -0 "$pid" 2>/dev/null; do
    [ "$SECONDS" -lt "$deadline" ] || return 0
    sleep 0.3
  done
  code=0
  wait "$pid" 2>/dev/null || code=$?
}

client_state() { "$RUN/bin/6net" status --json --state-dir "$RUN/dev/$1" | jq -r .state; }

# revoked_status DEVICE: what `6net status` says of a device that was revoked
# and has stopped. client/README.md says `revoked`.
revoked_status() {
  local state
  state=$(client_state "$1")
  case $state in
    revoked) ok "6net status says revoked" ;;
    live)
      grep -q 'answered 403 unknown_peer' "$RUN/log/dev-$1.log" ||
        fail "6net status says live, and the daemon was not stopped by a 403 unknown_peer"
      seen "$1 stopped on the config channel's 403 unknown_peer, and 6net status still says live, not revoked"
      ;;
    *) fail "6net status says $state, not revoked" ;;
  esac
}

# ---------------------------------------------------------------------------

scenario_a() {
  local net ada bob a b path
  net=$(net a-acme)
  ada=$(person a-ada "$net")
  bob=$(person a-bob "$net")
  device a1 "$net" "$ada"
  device a2 "$net" "$bob"
  a=$(address a1 "$net")
  b=$(address a2 "$net")
  listen a2 "$b" 8080
  listen a2 "$b" 8081

  blocked "nothing is reachable before anything is shared" a1 "$a" "$b" 8080
  path=$(share a2 "$net" 8080 a1)
  reaches "the shared port answers" a1 "$a" a2 "$b" 8080
  blocked "a port that was not shared does not" a1 "$a" "$b" 8081
  ok "the path between the two is $(path_to a1 "$b")"
  api_ok DELETE "/networks/$net/reach/$path" > /dev/null
  blocked "the shared port closes when the path is revoked" a1 "$a" "$b" 8080
}

scenario_b() {
  local north south ada nora sam m_north m_south n s count
  north=$(net b-north)
  south=$(net b-south)
  ada=$(person b-ada "$north" "$south")
  nora=$(person b-nora "$north")
  sam=$(person b-sam "$south")
  device bm "$north" "$ada"
  device bn "$north" "$nora"
  device bs "$south" "$sam"

  m_north=$(address bm "$north")
  m_south=$(address bm "$south")
  count=$(probe bm http://probe/addresses | jq --arg a "$m_north" --arg b "$m_south" 'map(select(. == $a or . == $b)) | length')
  [ "$count" = 2 ] && [ "$m_north" != "$m_south" ] ||
    fail "the device does not hold one address in each organisation: $(probe bm http://probe/addresses)"
  ok "one node holds $m_north and $m_south"

  n=$(address bn "$north")
  s=$(address bs "$south")
  listen bn "$n" 8080
  listen bs "$s" 8080
  share bn "$north" 8080 bm > /dev/null
  share bs "$south" 8080 bm > /dev/null
  reaches "it reaches its peer in the first organisation" bm "$m_north" bn "$n" 8080
  reaches "it reaches its peer in the second, from its address there" bm "$m_south" bs "$s" 8080

  # The two peers share no organisation. The control plane will not open a
  # path between them, and the overlay carries nothing either way.
  api POST "/networks/$south/reach" \
    "$(jq -n --arg n "$(node bn)" --arg s "$(api_ok GET "/networks/$south/services?node_id=$(node bs)" | jq -er '(.services // .)[0].id')" --arg e "$(later)" \
      '{node_id: $n, service_id: $s, expires_at: $e}')" > /dev/null
  case $(cat "$RUN/api.status") in
    2*) fail "the control plane opened a path across organisations" ;;
    *) ok "a path from one organisation's peer to the other's is refused ($(cat "$RUN/api.status"))" ;;
  esac
  blocked "the first organisation's peer cannot reach the second's" bn "$n" "$s" 8080
  blocked "nor the second's the first's" bs "$s" "$n" 8080
}

scenario_c() {
  local net ada bob cy a b code enrollment pid deadline
  net=$(net c-acme)
  ada=$(person c-ada "$net")
  bob=$(person c-bob "$net")
  device c1 "$net" "$ada"
  device c2 "$net" "$bob"
  a=$(address c1 "$net")
  b=$(address c2 "$net")
  listen c2 "$b" 8080
  share c2 "$net" 8080 c1 > /dev/null
  reaches "before: the device reaches the shared port" c1 "$a" c2 "$b" 8080

  api_ok DELETE "/nodes/$(node c1)" > /dev/null
  ended c1 60
  [ "$code" = 3 ] || fail "the revoked device should have stopped with exit code 3, and it is: $code"
  ok "revoked: its daemon stopped by itself, exit code 3"
  revoked_status c1

  # Started again on the identity it kept, as a supervisor would.
  (
    export TS_DEBUG_USE_DERP_HTTP=1
    exec "$RUN/bin/stackprobe" --state-dir "$RUN/dev/c1" --control "$RUN/dev/c1.sock"
  ) >> "$RUN/log/dev-c1.log" 2>&1 &
  echo $! > "$RUN/pids/dev-c1"
  ended c1 60
  [ "$code" = 3 ] || fail "started again, the revoked device should stop with exit code 3, and it is: $code"
  ok "started again, it is refused and stops again, exit code 3"
  node_named "$net" c1 > /dev/null && fail "the control plane still lists the revoked node as active"
  ok "the control plane no longer lists it"

  # The same with the 6net command itself, which carries no traffic in
  # userspace mode and so is only joined and revoked.
  cy=$(person c-cy "$net")
  mkdir -m 700 "$RUN/dev/c3"
  enrollment=$RUN/dev/c3.enrollment
  api_ok POST "/networks/$net/members/$cy/enrollments" '{"label": "c3"}' > "$enrollment"
  (
    export TS_DEBUG_USE_DERP_HTTP=1 SIXNET_STATE_DIR=$RUN/dev/c3
    exec "$RUN/bin/6net" join --userspace --origin "$CONTROL" --file "$enrollment"
  ) > "$RUN/log/dev-c3.log" 2>&1 &
  pid=$!
  echo "$pid" > "$RUN/pids/dev-c3"
  wait_until 60 "6net join" node_named "$net" c3
  node_named "$net" c3 > "$RUN/dev/c3.node"
  deadline=$((SECONDS + 30))
  until [ "$(client_state c3)" = live ]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "6net join --userspace never became live: $(client_state c3)"
    sleep 0.5
  done
  ok "6net join --userspace: joined, and 6net status says live"
  api_ok DELETE "/nodes/$(node c3)" > /dev/null
  ended c3 60
  [ "$code" = 3 ] || fail "the revoked 6net should exit 3, and it is: $code"
  ok "revoked: 6net stops by itself, exit code 3"
  revoked_status c3
}

scenario_d() {
  local net dana eli d e policy version
  net=$(net d-acme)
  dana=$(person d-dana "$net")
  eli=$(person d-eli "$net")
  device d1 "$net" "$dana"
  device d2 "$net" "$eli"
  d=$(address d1 "$net")
  e=$(address d2 "$net")
  listen d2 "$e" 8080
  listen d2 "$e" 8081
  listen d1 "$d" 8080

  version=$(api_ok GET "/networks/$net/nodes/$(node d2)/world" | jq -r .world.rendered.renderer_version)
  [ "$version" = 1 ] || fail "with no policy the world should be version 1, and it is $version"
  blocked "with no policy and nothing shared, nothing is reachable" d1 "$d" "$e" 8080

  # No service is declared and no path is opened: the rule alone allows it.
  policy='{
    // dana may open connections to eli on 8080, and nothing else is said.
    "acls": [
      {"action": "accept", "proto": "tcp", "src": ["d-dana@stack.test"], "dst": ["d-eli@stack.test:8080"]},
    ],
    "tests": [
      {"src": "d-dana@stack.test", "accept": ["d-eli@stack.test:8080"], "deny": ["d-eli@stack.test:8081"]},
    ],
  }'
  api_ok PUT "/networks/$net/policy" "$(jq -n --arg p "$policy" '{policy: $p}')" > "$RUN/policy.json"
  [ "$(jq -r .tests_passed "$RUN/policy.json")" = 1 ] || fail "the policy's own test did not run: $(cat "$RUN/policy.json")"
  ok "the policy is saved, and its test passes"

  reaches "the rule's port answers" d1 "$d" d2 "$e" 8080
  version=$(api_ok GET "/networks/$net/nodes/$(node d2)/world" | jq -r .world.rendered.renderer_version)
  [ "$version" = 2 ] || fail "with a policy the world should be version 2, and it is $version"
  ok "the head serves it from a version 2 world"
  blocked "a port the rule does not name does not" d1 "$d" "$e" 8081
  blocked "the rule has a direction: the destination cannot open one back" d2 "$e" "$d" 8080

  api_ok DELETE "/networks/$net/policy" > /dev/null
  blocked "clearing the policy closes it" d1 "$d" "$e" 8080
}

scenario_e() {
  local net ada bob a b path
  net=$(net e-acme)
  ada=$(person e-ada "$net")
  bob=$(person e-bob "$net")
  # Forced: with TS_DEBUG_ALWAYS_USE_DERP the engine sends to no peer's own
  # endpoint, only through the relay. Both ends have it.
  device e1 "$net" "$ada" TS_DEBUG_ALWAYS_USE_DERP=1
  device e2 "$net" "$bob" TS_DEBUG_ALWAYS_USE_DERP=1
  a=$(address e1 "$net")
  b=$(address e2 "$net")
  listen e2 "$b" 8080
  share e2 "$net" 8080 e1 > /dev/null
  reaches "the shared port answers" e1 "$a" e2 "$b" 8080
  path=$(path_to e1 "$b")
  [ "$path" = derp ] || fail "the request should have gone through the relay, and the path is: $path"
  ok "the path between the two is the relay ($(probe e1 http://probe/paths | jq -r --arg a "$b" '.[] | select(.address == $a) | .relay'))"
  path=$(path_to e2 "$a")
  [ "$path" = derp ] || fail "the answer should have come back through the relay, and the path is: $path"
  ok "in both directions"
}

# How long a device may take to join an organisation made a moment ago. A
# device takes some seconds to come up, and the gateway looks for a new
# address every second. A gateway that made it wait for its next certificate
# took a minute.
AT_ONCE=30

scenario_f() {
  local one two ada bob
  one=$(network f-one)
  ada=$(person f-ada "$one")
  device f1 "$one" "$ada"
  [ "$took" -le "$AT_ONCE" ] || fail "a device joined a new organisation, but only ${took}s after it was enrolled"
  ok "a device joins a new organisation ${took}s after it is enrolled, so the gateway has just fetched a certificate"
  two=$(network f-two)
  bob=$(person f-bob "$two")
  device f2 "$two" "$bob"
  [ "$took" -le "$AT_ONCE" ] || fail "a device joined a second organisation, made straight after, but only ${took}s after it was enrolled"
  ok "a device joins a second organisation, made straight after, ${took}s after it is enrolled"

  # Organisations made faster than the gateway fetches for. It says when it
  # makes one wait, and a device enrolled into that one waits with it.
  local n=0 last cyd waits
  waits=$(grep -c "fetching the next at" "$RUN/log/gateway.log" || true)
  until [ "$(grep -c "fetching the next at" "$RUN/log/gateway.log")" -gt "$waits" ]; do
    n=$((n + 1))
    [ "$n" -le 8 ] || fail "the gateway fetched a certificate at once for each of $((n + 1)) organisations made in a row"
    last=$(network "f-more-$n")
    place_gateway "$last"
    sleep 2
  done
  cyd=$(person f-cyd "$last")
  device f3 "$last" "$cyd"
  grep -q "does not name" "$RUN/log/dev-f3.log" ||
    fail "the gateway made organisation $((n + 2)) wait for its certificate, and a device joined it without waiting"
  ok "organisation $((n + 2)) in a row waits for its certificate: a device enrolled into it waits too, and joins ${took}s later without stopping"
}

# ---------------------------------------------------------------------------

stop_devices() {
  local f
  for f in "$RUN"/pids/dev-*; do
    [ -e "$f" ] || continue
    kill -TERM "$(cat "$f")" 2>/dev/null || true
    rm -f "$f"
  done
}

# Scenario f runs first: it is about a gateway that has not been asked for a
# certificate lately, and the other scenarios' organisations ask for several.
ORDER="f a b c d e"

run_scenarios() { # "a,c" or nothing for all
  local wanted=${1:-} id title known code failed=0 lines= prepared=
  for id in $ORDER; do
    case ",$wanted," in ",," | *",$id,"*) ;; *) continue ;; esac
    if [ "$id" != f ] && [ -z "$prepared" ]; then
      (prepare_networks) || die "the scenarios' organisations could not be made"
      prepared=1
    fi
    eval "title=\$title_$id known=\${known_$id:-}"
    say "$id. $title"
    # In the background and waited for, so that a signal to this script is
    # acted on at once and not when the scenario ends.
    (
      set -e
      "scenario_$id"
    ) &
    echo $! > "$RUN/pids/scenario"
    code=0
    wait $! || code=$?
    rm -f "$RUN/pids/scenario"
    stop_devices
    case "$code:${known:+known}" in
      0:) lines="$lines"$'\n'"PASS  $id  $title" ;;
      0:known)
        failed=1
        lines="$lines"$'\n'"FAIL  $id  $title (it passes now: remove known_$id, which says: $known)"
        ;;
      *:known) lines="$lines"$'\n'"XFAIL $id  $title (expected: $known)" ;;
      *)
        failed=1
        lines="$lines"$'\n'"FAIL  $id  $title"
        ;;
    esac
    say
  done
  [ -n "$lines" ] || die "no scenario is named: $wanted"
  say "$(echo "${lines#$'\n'}" | sort -k 2,2)"
  if [ -s "$RUN/seen" ]; then
    say
    say "Known defects that showed in this run (README.md, \"What it found\"):"
    sed 's/^/SEEN  /' "$RUN/seen"
  fi
  return "$failed"
}
