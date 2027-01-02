# shellcheck shell=bash
# The restore drill: scenario ac, which follows docs/restore.md. Sourced by
# scenarios.sh, whose helpers it uses.
#
# It stops every part, throws away what it kept and starts it again from a
# backup, so it leaves the stack in a state no other scenario should meet. It
# is run by name and by itself: `stack/run --only ac`.

# The scenarios that run only when they are named.
ALONE="ac"

title_ac="the control plane, the accounts service, the head and the gateway are restored from backups made at different moments, by docs/restore.md: devices keep their addresses, what was withdrawn since is withdrawn before the head answers, and devices join"

# pg URL-FILE TOOL [ARGUMENT...]: one of PostgreSQL's own tools, on the
# database that the address in the file names. Its password is in the tool's
# environment and not on its command line.
pg() {
  local url tool=$2 at
  url=$(cat "$1")
  url=${url#*://}
  at=${url#*@}
  shift 2
  PGUSER=${url%%:*} PGPASSWORD=$(printf '%s' "${url%%@*}" | cut -d : -f 2-) PGHOST=${at%%:*} \
    PGPORT=$(printf '%s' "${at#*:}" | cut -d / -f 1) PGDATABASE=${at##*/} "$PG_BIN/$tool" "$@"
}

url_file() { # control | accounts: the file with the address of its database
  case $1 in
    control) echo "$RUN/secrets/database-url" ;;
    accounts) echo "$RUN/secrets/accounts-database-url" ;;
  esac
}

# dumps SET: both databases, one after the other, while both services run.
dumps() {
  local part
  mkdir -p "$RUN/backup/$1"
  for part in control accounts; do
    pg "$(url_file "$part")" pg_dump --format=custom --no-owner --no-acl \
      --file "$RUN/backup/$1/$part.dump" > "$RUN/log/dump.log" 2>&1 ||
      fail "the backup of the $part database failed: $(tail -n 2 "$RUN/log/dump.log" | cut -c1-260)"
  done
}

# copies: what is kept of the head and of the gateway, while both run.
copies() {
  local dir=$RUN/backup
  mkdir -p "$dir/head" "$dir/gateway/tailscale"
  sqlite3 "$RUN/head/db.sqlite" ".backup '$dir/head/db.sqlite'" ||
    fail "the head's database could not be copied"
  [ "$(sqlite3 "$dir/head/db.sqlite" 'PRAGMA integrity_check')" = ok ] ||
    fail "the copy of the head's database is not whole"
  cp "$RUN/head/noise_private.key" "$dir/head/"
  cp "$RUN/gateway/node.json" "$dir/gateway/"
  cp "$RUN/gateway/tailscale/tailscaled.state" "$dir/gateway/tailscale/"
}

# halt NAME...: each part is told to stop, and has.
halt() {
  local name pid deadline
  for name in "$@"; do
    pid=$(cat "$RUN/pids/$name")
    deadline=$((SECONDS + 40))
    signal TERM "$pid"
    while kill -0 "$pid" 2> /dev/null; do
      [ "$SECONDS" -lt "$deadline" ] || fail "$name did not stop when told to"
      sleep 0.2
    done
  done
}

# up_again NAME URL: the part was started, and answers there.
up_again() {
  local deadline=$((SECONDS + 90))
  until http_ok "$2"; do
    kill -0 "$(cat "$RUN/pids/$1")" 2> /dev/null ||
      fail "$1 stopped as it started again: $(tail -n 1 "$RUN/log/$1.log" | redact | cut -c1-260)"
    [ "$SECONDS" -lt "$deadline" ] || fail "$1 did not answer again within 90 s"
    sleep 0.5
  done
}

# restores PART SET: a new database is made from that backup and analyzed, and
# the service is given its address. The one it had is left as it is.
restores() {
  local file env=$RUN/secrets/$1.env name=restored_$1_$2
  file=$(url_file "$1")
  pg "$file" createdb --template=template0 "$name" > "$RUN/log/restore.log" 2>&1 ||
    fail "no database could be made to restore $1 into: $(tail -n 2 "$RUN/log/restore.log" | cut -c1-260)"
  printf '%s/%s' "$(sed 's|/[^/]*$||' "$file")" "$name" > "$file.new"
  mv "$file.new" "$file"
  pg "$file" pg_restore --no-owner --no-acl --exit-on-error --dbname "$name" \
    "$RUN/backup/$2/$1.dump" > "$RUN/log/restore.log" 2>&1 ||
    fail "the $1 database was not restored: $(tail -n 2 "$RUN/log/restore.log" | cut -c1-260)"
  pg "$file" psql -XqAt -v ON_ERROR_STOP=1 -c ANALYZE > "$RUN/log/restore.log" 2>&1 ||
    fail "the restored $1 database was not analyzed: $(tail -n 2 "$RUN/log/restore.log" | cut -c1-260)"
  awk -v file="$file" '/^DATABASE_URL=/ { getline url < file; printf "DATABASE_URL=\047%s\047\n", url; next } 1' \
    "$env" > "$env.new"
  mv "$env.new" "$env"
}

# both_restored CONTROL-SET ACCOUNTS-SET: the two databases are restored, the
# control plane is started, and then the accounts service, paused.
both_restored() {
  restores control "$1"
  restores accounts "$2"
  accounts_run bin/sixnet_accounts eval 'SixnetAccounts.Release.pause_control("the restore drill")' \
    > "$RUN/log/pause.log" 2>&1 ||
    fail "the accounts service was not paused: $(tail -n 2 "$RUN/log/pause.log" | cut -c1-260)"
  control_eval 'Sixnet.Release.restored()' > "$RUN/log/restored.log" 2>&1 ||
    fail "the configuration numbers were not raised: $(tail -n 2 "$RUN/log/restored.log" | cut -c1-260)"
  launch_control
  up_again control "$CONTROL/healthz"
  launch_accounts
  up_again accounts "$ACCOUNTS/healthz"
  [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$ACCOUNTS/readyz")" = 503 ] ||
    fail "the accounts service was started paused, and says that it is ready"
}

control_report() {
  accounts_run bin/sixnet_accounts eval 'SixnetAccounts.Release.control_report()' > "$RUN/report" 2> "$RUN/log/report.log" ||
    fail "control_report failed: $(tail -n 2 "$RUN/log/report.log" | cut -c1-260)"
}

# reconciles: the report is read, the accounts service is reconciled with the
# control plane, and everything that wrote has been delivered.
reconciles() {
  local tenant deadline
  control_report
  grep -q 'tenant: :ok' "$RUN/report" && grep -q 'unanswered: \[\]' "$RUN/report" ||
    fail "the report does not allow reconciling: $(tr -s ' \n' ' ' < "$RUN/report" | cut -c1-400)"
  tenant=$(sed -n 's/.*tenant_id: "\([0-9a-f-]*\)".*/\1/p' "$RUN/report" | head -n 1)
  accounts_run bin/sixnet_accounts eval "SixnetAccounts.Release.reconcile_control(\"$tenant\")" \
    > "$RUN/log/reconcile.log" 2>&1 ||
    fail "reconcile_control failed: $(tail -n 2 "$RUN/log/reconcile.log" | cut -c1-260)"
  deadline=$((SECONDS + 180))
  until control_report && grep -q 'unfinished_commands: 0' "$RUN/report"; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "180 s after reconciling, commands are still waiting: $(tr -s ' \n' ' ' < "$RUN/report" | cut -c1-400)"
    sleep 1
  done
}

# in_networks DEVICE: how many organisations the control plane has the device
# in, as the accounts tenant is told.
in_networks() { TENANT=accounts api_ok GET "/nodes/$(node "$1")" | jq '.network_ids | length'; }

# counts_past TABLE CONTROL-TABLE COLUMN: the head's count of what it numbers
# in its table is moved to the highest number the control plane has on record.
counts_past() {
  local highest
  highest=$(pg "$(url_file control)" psql -XAtc "SELECT coalesce(max($3::bigint), 0) FROM $2") ||
    fail "the highest $3 the control plane has could not be read"
  sqlite3 "$RUN/head/db.sqlite" "UPDATE sqlite_sequence SET seq = max(seq, $highest) WHERE name = '$1'"
  [ "$(sqlite3 "$RUN/head/db.sqlite" "SELECT seq FROM sqlite_sequence WHERE name = '$1'")" -ge "$highest" ] ||
    fail "the head's count of $1 was not moved to $highest"
}

# head_back: the head is started with no cache of what the control plane told it.
head_back() {
  rm -f "$RUN/head/registry-cache.json"
  launch_head
  up_again head "$HEAD/health"
}

# back WHAT FROM FROM-ADDRESS TO TO-ADDRESS PORT: as reaches, and tried for two
# and a half minutes, since a device whose head was away asks for it again
# after a while.
back() {
  local deadline=$((SECONDS + 150)) got
  until
    got=$(fetch "$2" "$3" "$5" "$6")
    [ "$got" = "$4:$6" ]
  do
    [ "$SECONDS" -lt "$deadline" ] || fail "$1: 150 s on, $2 got no answer from $4 on $6 ($(head -c 200 "$RUN/fetch.body"))"
    sleep 1
  done
  ok "$1"
}

# as_before WHEN: what stood at every backup stands: each device's address, on
# the daemon that never stopped, and each path between them. What was withdrawn
# since the first backup is withdrawn.
as_before() {
  back "$1, a device reaches its peer in the scripted tenant's organisation" ac1 "$a" ac2 "$b" 8081
  back "and one in the person's reaches its peer" ac4 "$x4" ac3 "$x3" 8080
  [ "$(address ac1 "$net")" = "$a" ] && [ "$(address ac2 "$net")" = "$b" ] ||
    fail "$1, the control plane has another address for a device"
  holds ac1 "$a"
  holds ac2 "$b"
  holds ac3 "$c" "$x3"
  holds ac4 "$d" "$x4"
  ok "each device holds the addresses it had"
  blocked "the path that was revoked after the first backup is closed" ac1 "$a" "$b" 8080
  blocked "the member who was removed after it does not reach the organisation" ac5 "$x5" "$x3" 8080
  [ "$(in_networks ac5)" = 1 ] || fail "$1, the control plane has the removed member's device in the organisation"
  ok "and their device is not in it"
}

# numbered_past NUMBER DEVICE...: the newest configuration of each is numbered
# past that.
numbered_past() {
  local past=$1 name number
  shift
  for name in "$@"; do
    number=$(api_ok GET "/networks/$net/nodes/$(node "$name")/world" | jq -er .config.revision) ||
      fail "$name has no numbered configuration"
    [ "$number" -gt "$past" ] || fail "$name's configuration is numbered $number, and not past $past"
  done
  ok "each configuration made since is numbered past any given out before the restore"
}

# goes_on NEW-DEVICE PORT LEASE: the restored stack takes new things: a device
# joins, a path to it opens and closes, and a lease opens. $halted is when the
# control plane was stopped, in the seconds its configurations are numbered by.
goes_on() {
  local path
  device "$1" "$net" "$ada"
  ok "a device joins (${took}s)"
  listen ac2 "$b" "$2"
  path=$(share ac2 "$net" "$2" "$1")
  back "a path opened to it lets it through" "$1" "$(address "$1" "$net")" ac2 "$b" "$2"
  api_ok DELETE "/networks/$net/reach/$path" > /dev/null
  closes "the path was revoked" "$1" "$(address "$1" "$net")" "$b" "$2"
  ok "and closes when it is revoked (${took}s)"
  numbered_past "$halted" "$1" ac2
  leased "$3" "$net" "$service"
  ok "a lease opens through the gateway"
}

# empty_gateway: the gateway's directory is lost, and is made again with the
# two files that were kept.
empty_gateway() {
  mv "$RUN/gateway" "$RUN/lost/gateway.$SECONDS"
  mkdir -m 700 "$RUN/gateway" "$RUN/gateway/tailscale"
  cp "$RUN/backup/gateway/node.json" "$RUN/gateway/"
  cp "$RUN/backup/gateway/tailscale/tailscaled.state" "$RUN/gateway/tailscale/"
}

gateway_serves_again() { # COUNT: more often than that, by its log
  local deadline=$((SECONDS + 90))
  until [ "$(grep -c 'gateway: serving' "$RUN/log/gateway.log")" -gt "$1" ]; do
    kill -0 "$(cat "$RUN/pids/gateway")" 2> /dev/null ||
      fail "the gateway stopped as it started again: $(tail -n 1 "$RUN/log/gateway.log" | cut -c1-260)"
    [ "$SECONDS" -lt "$deadline" ] || fail "the gateway did not serve again within 90 s"
    sleep 0.5
  done
}

# same_gateway WHAT: the node and the address the gateway had.
same_gateway() {
  [ "$(jq -er .node_id "$RUN/gateway/node.json")" = "$gateway" ] && [ "$(gateway_of "$net")" = "$gateway" ] &&
    [ "$(jq -er .gateway_addr "$RUN/dev/ac1/node.json")" = "$at" ] ||
    fail "$1, the gateway is another node or has another address"
  ok "$1, it is the node it was, at the address it had"
}

# Ada and Bob are the scripted tenant's people: ac1 and ac2. Pat and Sue sign
# in: ac3 and ac4 are Pat's, ac5 is Sue's, and Harbor is Pat's organisation.
scenario_ac() {
  local net ada bob a b c d e x3 x4 x5 org slug sue path service gateway at served halted
  mkdir -p "$RUN/streams" "$RUN/lost"
  net=$(network ac-acme)
  place_gateway "$net"
  ada=$(person ac-ada "$net")
  bob=$(person ac-bob "$net")
  device ac1 "$net" "$ada"
  device ac2 "$net" "$bob"
  a=$(address ac1 "$net")
  b=$(address ac2 "$net")
  listen ac2 "$b" 8080
  listen ac2 "$b" 8081
  accepts ac2 "$b" 9501
  path=$(share ac2 "$net" 8080 ac1)
  share ac2 "$net" 8081 ac1 > /dev/null
  service=$(api_ok PUT "/networks/$net/nodes/$(node ac2)/services/9501" '{"kind": "api", "approve": true}' | jq -er .id)
  reaches "a device of the scripted tenant's reaches its peer on one port" ac1 "$a" ac2 "$b" 8080
  reaches "and on another" ac1 "$a" ac2 "$b" 8081
  gateway=$(gateway_of "$net")
  at=$(jq -er .gateway_addr "$RUN/dev/ac1/node.json")

  signs_in ac-pat
  signs_in ac-sue
  logs_in ac3 ac-pat
  logs_in ac4 ac-pat
  logs_in ac5 ac-sue
  c=$(held ac3)
  d=$(held ac4)
  e=$(held ac5)
  press ac-pat / /orgs name=Harbor
  reads ac-pat / "Saved"
  slug=$(account ac3 orgs --json | jq -er '.orgs[] | select(.personal | not) | .slug') ||
    fail "6net orgs does not list the organisation that was made"
  org=/orgs/$slug
  x3=$(second ac3 "$c")
  x4=$(second ac4 "$d")
  listen ac3 "$x3" 8080
  press ac-pat "$org/policy" "$org/policy" 'policy={"acls": [{"action": "accept", "src": ["*"], "dst": ["*:*"]}]}'
  reads ac-pat "$org/policy" "Policy saved"
  invites ac-pat "$org"
  comes_in ac-sue "$RUN/web/ac-pat.invite" "$org" ac5
  x5=$(second ac5 "$e")
  reaches "in an organisation on the accounts service a member's device reaches another's" ac5 "$x5" ac3 "$x3" 8080
  reaches "and so does its owner's own" ac4 "$x4" ac3 "$x3" 8080

  # The backups. What changes between the two sets is in the second alone.
  dumps first
  copies
  ok "the first backup is made: both databases, the head's and what is kept of the gateway"
  [ "$(page ac-pat "$org")" = 200 ] || fail "the organisation's page did not load"
  sue=$(sed -n "s|.*action=\"$org/members/\([^\"/]*\)/remove\".*|\1|p" "$RUN/web/ac-pat.page" | head -n 1)
  [ -n "$sue" ] || fail "the organisation's page offers no member to remove"
  press ac-pat "$org" "$org/members/$sue/remove"
  reads ac-pat "$org" "Saved"
  closes "the member was removed" ac5 "$x5" "$x3" 8080
  api_ok DELETE "/networks/$net/reach/$path" > /dev/null
  blocked "after it a member is removed and a path is revoked" ac1 "$a" "$b" 8080
  device ac6 "$net" "$ada"
  device ac7 "$net" "$ada"
  stops ac7
  dumps second
  ok "two devices join, and the second backup is made of the databases"

  # The control plane from the first backup, and the accounts service from the
  # second. The head and the gateway keep what they had, and are started again.
  halt accounts head control
  halted=$(($(date +%s) - 1767225600))
  both_restored first second
  [ "$(in_networks ac5)" = 2 ] ||
    fail "the control plane was restored to before the member was removed, and does not have their device in the organisation"
  api_ok DELETE "/networks/$net/reach/$path" > /dev/null
  reconciles
  ok "the control plane is restored from the first backup and the accounts service from the second; the tenant withdraws the path again, and the accounts service is reconciled"
  head_back
  served=$(grep -c 'gateway: serving' "$RUN/log/gateway.log")
  halt gateway
  launch_gateway
  gateway_serves_again "$served"
  ok "the head is started after that, and the gateway again"
  as_before "with both started"
  api GET "/nodes/$(node ac6)" > /dev/null
  [ "$(cat "$RUN/api.status")" = 404 ] ||
    fail "a device that joined after the backup is answered $(cat "$RUN/api.status") by the restored control plane, and not 404"
  ok "a device that joined after the backup is not on record: it joins again"
  goes_on ac8 8083 ac-lease-one

  # The gateway alone.
  served=$(grep -c 'gateway: serving' "$RUN/log/gateway.log")
  halt gateway
  empty_gateway
  launch_gateway
  gateway_serves_again "$served"
  same_gateway "with the gateway's directory lost, and its two files put back"
  leased ac-lease-two "$net" "$service"
  ok "and a lease opens through it"

  # Everything at once, and the other way round: the accounts service from the
  # first backup and the control plane from the second.
  served=$(grep -c 'gateway: serving' "$RUN/log/gateway.log")
  halt accounts head control gateway
  halted=$(($(date +%s) - 1767225600))
  mv "$RUN"/head/db.sqlite* "$RUN/head/noise_private.key" "$RUN/lost/"
  cp "$RUN/backup/head/db.sqlite" "$RUN/backup/head/noise_private.key" "$RUN/head/"
  empty_gateway
  both_restored second first
  press ac-pat "$org" "$org/members/$sue/remove"
  reads ac-pat "$org" "Saved"
  reconciles
  ok "every part is started from backups, the accounts service's the older: its owner removes the member again while it is paused, and it is reconciled"
  counts_past nodes nodes head_node_id
  counts_past pre_auth_keys enrollments preauth_key_id
  head_back
  launch_gateway
  gateway_serves_again "$served"
  # The first key the restored head makes, asked for once.
  api_ok POST "/networks/$net/members/$ada/enrollments" '{"label": "ac-first"}' > "$RUN/dev/ac-first.enrollment"
  api_ok DELETE "/enrollments/$(jq -er .enrollment.enrollment_id "$RUN/dev/ac-first.enrollment")" > /dev/null
  ok "every part is up, and the first enrolment asked for is made"
  as_before "with everything restored"
  same_gateway "with everything restored"

  # On record at the control plane, and not at the head.
  resume ac7
  ended ac7 90
  note "a device the control plane has and the head does not: its daemon is ${code/#[0-9]*/stopped, exit code $code}, and 6net status says $(client_state ac7)"
  api_ok DELETE "/nodes/$(node ac7)" > /dev/null
  goes_on ac9 8084 ac-lease-three
}
