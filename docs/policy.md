# Access policy

An organisation may have one access policy: a HuJSON document that says which
of its devices may open connections to which others, on which ports and
protocols. The language is a subset of
[Tailscale's policy syntax](https://tailscale.com/kb/1337/policy-syntax), with
two additions for sharing between organisations: `exports` and `link:`.

This page says what 6net accepts. It was written from the code in
[`control/lib/sixnet/overlay/policy/`](../control/lib/sixnet/overlay/policy/),
and a test keeps the [worked example](#a-worked-example) and the
[list of what is refused](#tailscale-syntax-that-is-refused) true:
[`control/test/sixnet/overlay/policy_doc_test.exs`](../control/test/sixnet/overlay/policy_doc_test.exs).

## What a policy can and cannot do

- **Nothing is open by default.** An organisation with no policy allows only
  what its reach grants allow: a service somebody shared, and the paths 6net
  itself needs. `{}` is a valid policy and allows nothing more.
- **A policy only adds.** Every rule is an accept. There is no deny rule, and
  a policy cannot take away a reach grant: what a device may reach is the
  reach grants and the policy's rules together. Clearing the policy leaves the
  reach grants as they were.
- **A rule has a direction.** It lets `src` open connections to `dst`. It does
  not let `dst` open connections to `src`.
- **A policy stays inside its organisation.** Every selector resolves to
  devices' addresses inside the organisation's own `/80`. A device that is in
  two organisations is under each one's policy at its address in that
  organisation, and neither policy can name the other's addresses. The only
  way across is a [link](#links-between-organisations), which both
  organisations must agree to.
- **A policy opens nothing at the gateway.** The organisation's gateway is
  the platform's machine. It is the node of the organisation's gateway
  listener, from the moment that listener is declared, approved or not, until
  it is removed. No rule has it as a destination, however the rule names it:
  `*`, a tag, a group, a handle, a name in `hosts`, the node's name, its
  address, or a prefix it is inside. A destination that names other devices
  too still opens them. An [export](#exports) that names the gateway exports
  nothing of it. A device reaches the gateway by the path the platform
  grants to the gateway's own listener, and by nothing a policy says. A
  policy's own [test](#tests) that expects a way in to the gateway therefore
  fails, and the policy is refused.
- **A policy gives nothing to another machine of the platform's.** When the
  platform moves an organisation's gateway to another node, the node it moved
  from keeps its place in the organisation for a time, with its address and
  its name, and is no longer the gateway. It is the platform's machine still.
  No rule has it as a destination or as a source, however the rule names it,
  and `*` leaves it out at both ends. A rule that names other devices too
  still opens those. An [export](#exports) exports nothing of it, and a
  policy's own [test](#tests) that expects a way to it fails. A rule that was
  written for the gateway by its address or its name names the node the
  gateway moved from, and opens nothing until it names the gateway the
  organisation has now.
- **A policy cannot reach what is the gateway's alone.** A port that only the
  gateway may reach (a service of kind `site_runtime` or `vmrunner`, or of a
  kind the tenant defined with `reach` `gateway`) is taken out of every rule
  whose source is not the gateway, from the moment the service is declared,
  approved or not, until it is removed. A rule may name the gateway as its
  source; `*` as a source does not include it. Such a port is closed to the
  other devices of its own organisation by the control plane and, for the two
  kinds named, bound by the client on the device's address in that
  organisation; another tenant's organisation the device has a place in
  governs the device's address there by its own policy, and `GET /check`
  there answers by that policy.
- **A policy cannot reach a service of a kind this release does not know.** A
  later release may have written a service whose kind this one has no answers
  for. Its port is taken out of every rule, whatever the rule's source, the
  gateway included, from the moment it is declared until it is removed.

## The document

HuJSON is JSON with `//` and `/* */` comments and trailing commas. The text is
stored as it was written, comments included. It may be up to 256 KiB.

Seven top-level keys are accepted, all optional. Any other is refused, by name
(`unsupported field "ssh"`). Keys are matched exactly: `ACLs` is not `acls`.

| Key | What it is | At most |
|---|---|---|
| [`groups`](#groups) | Named sets of people | 256 |
| [`hosts`](#hosts) | Names for addresses in the organisation's `/80` | 1,000 |
| [`tagOwners`](#tagowners) | The tags that exist, and who may put each on a device | 256 |
| [`acls`](#acls) | Accept rules, with the ports written on the destination | 1,000 |
| [`grants`](#grants) | Accept rules, with the ports written apart from the destination | 1,000 |
| [`exports`](#exports) | The most a linked organisation may reach here | 256 |
| [`tests`](#tests) | Assertions that must hold before the policy is saved | 256 |

### `groups`

    "groups": { "group:eng": ["ada@acme.example", "user:0193c5a0-…"] }

A name is `group:` and then 1 to 63 of `a-z`, `0-9`, `.`, `_` and `-`,
starting with a letter or digit. A member is a person, named by handle or as
`user:<id>` (see [selectors](#selectors)). A group cannot contain a group, an
autogroup, a tag or a link. A member is checked as it is stored, without the
space around it. An empty group is accepted, with a warning.

### `hosts`

    "hosts": { "staging-db": "fd06:6e7:0:2::12", "lab": "fd06:6e7:0:2::100/120" }

A name is 1 to 63 of the same characters, with no `:`. A value is an IPv6
address or a prefix of `/80` or longer, inside the organisation's `/80`. An
IPv4 address, or an address in another organisation, is refused.

### `tagOwners`

    "tagOwners": { "tag:db": ["group:ops"], "tag:ci": ["*"] }

A tag is `tag:` and then a name of the same shape as a group's. Its owners are
a list, not empty, of groups defined in `groups`, handles, `user:<id>`, or
`"*"` for anybody. A tag cannot own a tag, and an autogroup cannot own one.

A rule may use a tag only if it is listed here. Listing it is also what limits
who may put it on a device: see [tags](#tags).

### `acls`

    { "action": "accept", "proto": "tcp", "src": ["group:eng"], "dst": ["web-1:80,443"] }

| Field | |
|---|---|
| `action` | Required, and always `"accept"` |
| `src` | Required: a list, not empty, of [selectors](#selectors) |
| `dst` | Required: a list, not empty, of `<selector>:<ports>` |
| `proto` | Optional: one [protocol](#ports-and-protocols) |

The ports follow the last `:` of a destination. An IPv6 address there is in
square brackets: `[fd06:6e7:0:2::12]:5432`, `[fd06:6e7:0:2::100/120]:*`.

### `grants`

    { "src": ["group:ops"], "dst": ["tag:db"], "ip": ["tcp:5432", "icmpv6:*"] }

| Field | |
|---|---|
| `src` | Required: a list, not empty, of selectors |
| `dst` | Required: a list, not empty, of selectors, with no ports and no brackets |
| `ip` | Required: a list, not empty, of `<ports>` or `<protocol>:<ports>` |

A grant does what an `acls` rule does. It can name several protocols in one
rule, and an IPv6 address in `dst` needs no brackets.

### `exports`

    { "to": "partner", "dst": ["tag:db"], "ip": ["tcp:5432"] }

| Field | |
|---|---|
| `to` | Required: the slug of the organisation the devices are offered to |
| `dst` | Required: a list, not empty, of selectors for this organisation's own devices |
| `ip` | Required, as in a grant: the most that organisation may be allowed |

An export opens nothing by itself. See [links](#links-between-organisations).

### `tests`

    { "src": "ada@acme.example", "proto": "tcp", "accept": ["tag:db:5432"], "deny": ["tag:db:22"] }

| Field | |
|---|---|
| `src` | Required: one selector that names something specific. Not `*`, a group, an autogroup or a link |
| `proto` | Optional: one protocol. `tcp` if absent |
| `accept` | `<selector>:<port>` targets the policy must allow |
| `deny` | Targets the policy must not allow |

A test needs at least one target. A target names something specific too (a
link is allowed, `*`, a group and an autogroup are not) and one port, or `*`
when the protocol has no ports.

Tests run when a policy is validated and again when it is saved, and a failure
refuses it. They are asked of the policy's own rules only: a reach grant does
not make an `accept` pass or a `deny` fail. A person, tag, host or address
that no device has yet is given a stand-in device for the test, so a policy
can be tested before anything has joined. A target finds the stand-in given to
the test's `src`, and none given to another target, so it is answered as it
would be alone in the test. There are two exceptions. Two targets that come to
one address, where at least one has a stand-in, share an answer: a way to that
address counts for both. And a rule that names a stand-in by its label or its
address is asked of all the test's stand-ins together. A member with no device
is the same person by handle and by `user:<id>`, in a rule and in a test.

The tests of a policy have 8 seconds to run in, all together, when it is
validated and again when it is saved. What they take grows with the tests,
their targets, the rules and the devices in the organisation, and with how busy
the server is. If they have not finished by then the policy is refused, with
one diagnostic at `$.tests` that says how many did. That is a limit on time and
finds no fault in the policy. Fewer tests, or fewer targets in a test, finish
sooner. The same policy may also be sent again as it is, and may finish. Reading
the policy is in the 8 seconds. Time a save spends waiting for another change to
the same policy is not.

A save runs its tests first and writes the policy after, so they are answered
for the organisation as it was up to about 8 seconds before. A device that joins
or leaves in between does not stop the save. If somebody else saves the policy
in between, the last save to finish is the one in force, unless it named the
version it was to replace (`--if-match`, and always from the web page): then it
is refused.

A device that is there by a link gets no stand-in, however the test names it:
by `link:<slug>/<name>`, by its address here, by a name in `hosts` for that
address, or by its own name here. It passes an `accept` only while the link is
live, the other side exports that device on that port, and a rule with a
`link:` destination opens it. A rule to `*`, to a prefix or to the address
does not, and as a test's `src` the device reaches nothing. Its address and
name stay its own after the link or the export has ended, and are then reached
by nothing. Once its person joins the organisation it is one of the
organisation's own devices, by its own name, and a test is answered as for any
of them. A prefix in a test names no such device: it is answered by the
organisation's own devices in it, or, where there are none, by a stand-in at an
address no link's device has.

A person's device whose claim in the organisation has lapsed gets no stand-in
either where a test names it by its name or its address. It keeps both, and
until the claim is renewed no rule opens anything at it or from it: an `accept`
fails and a `deny` passes. A tag or a person is answered by the other devices
that have it, or, where there are none, by a stand-in, as if no device had it.
So is a prefix, whose stand-in is never at the lapsed device's address.

A test that passed can stop passing when a device it names
[changes hands](#links-between-organisations), or when its claim lapses: the
policy in force stays as it is, and the next one to be validated or saved with
that test is refused.

## Selectors

| Selector | Where | What it matches |
|---|---|---|
| `*` | `src`, `dst`, `exports` | Every device in the organisation, except its gateway, any other machine of the platform's, and devices that are there by a link |
| `autogroup:member` | `src`, `dst`, `exports` | Every such device that belongs to a person |
| `autogroup:self` | `src`, `dst` | As a destination: the other devices of the person the source device belongs to. In `src` it is allowed only when every destination of the rule is `autogroup:self` too |
| `group:<name>` | `src`, `dst`, `exports` | The devices of the group's members. The group must be defined |
| `tag:<name>` | `src`, `dst`, `exports`, `tests` | The devices carrying the tag in this organisation. The tag must be in `tagOwners` |
| `user:<id>` | `src`, `dst`, `exports`, `tests` | The devices of one person. The id is a UUID: the one the person was created with in the control API |
| a bare name | `src`, `dst`, `exports`, `tests` | The first of these it is: a name in `hosts`; a person's handle, for all of their devices; a device's name in this organisation |
| an IPv6 address or prefix | `src`, `dst`, `exports`, `tests` | The devices whose address in this organisation is inside it. It must be inside the organisation's `/80`, and no wider |
| `link:<slug>/<name>`, `link:<slug>/*` | `dst`, and a test's targets | One device, or every device, that the organisation `<slug>` exports to this one |

A handle is whatever the client that created the person gave it. 6net's own
sign-in gives each account's email address. Handles and device names are
compared in lower case.

A bare name is not checked against anything when the policy is saved, so that
a policy can name a person or device before they arrive. If it matches nothing
at that moment, the answer carries a [warning](#warnings) and the rule matches
nothing until it does.

A destination that names the organisation's gateway and nothing else opens
nothing, [whatever names it](#what-a-policy-can-and-cannot-do). The policy is saved, and
the answer carries the [warning](#warnings) `gateway_destination`. A
destination that names the gateway among other devices opens the others and
draws no warning. Neither does an [export](#exports) that names the gateway
alone: it exports nothing, and the save says nothing of it.

A destination or a source that names a machine of the platform's which is not
the gateway, and nothing else, opens nothing either. The policy is saved, and
the answer carries the warning `platform_machine_destination` or
`platform_machine_source`.

## Ports and protocols

Ports are `*`, or a list separated by commas of single ports and ranges, each
from 1 to 65535: `22`, `80,443`, `8000-8100`.

A protocol is `tcp`, `udp`, `icmpv6`, `sctp`, or an IP protocol number from 1
to 255, as a number or a string. `icmp` is accepted and means ICMPv6, since
the overlay is IPv6-only. A rule with no protocol covers TCP, UDP and ICMPv6.

ICMPv6 has no ports, so its ports must be `*`: `"proto": "icmpv6"` with
`"web-1:*"` in an ACL, `"icmpv6:*"` in a grant.

## Tags

A tag is a label on one device in one organisation. The same device may carry
other tags, or none, in another organisation.

**A tagged device keeps its owner.** It still belongs to the person it
belonged to: it is still matched by their handle, by their groups, by
`autogroup:member` and by `autogroup:self`, and it still leaves the
organisation when they do.

**A tag goes when the device is let go.** A device that is let go and joins
again, for the same person or for another, starts with no tags. One whose
owner leaves an organisation and comes back has the tags it had there, unless
it was let go in between, as it is when its owner leaves the last of their
organisations.

Tags are set through the control API, the sign-in service or the command
line:

    PUT /api/v1/networks/:id/nodes/:node_id/tags     {"tags": ["tag:db"]}
    6net tag set --org acme-k7q2x <node-id> tag:db
    6net tag clear --org acme-k7q2x <node-id>

The list replaces the one before it, and an empty list clears it. While the
organisation's policy has a `tagOwners` section, a tag may be set only if it
is listed there and whoever sets it is one of its owners; otherwise the call is
403 `tag_not_allowed`. With no policy, or none with `tagOwners`, any
well-formed tag may be set. A name that is not a tag is 422 `invalid_tag`. In
6net's own sign-in service only an owner of the organisation may set tags at
all.

## Links between organisations

A link lets one organisation (the provider) offer some of its devices to
another (the consumer). Both must act, and both must say what they allow:

1. An owner of the provider offers the link, naming the consumer's slug, and
   is shown a token once: `6net link offer --org <provider> <consumer>`.
2. An owner of the consumer accepts it with that token:
   `6net link accept --org <consumer>`, which reads the token from the prompt
   or from standard input.
3. The provider's policy has an `exports` rule `to` the consumer. Each device
   it matches is given an address in the consumer's `/80` and the name
   `<name>.<provider-slug>` there, with the provider's slug exactly as it is.
4. The consumer's policy has a rule whose `dst` is `link:<provider-slug>/<name>`
   or `link:<provider-slug>/*`.

What the consumer's devices may then reach is what both allow: the consumer's
rule, cut down to the protocols and ports of the provider's export. The link
goes one way. The provider's devices are given nothing in the consumer, and
no selector but `link:` matches a device that is there by a link, so `*` in
the consumer's policy does not open it.

A device that is there by a link takes no service in the consumer: none can
be declared or approved on it there, and allowing a refused connection to it
opens nothing. A service would be reached by paths of the consumer's own
making, which the provider's export does not bound. Nor is it given a path to
anything in the consumer, the consumer's gateway included: none is opened for
it, and allowing a connection it was refused opens nothing. A relay on it is
not an exit the consumer can select.

A device that is there by a link stays for as long as the link stands and the
export names it. The provider ends it too: the device goes from the consumer
when its place in the provider ends, as it does when its owner leaves the
provider.

Two providers may export one device to the same consumer. It is there by the
first link that brought it, under that provider's name, for as long as that
link stands and its export names the device. A provider that is closed for a
time keeps it. When the first link ends or no longer exports it, it is there by
the other within a minute or two: at the same address, as
`<name>.<other-provider-slug>`, and the `link:` rules that name the other
provider match it.

A device has one place in an organisation. A person's device is in the
consumer in its own right for as long as the person is a member there. While
they are not, it is there by a link that exports it, if there is one. So when
a person whose device is exported joins the consumer or leaves it, the place
changes hands:

- **They join.** The device is theirs there: its name is `<name>`, it takes
  services and is given paths as any member's device is, and the consumer's
  rules for its owner, its tags and `*` match it. A `link:` rule stops
  matching it.
- **They leave.** If a link's export names the device it is there by the link
  again, as `<name>.<provider-slug>`, and `link:` rules match it. If none
  does, it has no place there.
- **They join, and the consumer asks for approval** of its members' devices
  (`control/README.md`, "Devices that wait for approval"). The place stays the
  link's until the device is let in, and is then theirs. A device that has no
  place there waits, and no link brings it in while they are a member.
- **They keep it out of the consumer**
  (`control/README.md`, "A device its person keeps out"). It has no place there,
  its own or by a link, whether or not they are a member, until they end that or
  the consumer's claim on the device ends.
- **The consumer takes it out** while they are a member
  (`DELETE …/nodes/:node_id/place`). It has no place there, and none by a link
  either, until the consumer gives it back or it is joined anew.

Either way it keeps its address, and the name it had the other way stops
resolving. A name a device has had as its own in an organisation is not given
to another device there, and the device has it again when its place is its own
again. What was opened for it the one way is not carried over: its
services in the consumer and the paths to and from it end, and are declared
and allowed again if they are wanted. Tags the consumer set on it as a
member's device are kept while it is there by a link, when nothing reads
them, and are its tags again if the person comes back under the same claim.

Two devices never have one name in an organisation. A device whose name another
device there has is given a new one, with the next free number after its first
part: `<name>-2`, or `<name>-2.<provider-slug>` by a link. Its address stays, and
a rule that names it needs the new name.

No part of a name between dots is longer than 63 characters, the number
included. A longer first part is shortened to make room for the number, and the
provider's slug never is. A `link:` rule names the device as it is in the
consumer.

A machine belongs to an organisation and not to a person, so an exported
server stays there by the link whoever joins or leaves.

Either organisation may revoke the link, with `6net link revoke`, and the
provider may change or remove its export. Either ends the access. A device
that came by a link cannot be exported onward to a third organisation.

Both organisations must belong to the same tenant of the control plane. For
6net's own sign-in service that is every organisation made there.

## A worked example

This is a policy for an organisation whose `/80` is `fd06:6e7:0:2::/80`.

<!-- The test reads the block below. Keep it the first `jsonc` block on the page. -->
```jsonc
// acme's policy. Nothing in acme is reachable until a rule here, or a
// reach grant, says so.
{
  // Named sets of people. A member is named by their handle, which for a
  // 6net account is their email address.
  "groups": {
    "group:eng": ["ada@acme.example", "bob@acme.example"],
    "group:ops": ["ada@acme.example"],
  },

  // Names for addresses inside acme's /80.
  "hosts": {
    "staging-db": "fd06:6e7:0:2::12",
  },

  // Who may put each tag on a device. A tag must be listed here before a
  // rule may use it.
  "tagOwners": {
    "tag:db": ["group:ops"],
    "tag:ci": ["group:ops"],
  },

  "acls": [
    // Every member's devices reach that member's other devices.
    { "action": "accept", "src": ["autogroup:member"], "dst": ["autogroup:self:*"] },

    // Engineers reach the staging database, and web ports on the device
    // named web-1.
    {
      "action": "accept",
      "proto": "tcp",
      "src": ["group:eng"],
      "dst": ["staging-db:5432", "web-1:80,443,8000-8100"],
    },
  ],

  "grants": [
    // Operators' devices and CI machines reach every device tagged as a
    // database, on PostgreSQL's port, and may ping it.
    { "src": ["group:ops", "tag:ci"], "dst": ["tag:db"], "ip": ["tcp:5432", "icmpv6:*"] },

    // Engineers reach whatever the organisation "partner" exports to acme,
    // on 443 and no further than partner's export allows.
    { "src": ["group:eng"], "dst": ["link:partner/*"], "ip": ["tcp:443"] },
  ],

  // The most that the organisation "auditor" may reach in acme, once a link
  // from acme to auditor is accepted.
  "exports": [
    { "to": "auditor", "dst": ["tag:db"], "ip": ["tcp:5432"] },
  ],

  // Checked on every save. If one fails, the policy is refused.
  "tests": [
    {
      "src": "ada@acme.example",
      "accept": ["tag:db:5432", "staging-db:5432"],
      "deny": ["tag:db:22"],
    },
    { "src": "bob@acme.example", "accept": ["staging-db:5432"], "deny": ["tag:db:5432"] },
    { "src": "tag:ci", "proto": "icmpv6", "accept": ["tag:db:*"] },
  ],
}
```

How it was checked: the test named at the top of this page reads this block
out of this file and gives it to `Sixnet.Overlay.Policies.validate/2`, which
is what `POST /policy/validate` calls, for an organisation with that `/80` and
no devices. It is accepted, and its three tests pass. In an organisation where
nobody has joined and no link exists it draws six warnings, which the test
also expects: one for each handle in `groups`, one for `web-1`, one for the
link from `partner` and one for the export to `auditor`.

## How this differs from Tailscale

- **Tags keep their owner.** In Tailscale a device has
  [tags or a user, not both](https://tailscale.com/kb/1068/tags): tagging it
  removes the user. Here a tag is added beside the owner, and it is per
  organisation. See [tags](#tags).
- **Organisations can export and link.** `exports` and `link:` are 6net's own.
  Tailscale's policy file has neither.
- **The policy is added to reach grants.** 6net has a second way to open a
  path: a reach grant from one device to one declared service. `6net share`
  makes them, and so does a client product through the control API
  (`POST /reach`). A policy can add to those and cannot remove them.
- **No policy means nothing is open.** A new tailnet starts with a policy file
  that [lets every device reach every other](https://tailscale.com/kb/1018/acls).
  A new 6net organisation starts with none, and its devices reach only what
  has been shared.
- **IPv6 only, and one organisation only.** An address or prefix must be IPv6
  and inside the organisation's `/80`.
- **People are named by handle or `user:<id>`.** A handle is one opaque
  string. There are no wildcards over a domain.
- **Tests cannot use groups.** A test's `src` and targets each name one
  specific thing.

## Tailscale syntax that is refused

Each of these stops the policy from being saved, with a message that names the
place. None is accepted and then left unenforced.

| What | Examples |
|---|---|
| Every top-level section but the seven above | `ssh`, `sshTests`, `autoApprovers`, `nodeAttrs`, `postures`, `ipsets`, `derpMap`, `disableIPv4`, `OneCGNATRoute`, `randomizeClientPort` |
| Device posture | `srcPosture` in a rule, `srcPostureAttrs` in a test |
| Application capabilities and routing in a grant | `app`, `via` |
| The older spellings of an ACL | `users` and `ports` in place of `src` and `dst` |
| An `action` other than `accept` | |
| Every autogroup but `autogroup:member` and `autogroup:self` | `autogroup:internet`, `autogroup:tagged`, `autogroup:admin`, `autogroup:owner`, `autogroup:shared`, `autogroup:nonroot`, `autogroup:danger-all` |
| A tag that owns a tag, an autogroup that owns a tag, a tag with no owners | `"tag:b": ["tag:a"]`, `"tag:b": ["autogroup:admin"]`, `"tag:b": []` |
| A tag used in a rule and not listed in `tagOwners` | |
| A group inside a group | |
| Selectors with other prefixes | `ipset:…`, `svc:…`, `host:…`, `localpart:*@example.com`, `user:*@example.com` |
| A protocol by any other name | `igmp`, `esp`: use the number |
| Port 0 | |

## Accepted, and matches nothing

Two things pass validation and have no effect. The second draws no warning,
so it has to be looked for.

- **An IPv4 address or prefix as a selector**, such as `10.0.0.1` or
  `10.0.0.0/24`. It has no `:`, so it is read as a bare name. No device has
  that name, so the rule matches nothing, and the answer carries an
  `unmatched_selector` warning. (In `hosts` an IPv4 value is refused.)
- **A group member written as `user:` and something that is not an id**, such
  as `user:*@example.com`. It is accepted and matches nobody, without a
  warning.

## Saving a policy

Three ways, which all end at the control API. The API's caller is a tenant:
see [`control/README.md`](../control/README.md#the-control-api).

| | Read | Check | Save | Clear |
|---|---|---|---|---|
| Control API, under `/api/v1/networks/:id` | `GET /policy` | `POST /policy/validate` | `PUT /policy` | `DELETE /policy` |
| Command line | `6net policy get --org <slug>` | `6net policy validate --org <slug> <file>` | `6net policy set --org <slug> <file>` | `6net policy clear --org <slug>` |
| Sign-in service, in a browser | `/orgs/<slug>/policy` | the same page | the same page | the same page |

For the command line `<file>` may be `-`, for standard input. In 6net's own
sign-in service any member of the organisation may read and check its policy,
and only an owner may save or clear it.

The API takes the policy as a string: `{"policy": "<the HuJSON text>"}`.

- `GET /policy` answers `policy` (null if there is none), `revision`, `etag`
  and `updated_at`.
- `POST /policy/validate` writes nothing. It answers `valid`, `tests_passed`,
  `warnings`, and `compiled_rules`: how many device-to-device rules the
  policy comes to as the organisation stands.
- `PUT /policy` answers as `GET` does, with `tests_passed` and `warnings`.
  Every device in the organisation is then given its new rules.
- `PUT` and `DELETE` take an `If-Match` header with the `etag` last read, and
  answer 409 `etag_mismatch` if the policy has changed since. On the command
  line that is `--if-match`.

A policy that is refused is 422 `invalid_policy`, with `diagnostics`: a list of
`path`, `message` and `code`, such as `$.acls[0].dst[1]`, `invalid port "0";
must be 1..65535 or *` and `invalid`. A failed test is reported the same way,
with the code `test_failed`, and so are
[tests that did not finish in their time](#tests), with `tests_out_of_time`.
At most 100 are listed, and then one that says how many more there are.
Nothing is saved unless the whole document is accepted and every test passes.

A policy may hold only so much: 256 KiB, and among other things a number of
destinations with their ports in `acls` and `grants` together. One that holds
more has the code `too_large`. The limits, and how each is counted, are in
[`control/README.md`](../control/README.md#what-a-policy-may-hold).

To ask what the rules allow between two devices as things stand, use
`GET /api/v1/networks/:id/check?from=&to=&port=&proto=`. `proto` is `tcp` if
absent.

### Warnings

A warning does not stop a save. It says a rule matches nothing yet, or, for
the last three, that it opens nothing while a machine of the platform's is
all that its destination or its source names.

| `code` | What it means |
|---|---|
| `empty_group` | A group has no members |
| `unmatched_selector` | A handle in a group, or a bare name in a rule, matches no member, device or host of the organisation now. A device whose claim has lapsed is not matched until the claim is renewed |
| `unlinked_export_target` | An export names an organisation with no accepted link from this one |
| `unlinked_consumer_selector` | A `link:` selector names an organisation with no accepted link to this one |
| `gateway_destination` | A destination of a rule names the organisation's gateway and no other device now. A policy opens nothing at the gateway, so the destination opens nothing until it names another device too, as a tag does once another device carries it |
| `platform_machine_destination` | A destination of a rule names a machine of the platform's that is not the organisation's gateway, and no other device now. A policy opens nothing at it, so the destination opens nothing. If the rule was written for the gateway, name the gateway the organisation has now |
| `platform_machine_source` | A source of a rule names such a machine and no other device now. A policy opens nothing from it, so the source opens nothing |

## Where the code and the design differ

The language was designed in
[`2026-12-21-json-access-control-design.md`](superpowers/specs/2026-12-21-json-access-control-design.md)
and
[`2026-12-21-json-access-control-phase2-design.md`](superpowers/specs/2026-12-21-json-access-control-phase2-design.md).
Where they and the code disagree, this page follows the code:

- The designs hold an organisation to a `/64`. It is a `/80`.
- The first design lists a `host:<name>` selector. A host is a bare name, and
  `host:` is refused.
- A comment in the first design's example says a group may contain groups.
  It may not.
- The first design puts an `app` field for grants and `service:<kind>`
  selectors off to a second phase. The second phase did not add them, and
  both are refused.
- The second design says a link may join organisations of different tenants.
  Both must be in one tenant.
- The second design says `"*"` in `tagOwners` means any owner or admin of the
  organisation. The control plane takes it to mean anybody. It is 6net's
  sign-in service that lets only an owner set a tag.
- The first design says a refused `validate` answers `{"valid": false}`. It
  answers 422 `invalid_policy`, as a refused save does.
- The first design names `6net policy edit`. The commands are `get`,
  `validate`, `set` and `clear`.
