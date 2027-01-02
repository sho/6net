# Moving the gateway to another node

The gateway is one node with a listener in every network it serves. The
listener in the platform's own network says which node it is. A move stands a
second gateway up beside the first, names it the installation's gateway, and
then moves the networks to it, one or all at a time. The move ends when the old
node is revoked. Devices keep their addresses and do not join again.

Six commands do the work. Each is run by an operator of the platform, from
the service's own image with the service's settings, and writes what no
tenant's call can:

| Command | What it does |
|---|---|
| `Sixnet.Release.gateway_move_report/0` | Says what each stored policy would lose by the move. Writes nothing |
| `Sixnet.Release.gateway_move_key/1` | Mints the key the new gateway joins with, into a file |
| `Sixnet.Release.gateway_move_discard/1` | Ends a node that joined and is not the one you started, before it is named |
| `Sixnet.Release.gateway_move_begin/1` | Names the node that joined the installation's gateway |
| `Sixnet.Release.gateway_move_out_of/2` | Moves one network to the new gateway, or every network |
| `Sixnet.Release.gateway_move_end/2` | Ends the old node's places and revokes it, once it is the gateway of no network |

The last three take `dry_run: true`, which says what they would do and writes
nothing. Each can be run again: a second run finds nothing to do and says so.

## What a move changes for a tenant

**The gateway's address.** The new gateway has an address of its own in each
network. A device that enrols after its network is moved is told the new one.
A device already there is given a World that has the new gateway's rule in
place of the old one's, in one revision; it is not left without either.
Connections between devices are not touched.

**The gateway's ways to services.** The platform gives a network's gateway a
way to each approved service others may reach. A move revokes the old node's
and gives the new node its own, in the same transaction.

**What a policy names.** A policy gives nothing to the old node once it is
not the network's gateway, however a rule names it (see
[`policy.md`](policy.md)). The old node keeps its address and its name in the
network, and the new one is given others. So a rule written for the gateway,
by its address or by its name there, goes on naming the old node and opens
nothing, and gives the new node nothing until the tenant writes it to name
that one. The report below lists every such entry.

**Leases.** The service asks one gateway for every lease, the one
`OVERLAY_GATEWAY_LEASE_URL` names, and a gateway reaches a service only in a
network whose gateway it is. So a new lease fails in a network while its
gateway and the gateway the setting names are different nodes. The steps below
make that time as short as it can be: the setting is changed after the new
node is named and just before the networks are moved, so it runs, for each
network, from the service's restart until that network is moved and the new
gateway has been told of its services. In that time a lease request is still
answered 200, with the new gateway's address, and that gateway refuses the
lease.

A lease that is open ends when its network is moved, at both of its ends, and
not when the old gateway is stopped: the move takes the old node's way to the
service. A program opens another through the new gateway.

With many networks most of them wait for a lease until the whole move is over,
because the new gateway is told of all its networks in one configuration, and
that is not finished while networks are still being moved to it. Measured from
the start of `gateway_move_out_of(:all)` on one machine, with one device and
one service in each network:

| Networks | | First | Median | Last |
|---|---|---|---|---|
| 150 | moved | 0.07 s | 3.3 s | 6.1 s |
| 150 | a lease can open | 0.16 s | 3.3 s | 6.2 s |
| 1,500 | moved | 0.07 s | 31.9 s | 64.7 s |
| 1,500 | a lease can open | 0.16 s | 72.4 s | 87.6 s |

A move is announced to tenants beforehand for all of this.

## Before you start

**1. The report.** With the service running:

    bin/sixnet eval 'Sixnet.Release.gateway_move_report()'

It prints, for each network whose policy names its gateway or would lose a
path, the entries and the paths, and one last line with the totals. A path
lost from the gateway's node is one a rule from the gateway gives it. One to a
device whose claim has lapsed is listed too: it does not come back when the
claim is renewed. `UNREAD` is a stored policy that could not be read: read that
network's policy by hand. `FAULT` is a path the move would open or would close
elsewhere: do not go on, and report the line.

**2. Tell the tenants.** Every tenant whose policy names the gateway's node
at either end, with what stops working when its network is moved, and that the
rule is to name the new node once it is: its address and its name are on the
network's list of nodes from then. And every tenant with a service it reaches
by a lease, with the time: a lease that is open ends when its network is moved,
and no new one opens for a while before and after.

**3. A host for the new gateway**, with the settings the old one has, a state
directory of its own, and an address the service can reach its lease listener
at.

## The move

Run each command in the service's container. Paths are inside that container.

**1. Mint the key, and start the new gateway with it.**

    bin/sixnet eval 'Sixnet.Release.gateway_move_key("/tmp/gateway-two.env")'

The file is the one `bootstrap_gateway/1` writes and as much a secret: see
"The gateway" in [`control/README.md`](../control/README.md) for how to copy
it. The key joins one node, once, within ten minutes. Start the new gateway
with the file as its environment. The node that joins is given nothing yet,
and the old gateway goes on serving every network.

A second key is refused once a node has joined; if that node is not the one
you started, step 2 says how to end it. If the key ran out unused, delete the
file and mint another: the first is ended when the second is minted, so one
key is good at a time.

**2. Name the new node.**

    bin/sixnet eval 'Sixnet.Release.gateway_move_begin(dry_run: true)'
    bin/sixnet eval 'Sixnet.Release.gateway_move_begin()'

The dry run names the node whose listener it would remove from the platform's
own network and the node it would place there, with the time that node
joined. Check that it is the node you started. If it is not, do not name it.
Discard it by the id the dry run printed, stop the gateway that joined as it
and delete the key's file, which step 1 does not write over. Then begin again
from step 1:

    bin/sixnet eval 'Sixnet.Release.gateway_move_discard("<node id>")'

Start the next gateway with an empty state directory. One started on the
directory of the node that was revoked is that node still, and does not use the
new key.

The node is revoked, here and at the head, and no network is changed. To delete
it at the head alone changes nothing here: the head does not report it, so the
node is still the one a move would go to, and a key is still refused. The
command refuses the installation's gateway, a node that is the gateway of any
network, the node a move came from and a node that did not join with such a
key, and says which it is.

From here the new node is the installation's gateway: a network that gets its
first device is given the new node. Every network that had the old node keeps
it, and is served by it, until step 4. Delete the key's file.

**3. Point leases at the new gateway.** Have step 4's commands ready: from the
restart until a network is moved, no new lease opens in it. A lease request is
answered 200 with the new gateway's address, and that gateway refuses it. Set
`OVERLAY_GATEWAY_LEASE_URL` to the new gateway's lease listener and restart
the service.

Not before step 2, when no network can be moved to the new gateway yet. And
not after step 4: every network would then be moved while the service still
asked the old gateway for its leases, and all of them would wait for the
restart.

**4. Move the networks**, at once after the restart.

    bin/sixnet eval 'Sixnet.Release.gateway_move_out_of(:all, dry_run: true)'
    bin/sixnet eval 'Sixnet.Release.gateway_move_out_of("<network id>")'
    bin/sixnet eval 'Sixnet.Release.gateway_move_out_of(:all)'

The dry run lists every network it would move. `:all` is every network, and
is asked for by that word: there is no default. One network can be moved
first, by its id, to see it work; the others' leases wait that much longer.
A network that is closed is moved like any other. A lease that is open in a
network ends when the network is moved, and "Leases" above says how long it
may be until a new one opens.

In each network the old node's listener is removed, the paths it held as the
gateway are revoked and the new gateway is placed, in one transaction, so no
network is without a gateway at any moment between the two. Each prints a line:

    network <id> (<slug>): removed the gateway listener of node <old>, and placed the gateway here

and the last line counts them. The old node keeps its place and its address
in each network; it is no longer the gateway there.

The new gateway answers a device under a certificate that names its address in
the device's network. It fetches one that names every address it holds, four
times without waiting and then once a minute, so while many networks are
moved a device in one of them may wait about a minute to be given its
configuration, or to join. Its connections to other devices do not wait.

**5. Check.** Run the last command again. It answers

    0 listeners removed, 0 would be. There is no other node's listener to remove.

**6. Stop the old gateway**, once the devices that are online have been given
the configuration that names the new one. No lease is open through it by then:
each ended when its network was moved.

A device that was off for the whole of the move still names the old gateway
when it comes back. The client then asks at the address its network map gives
for the platform's name, and at no other in the map. So a device that is started
before its map names the new gateway is served only once the map names it, and
that can take about a minute after it starts. Until then its log says that it
cannot reach the old one. That is not a failed move: give it that minute before
you look further. Try that on one such device before the old gateway is taken
away for good.

**7. Revoke the old node.** Until then it keeps its place, its address and its
name in each network it served. Do it after step 6, when step 5 answers as
above with no network `kept` or `FAILED`, and when a device that was off for
the whole of the move has come back and been given the new gateway. It is
final. Run it at a quiet time: an enrolment waits while its last step runs.

The old node's credential is good until the command's last step. Where the
move is made because of that credential, do not wait for such a device or for a
quiet time: stop the old gateway and run this step as soon as step 5 answers as
above.

    bin/sixnet eval 'Sixnet.Release.gateway_move_end("<old node id>", dry_run: true)'
    bin/sixnet eval 'Sixnet.Release.gateway_move_end("<old node id>")'

The id is the one steps 2 and 4 print for the old node. The dry run names the
node, when it joined, and each network its place would end in. The command
needs nothing of the old gateway's host, so it is the same where that
gateway's state directory is lost. It refuses the installation's gateway, a
node that is the gateway of any network still, each of which it names, a node
that never was a gateway, and any node while the installation has no gateway: a
listener that was removed can be put back, and a node that was revoked cannot.
A move is ended only once another node is the installation's gateway.

Where the node is also the host of a computer runner that `COMPUTER_RUNNERS`
names, the runner's door ends with it, and the dry run says so. Give the runner
another host first.

It ends the node's place in one network after another, and then revokes the
node. Stopped part way, it leaves the node active with the places that are
left: run it again, and it ends those. It says how many places it ended and how
many had ended before. Once the node is revoked, it says so and changes
nothing.

The node's place ends in every network, and its addresses are not given out
again. The gateway each network has, its devices, its services and its paths
stay as they are. A policy that names the old node is still accepted and, as
before, opens nothing by it. Delete the old gateway's state directory
afterwards, where there is one.

## When a command does not finish

**`gateway_move_begin/1` ends with an error.** It removes the old listener and
places the new node in one transaction, so the old node is the installation's
gateway still. Run it again.

**The old node's listener was removed from the platform's own network by
hand.** The installation then has no gateway, and an enrolment in a network
that has none yet answers 409 `no_gateway`. Where a node has joined for the
move, `gateway_move_begin/1` places it. Where none has, start from step 1: the
key is minted in this state too.

**`gateway_move_out_of/2` prints `FAILED` for a network.** That network is as
it was, with the old node for its gateway, and is named with the reason. The
others are moved, and the command ends with an error that says how many were
not. The reasons:

| Reason | What it is |
|---|---|
| `:placement_busy` | Another placement in that network held the lock for five seconds. Run the command again |
| `:node_not_active` | The new node was revoked. See below |
| `node_id: {"has already been taken", …}` | The new node had a place in that network that has ended, and a place is not given twice. That network stays with the old node until another node takes the gateway |

**The new node is revoked**, part way through the move or after it. The
installation then has no gateway. Every network not yet moved keeps the old
node and is served by it. A network that was moved has none: its devices keep
the connections and the configuration they have and are given no other until
there is a gateway, an enrolment there answers 409 `no_gateway`, and a lease
request 409 `not_leasable`. Start again from step 1 with another node, on an
empty state directory as in step 2; the old node is not gone back to. The key
is minted in this state too. Do not run `bootstrap_gateway/1` here: it has no
dry run, and would name a node that joined before the one that was revoked and
was never discarded. Once `gateway_move_begin/1` has named the node
that joined with it, a job places it within its minute in every network that
has no gateway, and `gateway_move_out_of(:all)` moves the ones that kept the
old node. Each network then has the one gateway, and the devices, services and
paths its tenant had; a closed network that had been moved is given its gateway
within about a minute of being reopened. Step 3 is due again as well, since the lease setting
names the gateway that was revoked.

**It prints `kept` for a network.** The new node's own listener there was
removed before, by somebody's act, and a placement does not put it back. The
old node's listener is left, since removing it would leave the network with
no gateway.

**`gateway_move_end/2` ends with an error.** It stops at the first network it
is refused in or fails in. Where it stopped part way, it says in how many
networks the node's place had ended by then, which stays so, and why it stopped.
Otherwise nothing was changed. Run it again where another placement held a
network's lock for five seconds, and after an error of the database's: it goes
on from there. Where the same error comes back, put right what it names first.

**`gateway_move_out_of/2` is stopped part way.** Each network is either moved or
as it was. Run it again: it moves the ones that are left.

## Going back

There is no command that undoes a move. The way back is another move: mint a
key, start a gateway with it on whatever host, name it, and move the networks
to it. The node a move came from is not gone back to, revoked or not.
