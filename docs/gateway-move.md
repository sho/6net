# Moving the gateway to another node

The gateway is one node with a listener in every network it serves. The
listener in the platform's own network says which node it is. A move stands a
second gateway up beside the first, names it the installation's gateway, and
then moves the networks to it, one or all at a time. Devices keep their
addresses and do not join again.

Four commands do the work. Each is run by an operator of the platform, from
the service's own image with the service's settings, and writes what no
tenant's call can:

| Command | What it does |
|---|---|
| `Sixnet.Release.gateway_move_report/0` | Says what each stored policy would lose by the move. Writes nothing |
| `Sixnet.Release.gateway_move_key/1` | Mints the key the new gateway joins with, into a file |
| `Sixnet.Release.gateway_move_begin/1` | Names the node that joined the installation's gateway |
| `Sixnet.Release.gateway_move_out_of/2` | Moves one network to the new gateway, or every network |

The last two take `dry_run: true`, which says what they would do and writes
nothing. Each can be run again: a second run finds nothing to do and says so.

## What a move changes for a tenant

**The gateway's address.** The new gateway has an address of its own in each
network. A device that enrols after its network is moved is told the new one.
A device already there is given a World that has the new gateway's rule in
place of the old one's, in one revision; it is not left without either.

**What a policy names.** A policy gives nothing to the old node once it is
not the network's gateway, however a rule names it (see
[`policy.md`](policy.md)). A rule that named the gateway by its address goes
on naming the old node, and opens nothing. A rule from the gateway that named
it by address gives the new node nothing until the rule names it. The report
in step 1 lists every such entry.

**Leases.** The service asks one gateway for every lease, the one
`OVERLAY_GATEWAY_LEASE_URL` names, and a gateway reaches a service only in a
network whose gateway it is. So a network's leases fail from the moment the
network's gateway and the gateway the setting names are different nodes until
they are the same again. FIGURE-LEASES

Because leases to a tenant's services fail for that time, a move is announced
to tenants beforehand.

## Before you start

**1. The report.** With the service running:

    bin/sixnet eval 'Sixnet.Release.gateway_move_report()'

It prints, for each network whose policy names its gateway or would lose a
path, the entries and the paths, and one last line with the totals. A path
lost from the gateway's node is one a rule from the gateway gives it. `UNREAD`
is a stored policy that could not be read: read that network's policy by
hand. `FAULT` is a path the move would open or would close elsewhere: do not
go on, and report the line.

**2. Tell the tenants.** Every tenant whose policy names the gateway's node
at either end, with what stops working when its network is moved and what to
name instead: the gateway by its tag or its name in the network, not by its
address. And every tenant with a service it reaches by a lease, with the
time.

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

A second key is refused once a node has joined. If the key ran out unused,
delete the file and mint another: the first is ended when the second is
minted, so one key is good at a time.

**2. Name the new node.**

    bin/sixnet eval 'Sixnet.Release.gateway_move_begin(dry_run: true)'
    bin/sixnet eval 'Sixnet.Release.gateway_move_begin()'

The dry run names the node whose listener it would remove from the platform's
own network and the node it would place there, with the time that node
joined. Check that it is the node you started. If it is not, delete that node
at the head and begin again from step 1.

From here the new node is the installation's gateway: a network that gets its
first device is given the new node. Every network that had the old node keeps
it, and is served by it, until step 4. Delete the key's file.

**3. Point leases at the new gateway.** Set `OVERLAY_GATEWAY_LEASE_URL` to the
new gateway's lease listener and restart the service. FIGURE-ORDER

**4. Move the networks.**

    bin/sixnet eval 'Sixnet.Release.gateway_move_out_of(:all, dry_run: true)'
    bin/sixnet eval 'Sixnet.Release.gateway_move_out_of("<network id>")'
    bin/sixnet eval 'Sixnet.Release.gateway_move_out_of(:all)'

The dry run lists every network it would move. One network can be moved
first, by its id, to see it work. `:all` is every network, and is asked for
by that word: there is no default.

In each network the old node's listener is removed and the new gateway is
placed in one transaction, so no network is without a gateway at any moment
between the two. Each prints a line:

    network <id> (<slug>): removed the gateway listener of node <old>, and placed the gateway here

and the last line counts them. The old node keeps its place and its address
in each network; it is no longer the gateway there.

**5. Check.** Run the last command again. It answers

    0 listeners removed, 0 would be. There is no other node's listener to remove.

**6. Stop the old gateway.** FIGURE-OLD-NODE

## When a command does not finish

**`gateway_move_begin/1` fails after it removed the old listener.** The
installation then has no gateway, and an enrolment answers 409 `no_gateway`.
Run it again: it finds the removal done and places the new node.

**`gateway_move_out_of/2` prints `FAILED` for a network.** That network is as
it was, with the old node for its gateway, and is named with the reason. The
others are moved, and the command ends with an error that says how many were
not. The reasons:

| Reason | What it is |
|---|---|
| `:placement_busy` | Another placement in that network held the lock for five seconds. Run the command again |
| `:node_not_active` | The new node was revoked. Every network not yet moved keeps the old node. Start again from step 1 with another node |
| `node_id: {"has already been taken", …}` | The new node had a place in that network that has ended, and a place is not given twice. That network stays with the old node until another node takes the gateway |

**It prints `kept` for a network.** The new node's own listener there was
removed before, by somebody's act, and a placement does not put it back. The
old node's listener is left, since removing it would leave the network with
no gateway.

**The command is stopped part way.** Each network is either moved or as it
was. Run it again: it moves the ones that are left.

## Going back

There is no command that undoes a move. The way back is another move: mint a
key, start a gateway with it on whatever host, name it, and move the networks
to it. The node a move came from is not gone back to.

## What was measured

FIGURE-MEASURED
