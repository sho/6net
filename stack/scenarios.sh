# shellcheck shell=bash
# The scenarios stack/run runs against the stack it has stood up. Sourced, not
# run. Each one asserts on an HTTP request sent over the overlay between two
# devices.
#
# The control plane has three tenants here. Scenarios a to f, k to n, t, v to
# z and ab drive it as the first, a script with a credential, over /api/v1.
# Scenarios g to j and aa go through the second, the accounts service: a person
# signs in there with the link in a mail, and each of their devices joins with
# `6net login`. Scenarios p to s are about one device that both of those hold.
# Scenario w has the third, a script with a credential of its own
# (`TENANT=other`), so that a device two tenants hold needs no accounts
# service.
#
# A device is stack/probe: the client's own daemon, with a socket beside it
# that this file asks to listen and to fetch. In scenarios k and l one device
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
title_k="a device with no interface: a program on its machine reaches 6net through its proxy, and nothing else"
title_l="a device with no interface: a port it shares reaches the program behind it"
title_m="a tenant's claim on a device lapses and is renewed: out of the organisation, and back as it was"
title_n="a device kept in a second state directory leaves, and the machine's installed service stays"
title_p="a device on 6net is added to a second tenant's organisation, in either order, and each tenant takes it back alone"
title_q="a device added to a second organisation while its daemon runs is told of it at once"
title_r="a device that logged in takes an organisation's enrolment with the origin the organisation gives"
title_s="a sign-in lapses and 6net login renews it: out of the person's organisation and back, and in its other one throughout"
title_t="the certificate authority's root is replaced under two running devices, with one of them and the control plane restarted part-way"
title_u="a device two tenants hold, while one tenant's claim lapses and is renewed: the other is shown no change, and its traffic goes on"
title_v="a place two devices shared ends, by a membership, a link or a path: nothing passes between them, and neither lists the other"
title_w="a runner's door on a machine two tenants hold: its own organisation's gateway reaches it, nothing of it listens at the machine's address in the other's, and where each tenant has a door there, each one's lease reaches the program whatever the other's door is"
title_x="a connection that is open when access to it is withdrawn is closed at both ends, and the same device's other connections go on"
title_o="the gateway is moved to another node by the operator's commands, under devices that run and devices that join"
title_y="forty devices registered in one organisation: a device that joins costs the head few reads of the control plane, none is refused, a path revoked while three join closes at once, and calls without the secret are not counted as the head's"
title_z="a device exported to another organisation, as its person joins that one and leaves it: one address, its person's there while they are a member and the link's otherwise, and what was opened for it the one way is closed the other"
title_aa="an owner lets a person's devices into an organisation, takes one out and lets it back, and its person keeps it out: each on its page, and the person's other device and own organisation go on"
title_ab="kinds of service a tenant defined: who reaches a service of each is what its definition says, and retiring a kind leaves its services as they are"

# The scenarios that sign a person in. stack/run builds and starts the
# accounts service only when one of them is to run.
WITH_ACCOUNTS="g h i j p q r s u aa ac"

# A scenario is added by writing its scenario_<letter> and title_<letter> here
# and putting the letter in ORDER. What one can use is here already: two
# tenants (`TENANT=accounts api ...` asks the control plane as the second), a
# person's browser (signs_in, page, submit), a device of theirs (logs_in,
# account), and the control plane's own commands (control_eval in stack/run).

# A scenario that fails because the product is wrong is named here with the
# evidence, in two lines:
#
#   known_<letter>_step="words of the step that fails"
#   known_<letter>="what is wrong, and where it is reported"
#
# The first is a part of what that step says when it fails (the line that
# begins NO), as it stands, with no pattern in it. The scenario is still run.
# It counts as expected only while it fails at that step. It is a failure of
# the run when it fails anywhere else, or stops without a step saying why,
# because that is something else that is wrong; and when it passes, so the
# lines are removed with the fix. README.md has each one under "What it found".

# What scenario y allows the head for one device joining an organisation of up
# to forty nodes: reads of a World from the control plane.
Y_READS_A_JOIN=20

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
# fail WHAT: the step that failed, said and kept, and the scenario ends.
# run_scenarios reads what was kept to tell an expected failure from another.
fail() {
  printf '   NO  %s\n' "$*" >&2
  printf '%s\n' "$*" > "$RUN/failed"
  exit 1
}
uuid() { (uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid) | tr '[:upper:]' '[:lower:]'; }
later() { jq -rn 'now + 3600 | todate'; }

# api METHOD PATH [JSON]: the answer on stdout, its status in $RUN/api.status.
# As the scripted tenant, or as the one named in $TENANT. The answer is kept in
# files, so what asks while something else does sets $API_OF to a name of its
# own, and has its answers in $RUN/api.$API_OF.status and the like. Without
# that one reads the other's (README.md, "What it found").
api_files() { echo "$RUN/api${API_OF:+.$API_OF}"; }
api() {
  local files
  files=$(api_files)
  local args=(-sS -o "$files.body" -w '%{http_code}' --max-time 30 -X "$1"
    -H "@$RUN/secrets/tenant-${TENANT:-stack}.header" -H 'content-type: application/json')
  [ $# -ge 3 ] && args+=(-d "$3")
  curl "${args[@]}" "$CONTROL/api/v1$2" > "$files.status" || echo 000 > "$files.status"
  cat "$files.body"
}

# The same, and anything but a 2xx ends the scenario.
api_ok() {
  local files
  files=$(api_files)
  api "$@" > "$files.out"
  case $(cat "$files.status") in
    2*) cat "$files.out" ;;
    *) fail "$1 $2 answered $(cat "$files.status"): $(head -c 300 "$files.out")" ;;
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
NETWORKS="a-acme b-north b-south c-acme d-acme e-acme h-acme k-acme l-acme m-acme n-acme p-acme q-acme r-acme s-acme t-acme u-acme v-acme v-north v-south v-wait w-north x-north x-south y-acme z-north z-south ab-acme o-acme o-north"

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

# spent_key NAME: what there is to read of a device that stopped because the
# head refused it with a key made for it alone. The head lets a device whose
# registration it never answered register again, so what is left is a device
# that has used up those attempts ("already used"), and the two cases in which
# the control plane's answer to the head was lost and the two hold different
# node keys: at the first registration ("a different machine") and at a later
# one ("refused by the registry"). The device's last line does not say what was
# lost. So the device's own last lines are printed, and with them the head's
# lines for registrations and whatever it warned of. The head's lines name no
# device: those from the device's last minute are among the last forty. Before
# them it says which enrolment the device was given, and which other device was
# given the same one: the head refuses the second of two with one key, and is
# right to. Printed where a failure is, because a step that joins several
# devices at once shows nothing else of them.
spent_key() {
  grep -aq -e 'authkey already used' -e 'authkey is bound to a different machine' \
    -e 'node key rotation refused by the registry' "$RUN/log/dev-$1.log" 2> /dev/null || return 0
  {
    printf '       %s was refused its registration. Its own last lines:\n' "$1"
    tail -n 20 "$RUN/log/dev-$1.log" | cut -c1-400 | redact | sed 's/^/         /'
    printf '       Its enrolment is %s\n' "$(enrolment_of "$1")"
    printf '       The head, of registrations and of what it warned of, last:\n'
    grep -a 'path=/machine/register\| WRN \| ERR ' "$RUN/log/head.log" 2> /dev/null |
      tail -n 40 | cut -c1-400 | redact | sed 's/^/         /'
  } >&2
}

# enrolment_of NAME: the id of the enrolment the device was given, and the other
# devices that were given it.
enrolment_of() {
  local id f others=
  id=$(jq -r '.enrollment.enrollment_id // empty' "$RUN/dev/$1.enrollment" 2> /dev/null) || true
  [ -n "$id" ] || { echo "not known"; return 0; }
  for f in "$RUN"/dev/*.enrollment; do
    [ "$f" = "$RUN/dev/$1.enrollment" ] ||
      [ "$(jq -r '.enrollment.enrollment_id // empty' "$f" 2> /dev/null)" != "$id" ] ||
      others="$others $(basename "$f" .enrollment)"
  done
  echo "$id, given to ${others:+$1 and to}${others:-no other device}"
}

# given NAME: the path the device's daemon is started with. It is the
# device's directory, unless a scenario wrote another way of naming it in
# dev/NAME.given.
given() { cat "$RUN/dev/$1.given" 2> /dev/null || echo "$RUN/dev/$1"; }

launch() { # NAME [VAR=VALUE...]: starts the device's daemon
  local name=$1
  shift
  (
    export TS_DEBUG_USE_DERP_HTTP=1 "$@"
    exec "$RUN/bin/stackprobe" --state-dir "$(given "$name")" --control "$RUN/dev/$name.sock" \
      --origin "$CONTROL" --file "$RUN/dev/$name.enrollment" --hostname "$name"
  ) >> "$RUN/log/dev-$name.log" 2>&1 &
  started "dev-$name" $!
}

resume() { # NAME: starts the daemon of a device that has joined, on the identity it kept
  (
    export TS_DEBUG_USE_DERP_HTTP=1
    exec "$RUN/bin/stackprobe" --state-dir "$(given "$1")" --control "$RUN/dev/$1.sock"
  ) >> "$RUN/log/dev-$1.log" 2>&1 &
  started "dev-$1" $!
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
    kill -0 "$(cat "$RUN/pids/dev-$name")" 2> /dev/null || {
      spent_key "$name"
      fail "$name stopped before it had joined: $(tail -n 1 "$RUN/log/dev-$name.log" | cut -c1-260)"
    }
    sleep 0.3
  done
  took=$((SECONDS - began))
}

node() { cat "$RUN/dev/$1.node"; }

address() { # DEVICE NETWORK: the device's address in that organisation
  api_ok GET "/networks/$2/nodes/$(node "$1")" | jq -er '.address'
}

# address_when_added DEVICE NETWORK: the address of a device that `6net join`
# has just added to that organisation. Waited for: the command says "was
# added" when the control plane has taken the enrolment, and the device is
# among the organisation's nodes once its grant there has been made, which is
# a moment later ("Its new addresses arrive in a moment"). Read once, straight
# after the command, the node can be answered 404.
address_when_added() {
  local path files began=$SECONDS deadline=$((SECONDS + ${ADDED_WAIT:-30}))
  files=$(api_files)
  path=/networks/$2/nodes/$(node "$1")
  until
    api GET "$path" > "$files.out"
    case $(cat "$files.status") in 2*) jq -e '.address | strings' "$files.out" > /dev/null 2>&1 ;; *) false ;; esac
  do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "$((SECONDS - began)) s after $1 was added, GET $path answered $(cat "$files.status") and no address: $(head -c 300 "$files.out")"
    sleep 0.3
  done
  jq -r '.address' "$files.out"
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

# closes WHAT FROM FROM-ADDRESS TO-ADDRESS PORT: waits, two and a half minutes
# at most, for a path that answers to stop answering. $took is then how many
# seconds it was.
closes() {
  local began=$SECONDS deadline=$((SECONDS + 150))
  until
    fetch "$2" "$3" "$4" "$5" 2s > /dev/null
    [ "$(cat "$RUN/fetch.status")" = 502 ]
  do
    [ "$SECONDS" -lt "$deadline" ] || fail "150 s after $1, $2 still reaches [$4]:$5"
    sleep 1
  done
  took=$((SECONDS - began))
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
  signal TERM "$(cat "$RUN/pids/dev-$1")"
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

# approves WHO DEVICE LOG PID: the person's side of a `6net login` that is
# running as PID and writing to LOG. It prints a link and a code. The person
# opens the link in the browser they are signed in with, which fills the code
# in, checks it is the one their terminal shows, and approves.
approves() {
  local who=$1 name=$2 log=$3 pid=$4 status deadline=$((SECONDS + 30))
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
}

# logs_in DEVICE WHO: `6net login` on a new device. It prints a link and a
# code. The person opens the link in the browser they are signed in with, which
# fills the code in, checks it is the one their terminal shows, and approves.
# The command then enrols the device and joins. Then the device's
# daemon is started on the identity that left, as `6net serve` would be, and
# waited for. $took is then how many seconds it was from the command to that.
logs_in() {
  local name=$1 who=$2 log=$RUN/log/login-$1.log pid code=0 began=$SECONDS deadline
  mkdir -m 700 "$RUN/dev/$name"
  (
    export TS_DEBUG_USE_DERP_HTTP=1 SIXNET_STATE_DIR=$RUN/dev/$name
    exec "$RUN/bin/6net" login --accounts-origin "$ACCOUNTS" --no-browser --label "$name"
  ) > "$log" 2>&1 &
  pid=$!
  started "dev-$name" "$pid"
  approves "$who" "$name" "$log" "$pid"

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

# logs_in_again DEVICE WHO [ARGUMENT...]: `6net login` on a device that is on
# 6net already. The person approves in their browser as for a new device.
# Where the device is the person's already, that renews its sign-in. Where
# another tenant enrolled it, the command then asks whoever is at the machine
# whether to add it to the account. Nobody is, so it is --yes or nothing. What
# it said is left in $RUN/log/add-DEVICE.log and how it ended in $code.
logs_in_again() {
  local name=$1 who=$2 log=$RUN/log/add-$1.log pid
  shift 2
  [ -e "$RUN/dev/$name/node.json" ] || fail "$name is not on 6net, so it cannot be added to anything"
  (
    export TS_DEBUG_USE_DERP_HTTP=1 SIXNET_STATE_DIR=$RUN/dev/$name
    exec "$RUN/bin/6net" login --accounts-origin "$ACCOUNTS" --no-browser --label "$name" "$@" < /dev/null
  ) > "$log" 2>&1 &
  pid=$!
  record "$pid"
  approves "$who" "$name" "$log" "$pid"
  code=0
  wait "$pid" || code=$?
}

# knows DEVICE COUNT: the device's daemon has been given a configuration that
# names that many organisations. It is what `6net status` shows, and a device
# dials from an address only once its configuration names it. $took is then
# how many seconds that was.
knows() {
  local began=$SECONDS deadline=$((SECONDS + ${3:-150})) got
  until
    got=$("$RUN/bin/6net" status --json --state-dir "$RUN/dev/$1" | jq -r '.organizations | length')
    [ "$got" = "$2" ]
  do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "$((SECONDS - began)) s on, $1's configuration names $got organisation(s) and not $2"
    sleep 1
  done
  took=$((SECONDS - began))
}

# joins_too DEVICE FILE ORIGIN [ARGUMENT...]: `6net join` with another
# organisation's enrolment, on a device that is on 6net already, naming that
# origin. Nobody is at the machine.
# What it said is left in $RUN/log/add-DEVICE.log and how it ended in $code.
# --userspace changes nothing for a device that has an identity, and one that
# had none would join in this process and claim nothing of the machine's.
joins_too() {
  local name=$1 file=$2 origin=$3
  shift 3
  [ -e "$RUN/dev/$name/node.json" ] || fail "$name is not on 6net, so it cannot be added to anything"
  code=0
  TS_DEBUG_USE_DERP_HTTP=1 SIXNET_STATE_DIR=$RUN/dev/$name \
    "$RUN/bin/6net" join --userspace --origin "$origin" --file "$file" "$@" \
    < /dev/null > "$RUN/log/add-$name.log" 2>&1 || code=$?
}

# holds DEVICE ADDRESS...: the device holds exactly these addresses. Waited
# for: an address comes and goes with the next document the device is given.
holds() {
  local name=$1 want got deadline=$((SECONDS + 60))
  shift
  want=$(printf '%s\n' "$@" | sort | tr '\n' ' ')
  until
    got=$(probe "$name" http://probe/addresses 2> /dev/null | jq -r '.[]' 2> /dev/null | sort | tr '\n' ' ')
    [ "$got" = "$want" ]
  do
    kill -0 "$(cat "$RUN/pids/dev-$name")" 2> /dev/null ||
      fail "$name's daemon stopped: $(tail -n 1 "$RUN/log/dev-$name.log" | cut -c1-260)"
    [ "$SECONDS" -lt "$deadline" ] || fail "$name holds ${got:-nothing}, and not $want"
    sleep 0.5
  done
}

# ---------------------------------------------------------------------------
# A device with no interface, as a person runs one: `6net serve --userspace`
# itself and not the probe, so that what carries a program's traffic is the
# client and nothing of the harness's.

# daemon NAME [ARGUMENTS...]: starts `6net serve --userspace` with them, on
# the device's state directory.
daemon() {
  local name=$1
  shift
  grep -c 'config rev [0-9]* applied' "$RUN/log/dev-$name.log" > "$RUN/dev/$name.applied" 2>/dev/null || true
  (
    export TS_DEBUG_USE_DERP_HTTP=1
    exec "$RUN/bin/6net" serve --userspace --state-dir "$RUN/dev/$name" "$@"
  ) >> "$RUN/log/dev-$name.log" 2>&1 &
  started "dev-$name" $!
}

# up NAME: waits for the daemon started last to have joined and to have
# applied a config document, which is when it carries anything.
up() {
  local deadline=$((SECONDS + 150)) before
  before=$(cat "$RUN/dev/$1.applied" 2>/dev/null || echo 0)
  until [ "$(grep -c 'config rev [0-9]* applied' "$RUN/log/dev-$1.log")" -gt "$before" ] &&
    "$RUN/bin/6net" status --json --state-dir "$RUN/dev/$1" | jq -er .node_id > "$RUN/dev/$1.node"; do
    [ "$SECONDS" -lt "$deadline" ] || fail "$1 did not join"
    kill -0 "$(cat "$RUN/pids/dev-$1")" 2> /dev/null || {
      spent_key "$1"
      fail "$1 stopped before it had joined: $(tail -n 1 "$RUN/log/dev-$1.log" | cut -c1-260)"
    }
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
  daemon "$name" "$@"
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
  refusal "$@"
  ok "$1"
}

refusal() {
  local what=$1 name=$2 url=$3
  shift 3
  through "$name" "$url" "$@" > /dev/null
  [ "$(cat "$RUN/curl.status")" = 97 ] ||
    fail "$what: curl ended $(cat "$RUN/curl.status") and not 97, the proxy's refusal ($(head -c 200 "$RUN/curl.error"))"
}

# declined WHAT DEVICE URL WHY [CURL-ARGUMENTS...]: refused, and by the proxy
# itself, which dialled nothing. curl is told the same of a destination the
# proxy would not dial and of one it dialled in vain, so `refused` cannot tell
# them apart. The device's log can: it gives WHY only for the first. A device
# writes only so many lines about its clients at a time, so a refusal whose
# line was held back is asked for again.
declined() {
  local what=$1 name=$2 url=$3 why=$4 deadline=$((SECONDS + 60)) seen try
  shift 4
  while :; do
    seen=$(wc -l < "$RUN/log/dev-$name.log")
    refusal "$what" "$name" "$url" "$@"
    for try in 1 2 3 4 5 6 7 8 9 10; do
      if tail -n "+$((seen + 1))" "$RUN/log/dev-$name.log" | grep -F 'socks5:' | grep -qF -- "$why"; then
        ok "$what"
        return 0
      fi
      sleep 0.2
    done
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "$what: it was refused, but the device did not say that the proxy would not dial it ($why)"
    sleep 3
  done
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
  started "dev-c3" "$pid"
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
  #
  # Each is made once the gateway has fetched for the one before. Made without
  # looking, several can reach the gateway together and cost it one fetch
  # between them, and then it is never asked for one more than it allows.
  local n=0 last cyd waits fetched deadline
  waits=$(grep -c "fetching the next at" "$RUN/log/gateway.log" || true)
  until [ "$(grep -c "fetching the next at" "$RUN/log/gateway.log")" -gt "$waits" ]; do
    n=$((n + 1))
    fetched=$(grep -c "certificate issued (an address" "$RUN/log/gateway.log" || true)
    [ "$n" -le 8 ] ||
      fail "the gateway made none of $((n + 1)) organisations made in a row wait: it has fetched $fetched certificate(s) for a new address"
    last=$(network "f-more-$n")
    place_gateway "$last"
    deadline=$((SECONDS + 30))
    until [ "$(grep -c "certificate issued (an address" "$RUN/log/gateway.log")" -gt "$fetched" ] ||
      [ "$(grep -c "fetching the next at" "$RUN/log/gateway.log")" -gt "$waits" ]; do
      [ "$SECONDS" -lt "$deadline" ] ||
        fail "30 s after organisation $((n + 2)) was made, the gateway has neither fetched a certificate for it nor said it is making it wait"
      sleep 0.2
    done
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

scenario_k() {
  local net ada bob a b socket mode
  net=$(net k-acme)
  ada=$(person k-ada "$net")
  bob=$(person k-bob "$net")
  device k2 "$net" "$bob"
  client k1 "$net" "$ada" --socks5 "127.0.0.1:$SOCKS_PORT"
  echo "socks5://127.0.0.1:$SOCKS_PORT" > "$RUN/dev/k1.proxy"
  a=$(address k1 "$net")
  b=$(address k2 "$net")
  listen k2 "$b" 8080
  listen k2 "$b" 8081
  ok "6net serve --userspace --socks5 joined as $a"

  grep -q 'with no password: any user or process on this machine can act as this device' "$RUN/log/dev-k1.log" ||
    fail "it did not say who can use a proxy on a loopback port with no password"
  ok "it says that any user or process on the machine can use a loopback port with no password"

  # What the proxy will not dial. The control plane answers on this machine,
  # so only the proxy stands between a program and it.
  curl -fsS --max-time 10 -o /dev/null "$CONTROL/healthz" || fail "the control plane does not answer directly"
  declined "an address outside 6net's range is refused, with nothing dialled: this machine" \
    k1 "$CONTROL/healthz" "refused 127.0.0.1:$CONTROL_PORT: outside"
  declined "and so is a name, which the proxy does not look up" \
    k1 "http://localhost:$CONTROL_PORT/healthz" "names are not looked up" --proxy "socks5h://127.0.0.1:$SOCKS_PORT"
  declined "and an IPv4 address written as IPv6" \
    k1 "http://[::ffff:127.0.0.1]:$CONTROL_PORT/healthz" ": outside"
  declined "and the device's own address: the proxy reaches other devices, not this machine" \
    k1 "http://[$a]:8080/" "refused [$a]:8080: it is this device's own address"

  refused "nothing is reachable through the proxy before anything is shared" k1 "http://[$b]:8080/"
  share k2 "$net" 8080 k1 > /dev/null
  carried "a program reaches the shared port through the proxy" k1 k2 "$b" 8080
  refused "a port that was not shared does not answer through it" k1 "http://[$b]:8081/"
  carried "the shared port still answers after the refusals" k1 k2 "$b" 8080

  # Again, on a unix socket and with a password.
  stops k1
  socket=$RUN/dev/k1.socks
  secret socks-k1 24
  daemon k1 --socks5 "unix:$socket" --socks5-password-file "$RUN/secrets/socks-k1"
  up k1
  mode=$(stat -c %a "$socket" 2> /dev/null || stat -f %Lp "$socket")
  [ -S "$socket" ] && [ "$mode" = 600 ] || fail "the proxy's socket has mode $mode, not 600"
  ok "started again on a unix socket, which only its owner can open (mode $mode)"

  echo "socks5://localhost$socket" > "$RUN/dev/k1.proxy"
  refused "a program without the password is refused" k1 "http://[$b]:8080/"
  printf 'proxy-user = "6net:%s"\n' "$(cat "$RUN/secrets/socks-k1")" > "$RUN/dev/k1.curlrc"
  carried "a program with the password reaches the shared port" k1 k2 "$b" 8080
  if grep -qF "$(cat "$RUN/secrets/socks-k1")" "$RUN/log/dev-k1.log"; then
    fail "the password is in the device's log"
  fi
}

scenario_l() {
  local net ada bob a b port=$LOCAL_PORT service deadline
  net=$(net l-acme)
  ada=$(person l-ada "$net")
  bob=$(person l-bob "$net")
  device l2 "$net" "$bob"
  b=$(address l2 "$net")

  # A program on this machine that knows nothing of 6net.
  "$RUN/bin/stackprobe" --answer "127.0.0.1:$port" --say "l1:$port" >> "$RUN/log/dev-l1-program.log" 2>&1 &
  started dev-l1-program $!

  # With the proxy as well, as a container that does both runs it.
  client l1 "$net" "$ada" --forward-shares --socks5 "127.0.0.1:$SOCKS_PORT"
  echo "socks5://127.0.0.1:$SOCKS_PORT" > "$RUN/dev/l1.proxy"
  a=$(address l1 "$net")
  ok "6net serve --userspace --forward-shares --socks5 joined as $a"

  blocked "nothing is reachable before anything is shared" l2 "$b" "$a" "$port"
  share l1 "$net" "$port" l2 > /dev/null
  reaches "the shared port reaches the program on this machine's port $port" l2 "$b" l1 "$a" "$port"

  # The device's own proxy is no way round. A program on this machine that
  # asked it for the device's own address would arrive at the shared port as
  # the device itself, past every rule about who may reach it.
  declined "the device's own proxy does not reach the port it shares" \
    l1 "http://[$a]:$port/" "refused [$a]:$port: it is this device's own address"

  # The control plane listens on this machine too, and nobody shared it.
  blocked "a port on this machine that was not shared stays closed" l2 "$b" "$a" "$CONTROL_PORT"

  # The proxy's port is never carried, even shared: a peer that reached it
  # would leave through this device as this device.
  share l1 "$net" "$SOCKS_PORT" l2 > /dev/null
  deadline=$((SECONDS + 30))
  until grep -qF "share: [$a]:$SOCKS_PORT is not carried, it is this node's own SOCKS5 port" "$RUN/log/dev-l1.log"; do
    [ "$SECONDS" -lt "$deadline" ] || fail "the device did not say that it does not carry its proxy's port"
    sleep 0.3
  done
  if grep -qF "share: carrying [$a]:$SOCKS_PORT " "$RUN/log/dev-l1.log"; then
    fail "the device carries its own proxy's port to a peer"
  fi
  ok "the proxy's own port is not carried when it is shared, and the device says why"

  service=$(api_ok GET "/networks/$net/services" |
    jq -er --arg n "$(node l1)" --argjson p "$port" '.services[] | select(.node_id == $n and .port == $p) | .id')
  api_ok DELETE "/networks/$net/services/$service" > /dev/null
  blocked "the port closes when the share is removed" l2 "$b" "$a" "$port"
  deadline=$((SECONDS + 30))
  until grep -qF "share: [$a]:$port is no longer shared, closed" "$RUN/log/dev-l1.log"; do
    [ "$SECONDS" -lt "$deadline" ] || fail "the device did not say that it stopped carrying the port"
    sleep 0.3
  done
  ok "the device stopped carrying it, and says so"

  share l1 "$net" "$port" l2 > /dev/null
  reaches "shared again, it answers again" l2 "$b" l1 "$a" "$port"

  # The same device without --forward-shares: the share and the path are
  # still there, and nothing on the machine can hear them.
  stops l1
  daemon l1
  up l1
  blocked "without --forward-shares the same share reaches nothing" l2 "$b" "$a" "$port"
}

# claim NODE: the tenant's claim on the device as the control plane has it,
# as "<when it lapses, to the second, or null> <whether it has>".
claim() {
  api_ok GET "/nodes/$1" |
    jq -er '"\(.claim_expires_at | if . then sub("\\.[0-9]+Z$"; "Z") else . end) \(.claim_lapsed)"'
}

scenario_m() {
  local net ada bob a b node pid at deadline lapsed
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

  closes "the claim was given 20 seconds" m1 "$a" "$b" 8080
  lapsed=$((took - 20))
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

# leaves_beside DEVICE ROOT [DIR LOG]: what `6net leave` does on a machine
# whose installed 6net service is the unit under ROOT, a directory of the
# run's that stands for /. The client reads the unit and decides what to do
# about the service, and then withdraws the device. The probe uninstalls
# nothing: where the client decides to, the probe refuses, and nothing is
# withdrawn. DIR is the device's state directory by another path, and LOG the
# name of that run's log.
leaves_beside() {
  "$RUN/bin/stackprobe" --leave --state-dir "${3:-$RUN/dev/$1}" --service-root "$2" \
    > "$RUN/log/leave-${4:-$1}.log" 2>&1
}

scenario_n() {
  local net kay root unit
  net=$(net n-acme)
  kay=$(person n-kay "$net")
  device n1 "$net" "$kay"
  stops n1
  root=$RUN/root-n

  # The service the machine has installed runs this device's own directory.
  # Leaving has to stop it first, as it always has.
  "$RUN/bin/stackprobe" --write-unit --service-root "$root" --state-dir "$RUN/dev/n1" ||
    fail "the unit 6net install writes could not be written"
  unit=$(find "$root" -type f)
  [ "$(echo "$unit" | wc -l)" -eq 1 ] && grep -q -- '--state-dir' "$unit" ||
    fail "no unit was written under $root"
  if leaves_beside n1 "$root"; then
    fail "the service runs the device's own directory, and leave did not go to uninstall it"
  fi
  grep -q 'would be uninstalled' "$RUN/log/leave-n1.log" ||
    fail "leave stopped, and not at the uninstall: $(tail -n 1 "$RUN/log/leave-n1.log" | cut -c1-260)"
  [ -e "$RUN/dev/n1/node.json" ] || fail "the uninstall did not happen, and the identity is gone"
  node_named "$net" n1 > /dev/null || fail "the uninstall did not happen, and the device was revoked"
  ok "a service installed on the device's own directory: leave goes to uninstall it, and withdraws nothing until it has"

  # The same directory by another path, with a link on the way to it. Read as
  # another directory, the device would be withdrawn and the service left
  # behind, running nothing.
  ln -s dev "$RUN/by-link"
  if leaves_beside n1 "$root" "$RUN/by-link/n1" n1-by-link; then
    fail "the device's directory was given by a path with a link in it, and leave took it for another"
  fi
  grep -q 'would be uninstalled' "$RUN/log/leave-n1-by-link.log" ||
    fail "leave by a path with a link in it stopped, and not at the uninstall: $(tail -n 1 "$RUN/log/leave-n1-by-link.log" | cut -c1-260)"
  [ -e "$RUN/dev/n1/node.json" ] || fail "leave stopped at the uninstall, and the identity is gone"
  node_named "$net" n1 > /dev/null || fail "leave stopped at the uninstall, and the device was revoked"
  rm "$RUN/by-link"
  ok "the same directory by a path with a symbolic link in it: it is still the service's, and nothing is withdrawn"

  # A directory that is itself a link is one nothing is written through, so
  # the device could not be withdrawn from it. That is said before the
  # service is looked at, and not after it has been removed.
  ln -s n1 "$RUN/dev/n1-link"
  if leaves_beside n1-link "$root"; then
    fail "the state directory was a symbolic link, and the device left through it"
  fi
  grep -q 'symbolic link' "$RUN/log/leave-n1-link.log" ||
    fail "leave of a linked directory stopped, and not because it is one: $(tail -n 1 "$RUN/log/leave-n1-link.log" | cut -c1-260)"
  grep -q 'would be uninstalled' "$RUN/log/leave-n1-link.log" &&
    fail "leave of a linked directory went to uninstall the service before it refused"
  [ -e "$RUN/dev/n1/node.json" ] || fail "a linked directory was refused, and the identity is gone"
  node_named "$net" n1 > /dev/null || fail "a linked directory was refused, and the device was revoked"
  rm "$RUN/dev/n1-link"
  ok "a state directory that is itself a symbolic link: refused before the service is touched, and nothing is withdrawn"

  # A second device, whose daemon is started by a path that is its directory
  # with `x/..` in it, where x is a link. To the system that path leads
  # somewhere else: `..` after a link is the directory above where the link
  # leads. A state directory is not read that way. The path is made plain
  # where it is taken, so the daemon's identity is in the directory beside
  # x, and that is the directory a service on that path runs.
  #
  # The harness's daemon holds its directory as `6net serve` does, and takes
  # it by the plain path: started on the path as given, it would be refused
  # before it joined. There is no step here that shows `leave` refused as
  # busy while that daemon runs; that is the client's own tests'.
  local roundabout=$RUN/dev/x/../n2
  mkdir -p "$RUN/far/sub"
  ln -s "$RUN/far/sub" "$RUN/dev/x"
  echo "$roundabout" > "$RUN/dev/n2.given"
  device n2 "$net" "$kay"
  [ -e "$RUN/dev/n2/node.json" ] || fail "a daemon started on $roundabout does not keep its identity in $RUN/dev/n2"
  [ ! -e "$RUN/far/n2" ] || fail "a daemon started on $roundabout made $RUN/far/n2, where the link and .. lead"
  node_named "$net" n2 > /dev/null || fail "a daemon started on $roundabout did not join as n2"
  stops n2
  # The unit install writes for that path names the plain one.
  "$RUN/bin/stackprobe" --write-unit --service-root "$root" --state-dir "$roundabout" ||
    fail "the unit 6net install writes could not be written"
  grep -q -- "$RUN/dev/n2" "$unit" || fail "the unit written for $roundabout does not name $RUN/dev/n2"
  grep -q -- "$RUN/dev/x" "$unit" && fail "the unit written for $roundabout names the path as it was given"
  # And it is this device's service, by either way of writing the path.
  if leaves_beside n2 "$root"; then
    fail "the service runs the second device's directory, and leave did not go to uninstall it"
  fi
  grep -q 'would be uninstalled' "$RUN/log/leave-n2.log" ||
    fail "leave of the second device stopped, and not at the uninstall: $(tail -n 1 "$RUN/log/leave-n2.log" | cut -c1-260)"
  if leaves_beside n2 "$root" "$roundabout" n2-roundabout; then
    fail "the service runs the second device's directory, and leave by the path it was started with did not go to uninstall it"
  fi
  grep -q 'would be uninstalled' "$RUN/log/leave-n2-roundabout.log" ||
    fail "leave by the path the daemon was started with stopped, and not at the uninstall: $(tail -n 1 "$RUN/log/leave-n2-roundabout.log" | cut -c1-260)"
  [ -e "$RUN/dev/n2/node.json" ] || fail "leave stopped at the uninstall, and the second device's identity is gone"
  node_named "$net" n2 > /dev/null || fail "leave stopped at the uninstall, and the second device was revoked"
  [ ! -e "$RUN/far/n2" ] || fail "leave made $RUN/far/n2, where the link and .. lead"
  rm "$RUN/dev/x"
  ok "a daemon started by a path with .. after a link: its identity is in the plain path's directory, and a service on that path is its own"

  # The machine's service runs another directory, as it does on a machine
  # that is a 6net device itself and also keeps this one.
  "$RUN/bin/stackprobe" --write-unit --service-root "$root" --state-dir /var/lib/6net ||
    fail "the unit 6net install writes could not be written"
  cp "$unit" "$RUN/root-n.before"
  leaves_beside n1 "$root" || fail "the device could not leave: $(tail -n 1 "$RUN/log/leave-n1.log" | cut -c1-260)"
  grep -q 'another state directory' "$RUN/log/leave-n1.log" ||
    fail "leave did not say that it left the installed service alone"
  [ ! -e "$RUN/dev/n1/node.json" ] || fail "the device left, and its identity is still there"
  node_named "$net" n1 > /dev/null && fail "the device left, and the control plane still lists it as active"
  cmp -s "$unit" "$RUN/root-n.before" || fail "the installed service's unit was changed"
  ok "a service installed on another directory: the device leaves, the control plane lists it no longer, and the service's unit is as it was"
}

scenario_p() {
  local net ada bob cy a b c a2 c2 slug node1 node3 pid1 pid3 status
  net=$(net p-acme)
  ada=$(person p-ada "$net")
  bob=$(person p-bob "$net")
  cy=$(person p-cy "$net")
  device p1 "$net" "$ada"
  device p2 "$net" "$bob"
  a=$(address p1 "$net")
  b=$(address p2 "$net")
  node1=$(node p1)
  pid1=$(cat "$RUN/pids/dev-p1")
  listen p2 "$b" 8080
  listen p2 "$b" 8081
  listen p1 "$a" 8082
  share p2 "$net" 8080 p1 > /dev/null
  share p1 "$net" 8082 p2 > /dev/null
  reaches "before: a device of the scripted tenant reaches its peer" p1 "$a" p2 "$b" 8080
  reaches "and is reached by it" p2 "$b" p1 "$a" 8082

  signs_in p-pat
  logs_in p3 p-pat
  c=$(held p3)
  slug=$(personal p3)
  node3=$(node p3)
  pid3=$(cat "$RUN/pids/dev-p3")
  listen p3 "$c" 8080
  account p3 share 8080 --org "$slug" --kind ssh > /dev/null || fail "6net share was refused"
  TENANT=accounts api GET "/nodes/$node1" > /dev/null
  [ "$(cat "$RUN/api.status")" = 404 ] ||
    fail "before it was added, the accounts tenant was answered $(cat "$RUN/api.status") for the scripted tenant's device"

  # One order: enrolled by an organisation, then added to a person's account
  # with `6net login`, while its daemon runs. Nobody is at the machine to be
  # asked, so without --yes it is not added, and the login it made is ended.
  logs_in_again p1 p-pat
  [ "$code" = 2 ] || fail "6net login without --yes, with nobody to ask, ended with exit code $code: $(tail -n 1 "$RUN/log/add-p1.log" | cut -c1-260)"
  grep -q 'pass --yes to agree' "$RUN/log/add-p1.log" || fail "6net login did not say that it needs --yes"
  grep -q 'the new login was ended' "$RUN/log/add-p1.log" || fail "6net login did not end the login nobody agreed to"
  [ ! -e "$RUN/dev/p1/auth.json" ] || fail "a login nobody agreed to was written down"
  holds p1 "$a"
  ok "6net login on a device another tenant enrolled, with nobody to ask and no --yes: not added, and the login is ended"

  logs_in_again p1 p-pat --yes
  [ "$code" = 0 ] || fail "6net login --yes ended with exit code $code: $(tail -n 1 "$RUN/log/add-p1.log" | cut -c1-260)"
  grep -q "This machine ($node1) was added to the account as p1 and keeps what it already belonged to" "$RUN/log/add-p1.log" ||
    fail "6net login did not say that the machine was added: $(tail -n 3 "$RUN/log/add-p1.log" | cut -c1-400)"
  grep -q "($slug)" "$RUN/log/add-p1.log" || fail "6net login did not name the organisation the machine would be added to"
  [ "$(jq -r .node_id "$RUN/dev/p1/node.json")" = "$node1" ] || fail "the device's identity changed"
  kill -0 "$pid1" 2> /dev/null || fail "the device's daemon stopped"
  a2=$(account p1 devices --json | jq -er --arg n "$node1" '.devices[] | select(.node_id == $n and .this_device) | .addresses[0].address') ||
    fail "6net devices does not list the machine as this device of the account"
  holds p1 "$a" "$a2"
  [ "${a2%:*}" = "${c%:*}" ] || fail "the address it gained, $a2, is not in the person's organisation, where $c is"
  ok "with --yes it is added as the device it is: the same node and daemon, $a as before and now $a2 in $slug"
  TENANT=accounts api_ok GET "/nodes/$node1" > /dev/null
  ok "the control plane now tells both tenants about the device"
  knows p1 2
  note "its daemon was given the configuration that names both ${took}s later (scenario q is about how long that is)"
  reaches "it reaches the person's other device, from its address there" p1 "$a2" p3 "$c" 8080
  reaches "and still reaches its peer in the organisation that enrolled it" p1 "$a" p2 "$b" 8080
  blocked "that peer and the person's other device share nothing, and reach nothing" p2 "$b" "$c" 8080

  # The other order: joined with `6net login`, then given an organisation's
  # enrolment with `6net join`. The origin named is the one the device holds
  # already, the accounts service's. Scenario r names the organisation's.
  api_ok POST "/networks/$net/members/$cy/enrollments" '{"label": "p3"}' > "$RUN/dev/p3.second"
  joins_too p3 "$RUN/dev/p3.second" "$ACCOUNTS"
  [ "$code" = 2 ] || fail "6net join without --yes, with nobody to ask, ended with exit code $code: $(tail -n 1 "$RUN/log/add-p3.log" | cut -c1-260)"
  grep -q 'this machine is on 6net already' "$RUN/log/add-p3.log" && grep -q 'pass --yes to agree' "$RUN/log/add-p3.log" ||
    fail "6net join did not say that the machine is on 6net and that it needs --yes"
  holds p3 "$c"
  ok "6net join on a device that logged in, with nobody to ask and no --yes: not added"

  joins_too p3 "$RUN/dev/p3.second" "$ACCOUNTS" --yes
  [ "$code" = 0 ] || fail "6net join --yes ended with exit code $code: $(tail -n 1 "$RUN/log/add-p3.log" | cut -c1-260)"
  grep -q "This machine ($node3) was added to network $net. It keeps what it already belonged to" "$RUN/log/add-p3.log" ||
    fail "6net join did not say that the machine was added: $(tail -n 3 "$RUN/log/add-p3.log" | cut -c1-400)"
  [ "$(jq -r .node_id "$RUN/dev/p3/node.json")" = "$node3" ] || fail "the device's identity changed"
  kill -0 "$pid3" 2> /dev/null || fail "the device's daemon stopped"
  c2=$(address_when_added p3 "$net")
  holds p3 "$c" "$c2"
  ok "with --yes the enrolment the refusal left unused adds it: the same node and daemon, $c as before and now $c2"
  knows p3 2
  note "its daemon was given the configuration that names both ${took}s later"
  share p2 "$net" 8081 p3 > /dev/null
  reaches "it reaches a peer in the organisation it was added to, from its address there" p3 "$c2" p2 "$b" 8081
  reaches "and is still reached in the person's own" p1 "$a2" p3 "$c" 8080

  # `6net leave` removes a device everywhere. On one that more than one tenant
  # holds it asks first, and with nobody to ask it refuses, before it looks at
  # the machine's installed service. It is the one place the command itself is
  # run, and only where the run was told the machine has no 6net of its own:
  # were this check to fail, the command would go on to that service.
  if [ "${STACK_LEAVE_COMMAND:-}" = 1 ]; then
    status=0
    SIXNET_STATE_DIR=$RUN/dev/p1 "$RUN/bin/6net" leave < /dev/null > "$RUN/log/leave-p1.log" 2>&1 || status=$?
    [ "$status" = 2 ] || fail "6net leave without --yes, with nobody to ask, ended with exit code $status: $(tail -n 1 "$RUN/log/leave-p1.log" | cut -c1-260)"
    grep -q 'This machine was added to 6net 2 times' "$RUN/log/leave-p1.log" &&
      grep -q 'Nothing was removed: there is no terminal to ask on. Pass --yes' "$RUN/log/leave-p1.log" ||
      fail "6net leave did not say what the machine belongs to and that nothing was removed: $(tail -n 3 "$RUN/log/leave-p1.log" | cut -c1-400)"
    [ "$(jq -r .node_id "$RUN/dev/p1/node.json")" = "$node1" ] || fail "6net leave refused, and the identity is gone"
    kill -0 "$pid1" 2> /dev/null || fail "6net leave refused, and the device's daemon stopped"
    holds p1 "$a" "$a2"
    ok "6net leave on it, with nobody to ask and no --yes: refuses, says what it was added to, and removes nothing"
  else
    note "6net leave refusing without --yes was not run: this machine may have a 6net of its own (STACK_LEAVE_COMMAND=1 runs it)"
  fi

  # Each tenant takes back what it gave, and only that. First the tenant that
  # enrolled the first device.
  api_ok DELETE "/nodes/$node1" > /dev/null
  holds p1 "$a2"
  kill -0 "$pid1" 2> /dev/null || fail "the device's daemon stopped when one tenant released it"
  node_named "$net" p1 > /dev/null && fail "the scripted tenant released the device, and still lists it as active"
  [ "$(client_state p1)" = live ] || fail "released by one tenant, 6net status says $(client_state p1)"
  blocked "released by the tenant that enrolled it, it is out of that organisation" p2 "$b" "$a" 8082
  reaches "and is still in the person's, on the address it had there" p1 "$a2" p3 "$c" 8080
  [ "$(account p3 devices --json | jq --arg n "$node1" '[.devices[] | select(.node_id == $n and (.removing | not))] | length')" = 1 ] ||
    fail "the account no longer lists the device the other tenant released"
  knows p1 1
  ok "its daemon never stopped, 6net status says live and names the one organisation, and the account still lists it"

  # Then the person, on their home page, the device that logged in first.
  [ "$(page p-pat /)" = 200 ] || fail "the home page did not load"
  status=$(submit p-pat "/devices/$node3/remove")
  [ "$status" = 302 ] || fail "removing the device answered $status"
  holds p3 "$c2"
  kill -0 "$pid3" 2> /dev/null || fail "the device's daemon stopped when the person removed it from their account"
  reaches "removed from the person's account, it is still in the organisation it was added to" p3 "$c2" p2 "$b" 8081
  unlisted p-pat p3 p1
  [ "$(client_state p3)" = live ] || fail "removed from the account, 6net status says $(client_state p3)"
  knows p3 1
  ok "its daemon never stopped, 6net status says live and names the one organisation, and the home page and 6net devices no longer list it"
}

scenario_q() {
  local net ada a node
  net=$(net q-acme)
  ada=$(person q-ada "$net")
  device q1 "$net" "$ada"
  a=$(address q1 "$net")
  node=$(node q1)
  signs_in q-quin
  logs_in q2 q-quin
  logs_in_again q1 q-quin --yes
  [ "$code" = 0 ] || fail "6net login --yes ended with exit code $code: $(tail -n 1 "$RUN/log/add-q1.log" | cut -c1-260)"
  ok "a device an organisation enrolled is added to a person's account while its daemon runs"

  # It was left for the daemon, which holds the state directory, and the
  # daemon presented it: the command did not bring the node up a second time.
  grep -q 'attach: enrolment .*: attached' "$RUN/log/dev-q1.log" ||
    fail "the daemon's log does not say that it presented the enrolment: $(tail -n 3 "$RUN/log/dev-q1.log" | cut -c1-400)"
  ok "the daemon presented the enrolment that 6net login left for it"

  # The control plane writes the device's new configuration as it is added,
  # and a device's poll for it is answered within a second of a change.
  knows q1 2 30
  ok "its daemon was given the configuration that names both organisations ${took}s later"
}

scenario_r() {
  local net cy bob node pid a a2 b
  net=$(net r-acme)
  cy=$(person r-cy "$net")
  bob=$(person r-bob "$net")
  signs_in r-rae
  logs_in r1 r-rae
  node=$(node r1)
  pid=$(cat "$RUN/pids/dev-r1")
  # Read before the join: it is the one address the device holds until then.
  a=$(held r1)
  device r2 "$net" "$bob"
  b=$(address r2 "$net")
  listen r2 "$b" 8080

  # The organisation's administrator hands over an enrolment and the origin
  # that goes with it, as for a device that is new. Here that origin is the
  # control plane's own, and the one the device holds is the accounts
  # service's: two tenants of one 6net. The device keeps the one it holds,
  # and is told so.
  api_ok POST "/networks/$net/members/$cy/enrollments" '{"label": "r1"}' > "$RUN/dev/r1.second"
  joins_too r1 "$RUN/dev/r1.second" "$CONTROL" --yes
  [ "$code" = 0 ] ||
    fail "6net join --origin $CONTROL --yes ended with exit code $code: $(tail -n 1 "$RUN/log/add-r1.log" | cut -c1-260)"
  grep -qF "This machine keeps the origin it has ($ACCOUNTS). The one given ($CONTROL) is not used." "$RUN/log/add-r1.log" ||
    fail "6net join did not say that the machine keeps its origin: $(head -n 3 "$RUN/log/add-r1.log" | cut -c1-400)"
  grep -q "This machine ($node) was added to network $net. It keeps what it already belonged to" "$RUN/log/add-r1.log" ||
    fail "6net join did not say that the machine was added: $(tail -n 3 "$RUN/log/add-r1.log" | cut -c1-400)"
  [ "$(jq -r .node_id "$RUN/dev/r1/node.json")" = "$node" ] || fail "the device's identity changed"
  [ "$(jq -r .origin "$RUN/dev/r1/node.json")" = "$ACCOUNTS" ] ||
    fail "the device holds the origin $(jq -r .origin "$RUN/dev/r1/node.json"), and not the one it had, $ACCOUNTS"
  kill -0 "$pid" 2> /dev/null || fail "the device's daemon stopped"
  a2=$(address_when_added r1 "$net")
  holds r1 "$a" "$a2"
  ok "a device that logged in is added with an organisation's enrolment and the organisation's origin: the same node and daemon, $a as before and now $a2"
  ok "it is told that it keeps the origin it has, and holds it still"

  knows r1 2
  share r2 "$net" 8080 r1 > /dev/null
  reaches "it reaches a peer in the organisation it was added to, from its address there" r1 "$a2" r2 "$b" 8080
}

# sign_in_until DEVICE TIME: the device's sign-in, moved to lapse at TIME. A
# sign-in lasts a whole number of days (DEVICE_SIGN_IN_DAYS), which no run can
# wait out, so this is the one place the harness writes what a service keeps:
# the time in the accounts service's row for the device, marked as not sent
# yet, and the control plane's claim left with no expiry. That is a device
# from before there was any expiry, as accounts' own end-to-end test makes
# one. What follows is the services' own doing.
sign_in_until() {
  TENANT=accounts api_ok PUT "/nodes/$(node "$1")/claim-expiry" '{"expires_at": null}' > /dev/null
  NODE=$(node "$1") LAPSES=$2 accounts_run bin/sixnet_accounts eval '
    Application.load(:sixnet_accounts)
    {:ok, 1, _started} =
      Ecto.Migrator.with_repo(SixnetAccounts.Repo, fn repo ->
        repo.query!(
          "UPDATE devices SET sign_in_expires_at = ($1::text)::timestamptz AT TIME ZONE $2, " <>
            "sign_in_expiry_send = $3 WHERE node_id = $4 AND removed_at IS NULL",
          [System.fetch_env!("LAPSES"), "UTC", "set", Ecto.UUID.dump!(System.fetch_env!("NODE"))]
        ).num_rows
      end)' > "$RUN/log/sign-in-$1.log" 2>&1 ||
    fail "the device's sign-in could not be moved: $(tail -n 1 "$RUN/log/sign-in-$1.log" | cut -c1-260)"
}

# sign_in DEVICE: what the control plane holds for the accounts service's
# claim on the device: the days it has left, to a hundredth, and whether it
# has lapsed.
sign_in() {
  TENANT=accounts api_ok GET "/nodes/$(node "$1")" | jq -er '
    "\((.claim_expires_at | sub("\\.[0-9]+Z$"; "Z") | fromdate) - now | . / 864 | round / 100) \(.claim_lapsed)"'
}

# listed DEVICE BY: whether BY's `6net devices` says DEVICE's sign-in has expired
listed() {
  account "$2" devices --json | jq -er --arg n "$(node "$1")" '.devices[] | select(.node_id == $n) | .expired // false'
}

scenario_s() {
  local net bob cy a b c a2 slug node pid at began deadline sent
  signs_in s-sam
  logs_in s1 s-sam
  logs_in s2 s-sam
  a=$(held s1)
  b=$(held s2)
  slug=$(personal s1)
  node=$(node s1)
  pid=$(cat "$RUN/pids/dev-s1")
  listen s2 "$b" 8080
  listen s1 "$a" 8081
  account s2 share 8080 --org "$slug" --kind ssh > /dev/null || fail "6net share was refused"
  account s1 share 8081 --org "$slug" --kind ssh > /dev/null || fail "6net share was refused"
  reaches "before: the device reaches its person's other device" s1 "$a" s2 "$b" 8080
  reaches "and is reached by it" s2 "$b" s1 "$a" 8081

  # Its other organisation is the scripted tenant's, which gives its claim no
  # expiry.
  net=$(net s-acme)
  bob=$(person s-bob "$net")
  cy=$(person s-cy "$net")
  device s3 "$net" "$bob"
  c=$(address s3 "$net")
  api_ok POST "/networks/$net/members/$cy/enrollments" '{"label": "s1"}' > "$RUN/dev/s1.second"
  joins_too s1 "$RUN/dev/s1.second" "$ACCOUNTS" --yes
  [ "$code" = 0 ] || fail "6net join --yes ended with exit code $code: $(tail -n 1 "$RUN/log/add-s1.log" | cut -c1-260)"
  a2=$(address_when_added s1 "$net")
  holds s1 "$a" "$a2"
  knows s1 2
  listen s3 "$c" 8080
  listen s1 "$a2" 8082
  share s3 "$net" 8080 s1 > /dev/null
  share s1 "$net" 8082 s3 > /dev/null
  reaches "it is added to an organisation of the scripted tenant's, and reaches a peer there" s1 "$a2" s3 "$c" 8080
  reaches "and is reached by it" s3 "$c" s1 "$a2" 8082
  reaches "and still reaches its person's other device" s1 "$a" s2 "$b" 8080

  [ "$(sign_in s1)" = "180 false" ] ||
    fail "the accounts service's claim on the device has $(sign_in s1) (days left, lapsed), and not 180 days"
  [ "$(claim "$node")" = "null false" ] || fail "the scripted tenant's claim on the device is $(claim "$node")"
  [ "$(listed s1 s2)" = false ] || fail "6net devices says the sign-in has expired already"
  ok "the sign-in it joined with lasts 180 days at the control plane, and the scripted tenant's claim has no expiry"

  at=$(jq -rn 'now + 70 | todate')
  sign_in_until s1 "$at"
  account s1 orgs > /dev/null 2> "$RUN/log/orgs-s1.log" ||
    fail "before its sign-in lapsed the device's saved login was refused: $(head -c 260 "$RUN/log/orgs-s1.log")"
  began=$SECONDS deadline=$((SECONDS + 68))
  until [ "$(TENANT=accounts claim "$node" | cut -d' ' -f1)" = "$at" ]; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "the accounts service did not tell the control plane when the sign-in lapses: its claim is $(TENANT=accounts claim "$node")"
    sleep 1
  done
  sent=$((SECONDS - began))
  ok "the sign-in is set to lapse in 70 seconds, and the accounts service tells the control plane ${sent}s later"

  # From that instant the accounts service refuses the login the device saved.
  until [ "$(jq -rn --arg t "$at" 'now >= ($t | fromdate)')" = true ]; do sleep 0.5; done
  code=0
  account s1 orgs > "$RUN/log/orgs-s1.log" 2>&1 || code=$?
  [ "$code" != 0 ] || fail "the accounts service still answers the device's saved login after its sign-in lapsed"
  grep -q "this device's sign-in has expired; sign in again with \`6net login\`" "$RUN/log/orgs-s1.log" ||
    fail "6net orgs does not say the sign-in has expired: $(head -c 260 "$RUN/log/orgs-s1.log")"
  ok "at that time 6net orgs on the device is refused (exit $code), and says to sign in again with 6net login"

  # The paths close with the next document each end is given, which the
  # control plane writes within a minute. The two ends are not given theirs
  # together.
  began=$SECONDS
  closes "its sign-in lapsed" s1 "$a" "$b" 8080
  blocked "${took}s after, the device reaches nothing in its person's organisation" s1 "$a" "$b" 8080
  closes "its sign-in lapsed" s2 "$b" "$a" 8081
  blocked "and $((SECONDS - began))s after, nothing there reaches it" s2 "$b" "$a" 8081
  holds s1 "$a2"
  reaches "in its other organisation it reaches its peer as before" s1 "$a2" s3 "$c" 8080
  reaches "and is reached by it" s3 "$c" s1 "$a2" 8082
  [ "$(TENANT=accounts claim "$node")" = "$at true" ] ||
    fail "the control plane has the accounts service's claim as $(TENANT=accounts claim "$node")"
  [ "$(claim "$node")" = "null false" ] || fail "the scripted tenant's claim on the device is $(claim "$node")"

  kill -0 "$pid" 2> /dev/null || fail "the device's daemon stopped when its sign-in lapsed"
  deadline=$((SECONDS + 60))
  until [ "$("$RUN/bin/6net" status --json --state-dir "$RUN/dev/s1" | jq -r '[.sign_in_expired[]?.org] | join(" ")')" = "$slug" ]; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "6net status does not say the sign-in to $slug has expired: $("$RUN/bin/6net" status --json --state-dir "$RUN/dev/s1" | head -c 300)"
    sleep 1
  done
  knows s1 1
  note "its daemon was given the configuration without the organisation $((SECONDS - began))s after the sign-in lapsed"
  [ "$(listed s1 s2)" = true ] || fail "6net devices on the person's other device does not say the sign-in has expired"
  [ "$(page s-sam /)" = 200 ] || fail "the home page did not load"
  grep -q "Sign-in expired. Run 6net login on this device to bring it back." "$RUN/web/s-sam.page" ||
    fail "the home page does not say the device's sign-in has expired"
  ok "its daemon keeps running; 6net status, 6net devices and the person's home page each say the sign-in has expired"

  # Renewed the way each of them says: 6net login on the device, approved in
  # the person's browser. There is nothing to agree to, so no --yes.
  logs_in_again s1 s-sam
  [ "$code" = 0 ] || fail "6net login ended with exit code $code: $(tail -n 1 "$RUN/log/add-s1.log" | cut -c1-260)"
  grep -q "(device $node rebound)" "$RUN/log/add-s1.log" ||
    fail "6net login does not say the device is the one it was: $(tail -n 1 "$RUN/log/add-s1.log" | cut -c1-260)"
  began=$SECONDS deadline=$((SECONDS + 70))
  until [ "$(sign_in s1)" = "180 false" ]; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "70 s after 6net login the accounts service's claim has $(sign_in s1) (days left, lapsed)"
    sleep 1
  done
  ok "6net login on the device renews it: $((SECONDS - began))s later the control plane holds 180 days again"

  holds s1 "$a" "$a2"
  knows s1 2 30
  reaches "the device reaches its person's other device again" s1 "$a" s2 "$b" 8080
  reaches "and is reached again" s2 "$b" s1 "$a" 8081
  reaches "and its other organisation is as it was" s1 "$a2" s3 "$c" 8080
  kill -0 "$pid" 2> /dev/null || fail "the device's daemon stopped"
  account s1 orgs > /dev/null 2> "$RUN/log/orgs-s1.log" ||
    fail "after 6net login the device's login is refused: $(head -c 260 "$RUN/log/orgs-s1.log")"
  [ "$(listed s1 s2)" = false ] || fail "6net devices still says the sign-in has expired"
  deadline=$((SECONDS + 60))
  until [ "$("$RUN/bin/6net" status --json --state-dir "$RUN/dev/s1" | jq -r '.sign_in_expired | length')" = 0 ]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "6net status still says a sign-in has expired"
    sleep 1
  done
  ok "with the addresses it had and the daemon that never stopped; 6net orgs answers, and nothing says expired"
}

# shown NETWORK NODE: what the tenant that asks is shown of the device in its
# organisation, `GET /networks/N/nodes/ID/world`: the device's configuration
# and its rules, each with its revision and the time it was made. Waited for
# until two readings three seconds apart are the same, so that one taken just
# after a change is not a reading of the change half made.
shown() {
  local last='' now deadline=$((SECONDS + 60))
  until
    now=$(api_ok GET "/networks/$1/nodes/$2/world" | jq -S .)
    [ "$now" = "$last" ]
  do
    [ "$SECONDS" -lt "$deadline" ] || fail "what a tenant is shown of the device did not stay the same for three seconds in a minute"
    last=$now
    sleep 3
  done
  printf '%s\n' "$now"
}

# lapses NODE TIME: waits, two minutes at most, for the control plane to say
# that the asking tenant's claim on the device, given that time, has lapsed.
# A job for the claim's own deadline records that, and one that runs every
# minute records what such a job missed. $took is then how many seconds it was.
lapses() {
  local began=$SECONDS deadline=$((SECONDS + 120))
  until [ "$(claim "$1")" = "$2 true" ]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "120 s on, the control plane has the claim that lapses at $2 as $(claim "$1")"
    sleep 1
  done
  took=$((SECONDS - began))
}

# lapse_recorded NODE: when the control plane recorded the lapse of the one
# claim on the device that has lapsed, in seconds since 1970. The API says that
# a claim has lapsed from the instant of its time, recorded or not, and a
# connection's limit is counted from the record, so it is read from the stack's
# own control database, as rendered reads. Waited for a minute and a half: the
# job that records what a claim's own job missed runs every minute.
lapse_recorded() {
  local at deadline=$((SECONDS + 90))
  until
    at=$(NODE=$1 control_eval '
      {:ok, rows, _started} =
        Ecto.Migrator.with_repo(Sixnet.Repo, fn repo ->
          repo.query!(
            "SELECT extract(epoch FROM lapsed_at)::text FROM node_claims WHERE node_id = $1 AND ended_at IS NULL AND lapsed_at IS NOT NULL",
            [Ecto.UUID.dump!(System.fetch_env!("NODE"))]
          ).rows
        end)
      IO.puts(["lapsed_at=" | List.flatten(rows)])' 2> /dev/null | sed -n 's/^lapsed_at=//p')
    [ -n "$at" ]
  do
    [ "$SECONDS" -lt "$deadline" ] || fail "90 s on, the control plane has not recorded the lapse of a claim on the device"
    sleep 1
  done
  printf '%s\n' "$at"
}

# held_until_withdrawn NAME: the stream flowed until $withdrawn: each end had
# a line in the three seconds before it or since, and no error before it.
held_until_withdrawn() {
  jq -es --argjson w "$withdrawn" 'length == 2 and all(.[];
      .last_rx_at > $w - 3 and ([(.read_err_at // empty), (.write_err_at // empty)] | all(. >= $w)))' \
    "$RUN/streams/$1.dial.json" "$RUN/streams/$1.listen.json" > /dev/null 2>&1 ||
    fail "the stream $1 did not flow until access to it was withdrawn: $(ends "$1")"
}

# unchanged WHAT BEFORE NOW: the two readings are the same, to the byte.
unchanged() {
  cmp -s "$2" "$3" || fail "$1: $(jq -rn --slurpfile was "$2" --slurpfile is "$3" '
    def brief: "gateway \(.config.rendered.gateway.address // "none"), revision \(.config.revision) of its configuration and \(.world.revision) of its rules";
    "it was shown \($was[0] | brief), and is now shown \($is[0] | brief)"')"
}

scenario_u() {
  local net anet ada bob a b c a2 slug node pid at late withdrawn
  net=$(net u-acme)
  ada=$(person u-ada "$net")
  bob=$(person u-bob "$net")
  device u1 "$net" "$ada"
  device u2 "$net" "$bob"
  a=$(address u1 "$net")
  b=$(address u2 "$net")
  node=$(node u1)
  pid=$(cat "$RUN/pids/dev-u1")
  listen u2 "$b" 8080
  share u2 "$net" 8080 u1 > /dev/null
  reaches "before: a device of the scripted tenant reaches its peer" u1 "$a" u2 "$b" 8080
  signs_in u-pat
  logs_in u3 u-pat
  c=$(held u3)
  slug=$(personal u3)
  listen u3 "$c" 8080
  account u3 share 8080 --org "$slug" --kind ssh > /dev/null || fail "6net share was refused"
  logs_in_again u1 u-pat --yes
  [ "$code" = 0 ] || fail "6net login --yes ended with exit code $code: $(tail -n 1 "$RUN/log/add-u1.log" | cut -c1-260)"
  a2=$(account u1 devices --json | jq -er --arg n "$node" '.devices[] | select(.node_id == $n and .this_device) | .addresses[0].address') ||
    fail "6net devices does not list the machine as this device of the account"
  holds u1 "$a" "$a2"
  knows u1 2
  reaches "added to a person's account, it reaches the person's other device too" u1 "$a2" u3 "$c" 8080
  anet=$(TENANT=accounts api_ok GET "/nodes/$node" | jq -er '.network_ids[0]')

  # The tenant that enrolled the device lets its claim lapse. Its claim is the
  # older one, so the device's gateway is its: this is the lapse that moves
  # the most. The accounts tenant is asked what it is shown before and after.
  # The device holds a stream open in each organisation all the while.
  reaches "and still reaches its peer in the organisation that enrolled it" u1 "$a" u2 "$b" 8080
  mkdir -p "$RUN/streams"
  accepts u2 "$b" 8081
  share u2 "$net" 8081 u1 > /dev/null
  accepts u3 "$c" 8081
  account u3 share 8081 --org "$slug" --kind ssh > /dev/null || fail "6net share was refused"
  stream u-held u1 "$a" "$b" 8081
  stream u-other u1 "$a2" "$c" 8081
  flows "the device holds a stream open in each organisation" u-held u-other
  TENANT=accounts shown "$anet" "$node" > "$RUN/u-accounts.before"
  at=$(jq -rn 'now + 20 | todate')
  api_ok PUT "/nodes/$node/claim-expiry" "$(jq -n --arg t "$at" '{expires_at: $t, shorten: true}')" > /dev/null
  lapses "$node" "$at"
  late=$((took > 20 ? took - 20 : 0))
  closes "the scripted tenant's claim lapsed" u1 "$a" "$b" 8080
  ok "the scripted tenant's claim lapses: the control plane says so ${late}s after the time it was given, and ${took}s on the device is out of its organisation"
  withdrawn=$(lapse_recorded "$node")
  held_until_withdrawn u-held
  severed "after the lapse was recorded, $(jq -n --arg t "$at" --argjson w "$withdrawn" '($w - ($t | fromdate)) * 10 | round / 10') s after the claim's time" u-held
  told_why u-held
  no_end u-held
  flows "the stream it holds in the person's organisation flowed throughout" u-other
  reaches "in the person's organisation its traffic goes on" u1 "$a2" u3 "$c" 8080
  TENANT=accounts shown "$anet" "$node" > "$RUN/u-accounts.lapsed"
  unchanged "the scripted tenant's claim lapsed, and what the accounts tenant is shown of the device changed" \
    "$RUN/u-accounts.before" "$RUN/u-accounts.lapsed"
  ok "and the accounts tenant is shown what it was shown before: the same gateway, revisions and times"

  # The device is told of each change before the next is made: a renewal made
  # while it has yet to hear of the lapse would be a different scenario.
  knows u1 1
  api_ok PUT "/nodes/$node/claim-expiry" '{"expires_at": null}' > /dev/null
  knows u1 2
  reaches "the scripted tenant renews: the device is back in its organisation" u1 "$a" u2 "$b" 8080
  stream u-again u1 "$a" "$b" 8081
  flows "a stream opens again on the path the claim's lapse closed, and the one in the person's organisation never stopped" u-again u-other
  reaches "its traffic in the person's organisation goes on" u1 "$a2" u3 "$c" 8080
  TENANT=accounts shown "$anet" "$node" > "$RUN/u-accounts.renewed"
  unchanged "the scripted tenant's claim was renewed, and what the accounts tenant is shown of the device changed" \
    "$RUN/u-accounts.before" "$RUN/u-accounts.renewed"
  ok "and the accounts tenant is still shown what it was shown before"

  # The other way round: the accounts tenant's claim, the later one, lapses.
  # The harness says so with that tenant's credential, as the accounts service
  # does when a sign-in runs out (scenario s has the service do it).
  shown "$net" "$node" > "$RUN/u-scripted.before"
  at=$(jq -rn 'now + 20 | todate')
  TENANT=accounts api_ok PUT "/nodes/$node/claim-expiry" "$(jq -n --arg t "$at" '{expires_at: $t, shorten: true}')" > /dev/null
  TENANT=accounts lapses "$node" "$at"
  late=$((took > 20 ? took - 20 : 0))
  closes "the accounts tenant's claim lapsed" u1 "$a2" "$c" 8080
  ok "the accounts tenant's claim lapses: the control plane says so ${late}s after the time it was given, and ${took}s on the device is out of the person's organisation"
  reaches "in the scripted tenant's organisation its traffic goes on" u1 "$a" u2 "$b" 8080
  shown "$net" "$node" > "$RUN/u-scripted.lapsed"
  unchanged "the accounts tenant's claim lapsed, and what the scripted tenant is shown of the device changed" \
    "$RUN/u-scripted.before" "$RUN/u-scripted.lapsed"
  ok "and the scripted tenant is shown what it was shown before"

  knows u1 1
  TENANT=accounts api_ok PUT "/nodes/$node/claim-expiry" '{"expires_at": null}' > /dev/null
  knows u1 2
  reaches "the accounts tenant renews: the device is back in the person's organisation" u1 "$a2" u3 "$c" 8080
  shown "$net" "$node" > "$RUN/u-scripted.renewed"
  unchanged "the accounts tenant's claim was renewed, and what the scripted tenant is shown of the device changed" \
    "$RUN/u-scripted.before" "$RUN/u-scripted.renewed"
  holds u1 "$a" "$a2"
  kill -0 "$pid" 2> /dev/null || fail "the device's daemon stopped"
  ok "and the scripted tenant is still shown what it was shown before; the device holds both addresses, on the daemon that never stopped"
}

# ---------------------------------------------------------------------------
# An organisation several people are in, on the accounts service's pages.

# an_hour_on: the logins started so far were started an hour ago. The accounts
# service lets one caller start twenty in an hour (SixnetAccounts.RateLimit),
# and every device here calls from this machine (README.md, "Twenty logins an
# hour").
an_hour_on() {
  accounts_run bin/sixnet_accounts eval '
    Application.load(:sixnet_accounts)
    {:ok, _moved, _started} =
      Ecto.Migrator.with_repo(SixnetAccounts.Repo, fn repo ->
        repo.query!(
          ~s|UPDATE rate_hits SET "at" = "at" - make_interval(hours => 1) WHERE "limit" = $1|,
          ["cli_login_by_caller"]
        ).num_rows
      end)' > "$RUN/log/an-hour-on.log" 2>&1 ||
    fail "the logins started so far could not be moved: $(tail -n 1 "$RUN/log/an-hour-on.log" | cut -c1-260)"
}

# offers WHO PAGE ACTION...: the person's PAGE has a form that goes to each
# ACTION. Waited for, a minute at most: the accounts service learns of a device
# and of an organisation's network a moment after they are made.
offers() {
  local who=$1 at=$2 action got missing deadline=$((SECONDS + 60))
  shift 2
  while :; do
    got=$(page "$who" "$at") missing=
    for action in "$@"; do
      grep -q "<form[^>]* action=\"$action\"" "$RUN/web/$who.page" || missing=$action
    done
    [ "$got" != 200 ] || [ -n "$missing" ] || break
    [ "$SECONDS" -lt "$deadline" ] || fail "a minute on, $at answers $who $got, with ${missing:+no }form that goes to ${missing:-$*}"
    sleep 1
  done
}

# press WHO PAGE ACTION [NAME=VALUE | NAME@FILE]...: the person opens PAGE and
# presses the button of its form that goes to ACTION. The form is sent with
# what the page has hidden in it, and with what is given here. $status is then
# the answer's.
press() {
  local who=$1 at=$2 action=$3 form=$RUN/web/$1.form name
  shift 3
  offers "$who" "$at" "$action"
  sed -n "\|<form[^>]* action=\"$action\"|,\|</form>|p" "$RUN/web/$who.page" > "$form"
  # shellcheck disable=SC2013 # each is one word
  for name in $(sed -n 's/.*type="hidden" name="\([a-z_]*\)" value=.*/\1/p' "$form"); do
    [ "$name" != _csrf_token ] || continue
    sed -n "s/.*name=\"$name\" value=\"\([^\"]*\)\".*/\1/p" "$form" | tr -d '\n' > "$form.$name"
    set -- "$@" "$name@$form.$name"
  done
  status=$(submit "$who" "$action" "$@")
}

# reads WHO PAGE WORDS: the button they pressed sent them on to PAGE, and it
# says WORDS.
reads() {
  local got
  [ "$status" = 302 ] || fail "the button $1 pressed answered $status, and not with the way to $2"
  got=$(page "$1" "$2")
  [ "$got" = 200 ] || fail "after the button $1 pressed, $2 answered $got"
  grep -qF "$3" "$RUN/web/$1.page" ||
    fail "$2 does not say \"$3\" to $1, but: $(sed -n '/class="flash/,/<\/div>/s/<[^>]*>/ /gp' "$RUN/web/$1.page" | tr -s ' \n' ' ' | cut -c1-260)"
}

# invites OWNER ORG-PAGE: the owner makes an invitation link on the
# organisation's page. Its token is left in $RUN/web/OWNER.invite.
invites() {
  press "$1" "$2" "$2/invites"
  [ "$status" = 200 ] || fail "making an invitation link answered $status"
  sed -n "s|.*<code id=\"invite-link\">$ACCOUNTS/invites#t=\([^<]*\)</code>.*|\1|p" "$RUN/web/$1.page" | tr -d '\n' \
    > "$RUN/web/$1.invite"
  [ -s "$RUN/web/$1.invite" ] || fail "the page shows no invitation link to $ACCOUNTS/invites"
}

# comes_in WHO TOKEN-FILE ORG-PAGE DEVICE...: the person opens the invitation
# link and joins, with each of the devices ticked on the page that asks. The
# link's page takes the token from the link with a script, which is done for it
# here as signs_in does.
comes_in() {
  local who=$1 token=$2 org=$3 name n what file deadline=$((SECONDS + 60))
  shift 3
  press "$who" /invites /invites "token@$token"
  [ "$status" = 302 ] || fail "opening the invitation answered $status"
  # A device can be chosen for once the accounts service has read that it
  # joined.
  for name in "$@"; do
    until
      offers "$who" /invites/confirm /invites/accept
      grep -q "name=\"devices\[$(node "$name")\]\[in\]\" value=\"1\" checked" "$RUN/web/$who.page"
    do
      [ "$SECONDS" -lt "$deadline" ] || fail "the page that asks $who to join does not have $name ticked"
      sleep 1
    done
  done
  for name in "$@"; do
    n=$(node "$name")
    shift
    for what in claim shown; do
      file=$RUN/web/$who.$name.$what
      sed -n "s/.*name=\"devices\[$n\]\[$what\]\" value=\"\([^\"]*\)\".*/\1/p" "$RUN/web/$who.page" | tr -d '\n' > "$file"
      set -- "$@" "devices[$n][$what]@$file"
    done
    set -- "$@" "devices[$n][in]=1"
  done
  press "$who" /invites/confirm /invites/accept "$@"
  reads "$who" "$org" "You joined "
}

# second DEVICE ADDRESS: waits for the device to hold one address besides
# ADDRESS, two and a half minutes at most, and prints it. An organisation is
# given its gateway within a minute, and a device in it is told nothing new
# until then.
second() {
  local got deadline=$((SECONDS + 150))
  until
    got=$(probe "$1" http://probe/addresses 2> /dev/null |
      jq -er --arg a "$2" 'select(length == 2 and any(.[]; . == $a)) | .[] | select(. != $a)' 2> /dev/null)
  do
    [ "$SECONDS" -lt "$deadline" ] || fail "150 s on, $1 holds no address besides $2"
    sleep 0.5
  done
  printf '%s\n' "$got"
}

# opens WHAT DEVICE ADDRESS PORT FROM FROM-ADDRESS: the person shares one more
# port of the device in their own organisation, and their other device reaches
# it. The rule that lets it in is in a document the device was given after
# whatever was done before this. So what the device then does not hold, or does
# not answer, is not something it has yet to be told of.
opens() {
  listen "$2" "$3" "$4"
  account "$2" share "$4" --org "$(personal "$2")" --kind ssh > /dev/null || fail "$1: 6net share was refused"
  reaches "$1" "$5" "$6" "$2" "$3" "$4"
}

# Bob owns Acme and Ada is a member. aa1 is Bob's device, and aa2 and aa3 are
# Ada's. Everything is done with `6net login`, `6net share` and the buttons on
# the pages.
scenario_aa() {
  local status slug acme b a2 a3 x1 x2 x3 letin takeout own
  an_hour_on
  signs_in aa-bob
  signs_in aa-ada
  logs_in aa1 aa-bob
  logs_in aa2 aa-ada
  logs_in aa3 aa-ada
  b=$(held aa1)
  a2=$(held aa2)
  a3=$(held aa3)

  press aa-bob / /orgs name=Acme
  reads aa-bob / "Saved"
  slug=$(account aa1 orgs --json | jq -er '.orgs[] | select(.personal | not) | .slug') ||
    fail "6net orgs on the owner's device does not list the organisation they made"
  acme=/orgs/$slug
  letin=$acme/devices/$(node aa2)/let-in
  takeout=$acme/devices/$(node aa2)/take-out
  own=/devices/$(node aa2)
  x1=$(second aa1 "$b")
  listen aa1 "$x1" 8080
  press aa-bob "$acme/devices" "$acme/devices/approval"
  reads aa-bob "$acme/devices" "New devices now wait here until an owner lets them in."
  press aa-bob "$acme/policy" "$acme/policy" 'policy={"acls": [{"action": "accept", "src": ["*"], "dst": ["*:*"]}]}'
  reads aa-bob "$acme/policy" "Policy saved"
  ok "a person makes an organisation, their device is in it, and it asks for approval and lets its devices reach each other"

  # Waiting. That they wait is on the owner's page before either is asked what
  # it holds.
  invites aa-bob "$acme"
  comes_in aa-ada "$RUN/web/aa-bob.invite" "$acme" aa2 aa3
  offers aa-bob "$acme/devices" "$letin" "$acme/devices/$(node aa3)/let-in"
  ok "another person joins it by an invitation link, with both their devices ticked, and the owner's page has the two waiting"
  opens "in their own organisation one of the two reaches the other" aa2 "$a2" 8090 aa3 "$a3"
  opens "and is reached by it" aa3 "$a3" 8091 aa2 "$a2"
  holds aa2 "$a2"
  holds aa3 "$a3"
  ok "neither holds an address in the organisation it waits for"

  press aa-bob "$acme/devices" "$letin"
  reads aa-bob "$acme/devices" "The device was let in."
  x2=$(second aa2 "$a2")
  knows aa2 2 30
  listen aa2 "$x2" 8080
  reaches "the owner lets one in: it reaches the owner's device" aa2 "$x2" aa1 "$x1" 8080
  reaches "and is reached by it" aa1 "$x1" aa2 "$x2" 8080
  opens "the other is told of a port its person shares after that" aa3 "$a3" 8092 aa2 "$a2"
  holds aa3 "$a3"
  ok "and still holds no address in the organisation"
  press aa-bob "$acme/devices" "$acme/devices/$(node aa3)/let-in"
  reads aa-bob "$acme/devices" "The device was let in."
  x3=$(second aa3 "$a3")
  knows aa3 2 30
  reaches "the owner lets the other in, and it reaches the owner's device" aa3 "$x3" aa1 "$x1" 8080

  # Taken out.
  press aa-bob "$takeout" "$takeout"
  reads aa-bob "$acme/devices" "The device was taken out of Acme."
  aa_out "the owner takes the first out" 8093

  # Let back in.
  press aa-bob "$acme/devices" "$letin"
  reads aa-bob "$acme/devices" "The device was let in."
  aa_back "the owner lets it back in"

  # Kept out by its person, through the owner's letting it in.
  press aa-bob "$takeout" "$takeout"
  reads aa-bob "$acme/devices" "The device was taken out of Acme."
  press aa-ada "$own" "$own/orgs/$slug/keep-out"
  reads aa-ada "$own" "This device is out of Acme"
  aa_out "the owner takes it out again and its person keeps it out" 8094
  press aa-bob "$acme/devices" "$letin"
  reads aa-bob "$acme/devices" "The device was let in."
  ok "the owner lets it back in, and is told what they were told before"
  aa_out "its person still keeps it out" 8095
  press aa-ada "$own" "$own/orgs/$slug/let-back"
  reads aa-ada "$own" "You no longer keep this device out of Acme."
  aa_back "its person lets it back"
}

# aa_out WHAT PORT: scenario aa's first device of Ada's is out of Acme, and
# nothing else has changed for her. PORT is one it does not share yet.
aa_out() {
  opens "$1: in its person's own organisation their other device reaches it" aa2 "$a2" "$2" aa3 "$a3"
  reaches "and it reaches that one" aa2 "$a2" aa3 "$a3" 8091
  blocked "it does not reach the owner's device" aa2 "$x2" "$x1" 8080
  blocked "nor does the owner's device reach it" aa1 "$x1" "$x2" 8080
  holds aa2 "$a2"
  ok "and it holds no address in the organisation"
  reaches "its person's other device still reaches the owner's" aa3 "$x3" aa1 "$x1" 8080
}

# aa_back WHAT: the same device is in Acme again, as it was.
aa_back() {
  holds aa2 "$a2" "$x2"
  knows aa2 2 30
  ok "$1: it holds the address it had there"
  reaches "it reaches the owner's device again" aa2 "$x2" aa1 "$x1" 8080
  reaches "and is reached by it" aa1 "$x1" aa2 "$x2" 8080
}

# ---------------------------------------------------------------------------
# The certificate authority's root. What an operator runs is a command of the
# control plane's release (control/README.md, "Replacing the certificate
# authority's root"), and so is what this runs.

# ca COMMAND: runs it, and leaves what it printed in $RUN/ca.out
ca() { control_eval "Sixnet.Release.$1" > "$RUN/ca.out" 2>&1; }

# root STATE: the sha256 of the root in that state, as ca_status prints it
root() {
  ca "ca_status()" || fail "ca_status failed: $(tail -n 2 "$RUN/ca.out" | cut -c1-260)"
  sed -n "s/^  $1 .* sha256 \([0-9a-f]\{64\}\) .*/\1/p" "$RUN/ca.out"
}

# behind STATE: the nodes the last ca_status lists under the root in that
# state: those that do not hold a root nodes are told to trust, or have not
# dropped one that is retired.
behind() {
  awk -v at="($1): " '
    /^[^ ]/ { on = index($0, at) > 0; next }
    on && $1 == "node" { print $2 }' "$RUN/ca.out"
}

# trusts DEVICE: the sha256 of each root the device keeps for the gateway, as
# its own state says, in the order it keeps them
trusts() {
  local pem='' line out=''
  while IFS= read -r line; do
    pem+=$line$'\n'
    case $line in
      *"END CERTIFICATE"*)
        out+=" $(printf '%s' "$pem" | openssl x509 -noout -fingerprint -sha256 | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f')"
        pem=''
        ;;
    esac
  done < <(jq -r '.ca_pem // empty' "$RUN/dev/$1/node.json")
  echo "${out# }"
}

# revision DEVICE: the revision of the configuration its daemon applied last
revision() { jq -er .last_revision "$RUN/dev/$1/node.json"; }

# serves DEVICE ROOT: whether the certificate the gateway serves the device
# verifies under that root alone. The root's certificate is the control
# plane's word for it (ca_certificate), and the handshake is the device's.
serves() {
  local file=$RUN/root-$2.pem gateway from
  [ -s "$file" ] || control_eval "Sixnet.Release.ca_certificate(\"$2\")" > "$file" 2> "$RUN/log/ca-certificate.log" ||
    fail "ca_certificate failed: $(tail -n 2 "$RUN/log/ca-certificate.log" | cut -c1-260)"
  gateway=$(jq -er '"[\(.gateway_addr)]:\(.gateway_port)"' "$RUN/dev/$1/node.json")
  from=$(probe "$1" http://probe/addresses | jq -er '.[0]')
  [ "$(probe "$1" -o "$RUN/verify.body" -w '%{http_code}' -X POST -H 'content-type: application/x-pem-file' --data-binary "@$file" \
    "http://probe/verify?from=$(jq -rn --arg v "$from" '$v | @uri')&to=$(jq -rn --arg v "$gateway" '$v | @uri')")" = 200 ] &&
    [ "$(cat "$RUN/verify.body")" = "$2" ]
}

# told ROOTS STATE DEVICE...: waits, two and a half minutes at most, until each
# device keeps exactly those roots and ca_status lists none of them under the
# root in that state. $took is then how many seconds it was.
told() {
  local want=$1 state=$2 began=$SECONDS deadline=$((SECONDS + 150)) name listed pending
  shift 2
  while :; do
    pending=''
    for name in "$@"; do
      [ "$(trusts "$name")" = "$want" ] || pending="$name keeps $(trusts "$name" | cut -c1-140)"
    done
    if [ -z "$pending" ]; then
      ca "ca_status()" || fail "ca_status failed: $(tail -n 2 "$RUN/ca.out" | cut -c1-260)"
      listed=$(behind "$state")
      for name in "$@"; do
        case " $(echo $listed) " in *" $(node "$name") "*) pending="ca_status lists $name under the $state root" ;; esac
      done
    fi
    [ -n "$pending" ] || break
    [ "$SECONDS" -lt "$deadline" ] || fail "150 s on, $pending"
    sleep 1
  done
  took=$((SECONDS - began))
}

# restart_gateway: stops the gateway and starts it again on the identity it
# keeps. It asks for a certificate as it starts. $RUN/gateway.gone is when
# the one that was stopped was gone, before the next was started.
restart_gateway() {
  local pid served deadline=$((SECONDS + 20))
  pid=$(cat "$RUN/pids/gateway")
  served=$(grep -c 'gateway: serving' "$RUN/log/gateway.log")
  signal TERM "$pid"
  while kill -0 "$pid" 2> /dev/null; do
    [ "$SECONDS" -lt "$deadline" ] || fail "the gateway did not stop when told to"
    sleep 0.2
  done
  clock > "$RUN/gateway.gone"
  launch_gateway
  deadline=$((SECONDS + 60))
  until [ "$(grep -c 'gateway: serving' "$RUN/log/gateway.log")" -gt "$served" ]; do
    kill -0 "$(cat "$RUN/pids/gateway")" 2> /dev/null ||
      fail "the gateway stopped as it started again: $(tail -n 1 "$RUN/log/gateway.log" | cut -c1-260)"
    [ "$SECONDS" -lt "$deadline" ] || fail "the gateway did not serve again within a minute"
    sleep 0.5
  done
}

# restart_control: stops the control plane and starts it again, as a deploy of
# it does. It comes back with its database and the settings it had.
restart_control() {
  local pid deadline=$((SECONDS + 30))
  pid=$(cat "$RUN/pids/control")
  signal TERM "$pid"
  while kill -0 "$pid" 2> /dev/null; do
    [ "$SECONDS" -lt "$deadline" ] || fail "the control plane did not stop when told to"
    sleep 0.2
  done
  launch_control
  deadline=$((SECONDS + 60))
  until http_ok "$CONTROL/healthz"; do
    kill -0 "$(cat "$RUN/pids/control")" 2> /dev/null ||
      fail "the control plane stopped as it started again: $(tail -n 1 "$RUN/log/control.log" | cut -c1-260)"
    [ "$SECONDS" -lt "$deadline" ] || fail "the control plane did not answer again within a minute"
    sleep 0.5
  done
}

# both_share PORT-OF-T1 PORT-OF-T2 SECONDS: each of scenario t's two devices
# shares a new port with the other, which changes its own configuration, and
# both are given theirs within that long. $took is then how many seconds it
# was.
both_share() {
  local net one two began=$SECONDS deadline=$((SECONDS + $3))
  net=$(net t-acme)
  one=$(revision t1)
  two=$(revision t2)
  listen t1 "$(address t1 "$net")" "$1"
  listen t2 "$(address t2 "$net")" "$2"
  share t1 "$net" "$1" t2 > /dev/null
  share t2 "$net" "$2" t1 > /dev/null
  until [ "$(revision t1)" -gt "$one" ] && [ "$(revision t2)" -gt "$two" ]; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "$3 s on, a change to each device's configuration has not reached both: t1 is at revision $(revision t1) and was at $one, t2 at $(revision t2) and was at $two"
    sleep 1
  done
  took=$((SECONDS - began))
}

scenario_t() {
  local net ada bob cy dee a b c old new pid both others deadline
  net=$(net t-acme)
  ada=$(person t-ada "$net")
  bob=$(person t-bob "$net")
  cy=$(person t-cy "$net")
  dee=$(person t-dee "$net")
  device t1 "$net" "$ada"
  device t2 "$net" "$bob"
  # A third is switched off from here on. It is never told of a root, and is
  # the device the activation below is forced past. The devices of earlier
  # scenarios were that until the harness began removing them.
  device t4 "$net" "$dee"
  stops t4
  a=$(address t1 "$net")
  b=$(address t2 "$net")
  pid=$(cat "$RUN/pids/dev-t1")
  listen t2 "$b" 8080
  listen t1 "$a" 8081
  share t2 "$net" 8080 t1 > /dev/null
  share t1 "$net" 8081 t2 > /dev/null
  reaches "before: each device reaches a port the other shares" t1 "$a" t2 "$b" 8080
  reaches "and is reached" t2 "$b" t1 "$a" 8081
  old=$(root issuing)
  [ -n "$old" ] || fail "ca_status names no root that issues: $(head -c 300 "$RUN/ca.out")"
  [ -z "$(root staged)$(root superseded)" ] || fail "a rotation is under way already: $(head -c 300 "$RUN/ca.out")"
  [ "$(trusts t1)" = "$old" ] || fail "t1 keeps $(trusts t1), and the root that issues is $old"
  [ "$(trusts t2)" = "$old" ] || fail "t2 keeps $(trusts t2), and the root that issues is $old"
  serves t1 "$old" || fail "the gateway's certificate does not verify under the root that issues: $(head -c 200 "$RUN/verify.body")"
  ok "one root: each device keeps it alone, and the certificate the gateway serves verifies under it"

  # 1 and 2. Stage, and wait until every node holds it.
  ca "ca_stage()" || fail "ca_stage failed: $(tail -n 2 "$RUN/ca.out" | cut -c1-260)"
  new=$(sed -n 's/^staged .*, sha256 \([0-9a-f]\{64\}\)$/\1/p' "$RUN/ca.out")
  [ -n "$new" ] || fail "ca_stage did not name the root it staged: $(head -c 300 "$RUN/ca.out")"
  both="$old $new"
  told "$both" staged t1 t2
  ok "a second root is staged: ${took}s later each device keeps both, and ca_status counts each as holding it"
  serves t1 "$old" || fail "staging changed the certificate the gateway serves: $(head -c 200 "$RUN/verify.body")"
  ! serves t1 "$new" || fail "the gateway serves a certificate under a root that signs nothing yet"
  reaches "the gateway's certificate is still the old root's, and the devices' paths answer" t1 "$a" t2 "$b" 8080

  # One device is restarted here. What it keeps on disk is what it comes back
  # with, and it has to say so again before it is counted.
  stops t2
  resume t2
  holds t2 "$b"
  listen t2 "$b" 8080
  [ "$(trusts t2)" = "$both" ] || fail "restarted, t2 keeps $(trusts t2)"
  reaches "one device is restarted: it comes back keeping both roots, and its path answers" t1 "$a" t2 "$b" 8080
  told "$both" staged t1 t2
  ok "and ${took}s later ca_status counts it as holding the staged root again"

  # The control plane is restarted here too. A planned replacement takes days,
  # and a deploy of the control plane falls inside them. All it has of the
  # rotation afterwards is what it wrote down: the staged root, its key, and
  # which devices said they hold it. Every certificate from here on is signed
  # by a control plane that read that key back.
  restart_control
  [ "$(root issuing) $(root staged)" = "$both" ] || fail "restarted, the control plane's roots are: $(head -c 400 "$RUN/ca.out")"
  [ -z "$(behind staged | grep -x -e "$(node t1)" -e "$(node t2)")" ] ||
    fail "restarted, the control plane no longer counts a device as holding the staged root: $(head -c 400 "$RUN/ca.out")"
  serves t1 "$old" || fail "the control plane's restart changed the certificate the gateway serves: $(head -c 200 "$RUN/verify.body")"
  ok "the control plane is restarted: it has the same two roots, and still counts both devices as holding the staged one"
  both_share 8086 8087 150
  ok "and ${took}s later both devices have been given a configuration made after it"

  # 3. Activate. A planned replacement waits fifteen minutes from the stage,
  # for a device that is part-way through joining. No run can, so this one is
  # forced past that wait, and what it must not be forced past is a device.
  ! ca "ca_activate(\"$new\")" || fail "ca_activate moved issuance less than fifteen minutes after the stage: $(head -c 300 "$RUN/ca.out")"
  grep -q "Nothing was changed" "$RUN/ca.out" || fail "ca_activate refused without saying nothing was changed: $(tail -n 2 "$RUN/ca.out" | cut -c1-260)"
  [ "$(root issuing)" = "$old" ] || fail "the refused ca_activate moved issuance"
  ! ca "ca_retire(\"$old\")" || fail "ca_retire retired the root that issues"
  ca "ca_activate(\"$new\", force: true)" || fail "ca_activate with force failed: $(tail -n 2 "$RUN/ca.out" | cut -c1-260)"
  ! grep -q "node $(node t1) \|node $(node t2) " "$RUN/ca.out" ||
    fail "ca_activate was forced past a device that held the root: $(grep 'does not hold it' "$RUN/ca.out" | cut -c1-260)"
  grep -q "node $(node t4) .*does not hold it" "$RUN/ca.out" ||
    fail "ca_activate was forced, and did not name t4, switched off since before the stage, as not holding the root: $(tail -n 3 "$RUN/ca.out" | cut -c1-260)"
  others=$(grep -c "does not hold it" "$RUN/ca.out" || true)
  [ "$(root issuing) $(root superseded)" = "$new $old" ] || fail "after ca_activate the roots are: $(head -c 400 "$RUN/ca.out")"
  ok "issuance moves to the new root: refused first, then forced past the fifteen minutes a planned one waits and the device that has been switched off since before the stage ($others named as not holding the root), and past neither of these two"
  serves t1 "$old" || fail "the gateway changed certificate before it was restarted: $(head -c 200 "$RUN/verify.body")"
  ! ca "ca_retire(\"$old\")" || fail "ca_retire retired the old root while the gateway still serves its certificate"
  ok "the gateway serves the certificate it had, and the old root cannot be retired while it does"

  # 4 and 5. Restart the gateway, and check what it serves against the new
  # root alone.
  restart_gateway
  deadline=$((SECONDS + 60))
  until serves t1 "$new"; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "a minute after it restarted the gateway's certificate does not verify under the new root: $(head -c 200 "$RUN/verify.body")"
    sleep 1
  done
  ! serves t1 "$old" || fail "the gateway's certificate still verifies under the old root alone"
  serves t2 "$new" || fail "the device that was restarted cannot verify the gateway's certificate: $(head -c 200 "$RUN/verify.body")"
  ok "restarted, the gateway serves a certificate that verifies under the new root alone, to both devices"

  # A change to each device's configuration now reaches it through that
  # certificate. Each had a poll open through the gateway as it stopped. A
  # device asks again at once when another request of its own finds that the
  # gateway dropped its connections, and one that makes no other request asks
  # again when the poll reaches the client's bound of 33 seconds.
  both_share 8082 8083 45
  ok "a port each device shares now is in the configuration it is given through that certificate, ${took}s later"
  reaches "and answers the other" t2 "$b" t1 "$a" 8082
  reaches "as do the paths they had" t1 "$a" t2 "$b" 8080

  # 7 and 8. Retire the old root.
  ca "ca_retire(\"$old\")" || fail "ca_retire failed: $(tail -n 2 "$RUN/ca.out" | cut -c1-260)"
  told "$new" retired t1 t2
  [ "$(root issuing) $(root retired)" = "$new $old" ] || fail "after ca_retire the roots are: $(head -c 400 "$RUN/ca.out")"
  ok "the old root is retired: ${took}s later each device keeps the new one alone, and ca_status has each as having dropped the old"
  both_share 8084 8085 30
  reaches "a port each shares after the retirement is in its configuration ${took}s later, and answers the other" t1 "$a" t2 "$b" 8085
  kill -0 "$pid" 2> /dev/null || fail "the first device's daemon stopped"
  [ "$(cat "$RUN/pids/dev-t1")" = "$pid" ] || fail "the first device's daemon was started again"
  ok "the first device's daemon ran throughout"

  # The restarted device once more, and a device that is new.
  stops t2
  resume t2
  holds t2 "$b"
  listen t2 "$b" 8080
  [ "$(trusts t2)" = "$new" ] || fail "restarted again, t2 keeps $(trusts t2)"
  reaches "restarted again, the other device comes back on the new root alone" t1 "$a" t2 "$b" 8080
  device t3 "$net" "$cy"
  c=$(address t3 "$net")
  [ "$(trusts t3)" = "$new" ] || fail "a device enrolled after the retirement keeps $(trusts t3)"
  share t2 "$net" 8080 t3 > /dev/null
  reaches "a device enrolled after the retirement joins, keeps the new root alone, and reaches its peer" t3 "$c" t2 "$b" 8080
}

# ---------------------------------------------------------------------------
# Scenario x: a connection that is open already when access to it is
# withdrawn.
#
# Every other scenario asks whether a connection can be opened: fetch makes a
# new one each time. This one opens connections once and holds them (the
# probe's /streams and /stream, stack/probe/streams.go): each end sends a line
# a second, and writes what it sees to $RUN/streams/NAME.dial.json or
# NAME.listen.json as it happens. From those two files a scenario can tell a
# stream that flows, one that has gone quiet with neither end told, and one
# that was closed at an end, and when.

# How long an open connection may last after access to it is withdrawn, in
# seconds, with the control plane and the head both answering.
BOUND=10

clock() { jq -n now; } # seconds since 1970, with a fraction

# accepts DEVICE ADDRESS PORT: the device accepts streams there.
accepts() {
  [ "$(probe "$1" -o /dev/null -w '%{http_code}' -X POST -G http://probe/streams \
    --data-urlencode "addr=$2" --data-urlencode "port=$3" --data-urlencode "dir=$RUN/streams")" = 200 ] ||
    fail "$1 could not accept streams on [$2]:$3"
}

# flowing NAME: each end of the stream has had a line in the last three
# seconds, neither has had an error, and no two lines at either end were more
# than five seconds apart since it was opened. The last is what says a stream
# flowed all through a time and did not stall and catch up: what was written
# while it stalled arrives together afterwards, so a count of lines does not
# show it.
flowing() {
  jq -es --argjson now "$(clock)" 'length == 2 and all(.[];
      (.read_err // "") == "" and (.write_err // "") == "" and .rx > 0 and
      $now - .last_rx_at < 3 and .longest_gap < 5)' \
    "$RUN/streams/$1.dial.json" "$RUN/streams/$1.listen.json" > /dev/null 2>&1
}

# ends NAME: what each end of the stream has seen, in words. A time is in
# seconds from $withdrawn, when that is set.
ends() {
  jq -rs --argjson now "$(clock)" --argjson w "${withdrawn:-0}" '
    def at: . - $w | . * 10 | round / 10;
    def seen:
      if (.read_err // "") != "" or (.write_err // "") != "" then
        [ (select((.read_err // "") != "") | "reading ended at \(.read_err_at | at) s with \"\(.read_err)\""),
          (select((.write_err // "") != "") | "writing at \(.write_err_at | at) s with \"\(.write_err)\"") ] | join(", ")
      elif $now - .last_rx_at < 3 then
        "lines still arrive" + (if .longest_gap >= 5 then ", after \(.longest_gap | round) s with none" else "" end)
      else "no line for \($now - .last_rx_at | round) s, and no error" end;
    map("at the \(if .side == "dial" then "dialling" else "listening" end) end \(seen)") | join("; ")' \
    "$RUN/streams/$1.dial.json" "$RUN/streams/$1.listen.json" 2> /dev/null | cut -c1-600 | grep . ||
    echo "there is no record of it"
}

# stream NAME FROM FROM-ADDRESS TO-ADDRESS PORT: the device opens a stream of
# that name and holds it. Tried for half a minute, as reaches is, and then
# both ends have had a line.
stream() {
  local deadline=$((SECONDS + 30))
  until [ "$(probe "$2" -o "$RUN/stream.body" -w '%{http_code}' -X POST -G http://probe/stream \
    --data-urlencode "from=$3" --data-urlencode "to=[$4]:$5" --data-urlencode "name=$1" \
    --data-urlencode "dir=$RUN/streams")" = 200 ]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "$2 could not open the stream $1 to [$4]:$5 ($(head -c 200 "$RUN/stream.body"))"
    sleep 0.5
  done
  deadline=$((SECONDS + 15))
  until flowing "$1"; do
    [ "$SECONDS" -lt "$deadline" ] || fail "the stream $1 was opened and does not flow: $(ends "$1")"
    sleep 0.3
  done
}

# lease_program NAME NETWORK SERVICE: starts the program that asks the gateway
# for a lease to the service and holds a stream of that name through it, unless
# it runs already or the control plane does not say yet where to ask. Which
# scenario asked for which lease is kept in $RUN/leases, for lease_lines.
lease_program() {
  local pid
  pid=$(cat "$RUN/pids/dev-$1-program" 2> /dev/null) || pid=
  [ -z "$pid" ] || ! kill -0 "$pid" 2> /dev/null || return 0
  api GET "/networks/$2/services/$3/lease-request" > "$RUN/streams/$1.lease"
  [ "$(cat "$RUN/api.status")" = 200 ] || return 0
  echo "$SCENARIO $1 $3" >> "$RUN/leases"
  "$RUN/bin/stackprobe" --lease "$RUN/streams/$1.lease" --name "$1" --streams "$RUN/streams" \
    >> "$RUN/log/dev-$1-program.log" 2>&1 &
  started "dev-$1-program" $!
}

# lease_lines: every lease asked for in this run, with its scenario, its stream,
# its node service and what its ends saw, and every line of the gateway's log
# about leases, with whose lease it is where the line names a node service.
lease_lines() {
  local scenario name service line whose
  : >> "$RUN/leases"
  echo "       Every lease asked for in this run, as scenario, stream and node service:"
  sort -u "$RUN/leases" | while read -r scenario name service; do
    echo "         $scenario $name $service: $(ends "$name")"
  done
  echo "       What the gateway said of leases:"
  grep -aE '(^|[^a-z])lease' "$RUN/log/gateway.log" 2> /dev/null | cut -c1-400 | redact | while IFS= read -r line; do
    service=$(printf '%s\n' "$line" | sed -n 's/.*(node service \([^)]*\)).*/\1/p')
    whose=$(awk -v s="$service" '$3 == s && !had[$1 $2]++ { printf "%s%s %s", sep, $1, $2; sep = ", " }' "$RUN/leases")
    echo "         [${whose:-names no lease}] $line"
  done
}

# leased NAME NETWORK SERVICE: a program on this machine that is no device
# opens a stream of that name to the service through a gateway lease, as a
# tenant's own server does: the control plane says where to ask and with what,
# the gateway answers with an address on this machine, and the program
# connects there. Tried for a minute: the gateway learns of a new service a
# moment after the control plane does, and refuses the lease until then.
leased() {
  local deadline=$((SECONDS + 60))
  until flowing "$1"; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "no stream $1 through a lease: $(tail -n 1 "$RUN/log/dev-$1-program.log" 2> /dev/null | cut -c1-200) ($(ends "$1"))"
    lease_program "$1" "$2" "$3"
    sleep 1
  done
}

# flows WHAT NAME...: every one of the streams flows, and has since it was
# opened. Given six seconds, for a line that is late on a busy machine.
flows() {
  local what=$1 name deadline
  shift
  for name in "$@"; do
    deadline=$((SECONDS + 6))
    until flowing "$name"; do
      [ "$SECONDS" -lt "$deadline" ] || fail "$what: the stream $name does not, or did not all the while: $(ends "$name")"
      sleep 0.5
    done
  done
  ok "$what"
}

# severed WHEN NAME: within $BOUND seconds of $withdrawn, each end of the
# stream was told: reading or writing ended with an error there. WHEN is
# what was withdrawn, as "after ...". A second more is waited than the
# bound, for the file to be written, and the times in the files are what
# counts.
severed() {
  until jq -es --argjson w "$withdrawn" --argjson bound "$BOUND" 'length == 2 and all(.[];
      [(.read_err_at // empty), (.write_err_at // empty)] | length > 0 and min - $w <= $bound)' \
    "$RUN/streams/$2.dial.json" "$RUN/streams/$2.listen.json" > /dev/null 2>&1; do
    [ "$(jq -n --argjson w "$withdrawn" --argjson bound "$BOUND" 'now - $w > $bound + 1')" = false ] ||
      fail "$BOUND s $1, the stream $2 is not closed at both ends: $(ends "$2")"
    sleep 0.5
  done
  ok "$1, the stream $2 is closed at both ends: $(ends "$2")"
}

# told_why NAME: an end of the stream was told why it ended, in the words a
# program is given when access to its connection was withdrawn. The other end
# may only have seen the connection end.
told_why() {
  jq -es 'any(.[]; [(.read_err // ""), (.write_err // "")] | any(contains("access to it was withdrawn")))' \
    "$RUN/streams/$1.dial.json" "$RUN/streams/$1.listen.json" > /dev/null 2>&1 ||
    fail "neither end of the stream $1 was told that access to it was withdrawn: $(ends "$1")"
}

# no_end NAME [SIDE]: no end of the stream, or not that one (dial or listen),
# was told that its stream had ended. Neither end had ended it, so a part must
# not read as a whole: an end is told why, or reads a reset. An end's writing
# can be told first, so its reading is given a moment to end.
no_end() {
  local deadline=$((SECONDS + ${READING_WAIT:-5}))
  until jq -es --arg side "${2:-}" 'length > 0 and all(.[]; ($side != "" and .side != $side) or (.read_err // "") != "")' \
    "$RUN/streams/$1.dial.json" "$RUN/streams/$1.listen.json" > /dev/null 2>&1; do
    [ "$SECONDS" -lt "$deadline" ] || fail "an end of the stream $1 is still reading: $(ends "$1")"
    sleep 0.2
  done
  jq -es --arg side "${2:-}" 'all(.[]; ($side != "" and .side != $side) or .read_err != "EOF")' \
    "$RUN/streams/$1.dial.json" "$RUN/streams/$1.listen.json" > /dev/null 2>&1 ||
    fail "an end of the stream $1 read the end of a stream that nobody ended: $(ends "$1")"
}

# lease_closed_why NAME SERVICE [directory]: why a stream through a gateway
# lease ended is said where somebody can read it. SERVICE is the node service
# the lease was to. Three things close a lease whose service is withdrawn,
# and which is first is not for a scenario to say:
#
#   - the device's node, a grace after its own map lost the rule. Its program
#     is then told why, as told_why has it;
#   - the gateway, a grace after the service left its directory, which is the
#     control plane's word to it. It says which lease it closed, by the
#     address and port it was to, the address it was from and the node
#     service, and that the service was withdrawn;
#   - the gateway's node, a grace after its own map lost the rule. It says
#     that it closed the connection, from its own address to the device's
#     address and port, because access to it was withdrawn.
#
# When either of the gateway's is first, neither end is told why: the program
# that asked for the lease has a plain connection to the gateway, and reads a
# reset, and the device's program reads the end of the stream before its own
# node closes anything. Then the gateway's log
# is where the reason is. So any of the three will do, and a stream that
# ended with none is a failure: an end told why, or a line of the gateway's
# for this connection and no other. The addresses and the port are the ones
# the listening end has for the connection.
#
# With "directory" only the gateway's line about the lease will do: for a
# service removed while no node can be given other rules, where the
# directory is the one thing that can have closed it.
#
# Three seconds are given for the gateway's line, which is written after the
# close (GATEWAY_LINE_WAIT, for the harness's own test, which waits for
# nothing).
lease_closed_why() {
  local service=$2 by=${3:-} node lease said deadline=$((SECONDS + ${GATEWAY_LINE_WAIT:-3}))
  node=$(jq -er '
    def parts: capture("^\\[(?<address>[0-9a-f:]+)\\]:(?<port>[0-9]+)$");
    (.remote | parts) as $from | (.local | parts) as $to |
    "closed the connection from \($from.address) to \($to.address) port \($to.port): access to it was withdrawn"' \
    "$RUN/streams/$1.listen.json" 2> /dev/null) &&
    lease=$(jq -er '
      def parts: capture("^\\[(?<address>[0-9a-f:]+)\\]:(?<port>[0-9]+)$");
      (.remote | parts) as $from | (.local | parts) as $to |
      "closed the lease to [\($to.address)]:\($to.port) from \($from.address) in "' \
      "$RUN/streams/$1.listen.json" 2> /dev/null) ||
    fail "the listening end of the stream $1 does not say which connection it was: $(ends "$1")"
  while :; do
    if [ -z "$by" ] && jq -es 'any(.[]; [(.read_err // ""), (.write_err // "")] | any(contains("access to it was withdrawn")))' \
      "$RUN/streams/$1.dial.json" "$RUN/streams/$1.listen.json" > /dev/null 2>&1; then
      ok "an end of the stream $1 was told that access to it was withdrawn"
      return
    fi
    said=$(grep -F -- "$lease" "$RUN/log/gateway.log" 2> /dev/null |
      grep -F -m 1 -- "(node service $service): the service was withdrawn") || said=
    if [ -n "$said" ]; then
      ok "neither end of the stream $1 was told why it ended, and the gateway said which lease it closed and why: $(printf '%s' "$said" | cut -c1-300)"
      return
    fi
    if [ -z "$by" ] && grep -qF -- "$node" "$RUN/log/gateway.log" 2> /dev/null; then
      ok "neither end of the stream $1 was told why it ended, and the gateway said why: $node"
      return
    fi
    [ "$SECONDS" -lt "$deadline" ] || break
    sleep 0.5
  done
  if [ -n "$by" ]; then
    fail "the gateway did not say that it closed the lease of the stream $1 because its service was withdrawn: $(ends "$1"); the line looked for in the gateway's log: $lease… (node service $service): the service was withdrawn"
  fi
  fail "neither end of the stream $1 was told that access to it was withdrawn, and the gateway did not say that it closed it for that: $(ends "$1"); the lines looked for in the gateway's log: $lease… (node service $service): the service was withdrawn; or $node"
}

# told_at_the_stop NAME: the listening end of a stream through a gateway
# lease was told by the gateway that was stopped, as it stopped, and not by
# the one started after it. Its reading ended with the end of the stream,
# which only the gateway that held the connection can send; or it ended, in
# whatever way, before that gateway was gone ($RUN/gateway.gone, which
# restart_gateway writes).
#
# `severed` does not say this. A gateway that stops and tells the far end
# nothing leaves it holding a connection to nobody. The gateway started next
# has the same address and knows nothing of the connection, so it refuses
# the next line sent on it, and the far end reads a reset: seconds after the
# stop, and inside the bound `severed` allows.
told_at_the_stop() {
  local gone
  gone=$(cat "$RUN/gateway.gone" 2> /dev/null) || fail "nothing says when the gateway that was stopped was gone"
  jq -e --argjson gone "$gone" '(.read_err // "") == "EOF" or ((.read_err // "") != "" and .read_err_at <= $gone)' \
    "$RUN/streams/$1.listen.json" > /dev/null 2>&1 ||
    fail "the listening end of the stream $1 was not told by the gateway that was stopped: its reading did not end with the end of the stream, nor before that gateway was gone, $(jq -n --argjson gone "$gone" --argjson w "${withdrawn:-0}" '$gone - $w | . * 10 | round / 10') s after the stop began: $(ends "$1")"
}

# closed_at_the_stop LINES NAME...: the gateway that was stopped closed the
# leases of these streams, which are all the leases the scenario has open. The
# far end of each was told by it, and it said, after the first LINES lines of
# its log, that it closed as many or more.
#
# Or more, because its line has a number and names no lease, and the number is
# of every lease it held. A lease whose device and program were both ended by
# the harness can stay in its hands for minutes, so an earlier scenario's can be
# among them. lease_lines says whose they may be.
closed_at_the_stop() {
  local lines=$1 name said
  shift
  for name in "$@"; do told_at_the_stop "$name"; done
  said=$(tail -n "+$((lines + 1))" "$RUN/log/gateway.log" |
    sed -n 's/.*gateway: \([0-9]*\) lease(s) were open when this gateway began to stop, and were closed at both ends.*/\1/p' | tail -n 1)
  [ "${said:-0}" -ge $# ] ||
    fail "the gateway was stopped with $# lease(s) of this scenario's open ($*), and said it closed ${said:-none}"
  ok "stopped with $# lease(s) of this scenario's open, the gateway told the device's end as it stopped, and said it closed $said at both ends"
}

# received NAME: how many lines the listening end of the stream has had.
received() { jq -er .rx "$RUN/streams/$1.listen.json"; }

# left WHEN NAME: $BOUND seconds after $withdrawn, and a second more, no end
# of the stream has been told anything: nothing closed it.
left() {
  sleep "$(jq -n --argjson w "$withdrawn" --argjson bound "$BOUND" '[$w + $bound + 1 - now, 0] | max | ceil')"
  jq -es 'length == 2 and all(.[]; (.read_err // "") == "" and (.write_err // "") == "")' \
    "$RUN/streams/$2.dial.json" "$RUN/streams/$2.listen.json" > /dev/null 2>&1 ||
    fail "$1, the stream $2 was closed: $(ends "$2")"
  ok "$((BOUND + 1)) s $1, the stream $2 is as it was left: $(ends "$2")"
}

# paused PART URL SECONDS: the process of that part of the stack (control,
# head) is stopped where it stands for that long, and goes on. Before it goes
# on it is asked for URL, which it answers when it runs: a part that answers
# was not stopped, and what follows would say nothing about a part that cannot
# be asked. Nothing between the stop and the going on can end the scenario, so
# the part is never left stopped.
paused() {
  local answered=
  signal STOP "$(cat "$RUN/pids/$1")"
  sleep "$3"
  curl -s -o /dev/null --max-time 2 "$2" && answered=1
  signal CONT "$(cat "$RUN/pids/$1")"
  [ -z "$answered" ] || fail "the $1 process was stopped, and $2 still answered: nothing was learned"
}

# removed_unheard NETWORK SERVICE: the head is stopped where it stands, the
# service is removed, and $BOUND seconds and one more later the head goes on.
# While it is stopped no node is given other rules, the gateway's node among
# them, so what closes meanwhile was closed without the head. $withdrawn is
# when the service was removed. Nothing between the stop and the going on can
# end the scenario, so the head is never left stopped; before it goes on it
# is asked for its health, as `paused` asks.
removed_unheard() {
  local answered= status
  signal STOP "$(cat "$RUN/pids/head")"
  withdrawn=$(clock)
  api DELETE "/networks/$1/services/$2" > /dev/null
  status=$(cat "$RUN/api.status")
  sleep "$((BOUND + 1))"
  curl -s -o /dev/null --max-time 2 "$HEAD/health" && answered=1
  signal CONT "$(cat "$RUN/pids/head")"
  case $status in
    2*) ;;
    *) fail "DELETE /networks/$1/services/$2 answered $status with the head stopped" ;;
  esac
  [ -z "$answered" ] || fail "the head process was stopped, and $HEAD/health still answered: nothing was learned"
}

scenario_x() {
  local north south ada bob cy a_n a_s b_n b_s c_n d_n node revoked unheld at given running service withdrawn had
  local south_service lines
  local all="one kept two lease-north lease-south left"
  # However it fails. The scenario has a shell of its own.
  trap '[ $? = 0 ] || lease_lines >&2' EXIT
  north=$(net x-north)
  south=$(net x-south)
  ada=$(person x-ada "$north" "$south")
  bob=$(person x-bob "$north" "$south")
  cy=$(person x-cy "$north")
  device x1 "$north" "$ada"
  device x2 "$north" "$bob"
  # Two more, started as a node is that was told to leave such connections
  # open: what every node did before, and the way back.
  device x3 "$north" "$cy" STACK_LEAVE_WITHDRAWN_OPEN=1
  device x4 "$north" "$bob" STACK_LEAVE_WITHDRAWN_OPEN=1
  a_n=$(address x1 "$north")
  a_s=$(address x1 "$south")
  b_n=$(address x2 "$north")
  b_s=$(address x2 "$south")
  c_n=$(address x3 "$north")
  d_n=$(address x4 "$north")
  node=$(node x1)
  mkdir -p "$RUN/streams"

  # Two devices that are each in two organisations. Between them: two streams
  # in the first organisation, each on a path of its own, and one in the
  # second. And into the second device from a program on this machine: a
  # stream through a gateway lease in each organisation. And one between the
  # two devices that were told to leave their connections open.
  accepts x2 "$b_n" 9101
  accepts x2 "$b_n" 9102
  accepts x2 "$b_n" 9103
  accepts x2 "$b_s" 9201
  accepts x2 "$b_s" 9203
  revoked=$(share x2 "$north" 9101 x1)
  share x2 "$north" 9102 x1 > /dev/null
  share x2 "$south" 9201 x1 > /dev/null
  accepts x4 "$d_n" 9104
  unheld=$(share x4 "$north" 9104 x3)
  stream left x3 "$c_n" "$d_n" 9104
  stream one x1 "$a_n" "$b_n" 9101
  stream kept x1 "$a_n" "$b_n" 9102
  stream two x1 "$a_s" "$b_s" 9201
  service=$(api_ok PUT "/networks/$north/nodes/$(node x2)/services/9103" '{"kind": "api", "approve": true}' | jq -er .id)
  leased lease-north "$north" "$service"
  south_service=$(api_ok PUT "/networks/$south/nodes/$(node x2)/services/9203" '{"kind": "api", "approve": true}' | jq -er .id)
  leased lease-south "$south" "$south_service"
  flows "six streams are open: three between two devices, two in one organisation and one in another, one through a gateway lease into each, and one between two devices told to leave theirs open" $all

  # What must not close a connection comes first, so that it is tried on
  # every run, whatever comes of the rest.

  # A claim that is renewed before its time was never withdrawn. Whether
  # that held is asked below, once the time it was given has passed, and the
  # control plane's job that runs every minute and records a lapse the
  # claim's own job missed has had the minute.
  at=$(jq -rn 'now + 20 | todate')
  given=$(clock)
  api_ok PUT "/nodes/$node/claim-expiry" "$(jq -n --arg t "$at" '{expires_at: $t, shorten: true}')" > /dev/null
  sleep 10
  api_ok PUT "/nodes/$node/claim-expiry" '{"expires_at": null}' > /dev/null
  [ "$(claim "$node")" = "null false" ] || fail "the renewed claim is $(claim "$node")"
  ok "the tenant gave its claim on the dialling device 20 seconds, and renewed it after 10"

  # A part of the stack that cannot be asked is not a withdrawal either.
  paused control "$CONTROL/healthz" 30
  running=$(clock)
  flows "with the control plane stopped for 30 seconds, every stream flowed throughout" $all
  paused head "$HEAD/health" 30
  flows "and with the head stopped for 30 seconds" $all

  sleep "$(jq -n --argjson r "$running" '[$r + 65 - now, 0] | max | ceil')"
  flows "the renewed claim closed nothing: $(jq -n --argjson g "$given" 'now - $g - 20 | round') s after the time it had been given, the last 65 with the control plane running, every stream flows" $all

  # Then what must. A path is revoked while another still joins the same two
  # addresses, so the two devices stay peers and no new connection to the
  # port is let in.
  withdrawn=$(clock)
  api_ok DELETE "/networks/$north/reach/$revoked" > /dev/null
  severed "after its path was revoked" one
  told_why one
  no_end one
  blocked "and no new connection is let in on that port" x1 "$a_n" "$b_n" 9101
  flows "the stream on the path that was not revoked, the other organisation's, both leases and the one left open go on" kept two lease-north lease-south left

  # The path is given back. A new connection opens on it; the one that was
  # closed stays closed, and nothing written to it since arrives.
  had=$(received one)
  share x2 "$north" 9101 x1 > /dev/null
  stream again x1 "$a_n" "$b_n" 9101
  [ "$(received one)" = "$had" ] || fail "the closed stream one delivered $(($(received one) - had)) more line(s) once its path was given back"
  jq -es 'all(.[]; (.read_err // "") != "" or (.write_err // "") != "")' \
    "$RUN/streams/one.dial.json" "$RUN/streams/one.listen.json" > /dev/null || fail "the closed stream one came back: $(ends one)"
  ok "the path is given back: a new connection opens on it, and the closed one stays closed and delivers nothing more"

  # The same withdrawal between the two devices that were told to leave
  # their connections open: new connections stop, and the open one is left.
  withdrawn=$(clock)
  api_ok DELETE "/networks/$north/reach/$unheld" > /dev/null
  blocked "a path between the two devices told to leave theirs open is revoked: no new connection is let in" x3 "$c_n" "$d_n" 9104
  left "after it" left

  # The dialling device's person leaves the first organisation. The device
  # stays up: it is still in the second.
  withdrawn=$(clock)
  api_ok DELETE "/networks/$north/members/$ada" > /dev/null
  severed "after the device's person left the organisation" kept
  told_why kept
  no_end kept
  flows "the same device's stream in its other organisation goes on, and both leases" two lease-north lease-south
  kill -0 "$(cat "$RUN/pids/dev-x1")" 2> /dev/null || fail "the device's daemon stopped when its person left one of its two organisations"

  # A service a lease is open to is removed. The device that had it is still
  # the gateway's peer, through its other services. The head is running, so
  # three things close the lease, the gateway by its directory, the gateway's
  # node and the device's node, and who is first changes what the two ends
  # read: lease_closed_why has what is asked whichever it is.
  withdrawn=$(clock)
  api_ok DELETE "/networks/$north/services/$service" > /dev/null
  severed "after the service it was leased to was removed" lease-north
  lease_closed_why lease-north "$service"
  no_end lease-north listen
  flows "the lease into the other organisation goes on, and the stream there" lease-south two

  # The gateway's directory is the control plane's word to the gateway, and
  # not the head's. With the head stopped where it stands no node's rules
  # change, and the service the other lease is open to is removed: the lease
  # is closed all the same, by the gateway alone, which says which lease it
  # closed and why; and the stream between the two devices there, which
  # nothing was taken from, goes on.
  removed_unheard "$south" "$south_service"
  severed "after the service it was leased to was removed while the head was stopped" lease-south
  lease_closed_why lease-south "$south_service" directory
  no_end lease-south listen
  flows "the stream between the two devices in that organisation goes on" two

  # The gateway is stopped with a lease open, as a deploy of it stops it. The
  # service is declared again and leased again, and nothing is withdrawn: the
  # gateway closes the lease at both ends as it stops, and says that it did.
  # Without that the device's end would hold a connection to a gateway that
  # is gone, and read nothing until the gateway started next refused a line
  # of it: so the device's end has to have been told by the one that stopped.
  service=$(api_ok PUT "/networks/$north/nodes/$(node x2)/services/9103" '{"kind": "api", "approve": true}' | jq -er .id)
  leased lease-stop "$north" "$service"
  flows "a lease to the service declared again is open" lease-stop
  lines=$(wc -l < "$RUN/log/gateway.log")
  withdrawn=$(clock)
  restart_gateway
  severed "after the gateway was stopped" lease-stop
  closed_at_the_stop "$lines" lease-stop
}

# Scenario v: what is left between devices when a place they shared ends, by
# a person's membership ending, by a link between two organisations being
# revoked, or by a path being revoked while a device waits for a gateway. What
# should be so is the same each time: within seconds nothing passes between
# them, and neither lists the other.

# parts WHAT FROM FROM-ADDRESS TO-ADDRESS PORT: a path that answers stops
# answering, in half a minute at most. A device whose daemon has stopped
# reaches nothing, and counts. $took is then how many seconds it was.
parts() {
  local began=$SECONDS deadline=$((SECONDS + 30)) last
  while :; do
    fetch "$2" "$3" "$4" "$5" 2s > /dev/null
    last=$(cat "$RUN/fetch.status")
    case $last in
      502) break ;;
      200) ;;
      *) kill -0 "$(cat "$RUN/pids/dev-$2")" 2> /dev/null || break ;;
    esac
    if [ "$SECONDS" -ge "$deadline" ]; then
      [ "$last" = 200 ] || fail "$1: $2's probe answered $last, so nothing was learned"
      fail "$1: 30 s on, $2 still reaches [$4]:$5"
    fi
    sleep 0.5
  done
  took=$((SECONDS - began))
}

# lists DEVICE ADDRESS: the device's engine has a peer at the address.
lists() {
  probe "$1" http://probe/paths > "$RUN/paths.json" 2> /dev/null ||
    fail "$1's probe did not say which peers it lists"
  jq -e --arg a "$2" 'any(.[]; .address == $a)' "$RUN/paths.json" > /dev/null
}

# forgets WHAT DEVICE ADDRESS...: the device stops listing a peer at each of
# the addresses, in half a minute at most.
forgets() {
  local what=$1 name=$2 deadline=$((SECONDS + 30)) address
  shift 2
  for address in "$@"; do
    while lists "$name" "$address"; do
      [ "$SECONDS" -lt "$deadline" ] || fail "$what: 30 s on, $name still lists $address as a peer"
      sleep 0.5
    done
  done
}

# stops_revoked DEVICE: its daemon stops by itself, as scenario c's does, and
# `6net status` says why.
stops_revoked() {
  ended "$1" 60
  [ "$code" = 3 ] || fail "$1 was revoked and should have stopped with exit code 3, and it is: $code"
  [ "$(client_state "$1")" = revoked ] || fail "$1 stopped, and 6net status says $(client_state "$1"), not revoked"
}

# denied NETWORK FROM TO PORT: asked, the control plane says the first device
# may not reach that port of the second.
denied() {
  api_ok GET "/networks/$1/check?from=$(node "$2")&to=$(node "$3")&port=$4" > "$RUN/check.json"
  [ "$(jq -r .allowed "$RUN/check.json")" = false ] ||
    fail "asked whether $2 may reach $3 on $4, the control plane says $(head -c 200 "$RUN/check.json")"
}

# never_ended WHAT NETWORK DEVICE: the organisation's own record of the
# device holds no end of its place there.
never_ended() {
  api_ok GET "/networks/$2/timeline?node_id=$(node "$3")" > "$RUN/timeline.json"
  jq -e '.events | map(select(.ledger == "node_grant_events")) | length > 0 and all(.type != "deactivated")' \
    "$RUN/timeline.json" > /dev/null ||
    fail "$1: the organisation's record of $3's place is $(jq -c '[.events[] | select(.ledger == "node_grant_events") | .type]' "$RUN/timeline.json" | head -c 200)"
}

# answers WHAT FROM FROM-ADDRESS TO TO-ADDRESS PORT SECONDS: the device goes
# on being answered for that long, asked once a second. One request that is
# not answered is asked again at once, and two running are a failure: a
# request lost on a busy machine is not a place that ended, and a place that
# ended stays ended for longer than two requests take.
answers() {
  local deadline=$((SECONDS + $7)) missed=0 got
  while [ "$SECONDS" -lt "$deadline" ]; do
    got=$(fetch "$2" "$3" "$5" "$6" 2s)
    if [ "$got" = "$4:$6" ]; then
      missed=0
      sleep 1
    else
      missed=$((missed + 1))
      [ "$missed" -lt 2 ] ||
        fail "$1: $((deadline - SECONDS))s before the end, $2 got no answer from $4 on $6, twice running"
    fi
  done
  ok "$1"
}

# gateway_removed NETWORK: marks the service of the organisation's gateway
# removed, on the node that is still the gateway there. A service only
# declared would do for a moment: the control plane places the gateway again
# each minute where a network has none, and approves it. A removed one it
# leaves as it is. Nothing a tenant may ask removes it, so this writes the row
# in the stack's own control database, through the control plane's release.
# The approved one alone: where scenario o has moved the gateway, the listener
# of the node it moved from is a row too, removed already. The control plane
# is told nothing: each device in the organisation waits for a gateway from
# its next render on, and holds until then what it held.
gateway_removed() {
  NETWORK=$1 control_eval '
    {:ok, 1, _started} =
      Ecto.Migrator.with_repo(Sixnet.Repo, fn repo ->
        repo.query!(
          "UPDATE node_services SET status = $1 WHERE kind = $2 AND status = $3 AND organization_id = $4",
          ["removed", "gateway", "approved", Ecto.UUID.dump!(System.fetch_env!("NETWORK"))]
        ).num_rows
      end)' > "$RUN/log/gateway-removed.log" 2>&1 ||
    fail "the gateway's service could not be marked removed: $(tail -n 1 "$RUN/log/gateway-removed.log" | cut -c1-260)"
}

# rendered DEVICE: how the control plane's last render of the device ended,
# read from the same database: `awaiting_gateway` for one that waits.
rendered() {
  NODE=$(node "$1") control_eval '
    {:ok, rows, _started} =
      Ecto.Migrator.with_repo(Sixnet.Repo, fn repo ->
        repo.query!(
          "SELECT outcome FROM overlay_render_marks WHERE node_id = $1",
          [Ecto.UUID.dump!(System.fetch_env!("NODE"))]
        ).rows
      end)
    IO.puts(["outcome=" | List.flatten(rows)])' 2> /dev/null | sed -n 's/^outcome=//p'
}

# waits DEVICE...: each has been rendered since its gateway went, and waits.
waits() {
  local name deadline=$((SECONDS + 30))
  for name in "$@"; do
    until [ "$(rendered "$name")" = awaiting_gateway ]; do
      [ "$SECONDS" -lt "$deadline" ] ||
        fail "$name should be waiting for a gateway, and its last render ended: $(rendered "$name")"
      sleep 1
    done
  done
}

# knocks WHAT FROM FROM-ADDRESS TO-ADDRESS PORT: something at the port answers
# the device over the overlay, whatever it says. A gateway's listener answers
# a request like this one that it wants TLS, and that is an answer.
knocks() {
  local deadline=$((SECONDS + 30))
  until
    fetch "$2" "$3" "$4" "$5" > /dev/null
    [ "$(cat "$RUN/fetch.status")" = 200 ]
  do
    [ "$SECONDS" -lt "$deadline" ] || fail "$1: nothing at [$4]:$5 answers $2"
    sleep 1
  done
}

# place_ended DEVICE NETWORK: ends the device's place in the organisation and
# leaves the device registered. Nothing a tenant may ask does that: a person
# taken out of their last organisation has their devices removed. So this
# calls the control plane's own Sixnet.Overlay.Grants.deactivate/3, in a
# second process of its release on the stack's own database, started the way
# the release's own tasks are (Sixnet.Release): nothing listens there, and
# the renders it queues are done by the control plane that is running.
place_ended() {
  NODE=$(node "$1") NETWORK=$2 control_eval '
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(:sixnet)

    for app <- Application.spec(:sixnet, :applications),
        do: {:ok, _started} = Application.ensure_all_started(app)

    oban =
      :sixnet
      |> Application.fetch_env!(Oban)
      |> Keyword.merge(queues: false, plugins: false, peer: false)

    {:ok, _supervisor} =
      Supervisor.start_link(
        [Sixnet.Vault, {Sixnet.Repo, pool_size: 2}, {Phoenix.PubSub, name: Sixnet.PubSub}, {Oban, oban}],
        strategy: :one_for_one
      )

    network = System.fetch_env!("NETWORK")

    grant =
      Sixnet.Repo.get_by!(Sixnet.Overlay.NodeGrant,
        node_id: System.fetch_env!("NODE"),
        organization_id: network,
        status: :active
      )

    actor = Sixnet.Actor.system(:overlay_membership, network_id: network)
    {:ok, _ended} = Sixnet.Overlay.Grants.deactivate(actor, grant, "the stack ended this place")' \
    > "$RUN/log/place-ended-$1.log" 2>&1 ||
    fail "$1's place could not be ended: $(tail -n 1 "$RUN/log/place-ended-$1.log" | cut -c1-260)"
}

# placeless DEVICE: the device holds no address, and its daemon runs on: it
# is not removed, so it is not told that it was.
placeless() {
  local deadline=$((SECONDS + 30)) got
  until
    got=$(probe "$1" http://probe/addresses 2> /dev/null | jq -c '. // []' 2> /dev/null)
    [ "$got" = "[]" ]
  do
    kill -0 "$(cat "$RUN/pids/dev-$1")" 2> /dev/null ||
      fail "$1 has no place and was not removed, and its daemon stopped: $(tail -n 1 "$RUN/log/dev-$1.log" | cut -c1-260)"
    [ "$SECONDS" -lt "$deadline" ] || fail "$1 has no place: 30 s on, it still holds ${got:-what its probe does not say}"
    sleep 0.5
  done
}

scenario_v() {
  local net north south hold ada cy dee nora sam pat quin wes wyn rae a b x y n1 n2 e1 e2 s
  local p1 p2 w1 w2 r h1 gate gate_port link path path_a path_b path_c path_d first deadline
  net=$(net v-acme)

  # One person's two devices, each sharing a port with the other, and the
  # person's membership ended: the call a tenant makes, and no device removed.
  # It was their only organisation, so both devices are revoked.
  ada=$(person v-ada "$net")
  device v1 "$net" "$ada"
  device v2 "$net" "$ada"
  a=$(address v1 "$net")
  b=$(address v2 "$net")
  listen v2 "$b" 8080
  listen v1 "$a" 8081
  share v2 "$net" 8080 v1 > /dev/null
  share v1 "$net" 8081 v2 > /dev/null
  reaches "one person's two devices: the first reaches a port the second shares" v1 "$a" v2 "$b" 8080
  reaches "and the second a port the first shares" v2 "$b" v1 "$a" 8081
  api_ok DELETE "/networks/$net/members/$ada" > /dev/null
  denied "$net" v1 v2 8080
  denied "$net" v2 v1 8081
  parts "the person's membership ended" v1 "$a" "$b" 8080
  first=$took
  parts "the person's membership ended" v2 "$b" "$a" 8081
  ok "the person's membership ends: the control plane says neither may reach the other, and ${first}s later neither does"
  stops_revoked v1
  stops_revoked v2
  ok "each device's daemon has stopped by itself, exit code 3, and 6net status says revoked"

  # A device of one person and a device of another, and the first person's
  # membership ended.
  cy=$(person v-cy "$net")
  dee=$(person v-dee "$net")
  device v3 "$net" "$cy"
  device v4 "$net" "$dee"
  x=$(address v3 "$net")
  y=$(address v4 "$net")
  listen v4 "$y" 8080
  listen v3 "$x" 8081
  share v4 "$net" 8080 v3 > /dev/null
  share v3 "$net" 8081 v4 > /dev/null
  reaches "two people's devices: the first reaches a port the second shares" v3 "$x" v4 "$y" 8080
  reaches "and the second a port the first shares" v4 "$y" v3 "$x" 8081
  api_ok DELETE "/networks/$net/members/$cy" > /dev/null
  denied "$net" v3 v4 8080
  denied "$net" v4 v3 8081
  parts "the first person's membership ended" v4 "$y" "$x" 8081
  first=$took
  parts "the first person's membership ended" v3 "$x" "$y" 8080
  forgets "the first person's membership ended" v4 "$x"
  ok "the first person's membership ends: ${first}s later nothing passes either way, and the other person's device no longer lists theirs"
  stops_revoked v3
  holds v4 "$y"
  ok "their device's daemon has stopped by itself, exit code 3; the other's runs on, with its address"

  # Two devices one organisation exports to another, and the link between the
  # two organisations revoked.
  north=$(net v-north)
  south=$(net v-south)
  nora=$(person v-nora "$north")
  sam=$(person v-sam "$south")
  device v5 "$north" "$nora"
  device v6 "$north" "$nora"
  device v7 "$south" "$sam"
  n1=$(address v5 "$north")
  n2=$(address v6 "$north")
  s=$(address v7 "$south")
  api_ok PUT "/networks/$north/policy" "$(jq -n \
    '{policy: "{ \"exports\": [ { \"to\": \"v-south\", \"dst\": [\"v-nora@stack.test\"], \"ip\": [\"tcp:8080\"] } ] }"}')" > /dev/null

  # The offer's answer holds the token the other organisation accepts with,
  # so it is kept with the secrets and sent from a file.
  api_ok POST "/networks/$north/links" '{"consumer_slug": "v-south"}' > "$RUN/secrets/v-link.json"
  link=$(jq -er .link.id "$RUN/secrets/v-link.json") || fail "the offer of a link names no link"
  jq '{token}' "$RUN/secrets/v-link.json" > "$RUN/secrets/v-link.accept"
  api_ok POST "/networks/$south/links/accept" "@$RUN/secrets/v-link.accept" > /dev/null
  api_ok PUT "/networks/$south/policy" "$(jq -n \
    '{policy: "{ \"grants\": [ { \"src\": [\"v-sam@stack.test\"], \"dst\": [\"link:v-north/*\"], \"ip\": [\"tcp:8080\"] } ] }"}')" > /dev/null

  # Each exported device is given an address in the other organisation.
  deadline=$((SECONDS + 60))
  until [ "$(probe v5 http://probe/addresses | jq length)" = 2 ] && [ "$(probe v6 http://probe/addresses | jq length)" = 2 ]; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "a minute after the link, the exported devices hold $(probe v5 http://probe/addresses | jq -c .) and $(probe v6 http://probe/addresses | jq -c .)"
    sleep 0.5
  done
  e1=$(probe v5 http://probe/addresses | jq -er --arg a "$n1" 'map(select(. != $a))[0]')
  e2=$(probe v6 http://probe/addresses | jq -er --arg a "$n2" 'map(select(. != $a))[0]')
  listen v5 "$e1" 8080
  listen v6 "$e2" 8080
  reaches "a link between two organisations: a device of the second reaches the first device the other exports" v7 "$s" v5 "$e1" 8080
  reaches "and the second" v7 "$s" v6 "$e2" 8080

  # The person whose devices are exported joins a third organisation and
  # leaves it again. Each is a membership of theirs written, and each has the
  # control plane make their devices' places follow the organisations they are
  # in: the first in a job, the second before the call is answered. They are
  # no member of the organisation their devices are exported to, as an
  # exported person ordinarily is not, and the devices are there by the link
  # all the same. The links are swept once a minute, and a sweep makes a place
  # that is missing, so the exchange is held for longer than that.
  api_ok PUT "/networks/$net/members/$nora" > /dev/null
  deadline=$((SECONDS + 60))
  until api GET "/networks/$net/nodes/$(node v5)" | jq -e '.status == "active"' > /dev/null 2>&1; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "a minute after its person joined a third organisation, v5 has no place in it"
    sleep 0.5
  done
  allowed "$south" v7 v5 8080
  allowed "$south" v7 v6 8080
  api_ok DELETE "/networks/$net/members/$nora" > /dev/null
  allowed "$south" v7 v5 8080
  allowed "$south" v7 v6 8080
  answers "the exporter joins a third organisation and leaves it: the device of the second goes on being answered by the first exported device, for 75 s" v7 "$s" v5 "$e1" 8080 75
  reaches "and is answered by the second" v7 "$s" v6 "$e2" 8080
  never_ended "the exporter joined a third organisation and left it" "$south" v5
  never_ended "the exporter joined a third organisation and left it" "$south" v6
  holds v5 "$n1" "$e1"
  holds v6 "$n2" "$e2"
  ok "the control plane allowed both throughout, its record of neither device shows an end, and each holds the addresses it held"

  api_ok DELETE "/networks/$north/links/$link" > /dev/null
  denied "$south" v7 v5 8080
  denied "$south" v7 v6 8080
  parts "the link was revoked" v7 "$s" "$e1" 8080
  first=$took
  parts "the link was revoked" v7 "$s" "$e2" 8080
  forgets "the link was revoked" v7 "$e1" "$e2"
  holds v5 "$n1"
  holds v6 "$n2"
  ok "the link is revoked: ${first}s later the device reaches neither and lists neither, and each exported device holds only its own organisation's address"

  # A path revoked while a device waits for a gateway. A device waits when
  # any organisation it is in has no approved gateway, and two of these five
  # are in a second organisation whose gateway is taken away (gateway_removed
  # says how). Four paths are revoked: to a device that waits, from one that
  # waits, between the two that wait, and to one that waits from a device
  # that keeps another path to it. The fifth device then loses its only place
  # and is not removed (place_ended says how).
  #
  # Every device joins before the gateway is taken away: the gateway's own
  # node is in that organisation, so it waits too, and while it does it is
  # told of no new device.
  #
  # The seven devices of the cases above go first, as a scenario's do when
  # the next begins (remove_devices). Nothing below uses them, and the head
  # reads every node that is registered through the busiest minute of the
  # run, which is this case's.
  stop_devices
  remove_devices
  hold=$(net v-wait)
  pat=$(person v-pat "$net")
  quin=$(person v-quin "$net")
  wes=$(person v-wes "$net" "$hold")
  wyn=$(person v-wyn "$net" "$hold")
  rae=$(person v-rae "$net")
  device v8 "$net" "$pat"
  device v9 "$net" "$quin"
  device v10 "$net" "$wes"
  device v11 "$net" "$wyn"
  device v12 "$net" "$rae"
  p1=$(address v8 "$net")
  p2=$(address v9 "$net")
  w1=$(address v10 "$net")
  w2=$(address v11 "$net")
  r=$(address v12 "$net")
  h1=$(address v10 "$hold")
  api_ok GET "/networks/$hold/services" > "$RUN/v-services.json"
  gate_port=$(jq -er '.services[] | select(.kind == "gateway" and .state == "approved") | .port' "$RUN/v-services.json")
  gate=$(api_ok GET "/networks/$hold/nodes/$(jq -er '.services[] | select(.kind == "gateway" and .state == "approved") | .node_id' "$RUN/v-services.json")" |
    jq -er .address)
  listen v10 "$w1" 8080
  listen v9 "$p2" 8080
  listen v11 "$w2" 8081
  listen v11 "$w2" 8082
  listen v11 "$w2" 8083
  listen v12 "$r" 8080
  listen v8 "$p1" 8084
  listen v10 "$w1" 8085
  path_a=$(share v10 "$net" 8080 v8)
  path_b=$(share v9 "$net" 8080 v11)
  path_c=$(share v11 "$net" 8081 v10)
  path_d=$(share v11 "$net" 8082 v9)
  share v11 "$net" 8083 v9 > /dev/null
  share v12 "$net" 8080 v8 > /dev/null
  share v8 "$net" 8084 v12 > /dev/null
  share v10 "$net" 8085 v12 > /dev/null
  reaches "five devices, two of them in a second organisation too: a path to one of those two answers" v8 "$p1" v10 "$w1" 8080
  reaches "and a path from the other" v11 "$w2" v9 "$p2" 8080
  reaches "and a path between the two" v10 "$w1" v11 "$w2" 8081
  reaches "and one of two paths between a pair" v9 "$p2" v11 "$w2" 8082
  reaches "and the other" v9 "$p2" v11 "$w2" 8083
  reaches "and a path to the fifth device" v8 "$p1" v12 "$r" 8080
  reaches "and a path from it" v12 "$r" v8 "$p1" 8084
  reaches "and a path from it to one of the two" v12 "$r" v10 "$w1" 8085
  knocks "a device of the second organisation and that organisation's gateway" v10 "$h1" "$gate" "$gate_port"
  ok "and the second organisation's gateway answers a device of it at its listener"
  gateway_removed "$hold"
  first=$SECONDS
  for path in "$path_a" "$path_b" "$path_c" "$path_d"; do
    api_ok DELETE "/networks/$net/reach/$path" > /dev/null
  done
  waits v10 v11
  [ "$(rendered v8)" != awaiting_gateway ] && [ "$(rendered v9)" != awaiting_gateway ] ||
    fail "a device that is in the one organisation waits for a gateway too"
  denied "$net" v8 v10 8080
  denied "$net" v11 v9 8080
  denied "$net" v10 v11 8081
  denied "$net" v9 v11 8082
  ok "the second organisation's gateway is taken away and the four paths are revoked: the two devices wait, and the control plane says no path may be used"
  parts "only the destination waits for a gateway and the path to it is revoked" v8 "$p1" "$w1" 8080
  ok "only the destination waits: the source does not reach it, $((SECONDS - first))s after the paths were revoked"
  parts "only the source waits for a gateway and the path from it is revoked" v11 "$w2" "$p2" 8080
  ok "only the source waits: it does not reach the destination, $((SECONDS - first))s after"
  knocks "a device waits for a gateway, and that gateway's listener" v10 "$h1" "$gate" "$gate_port"
  ok "a device that waits still reaches the listener of the gateway it waits for"
  parts "both ends wait for a gateway and the path between them is revoked" v10 "$w1" "$w2" 8081
  ok "both ends wait: the source does not reach the destination"
  parts "only the destination waits for a gateway, and one of the source's two paths to it is revoked" v9 "$p2" "$w2" 8082
  reaches "the destination waits and the source keeps another path to it: the revoked one is closed, and the other still answers" v9 "$p2" v11 "$w2" 8083
  forgets "a device waits for a gateway and the one path to it from a peer is revoked" v10 "$p1"
  forgets "a path to a device that waits for a gateway is revoked" v8 "$w1"
  ok "the device that waits and the peer whose one path to it was revoked no longer list each other"

  # The fifth device's only place ends, and the device is not removed.
  place_ended v12 "$net"
  first=$SECONDS
  parts "a device's last place ended" v8 "$p1" "$r" 8080
  parts "a device's last place ended" v12 "$r" "$p1" 8084
  parts "a device's last place ended, and its peer waits for a gateway" v12 "$r" "$w1" 8085
  first=$((SECONDS - first))
  forgets "a device's last place ended" v8 "$r"
  forgets "a device's last place ended, and its peer waits for a gateway" v10 "$r"
  ok "a device's last place ends and the device is not removed: ${first}s later nothing passes to it or from it, and neither peer lists it"
  placeless v12
  forgets "a device has no place" v12 "$p1" "$w1"
  ok "it holds no address and lists neither peer, and its daemon runs on"
}

# ---------------------------------------------------------------------------
# A door (scenario w).
#
# A door is a service only its organisation's gateway may reach: here a
# runner's, which a machine that runs computers carries to a socket. Two
# things keep it. The control plane leaves the door's port out of every rule
# of the door's own organisation, whatever its policy opens, so no other
# device there is let in. And the client binds the door on the machine's
# address in that organisation and on no other address the machine holds.
#
# The second is what matters on a machine that has a place in another
# organisation too, another tenant's. There the other organisation's policy
# decides what reaches the machine's address, as it does for any device: the
# control plane shuts no port in one tenant's rules for a service another
# tenant holds, and says so when asked. What keeps the door there is that
# nothing of it listens.

# stands_behind SOCKET: a program on this machine that is no device and knows
# nothing of 6net accepts streams on that socket, as the program behind a door
# does.
stands_behind() {
  "$RUN/bin/stackprobe" --door "$1" --streams "$RUN/streams" >> "$RUN/log/door.log" 2>&1 &
  started dev-door $!
  local deadline=$((SECONDS + 15))
  until [ -S "$1" ]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "the program behind the door did not start: $(tail -n 1 "$RUN/log/door.log" | cut -c1-200)"
    sleep 0.2
  done
}

# machine_joined DEVICE NETWORK: joined, for a machine's node, which is named
# after the machine and has no person's name after a dot.
machine_joined() {
  grep -q "exchanged: node" "$RUN/log/dev-$1.log" &&
    api GET "/networks/$2/nodes" |
    jq -er --arg n "$1" '.nodes[] | select(.status == "active" and .name == $n) | .node_id' > "$RUN/dev/$1.node" &&
    [ "$(probe "$1" http://probe/addresses | jq length)" -ge 1 ]
}

# runner NAME NETWORK SOCKET: a machine of the tenant's own joins the network
# and carries its runner's door to that socket, as a runner's host does: the
# daemon with `--forward vmrunner=SOCKET`. Waits for it to have joined, as
# device does. With no SOCKET it is a machine that has no runner.
runner() {
  local name=$1 net=$2 socket=${3:-} machine deadline=$((SECONDS + 150))
  machine=$(uuid)
  mkdir -m 700 "$RUN/dev/$name"
  api_ok PUT "/networks/$net/subjects/$machine" "$(jq -n --arg l "$name" '{kind: "machine", label: $l}')" > /dev/null
  api_ok POST "/networks/$net/subjects/$machine/enrollments" > "$RUN/dev/$name.enrollment"
  (
    export TS_DEBUG_USE_DERP_HTTP=1
    exec "$RUN/bin/stackprobe" --state-dir "$RUN/dev/$name" --control "$RUN/dev/$name.sock" \
      --origin "$CONTROL" --file "$RUN/dev/$name.enrollment" --hostname "$name" ${socket:+--forward "vmrunner=$socket"}
  ) >> "$RUN/log/dev-$name.log" 2>&1 &
  started "dev-$name" $!
  until machine_joined "$name" "$net" > /dev/null 2>&1; do
    [ "$SECONDS" -lt "$deadline" ] || fail "$name did not join"
    kill -0 "$(cat "$RUN/pids/dev-$name")" 2> /dev/null || {
      spent_key "$name"
      fail "$name stopped before it had joined: $(tail -n 1 "$RUN/log/dev-$name.log" | cut -c1-260)"
    }
    sleep 0.3
  done
}

# carries NAME SPEC: starts the daemon of a machine that has joined again, on
# the identity it kept, with `--forward SPEC`.
carries() {
  (
    export TS_DEBUG_USE_DERP_HTTP=1
    exec "$RUN/bin/stackprobe" --state-dir "$RUN/dev/$1" --control "$RUN/dev/$1.sock" --hostname "$1" --forward "$2"
  ) >> "$RUN/log/dev-$1.log" 2>&1 &
  started "dev-$1" $!
}

# told_after REVISION DEVICE WHAT: waits until the device's daemon has applied
# a configuration later than that one, which is how it learns of WHAT.
told_after() {
  local deadline=$((SECONDS + 60))
  until [ "$(revision "$2" 2> /dev/null || echo 0)" -gt "$1" ]; do
    kill -0 "$(cat "$RUN/pids/dev-$2")" 2> /dev/null ||
      fail "$2's daemon stopped: $(tail -n 1 "$RUN/log/dev-$2.log" | cut -c1-260)"
    [ "$SECONDS" -lt "$deadline" ] || fail "$2 was not told in a minute that $3"
    sleep 0.3
  done
}

# serving DEVICE SPEC ADDRESS: waits for the machine to say that it serves the
# forward's door at that address, on the runner's port.
serving() {
  local deadline=$((SECONDS + 60))
  until grep -qF "forward $2: serving [$3]:7470" "$RUN/log/dev-$1.log"; do
    kill -0 "$(cat "$RUN/pids/dev-$1")" 2> /dev/null ||
      fail "$1's daemon stopped: $(tail -n 1 "$RUN/log/dev-$1.log" | cut -c1-260)"
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "$1 does not say that it serves the door at [$3]:7470: $(grep -F 'forward ' "$RUN/log/dev-$1.log" | tail -n 2 | cut -c1-300 | tr '\n' ';')"
    sleep 0.3
  done
}

# kept WHAT DEVICE SPEC ADDRESS: the machine bound the forward's door once, at
# that address, and has not said since that nothing is bound.
kept() {
  [ "$(grep -cF "forward $3: serving" "$RUN/log/dev-$2.log")" = 1 ] &&
    grep -F "forward $3: " "$RUN/log/dev-$2.log" | grep -e ': serving ' -e ': nothing bound' | tail -n 1 |
    grep -qF "serving [$4]:7470" ||
    fail "$1: $(grep -F "forward $3: " "$RUN/log/dev-$2.log" | grep -v ': closed ' | cut -c1-200 | tr '\n' ';')"
  ok "$1"
}

# unreached WHAT NAME NETWORK SERVICE: a lease for the service is given, the
# stream of that name is opened through it, and it reaches no program: it ends
# having carried no line, and the program behind the door never saw it. A
# minute for the lease, as leased has, and twenty seconds for the stream to
# end: the machine refuses the gateway at once where nothing listens.
unreached() {
  local what=$1 name=$2 deadline=$((SECONDS + 60))
  until [ -s "$RUN/streams/$name.dial.json" ]; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "$what: no lease was given for the stream $name: $(tail -n 1 "$RUN/log/dev-$name-program.log" 2> /dev/null | cut -c1-200)"
    lease_program "$name" "$3" "$4"
    sleep 1
  done
  deadline=$((SECONDS + 20))
  until jq -e '(.read_err // "") != "" or (.write_err // "") != ""' "$RUN/streams/$name.dial.json" > /dev/null 2>&1; do
    [ ! -e "$RUN/streams/$name.listen.json" ] || fail "$what: the stream $name reached the program behind the door"
    [ "$SECONDS" -lt "$deadline" ] || fail "$what: the stream $name was neither carried nor ended: $(ends "$name")"
    sleep 0.5
  done
  [ ! -e "$RUN/streams/$name.listen.json" ] && jq -e '.rx == 0' "$RUN/streams/$name.dial.json" > /dev/null ||
    fail "$what: the stream $name reached the program behind the door: $(ends "$name")"
  ok "$what"
}

# door_of NETWORK DEVICE: waits for the runner's door the device's heartbeat
# declares there. $door is then its id and $state its state.
door_of() {
  local deadline=$((SECONDS + 60)) found
  until
    found=$(api GET "/networks/$1/services?kind=vmrunner&node_id=$(node "$2")" |
      jq -er '(.services // .)[] | "\(.id) \(.state)"' 2> /dev/null | head -n 1 | grep .)
  do
    [ "$SECONDS" -lt "$deadline" ] || fail "$2's heartbeat declared no runner's door in a minute"
    sleep 1
  done
  door=${found%% *} state=${found#* }
}

# heard NETWORK DEVICE: when the control plane last heard the device's
# heartbeat, as the organisation's tenant is told it.
heard() {
  api_ok GET "/networks/$1/nodes" |
    jq -r --arg n "$(node "$2")" '.nodes[] | select(.node_id == $n) | .presence.last_seen_at // ""'
}

# doors_stay WHAT NETWORK DEVICE [DOOR]: the control plane hears two more
# heartbeats of the device, and the runner's doors of the device declared
# there are then that one, as "ID STATE", or none where no door is given. A
# heartbeat is every half minute, so this is a minute at most of them, and two
# minutes are given.
#
# What is counted is a heartbeat later than one that was read. The first read
# may answer nothing, and what is read after it may be a heartbeat that was
# there all along.
doors_stay() {
  local what=$1 want=${4:-} last="" seen beats=0 deadline=$((SECONDS + 120)) found
  until [ "$beats" -ge 2 ]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "$what: the control plane heard $beats heartbeat(s) of $3 in two minutes"
    seen=$(heard "$2" "$3")
    if [ -n "$seen" ] && [ "$seen" != "$last" ]; then
      [ -z "$last" ] || beats=$((beats + 1))
      last=$seen
    fi
    [ "$beats" -ge 2 ] || sleep 1
  done
  found=$(api_ok GET "/networks/$2/services?kind=vmrunner&node_id=$(node "$3")" |
    jq -r '(.services // .)[] | "\(.id) \(.state)"')
  [ "$found" = "$want" ] ||
    fail "$what: the runner's doors of $3 there are \"$(printf '%s' "$found" | tr '\n' ';')\", and not \"$want\""
  ok "$what"
}

# said_since LINES DEVICE: what the device's daemon has logged since its log
# had that many lines.
said_since() { tail -n "+$(($1 + 1))" "$RUN/log/dev-$2.log"; }

# unbound DEVICE SPEC: waits for the machine to say that it binds nothing for
# the forward.
unbound() {
  local deadline=$((SECONDS + 60))
  until grep -qF "forward $2: nothing bound" "$RUN/log/dev-$1.log"; do
    kill -0 "$(cat "$RUN/pids/dev-$1")" 2> /dev/null ||
      fail "$1's daemon stopped: $(tail -n 1 "$RUN/log/dev-$1.log" | cut -c1-260)"
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "$1 does not say that it binds nothing for $2: $(grep -F 'forward ' "$RUN/log/dev-$1.log" | tail -n 2 | cut -c1-300 | tr '\n' ';')"
    sleep 0.3
  done
}

# allowed NETWORK FROM TO PORT: asked, the control plane says the first device
# may reach that port of the second.
allowed() {
  api_ok GET "/networks/$1/check?from=$(node "$2")&to=$(node "$3")&port=$4" > "$RUN/check.json"
  [ "$(jq -r .allowed "$RUN/check.json")" = true ] ||
    fail "asked whether $2 may reach $3 on $4, the control plane says $(head -c 200 "$RUN/check.json")"
}

# turned_away WHAT FROM FROM-ADDRESS TO-ADDRESS PORT: the request reaches the
# machine it was sent to and is refused there, because nothing listens on
# that port: three times running, and each inside a second. That is not a
# request the overlay does not carry. A dropped one is never answered, and
# the probe gives up on it when its time is out (blocked).
turned_away() {
  local run=0 began
  while [ "$run" -lt 3 ]; do
    began=$(clock)
    fetch "$2" "$3" "$4" "$5" 4s > /dev/null
    [ "$(cat "$RUN/fetch.status")" = 502 ] ||
      fail "$1: $2's probe answered $(cat "$RUN/fetch.status") for [$4]:$5 ($(head -c 200 "$RUN/fetch.body"))"
    grep -qi 'refused' "$RUN/fetch.body" && jq -en --argjson b "$began" --argjson n "$(clock)" '$n - $b < 1' > /dev/null ||
      fail "$1: the request to [$4]:$5 was not refused by the machine: $(head -c 200 "$RUN/fetch.body")"
    run=$((run + 1))
  done
  ok "$1"
}

scenario_w() {
  local north south socket door state a_n a_s c q ada quin pat open
  local door_n door_s b_n b_s mine at unnamed named first lines found
  north=$(net w-north)
  socket=$RUN/dev/w1.door
  mkdir -p "$RUN/streams"
  open='{"acls": [{"action": "accept", "src": ["*"], "dst": ["*:*"]}]}'

  # A machine of the scripted tenant's own that runs computers, and the
  # program its runner is. Its heartbeat says it has a runner, which declares
  # the door and no more.
  stands_behind "$socket"
  runner w1 "$north" "$socket"
  a_n=$(address w1 "$north")
  door_of "$north" w1
  [ "$state" = declared ] || fail "the door the heartbeat declared is $state, and not declared"
  grep -qF "forward vmrunner=$socket: nothing bound" "$RUN/log/dev-w1.log" ||
    fail "the machine does not say that it binds nothing for a door nobody approved: $(grep -F 'forward ' "$RUN/log/dev-w1.log" | tail -n 2 | cut -c1-300)"
  ok "a machine's heartbeat declares its runner's door, and until it is approved the machine binds nothing"

  api_ok PUT "/networks/$north/services/$door/approval" > /dev/null
  leased w-door "$north" "$door"
  grep -qF "forward vmrunner=$socket: serving [$a_n]:7470" "$RUN/log/dev-w1.log" ||
    fail "the machine does not say that it serves the door at [$a_n]:7470: $(grep -F 'forward ' "$RUN/log/dev-w1.log" | tail -n 2 | cut -c1-300)"
  ok "approved, it is bound at [$a_n]:7470, and the organisation's gateway reaches the program behind it: a stream through a lease flows"

  # The door's own organisation, under a policy that opens every port of
  # every device to every device. The control plane leaves the door's port out.
  ada=$(person w-ada "$north")
  device w3 "$north" "$ada"
  c=$(address w3 "$north")
  listen w1 "$a_n" 8080
  api_ok PUT "/networks/$north/policy" "$(jq -n --arg p "$open" '{policy: $p}')" > /dev/null
  reaches "under a policy that opens every port, a device of the door's organisation reaches another port of the machine" w3 "$c" w1 "$a_n" 8080
  denied "$north" w3 w1 7470
  blocked "and not the door's: the control plane leaves it out of the rule, and says so" w3 "$c" "$a_n" 7470

  # Another tenant, with an organisation of its own and a device in it. The
  # machine's operator adds the machine to that organisation as well, with an
  # enrolment the other tenant minted for a person of its own and `6net
  # join`: the same node, with a second address.
  south=$(TENANT=other network w-south)
  quin=$(TENANT=other person w-quin "$south")
  pat=$(TENANT=other person w-pat "$south")
  TENANT=other device w2 "$south" "$quin"
  q=$(TENANT=other address w2 "$south")
  TENANT=other api_ok POST "/networks/$south/members/$pat/enrollments" '{"label": "w1"}' > "$RUN/dev/w1.second"
  joins_too w1 "$RUN/dev/w1.second" "$CONTROL" --yes
  [ "$code" = 0 ] || fail "6net join --yes ended with exit code $code: $(tail -n 1 "$RUN/log/add-w1.log" | cut -c1-260)"
  a_s=$(TENANT=other address_when_added w1 "$south")
  holds w1 "$a_n" "$a_s"
  ok "the machine is added to another tenant's organisation: the same node, $a_n as before and now $a_s"

  # That organisation's policy opens every port too, and it has no door: the
  # door is the first tenant's. So its rules let its device in at the door's
  # port of the machine's address there, and the control plane says so.
  TENANT=other api_ok PUT "/networks/$south/policy" "$(jq -n --arg p "$open" '{policy: $p}')" > /dev/null
  listen w1 "$a_s" 8080
  reaches "the other tenant's device reaches a port a program listens on at the machine's address there" w2 "$q" w1 "$a_s" 8080
  TENANT=other allowed "$south" w2 w1 7470
  ok "asked about the door's port there, the control plane answers by that organisation's own policy: allowed"
  turned_away "and a request to it is refused by the machine: nothing of the door listens at [$a_s]:7470" w2 "$q" "$a_s" 7470

  # The door is where it was, and was never anywhere else.
  flows "the stream through the door's own gateway flowed throughout" w-door
  leased w-door-again "$north" "$door"
  ok "a new lease from the door's own organisation reaches the program behind it"
  [ "$(grep -cF "forward vmrunner=$socket: serving" "$RUN/log/dev-w1.log")" = 1 ] ||
    fail "the machine bound the door more than once: $(grep -F 'forward ' "$RUN/log/dev-w1.log" | cut -c1-200 | tr '\n' ';')"
  ok "the machine bound the door once, at its address in the door's organisation"

  # A second machine, which each tenant holds as a machine of its own. The
  # program is started as before, with a forward that names no organisation:
  # that is the door of the organisation the machine joined first, and its
  # heartbeat says so, so the door is declared there and nowhere else.
  unnamed="vmrunner=$socket"
  runner w4 "$north" "$socket"
  b_n=$(address w4 "$north")
  door_of "$north" w4
  door_n=$door
  api_ok PUT "/networks/$north/services/$door_n/approval" > /dev/null
  serving w4 "$unnamed" "$b_n"
  leased w-north "$north" "$door_n"
  ok "a second machine's door is approved and bound at [$b_n]:7470, and a stream through a lease from its organisation flows"

  mine=$(uuid)
  TENANT=other api_ok PUT "/networks/$south/subjects/$mine" '{"kind": "machine", "label": "w4"}' > /dev/null
  TENANT=other api_ok POST "/networks/$south/subjects/$mine/enrollments" > "$RUN/dev/w4.second"
  at=$(revision w4)
  joins_too w4 "$RUN/dev/w4.second" "$CONTROL" --yes
  [ "$code" = 0 ] || fail "6net join --yes ended with exit code $code: $(tail -n 1 "$RUN/log/add-w4.log" | cut -c1-260)"
  b_s=$(TENANT=other address_when_added w4 "$south")
  holds w4 "$b_n" "$b_s"
  told_after "$at" w4 "it has a place in the other tenant's organisation"
  TENANT=other doors_stay "the other tenant holds the machine as its own too, and two heartbeats later no door is declared there: the door of a forward that names no organisation is its home organisation's alone" "$south" w4
  door_of "$north" w4
  [ "$door $state" = "$door_n approved" ] || fail "the first tenant's door is $door, $state, and not $door_n, approved"
  flows "the first tenant's door stands, and its stream flows" w-north
  kept "the machine bound one door, once, at its address in the organisation it joined first, and kept it through all of that" w4 "$unnamed" "$b_n"

  # The other tenant's door comes of a forward that names its organisation,
  # by its id: the machine is stopped and started with one, its heartbeat
  # declares the door there, and until that tenant approves it the machine
  # binds nothing.
  named="vmrunner@$south=$socket"
  stops w4
  carries w4 "$named"
  TENANT=other door_of "$south" w4
  door_s=$door
  [ "$state" = declared ] || fail "the door the heartbeat declared in the other tenant's organisation is $state, and not declared"
  unbound w4 "$named"
  ok "started with a forward that names the other tenant's organisation, the machine's heartbeat declares a door there, and until it is approved the machine binds nothing"

  # Both doors stand now. The machine is started with a forward that names
  # the first tenant's organisation: it serves that door, whatever becomes of
  # the other.
  first="vmrunner@$north=$socket"
  stops w4
  carries w4 "$first"
  serving w4 "$first" "$b_n"
  leased w-north-named "$north" "$door_n"
  ok "started with a forward that names the first tenant's organisation, the machine binds that door at [$b_n]:7470, and a stream through a lease from that organisation flows"

  at=$(revision w4)
  TENANT=other api_ok PUT "/networks/$south/services/$door_s/approval" > /dev/null
  told_after "$at" w4 "the other tenant approved its door"
  flows "the other tenant approves its door: the first tenant's stream flows" w-north-named
  leased w-north-again "$north" "$door_n"
  ok "and a new lease from the first tenant's organisation reaches the program"
  TENANT=other unreached "a lease from the other tenant's organisation, for its door, is given and reaches no program: the door the machine serves is the first tenant's" w-south-early "$south" "$door_s"
  kept "the machine bound the first tenant's door once, at its address there, and kept it through all of that" w4 "$first" "$b_n"

  # The program is started as it was at first, with a forward that names no
  # organisation, while the other tenant's door is approved. That door stays
  # as it is. This does not show that the heartbeat declares nothing there: the
  # door that stands has the port, so a second is never made. The step where
  # the other tenant has just taken the machine, and has no door on it, does.
  stops w4
  lines=$(wc -l < "$RUN/log/dev-w4.log")
  carries w4 "$unnamed"
  leased w-north-unnamed "$north" "$door_n"
  TENANT=other doors_stay "started again with a forward that names no organisation, while the other tenant's door is approved: two heartbeats later that door is as it was, and approved still" "$south" w4 "$door_s approved"
  flows "and a stream through a lease from the organisation the machine joined first flows throughout" w-north-unnamed
  [ "$(said_since "$lines" w4 | grep -e ': serving ' -e ': nothing bound' | tail -n 1 | grep -cF "forward $unnamed: serving [$b_n]:7470")" = 1 ] ||
    fail "the machine's log does not end with the door bound at [$b_n]:7470: $(said_since "$lines" w4 | grep -F 'forward ' | tail -n 2 | cut -c1-300 | tr '\n' ';')"

  # The program is started again, with the forward that names the other
  # tenant's organisation. It is that organisation's door alone.
  stops w4
  carries w4 "$named"
  serving w4 "$named" "$b_s"
  TENANT=other leased w-south "$south" "$door_s"
  ok "started again with the forward that names the other tenant's organisation, the machine binds that door at [$b_s]:7470, and a stream through a lease from that organisation flows"

  # The first tenant's door is approved still, and is not the one served.
  # Then the first tenant removes it.
  unreached "a lease from the first tenant's organisation, whose door is approved still, is given and reaches no program: the door the machine serves is the organisation's it names" w-north-late "$north" "$door_n"
  at=$(revision w4)
  api_ok DELETE "/networks/$north/services/$door_n" > /dev/null
  told_after "$at" w4 "the first tenant removed its door"
  flows "the first tenant removes its door: the other tenant's stream flows" w-south
  TENANT=other leased w-south-again "$south" "$door_s"
  ok "and a new lease from the other tenant's organisation reaches the program"
  kept "the machine bound the named organisation's door once, at its address there, and kept it" w4 "$named" "$b_s"

  # The first machine is a person's device in the other tenant's
  # organisation, and a person's device may declare no runner's door. Started
  # with a forward that names that organisation, its heartbeat says the door
  # is for it: none is declared there, the heartbeat is taken,
  # and the control plane's log says why.
  stops w1
  lines=$(wc -l < "$RUN/log/dev-w1.log")
  carries w1 "vmrunner@$south=$socket"
  unbound w1 "vmrunner@$south=$socket"
  TENANT=other doors_stay "a machine that is a person's device in the organisation its forward names declares no door there" "$south" w1
  # The control plane keeps when it heard a heartbeat that it refuses, so the
  # machine is asked whether its own were taken.
  [ "$(said_since "$lines" w1 | grep -cF 'presence ok')" = 1 ] ||
    fail "none of w1's heartbeats was taken: $(said_since "$lines" w1 | grep -F 'report: ' | tail -n 1 | cut -c1-260)"
  [ "$(said_since "$lines" w1 | grep -cF 'to a heartbeat')" = 0 ] ||
    fail "a heartbeat of w1's was refused: $(said_since "$lines" w1 | grep -F 'to a heartbeat' | tail -n 1 | cut -c1-260)"
  ok "and its heartbeats are taken"
  found=$(grep -cF "node $(node w1) advertised vmrunner for organization $south, where it may not be declared" "$RUN/log/control.log" || true)
  [ "$found" = 1 ] ||
    fail "the control plane's log says $found times, and not once, that w1 advertised a door where it may not be declared"
  ok "and the control plane's log says, once, that the door was advertised for an organisation where it may not be declared"
}

# ---------------------------------------------------------------------------
# y. Many devices registered at the head, and what a join and a revoke cost.

# head_asked: how many Worlds the head has read from the control plane so far
# in this run, and how many of those reads were refused, as "READS REFUSED".
# Counted from the control plane's log, as head_calls counts.
head_asked() {
  LC_ALL=C awk '
    / GET \/overlay\/head\/world\/stranger/ { next }
    / GET \/overlay\/head\/world\// { asked[$2] = 1; reads++ }
    / Sent 429 / && ($2 in asked) { refused++ }
    END { printf "%d %d\n", reads, refused }' "$RUN/log/control.log"
}

# together NETWORK PERSON NAME...: the devices join at the same time, and the
# scenario ends if one does not. Each has its own answers from the control plane.
together() {
  local net=$1 who=$2 name pids=
  shift 2
  for name in "$@"; do
    (API_OF=$name device "$name" "$net" "$who" > /dev/null) &
    record $!
    pids="$pids $!"
  done
  for name in $pids; do
    wait "$name" || exit 1
  done
}

# switched_off NAME...: stops each device's daemon. The device stays
# registered: the control plane and the head hold it as they did.
switched_off() {
  local name
  for name in "$@"; do
    signal TERM "$(cat "$RUN/pids/dev-$name")"
    rm -f "$RUN/pids/dev-$name"
  done
}

# The head holds a World for every node registered with it, whether or not the
# node's device runs, and it is the head's reads of them that the control plane
# limits (head_calls). So the organisation is filled to forty nodes, with two
# devices running, and what is measured is what one more join costs the head,
# and whether a path revoked while devices join still closes at once.
scenario_y() {
  local net crowd a b c path i before now reads refused each stranger asked slowed given
  net=$(net y-acme)
  device y1 "$net" "$(person y-ada "$net")"
  device y2 "$net" "$(person y-bob "$net")"
  a=$(address y1 "$net")
  b=$(address y2 "$net")
  listen y2 "$b" 8080
  path=$(share y2 "$net" 8080 y1)
  reaches "the shared port answers" y1 "$a" y2 "$b" 8080

  # Thirty-three more, three at a time, each switched off once it has joined.
  # With the gateway and the two that run that is thirty-six nodes.
  crowd=$(person y-crowd "$net")
  before=$(head_asked)
  i=1
  while [ "$i" -le 33 ]; do
    together "$net" "$crowd" "y-c$i" "y-c$((i + 1))" "y-c$((i + 2))"
    switched_off "y-c$i" "y-c$((i + 1))" "y-c$((i + 2))"
    i=$((i + 3))
  done
  now=$(head_asked)
  reads=$((${now% *} - ${before% *}))
  each=$((reads / 33))
  [ "$each" -le "$Y_READS_A_JOIN" ] ||
    fail "thirty-three devices joined and the head read the control plane $reads times, $each for each: $Y_READS_A_JOIN is allowed"
  ok "thirty-three devices joined, and each cost the head $each reads of the control plane ($Y_READS_A_JOIN are allowed)"

  # Three more join at once, which makes forty nodes with the gateway, and
  # the path is revoked three seconds into their joining.
  (together "$net" "$crowd" y-l1 y-l2 y-l3) &
  i=$!
  record "$i"
  sleep 3
  api_ok DELETE "/networks/$net/reach/$path" > /dev/null
  closes "its path was revoked while three devices joined" y1 "$a" "$b" 8080
  [ "$took" -le 10 ] ||
    fail "a path revoked while three devices joined closed after $took s, and 10 s is allowed"
  ok "a path revoked while three devices joined closed after $took s"
  wait "$i" || exit 1

  # A device that joined in that crowd is told of a path as any other is.
  c=$(address y-l3 "$net")
  listen y-l3 "$c" 8081
  share y-l3 "$net" 8081 y1 > /dev/null
  reaches "a device that joined among them is reached on a port it then shares" y1 "$a" y-l3 "$c" 8081

  now=$(head_asked)
  reads=$((${now% *} - ${before% *}))
  refused=$((${now#* } - ${before#* }))
  [ "$refused" -eq 0 ] ||
    fail "the control plane refused the head $refused of the $reads reads it made while the organisation filled"
  ok "the head read the control plane $reads times while the organisation filled to forty nodes, and none was refused"

  # A program on this machine with no credential asks one of the head's routes
  # on the control plane until it is told to slow down, and goes on asking. It
  # asks for a node called `stranger`, so that its calls can be told from the
  # head's in the log. It is refused and nothing else, a port is shared and
  # reached meanwhile, and none of the head's calls is refused.
  before=$(head_asked)
  "$RUN/bin/stackprobe" --ask "$CONTROL/overlay/head/world/stranger" --every 20ms \
    > "$RUN/log/y-stranger.log" 2>&1 &
  stranger=$!
  started beside-y-stranger "$stranger"
  i=0
  until grep -q '^refused$' "$RUN/log/y-stranger.log"; do
    i=$((i + 1))
    [ "$i" -le 60 ] || fail "a caller with no credential asked for thirty seconds and was never told to slow down"
    sleep 0.5
  done
  listen y2 "$b" 8082
  share y2 "$net" 8082 y1 > /dev/null
  reaches "a port shared while a caller with no credential asks answers" y1 "$a" y2 "$b" 8082
  signal TERM "$stranger"
  wait "$stranger" 2> /dev/null || true
  rm -f "$RUN/pids/beside-y-stranger"
  asked=$(awk '$1 == "answered" && $2 != "none" { n += $3 } END { print n + 0 }' "$RUN/log/y-stranger.log")
  slowed=$(awk '$1 == "answered" && $2 == 429 { print $3 }' "$RUN/log/y-stranger.log")
  # Refused (401) or told to slow down (429), and nothing else. An ask that got
  # no answer at all is not counted.
  given=$(awk '$1 == "answered" && $2 != 401 && $2 != 429 && $2 != "none" { n += $3 } END { print n + 0 }' "$RUN/log/y-stranger.log")
  [ "$given" -eq 0 ] ||
    fail "a caller with no credential was given $given answers that were not refusals: $(awk '$1 == "answered" && $3 > 0 { printf "%s x %s, ", $2, $3 }' "$RUN/log/y-stranger.log")"
  now=$(head_asked)
  reads=$((${now% *} - ${before% *}))
  refused=$((${now#* } - ${before#* }))
  [ "$reads" -gt 0 ] || fail "the head read nothing while a caller with no credential asked"
  [ "$refused" -eq 0 ] ||
    fail "the control plane refused the head $refused of the $reads reads it made while a caller with no credential asked"
  ok "a caller with no credential was refused $asked times, ${slowed:-0} of them told to slow down, and none of the head's $reads reads was"
}

# ---------------------------------------------------------------------------

# Scenario z: a device that one organisation exports to another, as its person
# joins the other and leaves it (docs/policy.md, "Links between
# organisations").

# called NETWORK DEVICE NAME: the organisation comes to give the device's
# address that name, in half a minute at most: as its person joins, the place
# changes hands in a job. It does not say how soon. That the place is the link's
# when a removal has answered is held by the control plane's own tests.
called() {
  local got deadline=$((SECONDS + 30))
  until
    api_ok GET "/networks/$1/nodes/$(node "$2")" > "$RUN/node.json"
    got=$(jq -r '"\(.status) \(.dns_label)"' "$RUN/node.json")
    [ "$got" = "active $3" ]
  do
    [ "$SECONDS" -lt "$deadline" ] || fail "$2 is $got there, and not active $3"
    sleep 0.5
  done
}

scenario_z() {
  local north south nora sam own there from name
  north=$(net z-north)
  south=$(net z-south)
  nora=$(person z-nora "$north")
  sam=$(person z-sam "$south")
  device z1 "$north" "$nora"
  device z2 "$south" "$sam"
  own=$(address z1 "$north")
  from=$(address z2 "$south")
  name=$(api_ok GET "/networks/$north/nodes/$(node z1)" | jq -er .dns_label)

  api_ok PUT "/networks/$north/policy" "$(jq -n \
    '{policy: "{ \"exports\": [ { \"to\": \"z-south\", \"dst\": [\"z-nora@stack.test\"], \"ip\": [\"tcp:8080\"] } ] }"}')" > /dev/null
  # The offer's answer holds the token the other organisation accepts with,
  # so it is kept with the secrets and sent from a file.
  api_ok POST "/networks/$north/links" '{"consumer_slug": "z-south"}' > "$RUN/secrets/z-link.json"
  jq '{token}' "$RUN/secrets/z-link.json" > "$RUN/secrets/z-link.accept"
  api_ok POST "/networks/$south/links/accept" "@$RUN/secrets/z-link.accept" > /dev/null
  api_ok PUT "/networks/$south/policy" "$(jq -n \
    '{policy: "{ \"grants\": [ { \"src\": [\"z-sam@stack.test\"], \"dst\": [\"link:z-north/*\"], \"ip\": [\"tcp:8080\"] } ] }"}')" > /dev/null

  called "$south" z1 "$name.z-north"
  there=$(address z1 "$south")
  holds z1 "$own" "$there"
  listen z1 "$there" 8080
  listen z1 "$there" 8081
  reaches "by the link, a device of the second organisation reaches the exported device on the exported port" z2 "$from" z1 "$there" 8080

  # Its person joins the second organisation. The device is there as theirs.
  api_ok PUT "/networks/$south/members/$nora" > /dev/null
  called "$south" z1 "$name"
  denied "$south" z2 z1 8080
  parts "the exported device's person joined the second organisation" z2 "$from" "$there" 8080
  ok "its person joins the second organisation: the device is there under its own name, and ${took}s later the rule for the link lets nothing through to it"
  share z1 "$south" 8081 z2 > /dev/null
  reaches "it shares another port there, as a member's device does, and is reached on it" z2 "$from" z1 "$there" 8081
  holds z1 "$own" "$there"

  # And leaves it: the device comes to be there by the link again.
  api_ok DELETE "/networks/$south/members/$nora" > /dev/null
  called "$south" z1 "$name.z-north"
  denied "$south" z2 z1 8081
  allowed "$south" z2 z1 8080
  parts "the exported device's person left the second organisation" z2 "$from" "$there" 8081
  ok "its person leaves: the device is there by the link again under the link's name, and ${took}s later the port it shared is closed"
  reaches "and it is reached by the link on the exported port, at the address it had" z2 "$from" z1 "$there" 8080
  holds z1 "$own" "$there"

  # And joins again: what it shared the last time is not shared.
  api_ok PUT "/networks/$south/members/$nora" > /dev/null
  called "$south" z1 "$name"
  parts "the exported device's person joined again" z2 "$from" "$there" 8080
  denied "$south" z2 z1 8081
  blocked "its person joins again: neither the link's port nor the one it shared before is open" z2 "$from" "$there" 8081
  holds z1 "$own" "$there"
  holds z2 "$from"
  ok "it held the one address there throughout, and its daemon never stopped"
}

stop_devices() {
  local f
  # A scenario's devices, and any program it started beside them
  # (pids/beside-*): one a failed step left running must not go on into the
  # next scenario.
  for f in "$RUN"/pids/dev-* "$RUN"/pids/beside-*; do
    [ -e "$f" ] || continue
    signal TERM "$(cat "$f")"
    rm -f "$f"
  done
}

# remove_devices: lets go of every device the scenarios so far have left, for
# each tenant that has it. The control plane then takes the node from the head
# too. Without this a scenario's devices stay registered when it ends, stopped
# and never asked after again. The head this was written for went on reading
# the World of every one of them from the control plane each time it built a
# map: by the middle of a whole run it asked more often than the control plane
# answers it, and a scenario failed for what an earlier one had left
# (README.md, "What it found"). The head the lock names now reads a node when
# it changes, and the devices are still removed: a scenario should meet what
# it made and nothing else.
#
# It runs as the next scenario begins and not as one ends, so a stack that is
# kept still has the devices of its last scenario. Letting go of a device that
# is revoked already answers as the first time did, and a tenant that never
# had it answers 404.
remove_devices() {
  local f id tenant
  for f in "$RUN"/dev/*.node; do
    [ -e "$f" ] || continue
    id=$(cat "$f")
    for tenant in stack other accounts; do
      [ -e "$RUN/secrets/tenant-$tenant.header" ] || continue
      TENANT=$tenant api DELETE "/nodes/$id" > /dev/null
      case $(cat "$RUN/api.status") in
        2* | 404) ;;
        *) say "stack: $(basename "$f" .node) of an earlier scenario was not removed: DELETE /nodes/$id answered $(cat "$RUN/api.status")" >&2 ;;
      esac
    done
    rm -f "$f"
  done
}

# head_calls: how often the head asked the control plane in this run, how
# often in its busiest minute, and how often it was refused. It is said at the
# end of every run, and a run in which the head was refused at all fails. The
# control plane limits how often the head may ask (control/config/config.exs)
# and refuses it after that. A head that is refused learns late what it asked
# after, and the scenario that then fails is whichever was waiting, not the
# one that made the head ask (README.md, "What it found"). The figures are
# counted from the control plane's log.
head_calls() {
  [ -s "$RUN/log/control.log" ] || return 0
  LC_ALL=C awk '
    / GET \/overlay\/head\/world\/stranger/ { next }
    / GET \/overlay\/head\// { asked[$2] = 1; minute[substr($1, 1, 5)]++; total++ }
    / Sent 429 / && ($2 in asked) { refused++ }
    END {
      for (m in minute) if (minute[m] > most) most = minute[m]
      printf "HEAD  asked the control plane %d times: %d in its busiest minute, of the 6000 a minute it is answered, and %d refused\n", total, most, refused
      if (refused) {
        printf "FAIL  the control plane refused the head %d times: it asked more often than it is answered\n", refused
        exit 1
      }
    }' "$RUN/log/control.log"
}

# o: the gateway is moved to another node, by docs/gateway-move.md and with
# the commands it gives.

# move COMMAND: one of the control plane's commands for a move, as an operator
# runs it. What it printed is in $RUN/move.out.
move() { control_eval "Sixnet.Release.$1" > "$RUN/move.out" 2>&1; }

# moves WHAT COMMAND WORDS...: the command ends well, and printed each WORDS.
moves() {
  local what=$1 command=$2 words
  shift 2
  move "$command" ||
    fail "$what: $command failed: $(tail -n 2 "$RUN/move.out" | redact | cut -c1-300)"
  for words in "$@"; do
    grep -qF -- "$words" "$RUN/move.out" ||
      fail "$what: $command did not say \"$words\": $(tail -n 3 "$RUN/move.out" | redact | cut -c1-400)"
  done
  ok "$what"
}

# joins_for_move FILE NAME: a gateway of that name is started with the key in
# the file, and has joined when the dry run names a node to place. The file is
# then deleted, and what the dry run said is in $RUN/move.out.
joins_for_move() {
  local deadline
  mkdir -m 700 "$RUN/$2"
  launch_gateway "$1" "$2" "$MOVE_LEASE_PORT"
  deadline=$((SECONDS + 90))
  until move 'gateway_move_begin(dry_run: true)' && grep -q '^would place node ' "$RUN/move.out"; do
    kill -0 "$(cat "$RUN/pids/$2")" 2> /dev/null ||
      fail "$2 stopped before it had joined: $(tail -n 1 "$RUN/log/$2.log" | redact | cut -c1-260)"
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "$2 did not join: $(tail -n 2 "$RUN/move.out" | redact | cut -c1-300)"
    sleep 1
  done
  rm -f "$1"
}

# gateway_of NETWORK: the node whose gateway listener stands in the
# organisation, or nothing when it has none. No tenant is told which node its
# gateway is, so this reads the stack's own control database.
gateway_of() {
  NETWORK=$1 control_eval '
    {:ok, rows, _started} =
      Ecto.Migrator.with_repo(Sixnet.Repo, fn repo ->
        repo.query!(
          "SELECT node_id FROM node_services WHERE kind = $1 AND status = $2 AND organization_id = $3",
          ["gateway", "approved", Ecto.UUID.dump!(System.fetch_env!("NETWORK"))]
        ).rows
      end)
    IO.puts(["gateway=" | Enum.map(List.flatten(rows), &Ecto.UUID.load!/1)])' 2> /dev/null |
    sed -n 's/^gateway=//p'
}

# lease_tried NAME NETWORK SERVICE SECONDS: as leased, for that long, and
# whether a stream opened is the answer. A stream that does not open is not a
# failure here.
lease_tried() {
  local deadline=$((SECONDS + $4))
  until flowing "$1"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    lease_program "$1" "$2" "$3"
    sleep 1
  done
}

scenario_o() {
  local net north ada bob nora a b c file=$RUN/secrets/gateway-two.env key old wrong new was now
  local service service_n deadline pid moved at name
  net=$(net o-acme)
  north=$(net o-north)
  ada=$(person o-ada "$net")
  bob=$(person o-bob "$net")
  nora=$(person o-nora "$north")
  device o1 "$net" "$ada"
  device o2 "$net" "$bob"
  device o3 "$north" "$nora"
  a=$(address o1 "$net")
  b=$(address o2 "$net")
  c=$(address o3 "$north")
  mkdir -p "$RUN/streams"

  # What is there before the move and should be there after it: a port one
  # device shares with the other, a stream held open between them, and a
  # stream through a gateway lease from a program on this machine.
  listen o2 "$b" 8080
  share o2 "$net" 8080 o1 > /dev/null
  reaches "before the move a device reaches its peer" o1 "$a" o2 "$b" 8080
  accepts o2 "$b" 9301
  accepts o2 "$b" 9302
  share o2 "$net" 9301 o1 > /dev/null
  stream held o1 "$a" "$b" 9301
  service=$(api_ok PUT "/networks/$net/nodes/$(node o2)/services/9302" '{"kind": "api", "approve": true}' | jq -er .id)
  leased lease-old "$net" "$service"
  accepts o3 "$c" 9303
  service_n=$(api_ok PUT "/networks/$north/nodes/$(node o3)/services/9303" '{"kind": "api", "approve": true}' | jq -er .id)
  flows "a stream between the two is open, and one through a gateway lease" held lease-old

  moves "the report of what a move would take from each policy is printed" \
    'gateway_move_report()' 'policies read'
  moves "before a node has joined there is no node to name, and nothing is removed" \
    'gateway_move_begin()' 'no node has joined after it. Nothing was removed.'
  moves "nor is any organisation's listener" 'gateway_move_out_of(:all)' '0 listeners removed'

  # The key a gateway joins with.
  moves "the key the new gateway joins with is minted" "gateway_move_key(\"$file\")" "wrote $file"
  key=$(sed -n 's/^OVERLAY_PREAUTH_KEY=//p' "$file")
  [ -n "$key" ] || fail "the file the key was to be in holds none"
  ! grep -qF -- "$key" "$RUN/move.out" "$RUN/log/control.log" ||
    fail "the key of the new gateway was printed or logged"
  case $(ls -l "$file") in
    -rw-------*) ;;
    *) fail "the file the key is in can be read by others: $(ls -l "$file" | cut -c1-10)" ;;
  esac
  ok "it is in a file only its owner can read, and was neither printed nor logged"

  # A gateway that was not the one meant joins with it. Nothing but the
  # discard ends it here, and then a key is minted again.
  joins_for_move "$file" gateway-wrong
  old=$(sed -n 's/^would remove the gateway listener of node \([0-9a-f-]*\) .*/\1/p' "$RUN/move.out")
  wrong=$(sed -n 's/^would place node \([0-9a-f-]*\) .*/\1/p' "$RUN/move.out")
  [ -n "$old" ] && [ -n "$wrong" ] && [ "$old" != "$wrong" ] ||
    fail "the dry run did not name the two nodes: $(cut -c1-300 "$RUN/move.out")"
  grep -q 'Nothing was changed' "$RUN/move.out" || fail "the dry run did not say that nothing was changed"
  [ "$(gateway_of "$net")" = "$old" ] || fail "the dry run changed the organisation's gateway"
  ok "a gateway joined with it; the dry run names the node it would remove and the node it would place, and changes nothing"
  if move "gateway_move_key(\"$file\")"; then
    fail "a second key was minted after a node had joined for the move"
  fi
  grep -qF "gateway_move_discard(\"$wrong\")" "$RUN/move.out" && [ ! -e "$file" ] ||
    fail "the second key was not refused for the node that joined: $(tail -n 2 "$RUN/move.out" | redact | cut -c1-300)"
  ok "a second key is refused once a node has joined, with the command that ends one that was not meant"
  if move "gateway_move_discard(\"$old\")"; then
    fail "the gateway was discarded"
  fi
  grep -qF "it is the installation's gateway" "$RUN/move.out" && [ "$(gateway_of "$net")" = "$old" ] ||
    fail "the discard of the gateway was not refused for what it is: $(tail -n 2 "$RUN/move.out" | redact | cut -c1-300)"
  moves "the gateway is not discarded; the node that joined is" \
    "gateway_move_discard(\"$wrong\")" "revoked node $wrong"
  signal TERM "$(cat "$RUN/pids/gateway-wrong")"
  moves "no move goes to it after that" 'gateway_move_begin()' 'no node has joined after it. Nothing was removed.'

  moves "another key is minted" "gateway_move_key(\"$file\")" "wrote $file"
  joins_for_move "$file" gateway-two
  new=$(sed -n 's/^would place node \([0-9a-f-]*\) .*/\1/p' "$RUN/move.out")
  [ -n "$new" ] && [ "$new" != "$old" ] && [ "$new" != "$wrong" ] ||
    fail "the dry run did not name the node that joined with the second key: $(cut -c1-300 "$RUN/move.out")"
  ok "the new gateway joined with it, and is the node the dry run names"

  # The new node is named. Every organisation still has the old one.
  moves "the new node is named the gateway" 'gateway_move_begin()' \
    "removed the gateway listener of node $old" "placed node $new"
  moves "named again, nothing is done" \
    'gateway_move_begin()' 'no node has joined after it. Nothing was removed.'
  flows "both streams go on" held lease-old
  device o4 "$net" "$ada"
  was=$(jq -er .enrollment.gateway_addr "$RUN/dev/o4.enrollment")
  ok "every organisation keeps the old node, and a device joins through it (${took}s)"

  # A device that is away for the whole of its organisation's move.
  device o8 "$net" "$ada"
  stops o8

  # Leases. The control plane asks one gateway for every lease, the one its
  # setting names, and a gateway reaches a service only in an organisation
  # whose gateway it is. So the setting is changed first and the
  # organisations are moved at once after it: a new lease fails between the
  # two, and that is the whole of the time.
  leased lease-begun "$net" "$service"
  ok "a lease still opens through the old gateway"
  sed "s|^OVERLAY_GATEWAY_LEASE_URL=.*|OVERLAY_GATEWAY_LEASE_URL=http://127.0.0.1:$MOVE_LEASE_PORT|" \
    "$RUN/secrets/control.env" > "$RUN/secrets/control.env.new"
  mv "$RUN/secrets/control.env.new" "$RUN/secrets/control.env"
  grep -qF "$MOVE_LEASE_PORT" "$RUN/secrets/control.env" || fail "the control plane's lease setting was not changed"
  restart_control
  ! lease_tried lease-between "$net" "$service" 10 ||
    fail "a lease opened through the new gateway in an organisation whose gateway is the old one"
  flows "with the control plane restarted to ask the new gateway for leases, no new one opens yet, and the streams that are open go on" \
    held lease-old lease-begun

  # Every organisation. The old listener goes and the new node is placed in
  # the same act, so it is read at once and not waited for. In a whole run
  # these are the other scenarios' organisations too, and the new gateway
  # fetches a certificate that names an address in each: four times at once
  # and then once a minute, which the waits below allow for.
  moves "the moves are listed first, and none is made" 'gateway_move_out_of(:all, dry_run: true)' \
    "network $net (o-acme): would remove the gateway listener of node $old, and place the gateway here" \
    "network $north (o-north): would remove the gateway listener of node $old, and place the gateway here" \
    '0 listeners removed'
  [ "$(gateway_of "$net")" = "$old" ] || fail "listing the moves changed the organisation's gateway"
  withdrawn=$(clock)
  moves "every organisation is moved to the new node" 'gateway_move_out_of(:all)' \
    "network $net (o-acme): removed the gateway listener of node $old, and placed the gateway here" \
    "network $north (o-north): removed the gateway listener of node $old, and placed the gateway here"
  moved=$SECONDS
  [ "$(gateway_of "$net")" = "$new" ] && [ "$(gateway_of "$north")" = "$new" ] ||
    fail "an organisation that was moved does not have the new node for its gateway"
  ok "the gateway of each is the new node as the command ends"
  leased lease-new "$net" "$service"
  leased lease-north "$north" "$service_n"
  ok "in each a new lease opens through the new gateway, $((SECONDS - moved)) s after the move"
  flows "the stream between the two devices goes on" held
  reaches "and a device reaches its peer" o1 "$a" o2 "$b" 8080
  for name in lease-old lease-begun; do
    BOUND=60 severed "after its organisation was moved, with the old gateway still running" "$name"
  done
  device o5 "$net" "$bob"
  now=$(jq -er .enrollment.gateway_addr "$RUN/dev/o5.enrollment")
  [ "$now" != "$was" ] || fail "an enrolment after the move names the address the old gateway had"
  ok "a device joins through the new gateway, at its own address (${took}s)"
  deadline=$((moved + 180))
  until [ "$(jq -r .gateway_addr "$RUN/dev/o1/node.json")" = "$now" ]; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "a device that was running was not told the new gateway's address within 180 s of the move"
    sleep 1
  done
  ok "a device that was running holds a configuration that names the new gateway, read $((SECONDS - moved)) s after the move"
  device o6 "$north" "$nora"
  ok "a device joins the other organisation too (${took}s)"
  moves "moved again, nothing is" 'gateway_move_out_of(:all)' \
    "0 listeners removed, 0 would be. There is no other node's listener to remove."

  pid=$(cat "$RUN/pids/gateway")
  signal TERM "$pid"
  deadline=$((SECONDS + 20))
  while kill -0 "$pid" 2> /dev/null; do
    [ "$SECONDS" -lt "$deadline" ] || fail "the old gateway did not stop when told to"
    sleep 0.2
  done
  device o7 "$net" "$ada"
  ok "with the old gateway stopped, a device joins (${took}s)"
  at=$(revision o2)
  api_ok PUT "/networks/$net/nodes/$(node o2)/services/9304" '{"kind": "api", "approve": true}' > /dev/null
  told_after "$at" o2 "a service of its own was approved"
  ok "and a device that ran through the move is told of a change to it"

  # The device that was away comes back holding a configuration that names
  # the old gateway, which is stopped.
  resume o8
  at=$SECONDS
  until [ "$(jq -r .gateway_addr "$RUN/dev/o8/node.json")" = "$now" ]; do
    [ "$SECONDS" -lt $((at + 120)) ] ||
      fail "a device that was away for the move still names the old gateway 120 s after it came back: $(tail -n 1 "$RUN/log/dev-o8.log" | cut -c1-200)"
    sleep 1
  done
  ok "a device that was away for the move, back after the old gateway stopped, holds a configuration that names the new gateway ($((SECONDS - at))s)"
  flows "the stream between the two devices, open since before the move, and the lease through the new gateway go on" held lease-new
  reaches "and a device reaches its peer" o1 "$a" o2 "$b" 8080
}

# of_kind KIND PORT: puts a service of that kind on the port of scenario ab's
# machine, approved, and prints its id.
of_kind() {
  api_ok PUT "/networks/$net/nodes/$(node ab2)/services/$2" "$(jq -n --arg k "$1" '{kind: $k, approve: true}')" |
    jq -er --arg k "$1" 'select(.kind == $k and .state == "approved") | .id' ||
    fail "a service of the kind $1 was put on port $2 and is not answered as an approved one of that kind"
}

# opened SERVICE: asks for a path from scenario ab's device to the service. The
# answer is the API's.
opened() {
  api POST "/networks/$net/reach" \
    "$(jq -n --arg n "$(node ab1)" --arg s "$1" --arg e "$(later)" '{node_id: $n, service_id: $s, expires_at: $e}')"
}

# answered WHAT STATUS ERROR: how the API answered last, in $RUN/ab.answer.
answered() {
  [ "$(cat "$RUN/api.status")" = "$2" ] && [ "$(jq -r .error "$RUN/ab.answer")" = "$3" ] ||
    fail "$1: answered $(cat "$RUN/api.status") $(head -c 200 "$RUN/ab.answer"), and not $2 $3"
  ok "$1: $2 $3"
}

scenario_ab() {
  local net pat a b printer console agent
  net=$(net ab-acme)
  pat=$(person ab-pat "$net")
  device ab1 "$net" "$pat"
  runner ab2 "$net"
  a=$(address ab1 "$net")
  b=$(address ab2 "$net")
  mkdir -p "$RUN/streams"

  # One kind for each answer to who reaches it.
  api_ok PUT /service-kinds/printer '{"reach": "open"}' > /dev/null
  api_ok PUT /service-kinds/console '{"reach": "owner"}' > /dev/null
  api_ok PUT /service-kinds/agent '{"reach": "gateway"}' > /dev/null
  TENANT=other api_ok GET /service-kinds > "$RUN/ab.answer"
  jq -e '[.kinds[].name] | any(. == "printer" or . == "console" or . == "agent") | not' "$RUN/ab.answer" > /dev/null ||
    fail "another tenant is shown the kinds this one defined"
  ok "a tenant defines three kinds of its own, and another tenant is shown none of them"

  # Open: whoever is given a path, and the gateway.
  listen ab2 "$b" 9401
  accepts ab2 "$b" 9402
  printer=$(of_kind printer 9401)
  blocked "a service of an open kind is closed until a path is opened to it" ab1 "$a" "$b" 9401
  opened "$printer" > "$RUN/ab.answer"
  reaches "and then the device the path is from reaches it" ab1 "$a" ab2 "$b" 9401
  printer=$(of_kind printer 9402)
  leased ab-printer "$net" "$printer"
  ok "the organisation's gateway reaches one too: a stream through a lease flows"

  # Owner: whoever is given a path, and not the gateway.
  listen ab2 "$b" 9403
  console=$(of_kind console 9403)
  opened "$console" > "$RUN/ab.answer"
  reaches "a service of an owner's kind is reached by the device a path was opened from" ab1 "$a" ab2 "$b" 9403
  api GET "/networks/$net/services/$console/lease-request" > "$RUN/ab.answer"
  answered "no lease is given to it" 409 not_leasable

  # Gateway: the gateway, and nobody by a path or by a policy.
  listen ab2 "$b" 9404
  accepts ab2 "$b" 9405
  listen ab2 "$b" 9406
  agent=$(of_kind agent 9404)
  opened "$agent" > "$RUN/ab.answer"
  answered "no path is opened to a service of a gateway's kind" 409 gateway_only
  agent=$(of_kind agent 9405)
  leased ab-agent "$net" "$agent"
  ok "the organisation's gateway reaches one: a stream through a lease flows"
  api_ok PUT "/networks/$net/policy" \
    "$(jq -n '{policy: ({acls: [{action: "accept", src: ["*"], dst: ["*:*"]}]} | tojson)}')" > /dev/null
  reaches "under a policy that opens every port of every device, the device reaches a port with no service" ab1 "$a" ab2 "$b" 9406
  blocked "and not the port of the gateway's kind" ab1 "$a" "$b" 9404

  api_ok DELETE /service-kinds/printer > /dev/null
  api PUT "/networks/$net/nodes/$(node ab2)/services/9407" '{"kind": "printer", "approve": true}' > "$RUN/ab.answer"
  answered "a kind that is retired takes no new service" 409 kind_retired
  reaches "a service of it that stands is reached as before" ab1 "$a" ab2 "$b" 9401
  flows "and the streams through the leases never stopped" ab-printer ab-agent
}

# Scenario f runs first: it is about a gateway that has not been asked for a
# certificate lately, and the other scenarios' organisations ask for several.
# Scenario o runs after the others but v: it moves the gateway to another node
# and stops the one the others restart and read the log of. Scenario v runs
# last: it leaves an organisation without its gateway, and a device that joins
# after that cannot enrol.
ORDER="f a b c d e k l m n w g h i j p q r s u aa x y z ab t o v"

# shellcheck source=restore.sh
. "$HERE/restore.sh"

run_scenarios() { # "a,c" or nothing for all but those in $ALONE
  local wanted=${1:-} id title known step said code failed=0 lines= prepared=
  for id in $ORDER $ALONE; do
    case ",$wanted," in ",," | *",$id,"*) ;; *) continue ;; esac
    case " $ALONE :$wanted" in *" $id "*:) continue ;; esac
    if [ "$id" != f ] && [ -z "$prepared" ]; then
      (prepare_networks "$wanted") || die "the scenarios' organisations could not be made"
      prepared=1
    fi
    eval "title=\$title_$id known=\${known_$id:-} step=\${known_${id}_step:-}"
    [ -z "$known" ] || [ -n "$step" ] ||
      die "known_$id has no known_${id}_step: a mark names the step that is expected to fail"
    [ -z "$step" ] || [ -n "$known" ] ||
      die "known_${id}_step has no known_$id: a mark says what is wrong, and where it is reported"
    say "$id. $title"
    remove_devices
    rm -f "$RUN/failed"
    # In the background and waited for, so that a signal to this script is
    # acted on at once and not when the scenario ends.
    (
      set -e
      SCENARIO=$id
      "scenario_$id"
    ) &
    started scenario $!
    code=0
    wait $! || code=$?
    rm -f "$RUN/pids/scenario"
    stop_devices
    said=
    [ ! -s "$RUN/failed" ] || said=$(cat "$RUN/failed")
    case "$code:${known:+known}" in
      0:) lines="$lines"$'\n'"PASS  $id  $title" ;;
      0:known)
        failed=1
        lines="$lines"$'\n'"FAIL  $id  $title (it passes now: remove known_$id, which says: $known)"
        ;;
      *:known)
        case $said in
          *"$step"*) lines="$lines"$'\n'"XFAIL $id  $title (expected: $known)" ;;
          '')
            failed=1
            lines="$lines"$'\n'"FAIL  $id  $title (it stopped with no step saying why, and known_$id expects: $step)"
            ;;
          *)
            failed=1
            lines="$lines"$'\n'"FAIL  $id  $title (not the failure known_$id expects, which is at: $step)"
            ;;
        esac
        ;;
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
  say
  head_calls || failed=1
  return "$failed"
}
