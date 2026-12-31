# The whole stack, on one machine

`stack/run` builds every part of 6net, starts them together on this machine,
signs people in, sends traffic between their devices, and stops everything
again. It answers two questions that nothing else here does: which revisions
of the four repositories work together, and whether a change to one of them
still does.

    stack/run

It needs Go, Elixir and Erlang (the versions `control/` needs), `git`, `curl`,
`jq` and `openssl`, and PostgreSQL 18: either `initdb` on `PATH`, or a database
it may use, named in `STACK_DATABASE_URL` as `ecto://USER:PASS@HOST:PORT/DATABASE`.
It needs no root, no TUN device and no Docker. The first run builds the head
and the relay and takes some minutes. Later runs take about thirty minutes
on a Mac without scenario o, which has not been timed: about eighteen for
scenarios a to f, k to n, t, v to z and ab (`--no-accounts`), of which v is
about four, x about three and y about two (z and ab have not been timed), and
about twelve for g to j and p to s (`--accounts`).

It prints one line for each check as it goes, and at the end one line for each
scenario: `PASS`, `FAIL`, or `XFAIL` for one marked in
[`scenarios.sh`](scenarios.sh) as expected to fail because the product is
[wrong](#what-it-found) (none is, now). It exits 0 only if nothing failed.
The `HEAD` line at the end says how often the head asked the control plane in
the run, how often in its busiest minute, and how often it was
[refused](#what-it-found). A run in which it was refused at all fails, and a
`FAIL` line under it says so.

A mark names the step that is expected to fail, and says what is wrong. The
scenario is `XFAIL` only when it fails at that step. If it fails at another
step, or stops with no step saying why, it is a failure of the run, because
something else is wrong; and if it passes it is a failure too, so its mark is
removed with the fix. `stack/selftest` tries those rules on made-up scenarios,
with no stack, in a few seconds.

## What is in the stack

Everything is a plain process, listening on this machine only where it can be
told to.

| Part | Built from | How it runs |
|---|---|---|
| PostgreSQL | what is installed | A new cluster in the run's directory, on its own port. With `STACK_DATABASE_URL`, that database, which is left with the run's data in it |
| Control plane | `control/` in this checkout | The production release (`mix release`), with `bin/migrate` and `bin/server`, both listeners on |
| Head | [`stack.lock`](stack.lock) | `headscale serve`, with `registry.url` set to the control plane |
| Relay | [`stack.lock`](stack.lock) | The `derpex` release in its baseline profile, unmodified |
| Gateway | `client/` in this checkout | `6net-gateway`, joined the way `control/README.md` says, by `Sixnet.Release.bootstrap_gateway` |
| Devices | `client/` in this checkout | [The probe](#the-probe), in userspace mode, each with its own state directory |
| Accounts | `accounts/` in this checkout | The production release, with `bin/migrate` and `bin/server`, and a database of its own on the same PostgreSQL |
| Mail | [`mail/main.go`](mail/main.go) | A server that keeps what the accounts service sends: [signing in](#signing-in) |

The control plane has three tenants, each made with
`Sixnet.Release.create_tenant`:

- **The scripted tenant** is a credential and `curl`. Scenarios a to f, k to o, t, v to z and
  ab drive `/api/v1` with it for networks, people, enrolments, services, paths and
  policies, and its devices join with an enrolment file. Its devices hold the
  control plane's own address as their origin, which is what `LOGIN_ORIGIN` is
  set to.
- **The accounts tenant** is the accounts service, which is given the second
  credential as its `CONTROL_CREDENTIAL`. The tenant's `login_origin` is the
  accounts service's address. Scenarios g to j, p to r and aa never use that
  credential to change anything: a person signs in, and their devices join
  with `6net login`. Scenario s uses it once, [to move a sign-in's
  time](#a-sign-in-that-runs-out).

- **The other tenant** is a second credential and `curl`, with nothing else
  to it. Scenario w uses it for an organisation that is not the scripted
  tenant's, where no person has to sign in.

Scenarios p to s and u are about a device that the first two tenants hold: one
that joined through either and was then added by the other. Scenario w is
about a machine that the scripted tenant and the other tenant hold.

The accounts service and the mail server are built and started only when a
scenario that signs a person in is to run: g to j, p to s, u and aa.

## Signing in

A person here is a cookie jar and `curl`, and signs in the way a person does:
they ask for a link at `/login`, the accounts service mails it, and they use
it. `6net login` is the command itself, run with `--no-browser`: it prints a
code, and the person enters it at `/device` and approves, each a form sent
with the page's own token.

The accounts service sends mail only over TLS, to a server whose certificate
it can verify, and has no setting to do otherwise. So the mail server makes a
certificate authority for the run, and the accounts service is started with
`ERL_FLAGS=-public_key cacerts_path ...`, which names that authority's
certificate as the only one this one process trusts. It is Erlang's own
setting. No trust store of the machine is touched, and nothing in `accounts/`
is changed or configured in a way a deployment could not be.

The accounts service is told where it is with `BASE_URL`, so the link in a
mail and the link `6net login` prints are opened as they were written, and it
listens on this machine only (`BIND_IP`).

One thing is not as a person would do it: **no page's JavaScript runs.** The
page a sign-in link opens reads the token from the link with a script and puts
it in its form, and so does the page an invitation link opens. The harness does
that one step itself, and sends the form.

## What it proves

Each scenario asserts on an HTTP request sent over the overlay from one device
to another, and on the control plane's own view only where that is the point.
In k and l one end of the request is a program on this machine that is no
device: `curl`, or a listener. Scenario x asserts on connections it opens once
and holds open, and not on requests.

| | Scenario |
|---|---|
| a | Two devices in one organisation. Nothing is reachable. After a service is declared on one and a path to it opened from the other, that port answers and another port on the same device does not. Revoking the path closes it |
| b | One device in two organisations. It holds an address in each and reaches a peer in each, from its address there. The control plane refuses a path between the two peers, and neither reaches the other |
| c | A revoked device. Its daemon stops by itself with exit code 3, `6net status` says `revoked`, and started again it is refused and stops again. Then the same with the `6net` command itself |
| d | An organisation with an [access policy](../docs/policy.md). With no service and no path, the rule's port answers, another port does not, and the destination cannot open a connection back. The device's World is version 2 while the policy is there. Clearing the policy closes the port |
| e | A pair forced through the relay. Both are started with `TS_DEBUG_ALWAYS_USE_DERP=1`, which stops the engine sending to a peer's own endpoint. The request is answered, and each reports its path to the other as the relay |
| f | Organisations made one straight after another. A device joins each of the first two within seconds of being enrolled. Then organisations are made until the gateway says it is making one wait for its certificate: a device enrolled into that one waits for it, and joins without its daemon stopping. This scenario runs first |
| g | A person signs in with a mailed link. `6net login` on two devices, each approved in the person's browser, joins them to the person's own organisation, and each daemon comes up live on the identity the command left. Nothing is reachable between them. After `6net share` on one, that port answers the other and another port does not. `6net unshare` closes it |
| h | A device of each tenant. The scripted tenant's device reaches its own peer. The control plane tells each tenant that the other's device does not exist, and refuses the scripted tenant a path from it. Neither device reaches the other, on a port each has shared with its own |
| i | A person removes a device with the button on their home page. Its daemon stops by itself with exit code 3, `6net status` says `revoked`, the person's other device gets no answer from it, and started again it is refused and stops again. The home page and `6net devices` no longer list it, and the other device stays live. The removed device then leaves, with no login left to it, and its identity is gone |
| j | Two devices of one person join with `6net login`, and one leaves. The origin it holds is the accounts service, which passes its withdrawal on to the control plane. Its identity is gone, the home page and `6net devices` stop listing it without the accounts service having been told by anything but the control plane's events, and the person's other device is still listed, still live and still holds its address |
| k | A device with no interface, run as `6net serve --userspace --socks5` itself, and a program on its machine: `curl` through the proxy. It says at start that any user or process on the machine can use a loopback port with no password. An address on this machine, a name, and an IPv4 address written as IPv6 are each refused, though the control plane they name answers directly, and so is the device's own address; for each the device's log says that the proxy would not dial it, which is what tells a refusal from a connection that was tried and failed. Nothing answers through the proxy until a port is shared with the device; then that port answers and another does not. Started again on a unix socket with a password file, the socket has mode 0600, `curl` without the password is refused, and with it reaches the shared port |
| l | A device with no interface, run as `6net serve --userspace --forward-shares --socks5` itself, and a listener on `127.0.0.1` that knows nothing of 6net. Nothing reaches it until the device's port is shared; then a peer's request to the device's address is answered by the listener. A program on the machine that asks the device's own proxy for that address and port is refused, with nothing dialled. Another port that listens on the machine and was not shared stays closed to the peer, and the proxy's own port is not carried even when it is shared, which the device says. Removing the service closes the port, and the device says that it stopped carrying it. Shared again, it answers again. The same device started without `--forward-shares` answers nothing, with the service and the path still there |
| m | A tenant's claim on a person's device lapses and is renewed. Two devices each reach a port the other shares. The tenant gives its claim on one an expiry twenty seconds off and asks nothing more. Within a minute or so of that time the device reaches nothing and nothing reaches it. The control plane still lists it, with `claim_lapsed`, and says `claim_expired` when asked why. Its daemon keeps running, and `6net status` says its sign-in to the organisation has expired. The tenant renews the claim, and both ports answer again, with the address the device had and the daemon that never stopped |
| n | A device kept in a state directory of its own, on a machine that has the 6net service installed. The unit `6net install` writes is put under a directory that stands for `/`, and nothing is installed or uninstalled. With the unit on the device's own directory, `leave` goes to uninstall the service and withdraws nothing until it has; the same by a path with a symbolic link in it. A state directory that is itself a symbolic link is refused before the service is looked at. A second device's daemon is started by a path with `x/..` in it, where `x` is a link: its identity is kept in the directory the path names once `x/..` is struck from it, and not where the link and `..` lead; the unit written for that path names the plain one, and `leave` by either way of writing the path goes to uninstall that service, with nothing withdrawn. With the unit on another directory the first device leaves, the control plane lists it no longer, and the unit is as it was |
| o | The gateway is moved to another node, by [the runbook](../docs/gateway-move.md) an operator follows and with the commands it gives, under two organisations with devices that run, a stream between two of them and a stream through a gateway lease. Before another node has joined, the commands remove nothing. The key the second gateway joins with goes to a file only its owner can read, and is neither printed nor logged. A gateway joins with it that is taken to be the wrong one: a dry run names the node it would remove and the node it would place, and changes nothing, and a second key is refused. The gateway there is cannot be discarded, and the node that joined is; there is then no node to move to, another key is minted, and a gateway joins with that one. The new node is named: both streams go on, a device joins through the old gateway, which every organisation still has, and a new lease opens through it. The control plane is restarted to ask the new gateway for leases: no new lease opens, and the streams that are open go on. Every organisation is then moved by one command: the gateway of each is the new node as the command ends, a new lease opens in each, the leases opened through the old gateway end at both ends while it still runs, the stream between the devices goes on, a device joins through the new gateway, and a device that ran throughout holds a configuration that names it. A second run finds nothing to move. The old gateway is stopped: a device joins, a device that ran through the move is told of a change to it, and a device that was switched off for the whole move comes back and is given a configuration that names the new gateway. This scenario runs after every other but v |
| p | One device, two tenants, in either order. A device an organisation enrolled is added to a person's account with `6net login`, and a device that logged in is added with an organisation's enrolment and `6net join`, each while its daemon runs. Without `--yes` and with nobody to ask, neither is added: the login just approved is ended, and the enrolment is left unused and is the one that then adds the device. Added, each is the same node and the same daemon, keeps its address and gains one, and reaches a peer in each organisation from its address there; two peers that share no organisation reach nothing. `6net leave` on such a device, with nobody to ask and no `--yes`, refuses, says what the device was added to and removes nothing (in CI only: see below). Then each tenant takes back what it gave: the organisation releases the first device and the person removes the second on their home page. Each stays in the other's organisation on the address it had, its daemon never stops, and `6net status` says `live` |
| q | A device added to a second organisation while its daemon runs is given the configuration that names it within half a minute: `6net login` leaves the enrolment for the daemon, which presents it and says so in its log |
| r | A device that logged in takes an organisation's enrolment with `6net join --origin` naming the origin the organisation gives, which is the control plane's and not the accounts service's that the device holds. It is not refused: the command says that the machine keeps the origin it has and that the one given is not used, and adds the device. It is the same node and the same daemon, holds the origin it held, keeps its address and gains one, and reaches a peer in the organisation from its address there |
| s | A sign-in lapses and `6net login` renews it, through the accounts service. The device is a person's, and an organisation of the scripted tenant's has it too. As it joins, the control plane holds 180 days for the accounts service's claim. The time is then [moved to 70 seconds off](#a-sign-in-that-runs-out), and the accounts service tells the control plane within a minute. At that time `6net orgs` on the device is refused and says to sign in again. Within a minute or so the device reaches nothing in its person's organisation and nothing there reaches it. In its other organisation it reaches its peer and is reached, throughout. Its daemon keeps running, and `6net status`, `6net devices` on the person's other device and the person's home page each say the sign-in has expired. `6net login` on the device, approved in the browser, renews it: the control plane holds 180 days again, and the device is back on the address it had, with the same paths and the same daemon |
| t | The certificate authority's root is replaced, by [the procedure](../control/README.md#replacing-the-certificate-authoritys-root) an operator follows, under two running devices. Each keeps the one root, and the certificate the gateway serves verifies under it. A second root is staged: within seconds each device keeps both, and `ca_status` counts each as holding it. One device is restarted. It comes back keeping both and is counted again. The control plane is restarted too, as a deploy of it during a replacement would: it comes back with the same two roots, still counts both devices as holding the staged one, and gives each device a configuration made after it. Every certificate from there on is signed by a control plane that read the new root's key back from its database. A third device was switched off before the stage and stays off. `ca_activate` is refused inside the fifteen minutes a planned replacement waits; with `force: true` it moves issuance, names the device that is switched off as not holding the new root, and names neither of the two that run as left behind. The old root cannot be retired while the gateway serves its certificate. The gateway is restarted, and from each device the certificate it serves verifies under the new root alone. A port each device then shares is in the configuration it is given through that certificate. The old root is retired: each device keeps the new one alone, and `ca_status` has each as having dropped the old. The first device's daemon ran throughout. The other is restarted again and comes back on the new root alone, and a device enrolled after the retirement joins and reaches its peer. This scenario runs after every other but o and v |
| u | One device, two tenants, and each tenant's claim on it lapses and is renewed in turn. A device the scripted tenant enrolled is added to a person's account, so the scripted tenant's claim is the older and the device's gateway is its. That claim lapses: the device is out of the scripted tenant's organisation, and its traffic in the person's goes on. The device holds a stream open in each organisation from before the claim's time. The one in the scripted tenant's flows until the control plane records the lapse, and is closed at both ends within ten seconds of that, with an error that says access to it was withdrawn at one end at least; the one in the person's flows throughout, and once the claim is renewed a new stream opens where the first was closed. The accounts tenant is asked what it is shown of the device (`GET /networks/N/nodes/ID/world`: its configuration and rules, with their revisions and times) before the lapse, during it and after the renewal, and the three answers must be the same to the byte. Then the other way round: the accounts tenant's claim lapses and is renewed, the device's traffic in the scripted tenant's organisation goes on, and the scripted tenant's three readings must be the same. The device's daemon runs throughout and ends holding both addresses. |
| v | A place two devices shared ends, and each time nothing should pass between them and neither should list the other, within the half minute the harness allows; the seconds it took are printed. A person with two devices has their membership ended, by the call a tenant makes and with no device removed: the control plane says neither device may reach the other, neither does, and both stop by themselves as revoked. One of two people has theirs ended: nothing passes either way, the other person's device stops listing theirs and runs on. An organisation exports two devices to another over a [link](../docs/policy.md#links-between-organisations). The person whose devices they are joins a third organisation and leaves it again: the device that reaches them should go on being answered for longer than the minute between two sweeps of the links, the control plane should allow it throughout, and the second organisation's record of neither device should show an end. Then the link is revoked: the device that reached them reaches and lists neither, and each holds only its own organisation's address again. Paths are revoked while a device [waits for a gateway](#a-gateway-that-is-not-there): to a device that waits, from one that waits, between two that wait, and to one that waits from a device that keeps another path to it; the device that waits should stop listing a peer it has no path with, and should still reach the listener of the gateway it waits for. Last, a device's only place is ended and the device is [not removed](#a-gateway-that-is-not-there): nothing should pass to it or from it, no peer should list it, and it should hold no address and list no peer while its daemon runs on. This scenario runs last |
| w | A runner's door, on a machine that two tenants hold. A machine of the scripted tenant's own joins as a runner's host does, with the daemon's `--forward vmrunner=SOCKET`, and a program that knows nothing of 6net listens on the socket. Its heartbeat declares the door, and until the tenant approves it the machine binds nothing and says so. Approved, the machine says that it serves the door at its address in the organisation, port 7470, and a stream through a lease from the organisation's gateway flows to the program. The organisation is then given a policy that opens every port of every device to every device: another device there reaches another port of the machine, the control plane says it may not reach the door's, and it does not. The machine is then added to an organisation of the other tenant's, with an enrolment that tenant minted for a person of its own and `6net join`: it is the same node, with a second address. That organisation has the same open policy and no door, so its rules let its own device in at port 7470 of the machine's address there, and the control plane, asked, says so: a door is its own organisation's, and [another organisation's policy](../docs/policy.md#what-a-policy-can-and-cannot-do) governs the machine's address there. The other tenant's device reaches a port a program listens on at that address, and a request to port 7470 there is refused by the machine at once, three times running, which is a machine with nothing listening and not a request the overlay dropped. The stream through the door's own gateway flowed throughout, a new lease reaches the program, and the machine's log has bound the door once. A second machine of the scripted tenant's own then joins in the same way, its door is approved and a stream through a lease flows. The other tenant makes the machine one of its own machines too, with a machine's enrolment and `6net join`. A forward that names no organisation is its home organisation's, and the machine's heartbeat says which organisation its door is for: two heartbeats on, no door is declared in the other tenant's organisation, the first tenant's door stands approved, its stream is still flowing, and the machine's log has bound one door, once, at its address in the organisation it joined first. The other tenant's door comes of a forward that names its organisation. The machine is stopped and started with `--forward vmrunner@ORGANISATION=SOCKET`, naming the other tenant's organisation by its id: its heartbeat declares the door there, and until that tenant approves it the machine binds nothing and says so. Both doors stand from here. Started with a forward that names the first tenant's organisation, the machine binds that door at its address there and a stream through a lease flows. The other tenant then approves its door: the first tenant's stream is still flowing, a new lease from the first tenant's organisation reaches the program, a lease from the other tenant's organisation, for the door approved there, is given by the gateway and reaches no program, and the log has bound the first tenant's door once. Started again with the forward that names no organisation, while the other tenant's door is approved, it serves the first tenant's: two heartbeats later the other tenant's door is as it was, approved still, and the stream flows. Started again with the forward that names the other tenant's organisation, the machine binds that door at its address there, a stream through a lease from that organisation flows, and a lease from the first tenant's organisation, whose door is approved still, reaches no program. The first tenant then removes its own door: the stream is still flowing, a new lease from the other tenant's organisation reaches the program, and the log has bound the named door once and kept it. Last, the first machine, which is a person's device in the other tenant's organisation, is started with a forward that names that organisation. A person's device may declare no runner's door, so two heartbeats on none is declared there, though the heartbeats were taken, and the control plane's log says once that a door was advertised for an organisation where it may not be declared |
| x | A connection that is open already when access to it is withdrawn. Two devices are each in two organisations, and two more are started as a node is that was told to leave such connections open. Six streams are opened and held, with a line each way every second: two between the first two devices in the first organisation, each on a path of its own, one between them in the second, one from a program on this machine through a gateway lease into each organisation, and one between the two devices told to leave theirs open. First what must close nothing. The tenant gives its claim on the dialling device twenty seconds and renews it after ten; the control plane is stopped where it stands for thirty seconds, and then the head; and after the control plane's job that finds a claim due has had its minute, all six streams still flow and none has gone five seconds without a line. Then what must close a connection, within ten seconds and at both ends, with an error at each, and at one end at least an error that says access to it was withdrawn (the lease's stream apart, which is last here); neither end reads the end of the stream, which nobody ended, and nor does the device's end of a lease. A path is revoked while the other still joins the two devices: its stream is closed and no new connection is let in on the port, while every other stream goes on. The path is given back: a new connection opens on it, and the closed one stays closed and delivers nothing that was written to it since. A path between the two devices told to leave theirs open is revoked: no new connection is let in, and eleven seconds later neither end of the open one has been told anything. The dialling device's person leaves the first organisation: the remaining stream there is closed, the same device's stream in the second organisation goes on, and its daemon keeps running. A service a lease is open to is removed: that lease's stream is closed, and the lease into the other organisation goes on. Three things close such a lease, the device's node, the gateway's node, and the gateway itself when the service leaves its directory, and whichever is first somebody must have said why: either an end is told that access to it was withdrawn or, when the gateway closes it before the device does and neither end is told why, the gateway's log says so, of that lease by its two addresses, its port and its node service, or of that connection by its two addresses and its port; a stream that ended with none of these fails. Then the head is stopped where it stands, so that no node is given other rules, and the service the other lease is open to is removed: that lease is closed all the same, by the gateway, which holds a lease to its own directory, and there only the gateway's line about the lease will do; the stream between the two devices in that organisation goes on. Last the service is declared again, a lease is opened to it, and the gateway is stopped and started as a deploy of it does, with nothing withdrawn: the lease is closed at both ends within the bound, the device's end was told by the gateway that stopped (it read the end of the stream, or its reading ended before that gateway was gone: a gateway that stops and tells nobody leaves the device's end to read a reset from the one started next, seconds later and still inside the bound), and the gateway says it closed at least as many leases as this scenario had open, which is one. It says a number and names no lease, and it can hold a lease of an earlier scenario's for minutes after that lease's device and program were ended, so more than one is no failure. If the scenario fails, at whatever step, it prints every lease asked for in the run, with the scenario that asked, its node service and what its ends saw, and every line of the gateway's log about leases, with whose lease it is where the line names a node service. Every device here has no interface, so every connection is one the client itself holds |
| y | Forty nodes registered in one organisation, and what a device joining and a path revoked cost the head. The head holds a World for every node registered with it, whether or not the node's device runs, and the control plane limits how often the head may ask. Two devices run, and one reaches a port the other shares. Thirty-three more join, three at a time, and each is switched off once it has joined: it stays registered. The head's reads of Worlds are counted from the control plane's log, and a join may cost twenty; the count for each is printed. Three more join at once, and the path is revoked three seconds into their joining: nothing passes on it within ten seconds. One of those three then shares a port and is reached on it. The control plane has refused the head no read while the organisation filled. Then a program on the machine with no credential asks one of the head's routes again and again: every answer it gets is a refusal, and it comes to be told to slow down. While it asks, a port is shared and reached, and none of the head's calls is refused |
| z | A device that one organisation exports to another over a [link](../docs/policy.md#links-between-organisations), as its person joins the second and leaves it. By the link, a device of the second reaches it on the exported port. Its person joins the second organisation: the device is there under its own name, at the address it had, and the rule for the link lets nothing through to it. It shares another port there and is reached on it. Its person leaves: the device is there by the link again under the link's name, it is reached on the exported port, and the port it shared is closed. Its person joins again: neither port is open. The device holds the one address there throughout, and its daemon never stops |
| aa | An organisation that two people are in, and an owner and a person who each decide about the person's device, on the pages of the accounts service. One person makes the organisation, has it ask for approval, saves an access policy that lets its devices reach each other, and makes an invitation link. The other joins by it with two devices. Both wait: each is given a document made after that, in which a port newly shared in their person's own organisation is open, and neither holds an address in the organisation they wait for. The owner lets one in: it and the owner's device reach each other, and the other still holds no address there. Then the owner lets the other in. The owner takes the first out: nothing passes between it and the owner's device either way, and it holds no address there. The owner lets it back in: it holds the address it had, and the two reach each other again. The owner takes it out once more, its person keeps it out on its own page, and the owner lets it back in: it stays out until its person lets it back, on the same address. Each time it is out, the person's other device still reaches the owner's, and in the person's own organisation the two still reach each other |
| ab | A tenant defines three [kinds of service of its own](../control/README.md#a-tenants-own-kinds-of-service), one for each answer to who reaches a service of the kind, and another tenant is shown none of them. A machine of the tenant's own has a service of each, approved in the call that puts it, and a person's device is the one that asks. One of an open kind is closed until a path is opened to it; then the device reaches it, and a stream through a lease from the organisation's gateway flows to another of the kind. One of an owner's kind is reached by the path opened to it, and no lease is given to it. No path is opened to one of a gateway's kind, a stream through a lease flows to it, and under a policy that opens every port of every device to every device the device reaches a port with no service and not that kind's. The open kind is then retired: it takes no new service, the one that stands is reached as before, and both streams have flowed throughout |

Scenario p runs `6net leave` itself, once, where it must refuse. The harness
runs that command nowhere else, because it begins with the machine's installed
6net service and the machine may be a 6net device. So that one check runs only
when `STACK_LEAVE_COMMAND=1` says the machine has no 6net of its own, which the
workflow sets; without it the scenario says that the check was not run.

Scenario c ends with a device of the scripted tenant leaving, at the control
plane itself.

A scenario's devices are removed as the next one begins. The harness lets go
of each at the control plane (`DELETE /api/v1/nodes/:id`, as each tenant that
has it), which takes it from the head too. Left registered, they were read by
the head for the rest of the run, stopped as they were
([what it found](#what-it-found)), and later scenarios failed for what earlier
ones had left. No scenario uses a device of another's. The last scenario's
devices stay, so a stack kept with `--keep` has them still.

### A sign-in that runs out

A sign-in lasts a whole number of days (`DEVICE_SIGN_IN_DAYS`), and no run can
wait one out. So scenario s moves the time, and that is one of the places the
harness writes what a service keeps (the others are below:
[one](#twenty-logins-an-hour) and [another](#a-gateway-that-is-not-there)). It
sets the time in the accounts service's row for the device, marked as not sent
yet, and takes the expiry off the control plane's claim with the accounts
service's credential. That is a device from before there was any expiry, and
accounts' own end-to-end test makes one the same way.

Everything after that is the services' own doing. The accounts service sends
the time, the control plane lapses the claim when it passes, and `6net login`
renews both.

### Twenty logins an hour

The accounts service lets one caller start twenty logins in an hour. Every
device here calls from this machine, so a whole run of the scenarios that sign
a person in is one caller, and together they start more. So scenario aa begins
by moving the logins counted so far back an hour, in the accounts service's
own database. The limit is as it was, and counts the scenario's own logins.

### A gateway that is not there

A device waits for a gateway while any organisation it is in has none that is
approved, and the control plane renders it nothing new until there is one. An
organisation is in that state between its gateway being declared and being
approved, which the control plane ends within a minute, and for as long as
the gateway's service there is removed, which it leaves as it is. Nothing a
tenant may ask puts an organisation in either. So scenario v writes the one
that lasts: it marks the service of one organisation's gateway `removed` in
the stack's own control database, through the control plane's release, and
tells the control plane nothing. Two of the scenario's devices are in that
organisation and in the one the paths are in, and wait from their next render
on. The scenario reads how each device's last render ended from the same
database, so that a device it takes to be waiting is.

The gateway's own node is in that organisation too, so it waits as well, and
while it does it is told of no new device: one that joins then cannot reach
it to enrol. Every device of the scenario joins before the gateway is taken
away, and the scenario runs last, because it leaves that organisation without
its gateway.

The scenario's last device loses its only place and is not removed. Nothing a
tenant may ask does that either: a person taken out of their last organisation
has their devices removed. So the scenario calls the control plane's own
`Sixnet.Overlay.Grants.deactivate/3`, in a second process of the release on
the stack's database, started the way the release's own tasks are: nothing
listens there, and the control plane that is running does the renders it
queues.

Without the relay two devices on one machine still connect, directly: scenario
a reports its path as `direct`. The relay is there because a relayed path is
worth proving, and because a device joins in about a second with it and about
ten without.

## What it does not prove

- **No real network.** Every part is on one machine. There is no NAT, no
  firewall, no packet loss and no second address family to choose between, so
  it says nothing about whether two devices in two places find each other.
- **No system interface.** Devices run in userspace mode. The TUN device,
  routes and DNS that `6net join` sets up as root are not exercised. What a
  program on the machine gets from a device in userspace mode is: scenarios k
  and l.
- **No TLS at the relay.** The relay map the control plane renders names a
  host and a port and no certificate, so a TLS relay needs a certificate the
  machine trusts. Here the relay answers DERP over plain HTTP
  (`DERPEX_CLEAR_HTTP=1`) and every node is started with
  `TS_DEBUG_USE_DERP_HTTP=1`.
- **No relay admission.** The relay runs its baseline profile. The control
  plane's calls for a relay (`authorize`, revocations, metrics) are not made.
- **Little of the accounts service.** One way of signing in, a person's own
  organisation, `6net login`, `share`, `unshare`, `devices`, `orgs`, and
  removing a device; and of a shared organisation, making it, an invitation by
  link, saving a policy on its page, device approval, taking a device out and
  its person keeping it out. Not GitHub or passkeys, invitations by mail,
  changing or ending a membership, `6net policy`, `tag` or `link`, or closing
  an account.
- **No `6net leave` or `6net logout` command that removes anything, and no
  service installed.**
  Both commands begin with the machine's installed 6net service, and the
  machine a stack runs on may be a 6net device. The probe calls what
  `6net leave` calls, and looks for the service under a directory of the
  run's in place of `/` (scenario n), where it uninstalls nothing. No
  systemd is asked what it runs there: the probe answers as a systemd that
  has loaded the units under that directory as they are written
  (`client/internal/supervise/systemdtest`). What a real systemd answers is
  the client's own tests', against recorded answers and, in a container,
  against systemd itself. The probe's daemon also takes no lock on its state
  directory, as `6net serve` does, so no scenario shows `leave` refused
  while a daemon runs. The command itself runs once, in CI, where it must
  refuse before it comes to the service at all (scenario p). `6net logout`
  is not run at all.
- **Only one of the two ways a device is added to a second organisation.**
  `6net login` and `6net join` on a device that is on 6net hand the enrolment
  to the device's running daemon, or, with no daemon running, bring the node
  up themselves for the length of the call. A command tells which by the lock
  a daemon holds on its state directory, and [the probe](#the-probe) holds
  it as `6net serve` does. Scenarios p, q, r, s and u add their devices while
  the daemon runs, so by the handoff and no other way. Adding a device whose
  daemon is stopped is the client's own tests' (`client/internal/attach`).
- **Not all of a root's replacement.** Scenario t forces `ca_activate` past
  the fifteen minutes a planned replacement waits, since no run can wait
  them. The control plane is restarted once, between the stage and the
  activation, and at no other step. Two of its devices are running, or
  restarted within seconds. The third is switched off from before the stage
  and is not started again: that it has to join again, as the procedure
  says, is not tried. Nor is `ca_reverse`, or replacing a root that may be
  compromised.
- **Linux and macOS, as built here.** Nothing is cross-compiled or packaged.

## The probe

`6net serve --userspace` joins the overlay and, as it is started by default,
offers a test nothing to hold: it listens on no port a service was shared on,
and gives no other program a way to dial out. With `--socks5` and
`--forward-shares` it does both, and scenarios k and l run it that way, as the
command itself, with `curl` and a listener beside it. The other scenarios are
about what the overlay carries between two devices, and ask each device
directly.

So a device there is [`probe/main.go`](probe/main.go), with
[`probe/streams.go`](probe/streams.go) beside it. It runs the same daemon
as `6net serve --userspace` (`serve.Run` with `serve.Default`), and adds a
unix socket through which the scenarios ask the node that daemon joined with
to listen on an overlay address or to fetch from one. Joining, the exchange,
the config channel, presence and what a revocation does are the client's own
code.

Scenario w starts one with `--forward vmrunner=SOCKET`, which is the daemon's
own option (`serve.Options.Forward`), as `6net serve --userspace --forward` and
a product built on the client set it for a runner's host. The program behind
the socket is the probe again with `--door SOCKET`, which is no device and
accepts streams on a unix socket.

It holds its state directory for as long as it runs, as the daemon does
(`state.Exclusive`, which `sixnet.Client.Run` takes round `serve.Run`). That
lock is the only thing that tells a `6net` command a daemon is running. A
probe that did not hold it had `6net login` bring the node up a second time
beside it, on the same key: the head gave the node's place to the newcomer
for the seconds the command ran, and the daemon's open poll for its
configuration then carried nothing until the client's own limit, 90 seconds
then. That was this harness's fault and looked like the product's.

It is compiled into the client module with `go build -overlay`, as
`client/cmd/6net-stackprobe`, so it uses the client's own packages and the
engine `client/go.mod` pins. Nothing in `client/` is changed, and the files
are in no build but this one. Scenario c also joins and revokes the `6net` command
itself.

A device of the accounts tenant joins with the `6net login` command, which
leaves its identity in the state directory and stops. The probe is then
started on that directory, as `6net serve` would be.

The socket also has the device make a TLS handshake with the gateway and
check the certificate against roots it is handed, and nothing else. That is
the `openssl s_client` step of replacing the certificate authority's root,
which the procedure runs on a device with the system interface. Scenario t
uses it to see which root signed what the gateway serves.

With `--answer ADDRESS --say TEXT` the probe is no device at all: it is the
listener of scenario l, a program on this machine that answers `TEXT`.

For the scenarios that hold a connection open, as u and x do, the socket
also has the device accept and open streams
([`probe/streams.go`](probe/streams.go)). A stream is one TCP connection over
the overlay that is held open: each end sends a line a second, and writes
what it sees to a file of its own as it happens, which is the lines that
arrived, the longest it went without one, and the first error of reading and
of writing with the time of each. The files are how the scenario tells a
stream that flows from one that has gone quiet with neither end told, and from
one that was closed, and when. With `--lease FILE --name NAME --streams
DIRECTORY` the probe is again no device: it is a program on this machine that
asks the gateway for a lease to a device's service, as a tenant's own server
does, and holds a stream through the address the gateway answers with.
A device started with `STACK_LEAVE_WITHDRAWN_OPEN=1` in its environment is
told to leave a connection open when access to it is withdrawn, as a program
that uses the client library can tell its node, and as
`OVERLAY_LEAVE_WITHDRAWN_OPEN=1` tells `6net serve`.

With `--leave` the probe withdraws the device in a state directory and stops:
`sixnet.Client.Leave`, which is `6net leave` without the step that looks for
the machine's installed service. With `--service-root DIR` as well it takes
that step first, as the command does (`sixnet.Release`), looking for the unit
under DIR in place of `/`. It never uninstalls: where the command would, the
probe says so and stops, with nothing withdrawn. `--write-unit` writes under
DIR the unit `6net install` writes for `--state-dir`, and starts nothing.

## Testing another revision

    stack/run --client-ref REF      # client/ as it is at REF in this repository
    stack/run --head-ref REF        # a branch, tag or commit of the head
    stack/run --head-repo DIR       # a head from a local clone, with --head-ref
    stack/run --only a,d            # some scenarios
    stack/run --no-accounts         # a to f, k to o, t, v to z and ab: no accounts service is built or started
    stack/run --accounts            # g to j, p to s, u and aa: the scenarios that sign a person in
    stack/run --keep                # leave the run's directory and processes
    stack/run --stop DIR            # stop a stack that was kept, and remove its directory
    stack/run --only ac             # the restore drill, which runs only when it is named

`--client-ref` is for a change to the client or its engine: a branch that
moves the `replace` in `client/go.mod` is built with the engine it names, and
tested against the locked head. The gateway is built from the same ref. The
control plane and the accounts service are always this checkout's.

In CI, [`.github/workflows/stack.yml`](../.github/workflows/stack.yml) runs it
on each pull request that touches `client/`, `control/`, `accounts/` or
`stack/`, and by hand, where a head revision can be given. It runs as two jobs
side by side, `--no-accounts` and `--accounts`, each with a PostgreSQL of its
own. With its builds cached, `--no-accounts` takes about twenty-six
minutes and `--accounts` about fourteen.

## Bumping the lock

[`stack.lock`](stack.lock) names the head's commit and the relay's tag, with
the commit the tag was at. The client and the control plane are this
repository at the commit under test, and the engine is `client/go.mod`'s.

To move the head or the relay, change the file, run `stack/run`, and commit
the change if it passes. To try a head before changing the file, use
`--head-ref`. A relay tag that no longer points at the commit beside it is
refused.

## The restore drill

Scenario ac follows [`docs/restore.md`](../docs/restore.md): it backs up the
databases of the control plane and the accounts service, the head's and what is
kept of the gateway, and puts them back. It is in
[`restore.sh`](restore.sh), and runs only by name and by itself, because it
stops every part but the relay and leaves the stack in a state no other
scenario should meet. It needs `sqlite3`, and a cluster of the run's own, so it
refuses `STACK_DATABASE_URL`. It takes about four minutes.

Two sets of database backups are made. Between them a member is removed from an
organisation, a path is revoked and two devices join.

- **The control plane from the first set and the accounts service from the
  second.** The scripted tenant withdraws its path again, the accounts service
  is reconciled, the head is started after both, and the gateway is restarted.
  Every device that was there at the first backup holds its addresses and
  reaches its peer, on the daemon that never stopped. The path and the removed
  member's way in are closed. A device that joined since is not on record.
- **The gateway's directory** is lost and made again from its two files. It is
  the same node at the same address.
- **Every part at once, the accounts service from the first set and the control
  plane from the second.** The owner removes the member again before the accounts
  service is reconciled. The same holds as the first time.

Each time a new device then joins, a path to it opens and closes, and a lease
opens through the gateway. The configurations made for them are numbered past
any given out before the restore.

[`.github/workflows/restore-drill.yml`](../.github/workflows/restore-drill.yml)
runs it every night, by hand, and on a change to the drill, the document or the
stream the head follows.

## What it leaves behind

The run's directory is `/tmp/6net-stack.XXXXXX`: secrets, state directories,
sockets and logs. It is removed when the run ends, however it ends, after
every process of the run has been stopped. Each process is recorded as it is
started, by its pid and the time it began, and only those are signalled, and
those they started: a pid that belongs to another process by now is left alone,
and so are another stack on the machine and anything else that names the run's
directory. With `--keep` the stack goes on running, and `stack/run --stop DIR`,
which the run prints, stops it in the same way and removes the directory. If a scenario fails, the last lines
of each log are printed first, with the run's own secrets taken out.

What is kept is the build cache, `stack/.cache`: the head's and the relay's
source and builds, one for each revision, and the control plane's and the
accounts service's compiled dependencies. Remove it with `rm -rf stack/.cache`.
The Go and Hex caches in your home directory are used as any build uses them.

With `STACK_DATABASE_URL`, the accounts service's database is
`sixnet_stack_accounts` on the same server, made if it is not there, or the one
named in `STACK_ACCOUNTS_DATABASE_URL`. Both databases must be empty at the
start: the accounts service stops talking to a control plane that is not the
one it began with.

While it runs, the control plane's main listener and the relay accept
connections on every interface, because that is how each release binds. Both
are behind secrets made for the run. The accounts service and the mail server
listen on this machine only. The ports are thirteen in a row between 20000 and
29000, chosen where nothing is listening.

## What it found

What the stack met that is wrong in the product, not in the harness. Each is
still so but the first, which the head the lock names mends, and which is kept
for its figures.

**The head read the World of every node it had registered, from the control
plane, each time it built a map. The head the lock names now does not (scenario
y).** A node whose device had stopped was read as often as one that ran, and
every change had every node's map built again. The control plane limits how
often the head may ask and refuses it after that, and a head that is refused
learns late what it asked after. On a Mac a whole `--no-accounts` run on that
head (`79cb2529`), with 26 nodes registered by its end, asked 1083 times in its
busiest minute and was refused 857 times. The harness therefore removes a
scenario's devices as the next begins, which mended nothing: the same run, on
`main` at `f000402`, then asked 1769 times, 302 of them in its busiest minute,
and was not refused. Scenario y, which fills one organisation to forty nodes,
shows it without the rest: on that head, by its thirteenth device the head had
asked 1470 times in a minute and been refused 729 times, and that device's
enrolment was not answered in time.

The head now keeps a copy of every node's World and reads a node when the
control plane's change stream names it. On it scenario y's thirty-three
devices cost two reads each, the organisation filled to forty nodes for 113
reads with none refused, and the path revoked while three devices joined
closed in 3 s. A whole `--no-accounts` run, scenario y in it, asked 553 times,
93 of them in its busiest minute. The `HEAD` line at the end of a run now
fails the run if the head was refused at all. The harness still removes a
scenario's devices as the next begins.

**Two devices that joined at the same moment could be given one enrolment
(scenario y).** Three times, in a whole `--no-accounts` run, one of scenario y's
devices stopped seconds after it was started, with `authkey already used` from
the head, though its key was to be its own. The harness kept each answer of the
control plane in one file and then read it back. Scenario y enrols three devices
at once, so one could read the answer another had just been given, and two
devices then had one key. The head refused the second of them, and was right to.
Three calls answered at the same moment, on a made-up control plane, gave two
devices one enrolment every time. Those three runs did not say which enrolment a
device had, so this is the likeliest reading of them and is not proven. Each
device that joins beside others now has its own answers, and `selftest` holds
that.

A device that stops with one of the head's refusals of a key has its own last
lines printed where the step fails, with its enrolment, whichever other device
was given the same one, and the head's lines for registrations.

There is another way to the same words, and it is the head's. It keeps a
registration before it answers it, and the client makes a new node key for each
attempt, so a device whose answer did not arrive asks again as a new node key
with a spent key. A test of the head was refused that way. The head the lock
names lets such a device register again, with the key that made its node, while
that key has not expired and nothing has been heard from the node, three times at
most in one run of the head.

The answer that is lost can also be the control plane's to the head. The control
plane may then have recorded a node key that the head has not. The head
remembers the call and sends it again before the device's next one, so the
device is let in under the node key it has by then. It remembers in memory, for
an hour at most. A head that was restarted in between has forgotten, and the
device's next attempt is then refused: with `authkey is bound to a different
machine` if the call was the first registration, and with `node key rotation
refused by the registry` if it was a later one.

**A device that is refused while its sign-in has lapsed can be late with
the configuration that follows (scenario s).** The control plane answers a
poll within a second of a change, and a device whose poll is alive has its
new configuration that soon: scenario q's device has it a second after it is
added to a second organisation. A device that asks between a sign-in's lapse
and the configuration that says so (the next finding) is refused, and waits
longer each time before it asks again (0.6, 1.9, 3.4, 6.3, 10.4 and then 31.1
seconds in one log). An ask that falls after the configuration is written can
go through the lapsed organisation's gateway, on a path that has just closed.
Nothing answers it, and it ends at the client's bound for one ask. That bound
was 90 seconds when this was measured: in one lapse of six on a kept stack
the device applied the configuration 93 seconds after it was written, and the
other five, whose poll was open across the lapse, applied theirs 0.7 to 1.7
seconds after. The bound is 33 seconds now, and a connection that has failed
a request is no longer kept for the next; the lapse has not been measured
again since.

**From the instant a sign-in lapses the control plane answers the device 401,
up to a minute before it writes the configuration that takes the device out
(scenario s).** A job that runs on the minute
(`Sixnet.Overlay.ClaimExpirySweeper`) is what takes the device out of its
person's organisation, so the configuration without the organisation is
written 0 to 60 seconds after the lapse: 8 to 60 seconds in those six lapses,
each in the second the job ran. Until then the device holds a configuration
that names the organisation and its gateway, asks through that gateway, and
is refused, though it is in another organisation throughout. Its log, for a
sign-in that lapsed at 16:09:01:

    16:09:03 error: config: the mothership answered 401 claim_expired; trying again in 582.312325ms
    16:09:06 traffic: the mothership answered 401; kept 11 second(s) for the next
    16:09:21 report: the mothership answered 401 to a heartbeat

The requests are `GET /overlay/self/config`, `POST /overlay/self/traffic` and
`POST /overlay/self/presence` to `https://[fd06:6e7:0:1:2::1]:443`, the
gateway's address in the lapsed organisation. They are in the device's log
only: the control plane's and the gateway's logs here record neither the
requests nor the answers. Scenario s prints how long the device waited from
the lapse for its configuration, which is both delays together: 8 to 62
seconds in the runs without the second delay, and 126 to 153 in the four with
it. One of the four is the lapse above. The other three were in CI (126, 134
and 139), where no log is kept: there the cause is what the figure fits, not
what a log says.
