# shellcheck shell=bash
# The scenarios stack/run runs against the stack it has stood up. Sourced, not
# run. Each one asserts on an HTTP request sent over the overlay between two
# devices.
#
# The control plane has two tenants here. Scenarios a to f and m to o drive it
# as the first, a script with a credential, over /api/v1. Scenarios g to j go through
# the second, the accounts service: a person signs in there with the link in a
# mail, and each of their devices joins with `6net login`.
#
# A device is stack/probe: the client's own daemon, with a socket beside it
# that this file asks to listen and to fetch. In scenarios n and o one device
# is `6net serve --userspace` itself, and what is asked of it is asked by a
# program on this machine: curl through its proxy, and a listener behind a
# port it shares.

title_a="two devices, one organisation: closed until shared, and only the shared port"
title_b="one device in two organisations: an address and a peer in each, and no way across"
title_c="a revoked device loses the network and stops"
title_d="an organisation with an access policy (world version 2)"
title_e="a pair forced through the relay still passes traffic"
title_f="an organisation made straight after another can be joined at once"
title_g="a person signs in, and their devices join with 6net login and reach each other"
title_h="a device of each tenant: neither reaches the other"
title_i="a device removed on the accounts home page loses the network and stops"
title_j="a device that joined with 6net login leaves, and its person's other device stays"
title_m="a tenant's claim on a device lapses and is renewed: out of the organisation, and back as it was"
title_n="a device with no interface: a program on its machine reaches 6net through its proxy, and nothing else"
title_o="a device with no interface: a port it shares reaches the program behind it"

# The scenarios that sign a person in. stack/run builds and starts the
# accounts service only when one of them is to run.
WITH_ACCOUNTS="g h i j"

# Scenarios that wait for a pull request to merge are in README.md, under
# "Planned", with what each needs. One is added by writing its scenario_<letter>
# and title_<letter> here and putting the letter in ORDER. What they will use
# is here already: two tenants (`TENANT=accounts api ...` asks the control plane
# as the second), a person's browser (signs_in, page, submit), a device of
# theirs (logs_in, account), and the control plane's own commands
# (control_eval in stack/run).

# A scenario that fails because the product is wrong is named here with the
# evidence, as `known_<letter>="what is wrong, and where it is reported"`. It
# is still run. It then counts as expected while it fails, and as a failure of
# the run when it passes, so the line is removed with the fix. There is none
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
# As the scripted tenant, or as the one named in $TENANT.
api() {
  local args=(-sS -o "$RUN/api.body" -w '%{http_code}' --max-time 30 -X "$1"
    -H "@$RUN/secrets/tenant-${TENANT:-stack}.header" -H 'content-type: application/json')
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

# The scripted tenant's organisations are all made here, before the first
# scenario that has one runs, each named for its scenario's letter. The gateway
# fetches a certificate for a new organisation at once for the first few and
# then one a minute, and a device waits for it, so the later ones are named by
# the time their scenario comes. Scenario f is about the first few, and runs
# before this. Only those of the scenarios that are to run are made.
NETWORKS="a-acme b-north b-south c-acme d-acme e-acme h-acme m-acme n-acme o-acme"

prepare_networks() { # "a,c" or nothing for all
  local slug id
  for slug in $NETWORKS; do
    case ",$1," in ",," | *",${slug%%-*},"*) ;; *) continue ;; esac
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

resume() { # NAME: starts the daemon of a device that has joined, on the identity it kept
  (
    export TS_DEBUG_USE_DERP_HTTP=1
    exec "$RUN/bin/stackprobe" --state-dir "$RUN/dev/$1" --control "$RUN/dev/$1.sock"
  ) >> "$RUN/log/dev-$1.log" 2>&1 &
  echo $! > "$RUN/pids/dev-$1"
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

# revoked_status DEVICE: `6net status` says a device that was revoked and has
# stopped is revoked, whether the head or the config channel told it first.
revoked_status() {
  local state
  state=$(client_state "$1")
  [ "$state" = revoked ] || fail "6net status says $state, not revoked"
  ok "6net status says revoked"
  if grep -q 'answered 403 unknown_peer' "$RUN/log/dev-$1.log"; then
    note "$1 was told by the config channel (403 unknown_peer), before the head"
  fi
}

# stops DEVICE: its daemon is told to stop, and has.
stops() {
  kill -TERM "$(cat "$RUN/pids/dev-$1")" 2>/dev/null || true
  ended "$1" 20
  [ "$code" != running ] || fail "$1's daemon did not stop when told to"
}

# leaves DEVICE: what `6net leave` does to withdraw a device, on one whose
# daemon has stopped. The command itself is never run here: it begins with the
# machine's installed 6net service, and the machine may be a 6net device
# itself. The probe calls what the command calls next (sixnet.Client.Leave).
leaves() {
  "$RUN/bin/stackprobe" --leave --state-dir "$RUN/dev/$1" > "$RUN/log/leave-$1.log" 2>&1
}

# unlisted WHO DEVICE BY: the person's home page stops offering to remove the
# device, and the device BY's `6net devices` stops listing it. Nothing told
# the accounts service but the control plane's events, so it is waited for.
unlisted() {
  local who=$1 gone=$2 by=$3 deadline=$((SECONDS + 60))
  until [ "$(page "$who" /)" = 200 ] &&
    ! grep -q "action=\"/devices/$(node "$gone")/remove\"" "$RUN/web/$who.page" &&
    [ "$(account "$by" devices --json | jq --arg n "$(node "$gone")" \
      '[.devices[] | select(.node_id == $n and (.removing | not))] | length')" = 0 ]; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "the home page or 6net devices still lists $gone a minute after it left"
    sleep 1
  done
}

# ---------------------------------------------------------------------------
# The accounts tenant. A person is a browser: a cookie jar, and the page it
# loaded last. Nothing a person holds is put on a command line: a form's
# values are read from files.

# page WHO PATH-OR-ADDRESS [CURL-ARGUMENTS...]: loads the page, and prints
# its status.
page() {
  local who=$1 url=$2
  shift 2
  case $url in http://* | https://*) ;; *) url=$ACCOUNTS$url ;; esac
  curl -sS --max-time 30 -c "$RUN/web/$who.jar" -b "$RUN/web/$who.jar" -o "$RUN/web/$who.page" \
    -w '%{http_code}' "$@" "$url"
}

field() { # WHO NAME: what the field of that name in the page holds, kept in $RUN/web/WHO.NAME
  sed -n "s/.*name=\"$2\"[^>]* value=\"\([^\"]*\)\".*/\1/p" "$RUN/web/$1.page" | head -n 1 | tr -d '\n' \
    > "$RUN/web/$1.$2"
  [ -s "$RUN/web/$1.$2" ]
}

# submit WHO PATH [NAME=VALUE | NAME@FILE]...: sends a form of the page the
# person has open, with the page's own token, and prints the status. The
# answer becomes the page they have open.
submit() {
  local who=$1 path=$2 pair args
  shift 2
  field "$who" _csrf_token || fail "the page $who has open holds no form to send"
  args=(--data-urlencode "_csrf_token@$RUN/web/$who._csrf_token")
  for pair in "$@"; do args+=(--data-urlencode "$pair"); done
  curl -sS --max-time 30 -c "$RUN/web/$who.jar" -b "$RUN/web/$who.jar" -o "$RUN/web/$who.page" \
    -w '%{http_code}' "${args[@]}" "$ACCOUNTS$path"
}

# signs_in WHO: the person asks for a sign-in link for WHO@stack.test, the
# accounts service mails it, and they open it and press the button on its
# page. That page reads the token from the link with a script and puts it in
# its form. No script runs here, so that one step is done for it: the token
# is taken from the link and sent with the page's form.
signs_in() {
  local who=$1 mail=$RUN/mail/in/$1@stack.test deadline=$((SECONDS + 30)) status link
  rm -f "$mail"
  [ "$(page "$who" /login)" = 200 ] || fail "the sign-in page did not load"
  status=$(submit "$who" /login "email=$who@stack.test" "return_to=")
  [ "$status" = 200 ] || fail "asking for a sign-in link answered $status"
  until [ -s "$mail" ]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "no sign-in mail came for $who@stack.test"
    sleep 0.2
  done

  # The link, without what follows the #: a browser sends that part to nobody.
  link=$(sed -n 's|^\(https\{0,1\}://[^[:space:]#]*\)#t=.*|\1|p' "$mail" | head -n 1)
  [ "$link" = "$ACCOUNTS/login/email" ] ||
    fail "the link in the mail goes to ${link:-nowhere}, and the accounts service is at $ACCOUNTS"
  sed -n 's|^https\{0,1\}://[^[:space:]#]*#t=\([^[:space:]]*\).*|\1|p' "$mail" | head -n 1 | tr -d '\n' \
    > "$RUN/web/$who.token"
  [ -s "$RUN/web/$who.token" ] || fail "the link in the mail holds no token"
  [ "$(page "$who" "$link")" = 200 ] || fail "the link in the mail did not open"
  status=$(submit "$who" /login/email "token@$RUN/web/$who.token")
  [ "$status" = 302 ] || fail "using the sign-in link answered $status"
  [ "$(page "$who" /)" = 200 ] || fail "signed in, the home page answered otherwise"
  grep -q 'Your devices' "$RUN/web/$who.page" || fail "signed in, the home page is not the person's"
}

# account DEVICE COMMAND...: one of 6net's account commands, on that device.
account() {
  local name=$1
  shift
  case $1 in
    login | orgs | devices | share | unshare) ;;
    *) fail "the harness does not run 6net $1: it may act on the machine's own 6net service" ;;
  esac
  SIXNET_STATE_DIR=$RUN/dev/$name "$RUN/bin/6net" "$@"
}

# logs_in DEVICE WHO: `6net login` on a new device. It prints a link and a
# code. The person opens the link in the browser they are signed in with, which
# fills the code in, checks it is the one their terminal shows, and approves.
# The command then enrols the device and joins. Then the device's
# daemon is started on the identity that left, as `6net serve` would be, and
# waited for. $took is then how many seconds it was from the command to that.
logs_in() {
  local name=$1 who=$2 log=$RUN/log/login-$1.log pid status code=0 began=$SECONDS deadline=$((SECONDS + 30))
  mkdir -m 700 "$RUN/dev/$name"
  (
    export TS_DEBUG_USE_DERP_HTTP=1 SIXNET_STATE_DIR=$RUN/dev/$name
    exec "$RUN/bin/6net" login --accounts-origin "$ACCOUNTS" --no-browser --label "$name"
  ) > "$log" 2>&1 &
  pid=$!
  echo "$pid" > "$RUN/pids/dev-$name"
  until grep -q '^Code: ' "$log"; do
    kill -0 "$pid" 2> /dev/null ||
      fail "6net login stopped before it showed a code: $(tail -n 1 "$log" | cut -c1-260)"
    [ "$SECONDS" -lt "$deadline" ] || fail "6net login showed no code"
    sleep 0.2
  done
  sed -n 's/^Code: //p' "$log" | head -n 1 | tr -d '\n' > "$RUN/web/$who.code"
  grep -qx "  $ACCOUNTS/device" "$log" ||
    fail "6net login does not send the person to the accounts service at $ACCOUNTS/device"
  grep -q "^Direct link: $ACCOUNTS/device?user_code=" "$log" ||
    fail "6net login prints no link to $ACCOUNTS/device with the code in it"

  # The link with the code in it. The code goes to curl in a file.
  [ "$(page "$who" /device -G --data-urlencode "user_code@$RUN/web/$who.code")" = 200 ] ||
    fail "the link 6net login printed did not open"
  field "$who" user_code && cmp -s "$RUN/web/$who.user_code" "$RUN/web/$who.code" ||
    fail "the page the link opens does not show the code the terminal shows"
  status=$(submit "$who" /device "user_code@$RUN/web/$who.user_code")
  [ "$status" = 200 ] || fail "entering the code answered $status"
  grep -q "<dd>$name</dd>" "$RUN/web/$who.page" || fail "the page that asks to approve does not name the device"
  field "$who" id || fail "the page that asks to approve names no login"
  status=$(submit "$who" /device/approve "id@$RUN/web/$who.id")
  [ "$status" = 200 ] || fail "approving the login answered $status"

  # Two minutes and more: a device waits that long for the gateway's
  # certificate to name a new organisation.
  wait "$pid" || code=$?
  [ "$code" = 0 ] || fail "6net login ended with exit code $code: $(tail -n 1 "$log" | cut -c1-260)"
  jq -er .node_id "$RUN/dev/$name/node.json" > "$RUN/dev/$name.node" ||
    fail "6net login ended well and left no identity"

  resume "$name"
  deadline=$((SECONDS + 60))
  until [ "$(probe "$name" http://probe/addresses 2> /dev/null | jq length 2> /dev/null)" = 1 ] &&
    [ "$(client_state "$name")" = live ]; do
    kill -0 "$(cat "$RUN/pids/dev-$name")" 2> /dev/null ||
      fail "$name's daemon stopped: $(tail -n 1 "$RUN/log/dev-$name.log" | cut -c1-260)"
    [ "$SECONDS" -lt "$deadline" ] || fail "$name logged in, and its daemon did not come up on the identity"
    sleep 0.3
  done
  took=$((SECONDS - began))
}

held() { # DEVICE: the one address a device of a person with one organisation holds
  probe "$1" http://probe/addresses | jq -er '.[0]'
}

personal() { # DEVICE: the slug of its person's own organisation
  account "$1" orgs --json | jq -er '.orgs[] | select(.personal) | .slug'
}

# ---------------------------------------------------------------------------
# A device with no interface, as a person runs one: `6net serve --userspace`
# itself and not the probe, so that what carries a program's traffic is the
# client and nothing of the harness's.

# serves NAME [ARGUMENTS...]: starts `6net serve --userspace` with them, on
# the device's state directory.
serves() {
  local name=$1
  shift
  grep -c 'config rev [0-9]* applied' "$RUN/log/dev-$name.log" > "$RUN/dev/$name.applied" 2>/dev/null || true
  (
    export TS_DEBUG_USE_DERP_HTTP=1
    exec "$RUN/bin/6net" serve --userspace --state-dir "$RUN/dev/$name" "$@"
  ) >> "$RUN/log/dev-$name.log" 2>&1 &
  echo $! > "$RUN/pids/dev-$name"
}

# up NAME: waits for the daemon started last to have joined and to have
# applied a config document, which is when it carries anything.
up() {
  local deadline=$((SECONDS + 150)) before
  before=$(cat "$RUN/dev/$1.applied" 2>/dev/null || echo 0)
  until [ "$(grep -c 'config rev [0-9]* applied' "$RUN/log/dev-$1.log")" -gt "$before" ] &&
    "$RUN/bin/6net" status --json --state-dir "$RUN/dev/$1" | jq -er .node_id > "$RUN/dev/$1.node"; do
    [ "$SECONDS" -lt "$deadline" ] || fail "$1 did not join"
    kill -0 "$(cat "$RUN/pids/dev-$1")" 2> /dev/null ||
      fail "$1 stopped before it had joined: $(tail -n 1 "$RUN/log/dev-$1.log" | cut -c1-260)"
    sleep 0.3
  done
}

# client NAME NETWORK PERSON [ARGUMENTS...]: enrols a device of the person's,
# stages the enrolment with `6net join --stage`, which touches the state
# directory and nothing else, and serves it with the arguments.
client() {
  local name=$1 net=$2 who=$3
  shift 3
  mkdir -m 700 "$RUN/dev/$name"
  api_ok POST "/networks/$net/members/$who/enrollments" "$(jq -n --arg l "$name" '{label: $l}')" \
    > "$RUN/dev/$name.enrollment"
  "$RUN/bin/6net" join --stage --userspace --origin "$CONTROL" --state-dir "$RUN/dev/$name" \
    --file "$RUN/dev/$name.enrollment" > "$RUN/log/dev-$name.log" 2>&1 ||
    fail "6net join --stage refused the enrolment: $(tail -n 1 "$RUN/log/dev-$name.log" | cut -c1-260)"
  serves "$name" "$@"
  up "$name"
}

# through DEVICE URL [CURL-ARGUMENTS...]: one request from a program on this
# machine through the device's proxy. The body on stdout, and curl's exit
# status in $RUN/curl.status: 0 when the far end answered, 97 when the proxy
# would not or could not connect. $RUN/dev/DEVICE.proxy is the proxy's URL as
# curl takes it, and $RUN/dev/DEVICE.curlrc what else curl is told, which is
# where a password goes and a command line is not.
through() {
  local name=$1 url=$2 code=0
  shift 2
  : >> "$RUN/dev/$name.curlrc"
  curl -sS --max-time 15 -K "$RUN/dev/$name.curlrc" --proxy "$(cat "$RUN/dev/$name.proxy")" \
    -o "$RUN/curl.body" "$@" "$url" 2> "$RUN/curl.error" || code=$?
  echo "$code" > "$RUN/curl.status"
  [ "$code" != 0 ] || cat "$RUN/curl.body"
}

# carried WHAT DEVICE PEER PEER-ADDRESS PORT: the peer's port answers a
# program through the device's proxy. Tried for half a minute, as reaches is.
carried() {
  local deadline=$((SECONDS + 30)) got
  while :; do
    got=$(through "$2" "http://[$4]:$5/")
    [ "$got" = "$3:$5" ] && break
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "$1: a program got no answer from $3 on $5 through $2's proxy ($(head -c 200 "$RUN/curl.error"))"
    sleep 0.5
  done
  ok "$1"
}

# refused WHAT DEVICE URL [CURL-ARGUMENTS...]: the proxy answers that it will
# not, or cannot, connect. Only that counts: a proxy that is not there is not
# a refusal.
refused() {
  local what=$1 name=$2 url=$3
  shift 3
  through "$name" "$url" "$@" > /dev/null
  [ "$(cat "$RUN/curl.status")" = 97 ] ||
    fail "$what: curl ended $(cat "$RUN/curl.status") and not 97, the proxy's refusal ($(head -c 200 "$RUN/curl.error"))"
  ok "$what"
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
  resume c1
  ended c1 60
  [ "$code" = 3 ] || fail "started again, the revoked device should stop with exit code 3, and it is: $code"
  ok "started again, it is refused and stops again, exit code 3"
  node_named "$net" c1 > /dev/null && fail "the control plane still lists the revoked node as active"
  ok "the control plane no longer lists it"

  # A device that leaves revokes itself. It asks the origin it holds, which
  # for one that joined with a file is the control plane.
  stops c2
  leaves c2 || fail "the device could not leave: $(tail -n 1 "$RUN/log/leave-c2.log" | cut -c1-260)"
  [ ! -e "$RUN/dev/c2/node.json" ] || fail "the device left, and its identity is still there"
  node_named "$net" c2 > /dev/null && fail "the device left, and the control plane still lists it as active"
  ok "the other device leaves: the control plane confirms, lists it no longer, and its identity is gone"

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

scenario_g() {
  local a b slug count
  signs_in g-ada
  ok "a person signs in with the link in a mail the accounts service sent"
  logs_in g1 g-ada
  ok "6net login, approved in the person's browser: the device joined, and is live ${took}s after the command"
  logs_in g2 g-ada
  ok "a second device of theirs, the same way (${took}s)"

  a=$(held g1)
  b=$(held g2)
  slug=$(personal g1)
  count=$(account g1 devices --json | jq --arg a "$a" --arg b "$b" \
    '[.devices[] | select(.removing | not) | .addresses[].address] | map(select(. == $a or . == $b)) | length')
  [ "$count" = 2 ] && [ "$a" != "$b" ] ||
    fail "the accounts service does not list the two devices at the addresses they hold ($a, $b)"
  ok "both are in the person's own organisation, $slug: $a and $b"

  listen g2 "$b" 8080
  listen g2 "$b" 8081
  blocked "nothing is reachable between them before a port is shared" g1 "$a" "$b" 8080
  account g2 share 8080 --org "$slug" --kind ssh > /dev/null || fail "6net share was refused"
  reaches "the port one shares with 6net share answers the other" g1 "$a" g2 "$b" 8080
  blocked "a port that was not shared does not" g1 "$a" "$b" 8081
  account g2 unshare 8080 --org "$slug" > /dev/null || fail "6net unshare was refused"
  blocked "the shared port closes with 6net unshare" g1 "$a" "$b" 8080
}

scenario_h() {
  local net ada bob a b c service
  net=$(net h-acme)
  ada=$(person h-ada "$net")
  bob=$(person h-bob "$net")
  device h1 "$net" "$ada"
  device h2 "$net" "$bob"
  a=$(address h1 "$net")
  b=$(address h2 "$net")
  listen h2 "$b" 8080
  share h2 "$net" 8080 h1 > /dev/null
  reaches "the scripted tenant's device reaches its peer" h1 "$a" h2 "$b" 8080

  signs_in h-eve
  logs_in h3 h-eve
  c=$(held h3)
  listen h3 "$c" 8080
  account h3 share 8080 --org "$(personal h3)" --kind ssh > /dev/null || fail "6net share was refused"
  [ "${a%:*}" != "${c%:*}" ] || fail "the two tenants' devices are in one organisation: $a and $c"
  ok "the accounts tenant's device is in an organisation of its own: $c, and the scripted tenant's are $a and $b"

  # What one tenant can learn or ask of the other's device: nothing.
  api GET "/nodes/$(node h3)" > /dev/null
  [ "$(cat "$RUN/api.status")" = 404 ] ||
    fail "the scripted tenant asked the control plane for the accounts tenant's device and was answered $(cat "$RUN/api.status")"
  ok "the control plane tells the scripted tenant there is no such device (404)"
  service=$(api_ok GET "/networks/$net/services?node_id=$(node h2)" | jq -er '(.services // .)[0].id')
  api POST "/networks/$net/reach" \
    "$(jq -n --arg n "$(node h3)" --arg s "$service" --arg e "$(later)" '{node_id: $n, service_id: $s, expires_at: $e}')" > /dev/null
  case $(cat "$RUN/api.status") in
    2*) fail "the control plane opened a path to the scripted tenant's service from the accounts tenant's device" ;;
    *) ok "and refuses it a path from that device to its own service ($(cat "$RUN/api.status"))" ;;
  esac
  TENANT=accounts api GET "/nodes/$(node h1)" > /dev/null
  [ "$(cat "$RUN/api.status")" = 404 ] ||
    fail "the accounts tenant's credential was answered $(cat "$RUN/api.status") for the scripted tenant's device"
  ok "the same the other way: the accounts tenant's credential finds no such device (404)"

  blocked "the scripted tenant's device cannot reach the accounts tenant's" h1 "$a" "$c" 8080
  blocked "nor the accounts tenant's the scripted tenant's, on the port its peer reaches" h3 "$c" "$b" 8080
  reaches "and the scripted tenant's path still answers" h1 "$a" h2 "$b" 8080
}

scenario_i() {
  local a b status code
  signs_in i-ivy
  logs_in i1 i-ivy
  logs_in i2 i-ivy
  a=$(held i1)
  b=$(held i2)
  listen i2 "$b" 8080
  account i2 share 8080 --org "$(personal i2)" --kind ssh > /dev/null || fail "6net share was refused"
  reaches "before: the person's other device reaches the port it shares" i1 "$a" i2 "$b" 8080

  # The person removes it where they see it: the button on their home page.
  [ "$(page i-ivy /)" = 200 ] || fail "the home page did not load"
  grep -q "action=\"/devices/$(node i2)/remove\"" "$RUN/web/i-ivy.page" ||
    fail "the home page offers no way to remove the device"
  status=$(submit i-ivy "/devices/$(node i2)/remove")
  [ "$status" = 302 ] || fail "removing the device answered $status"
  ok "the person removes the device on their home page"

  ended i2 60
  [ "$code" = 3 ] || fail "the removed device should have stopped with exit code 3, and it is: $code"
  ok "its daemon stopped by itself, exit code 3"
  revoked_status i2
  blocked "the device that is left gets no answer from it" i1 "$a" "$b" 8080

  resume i2
  ended i2 60
  [ "$code" = 3 ] || fail "started again, the removed device should stop with exit code 3, and it is: $code"
  ok "started again, it is refused and stops again, exit code 3"

  [ "$(page i-ivy /)" = 200 ] || fail "the home page did not load"
  ! grep -q "action=\"/devices/$(node i2)/remove\"" "$RUN/web/i-ivy.page" ||
    fail "the home page still offers to remove the device"
  [ "$(account i1 devices --json | jq --arg n "$(node i2)" '[.devices[] | select(.node_id == $n and (.removing | not))] | length')" = 0 ] ||
    fail "6net devices still lists the removed device"
  ok "the home page and 6net devices no longer list it"
  [ "$(client_state i1)" = live ] || fail "the device that was not removed is no longer live"
  ok "the person's other device is still live"

  # What the daemon's last line and `6net status` tell a revoked device to
  # do. Its login ended with it, so the node's own credential is all it has.
  leaves i2 || fail "the removed device cannot leave: $(tail -n 1 "$RUN/log/leave-i2.log" | cut -c1-260)"
  [ ! -e "$RUN/dev/i2/node.json" ] || fail "the removed device left, and its identity is still there"
  ok "the removed device leaves, and its identity is gone"
  [ "$(client_state i1)" = live ] || fail "the other device is no longer live after the removed one left"
}

scenario_j() {
  local a b
  # A device that joined with an enrolment file holds the control plane's
  # address as its origin, and leaves through it: scenario c. One that joined
  # with `6net login` holds the accounts service's, which passes its
  # withdrawal on to the control plane.
  signs_in j-joe
  logs_in j1 j-joe
  logs_in j2 j-joe
  [ "$(jq -r .origin "$RUN/dev/j2/node.json")" = "$ACCOUNTS" ] ||
    fail "the device that logged in holds $(jq -r .origin "$RUN/dev/j2/node.json") as its origin, not the accounts service"
  ok "two devices join with 6net login; the origin each holds is the accounts service, $ACCOUNTS"
  a=$(held j1)
  b=$(held j2)
  listen j1 "$a" 8080
  account j1 share 8080 --org "$(personal j1)" --kind ssh > /dev/null || fail "6net share was refused"
  reaches "before: the one that will leave reaches the port the other shares" j2 "$b" j1 "$a" 8080

  stops j2
  leaves j2 || fail "it cannot leave: $(tail -n 1 "$RUN/log/leave-j2.log" | cut -c1-260)"
  [ ! -e "$RUN/dev/j2/node.json" ] || fail "the device left, and its identity is still there"
  [ ! -d "$RUN/dev/j2/tailscale" ] || fail "the device left, and its node key is still there"
  ok "one leaves: the control plane confirms through the accounts service, and its identity is gone"

  # The device told the accounts service nothing about itself: no login was
  # used. What the person sees follows from the control plane's events.
  unlisted j-joe j2 j1
  ok "the home page and 6net devices no longer list it"
  grep -q "action=\"/devices/$(node j1)/remove\"" "$RUN/web/j-joe.page" ||
    fail "the home page no longer lists the device that did not leave"
  [ "$(account j1 devices --json | jq --arg n "$(node j1)" \
    '[.devices[] | select(.node_id == $n and .this_device and (.removing | not))] | length')" = 1 ] ||
    fail "6net devices no longer lists the device that did not leave"
  [ "$(client_state j1)" = live ] || fail "the device that did not leave is no longer live"
  [ "$(held j1)" = "$a" ] || fail "the device that did not leave no longer holds $a"
  ok "the person's other device is still listed, still live, and still holds $a"
}

# claim NODE: the tenant's claim on the device as the control plane has it,
# as "<when it lapses, to the second, or null> <whether it has>".
claim() {
  api_ok GET "/nodes/$1" |
    jq -er '"\(.claim_expires_at | if . then sub("\\.[0-9]+Z$"; "Z") else . end) \(.claim_lapsed)"'
}

scenario_m() {
  local net ada bob a b node pid at began deadline lapsed
  net=$(net m-acme)
  ada=$(person m-ada "$net")
  bob=$(person m-bob "$net")
  device m1 "$net" "$ada"
  device m2 "$net" "$bob"
  a=$(address m1 "$net")
  b=$(address m2 "$net")
  node=$(node m1)
  pid=$(cat "$RUN/pids/dev-m1")
  listen m2 "$b" 8080
  listen m1 "$a" 8081
  share m2 "$net" 8080 m1 > /dev/null
  share m1 "$net" 8081 m2 > /dev/null
  reaches "the device reaches a port shared with it" m1 "$a" m2 "$b" 8080
  reaches "and a port it shares is reached" m2 "$b" m1 "$a" 8081
  [ "$(claim "$node")" = "null false" ] || fail "a claim nobody gave an expiry is $(claim "$node")"

  # A claim with no expiry counts as the latest there is, so giving it one
  # shortens it. Then nothing more is asked of the control plane: the time
  # passes, and its job, which runs every minute, finds the claim due.
  at=$(jq -rn 'now + 20 | todate')
  api_ok PUT "/nodes/$node/claim-expiry" "$(jq -n --arg t "$at" '{expires_at: $t, shorten: true}')" > /dev/null
  [ "$(claim "$node")" = "$at false" ] || fail "the claim was given $at and is $(claim "$node")"
  ok "the tenant says its claim on the device lapses in 20 seconds"

  began=$SECONDS deadline=$((SECONDS + 150))
  until
    fetch m1 "$a" "$b" 8080 2s > /dev/null
    [ "$(cat "$RUN/fetch.status")" = 502 ]
  do
    [ "$SECONDS" -lt "$deadline" ] || fail "150 s after the claim was to lapse the device still reaches the port"
    sleep 1
  done
  lapsed=$((SECONDS - began - 20))
  blocked "$lapsed s after the time, the device reaches nothing" m1 "$a" "$b" 8080
  blocked "and nothing reaches it" m2 "$b" "$a" 8081

  [ "$(claim "$node")" = "$at true" ] || fail "the control plane has the claim as $(claim "$node")"
  api_ok GET "/networks/$net/nodes" | jq -e --arg n "$node" '.nodes[] | select(.node_id == $n) | .claim_lapsed' > /dev/null ||
    fail "the network's list does not have the device with its claim lapsed"
  api_ok GET "/networks/$net/check?from=$node&to=$(node m2)&port=8080" > "$RUN/check.json"
  [ "$(jq -r '"\(.allowed) \(.reason)"' "$RUN/check.json")" = "false claim_expired" ] ||
    fail "asked whether the device may reach the port, the control plane says $(head -c 200 "$RUN/check.json")"
  ok "the control plane still lists the device, with its claim lapsed, and says why it reaches nothing"

  kill -0 "$pid" 2> /dev/null || fail "the device's daemon stopped when its claim lapsed"
  deadline=$((SECONDS + 60))
  until [ "$("$RUN/bin/6net" status --json --state-dir "$RUN/dev/m1" | jq -r '.sign_in_expired | length')" = 1 ]; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "6net status does not say the sign-in has expired: $("$RUN/bin/6net" status --json --state-dir "$RUN/dev/m1" | head -c 300)"
    sleep 1
  done
  ok "its daemon keeps running, and 6net status says its sign-in to the organisation has expired"

  # Renewed: null is never.
  api_ok PUT "/nodes/$node/claim-expiry" '{"expires_at": null}' > /dev/null
  [ "$(claim "$node")" = "null false" ] || fail "the renewed claim is $(claim "$node")"
  reaches "renewed, the device reaches the port again" m1 "$a" m2 "$b" 8080
  reaches "and is reached again" m2 "$b" m1 "$a" 8081
  [ "$(address m1 "$net")" = "$a" ] || fail "the device came back with $(address m1 "$net"), not $a"
  kill -0 "$pid" 2> /dev/null || fail "the device's daemon stopped"
  ok "with the address it had, the same paths, and the daemon that never stopped"
}

scenario_n() {
  local net ada bob a b socket mode
  net=$(net n-acme)
  ada=$(person n-ada "$net")
  bob=$(person n-bob "$net")
  device n2 "$net" "$bob"
  client n1 "$net" "$ada" --socks5 "127.0.0.1:$SOCKS_PORT"
  echo "socks5://127.0.0.1:$SOCKS_PORT" > "$RUN/dev/n1.proxy"
  a=$(address n1 "$net")
  b=$(address n2 "$net")
  listen n2 "$b" 8080
  listen n2 "$b" 8081
  ok "6net serve --userspace --socks5 joined as $a"

  grep -q 'with no password: any user or process on this machine can act as this device' "$RUN/log/dev-n1.log" ||
    fail "it did not say who can use a proxy on a loopback port with no password"
  ok "it says that any user or process on the machine can use a loopback port with no password"

  refused "nothing is reachable through the proxy before anything is shared" n1 "http://[$b]:8080/"
  share n2 "$net" 8080 n1 > /dev/null
  carried "a program reaches the shared port through the proxy" n1 n2 "$b" 8080
  refused "a port that was not shared does not answer through it" n1 "http://[$b]:8081/"

  # The control plane answers on this machine, so only the proxy stands
  # between a program and it.
  curl -fsS --max-time 10 -o /dev/null "$CONTROL/healthz" || fail "the control plane does not answer directly"
  refused "an address outside 6net's range is refused: this machine" n1 "$CONTROL/healthz"
  refused "and so is a name, which the proxy does not look up" n1 "http://localhost:$CONTROL_PORT/healthz" \
    --proxy "socks5h://127.0.0.1:$SOCKS_PORT"
  refused "and an IPv4 address written as IPv6" n1 "http://[::ffff:127.0.0.1]:$CONTROL_PORT/healthz"
  carried "the shared port still answers after the refusals" n1 n2 "$b" 8080

  # Again, on a unix socket and with a password.
  stops n1
  socket=$RUN/dev/n1.socks
  secret socks-n1 24
  serves n1 --socks5 "unix:$socket" --socks5-password-file "$RUN/secrets/socks-n1"
  up n1
  mode=$(stat -c %a "$socket" 2> /dev/null || stat -f %Lp "$socket")
  [ -S "$socket" ] && [ "$mode" = 600 ] || fail "the proxy's socket has mode $mode, not 600"
  ok "started again on a unix socket, which only its owner can open (mode $mode)"

  echo "socks5://localhost$socket" > "$RUN/dev/n1.proxy"
  refused "a program without the password is refused" n1 "http://[$b]:8080/"
  printf 'proxy-user = "6net:%s"\n' "$(cat "$RUN/secrets/socks-n1")" > "$RUN/dev/n1.curlrc"
  carried "a program with the password reaches the shared port" n1 n2 "$b" 8080
  if grep -qF "$(cat "$RUN/secrets/socks-n1")" "$RUN/log/dev-n1.log"; then
    fail "the password is in the device's log"
  fi
}

scenario_o() {
  local net ada bob a b port=$LOCAL_PORT service deadline
  net=$(net o-acme)
  ada=$(person o-ada "$net")
  bob=$(person o-bob "$net")
  device o2 "$net" "$bob"
  b=$(address o2 "$net")

  # A program on this machine that knows nothing of 6net.
  "$RUN/bin/stackprobe" --answer "127.0.0.1:$port" --say "o1:$port" >> "$RUN/log/dev-o1-program.log" 2>&1 &
  echo $! > "$RUN/pids/dev-o1-program"

  client o1 "$net" "$ada" --forward-shares
  a=$(address o1 "$net")
  ok "6net serve --userspace --forward-shares joined as $a"

  blocked "nothing is reachable before anything is shared" o2 "$b" "$a" "$port"
  share o1 "$net" "$port" o2 > /dev/null
  reaches "the shared port reaches the program on this machine's port $port" o2 "$b" o1 "$a" "$port"

  service=$(api_ok GET "/networks/$net/services" |
    jq -er --arg n "$(node o1)" --argjson p "$port" '.services[] | select(.node_id == $n and .port == $p) | .id')
  api_ok DELETE "/networks/$net/services/$service" > /dev/null
  blocked "the port closes when the share is removed" o2 "$b" "$a" "$port"
  deadline=$((SECONDS + 30))
  until grep -qF "share: [$a]:$port is no longer shared, closed" "$RUN/log/dev-o1.log"; do
    [ "$SECONDS" -lt "$deadline" ] || fail "the device did not say that it stopped carrying the port"
    sleep 0.3
  done
  ok "the device stopped carrying it, and says so"

  share o1 "$net" "$port" o2 > /dev/null
  reaches "shared again, it answers again" o2 "$b" o1 "$a" "$port"

  # The same device without --forward-shares: the share and the path are
  # still there, and nothing on the machine can hear them.
  stops o1
  serves o1
  up o1
  blocked "without --forward-shares the same share reaches nothing" o2 "$b" "$a" "$port"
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
ORDER="f a b c d e m n o g h i j"

run_scenarios() { # "a,c" or nothing for all
  local wanted=${1:-} id title known code failed=0 lines= prepared=
  for id in $ORDER; do
    case ",$wanted," in ",," | *",$id,"*) ;; *) continue ;; esac
    if [ "$id" != f ] && [ -z "$prepared" ]; then
      (prepare_networks "$wanted") || die "the scenarios' organisations could not be made"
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
