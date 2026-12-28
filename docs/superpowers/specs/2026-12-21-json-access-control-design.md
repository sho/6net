# Tailscale-style JSON access control lists in 6net

Status: approved, 2026-12-21.
Written against `main` at `8ae9335` (`control/`, `accounts/`, `client/`) and `headscale` branch `origin/registry-v2` at `518808e5`.

## Outcome

An organisation owner writes a Tailscale-style HuJSON policy for their network
to control which devices, users, groups, and (in Phase 2) tags may reach which
destinations, ports, and protocols—with inline `tests` checked before any change
takes effect.

A device that belongs to two organisations (including across two tenants)
enforces each organisation's policy strictly inside that organisation's `/64`,
with zero leakage across organisations and without ever breaking platform
gateway connectivity, egress relays, or explicit `reach_grants`.

## Scope

**In scope (Phase 1 — Core L3/L4 HuJSON ACLs):**
- One versioned HuJSON policy document per `Network` (organisation), stored and
  audited in `control/` via a `Sixnet.Ledger` event stream.
- Top-level blocks from a subset of Tailscale's policy syntax (what is
  accepted today is in [`docs/policy.md`](../../policy.md)): `groups`,
  `hosts`, `acls`, and `tests`.
- Selectors: `*`, `autogroup:member`, `autogroup:self`, `group:<name>`,
  `host:<name>` (plus org `dns_label` aliases), user identifiers, and IPv6
  addresses/CIDRs inside the network's `/64`.
- Port ranges (`*`, `22`, `8000-8100`) and protocol matching (`tcp`, `udp`,
  `icmp`, `icmpv6`, numeric IP protocols) delivered via `World` v2
  (`renderer_version: 2`) through `headscale` (`registry-v2`) to `genscale`.
- Control API endpoints under `/api/v1/networks/:network_id/policy`, native
  accounts web UI + `/cli/v1` endpoints, and `6net policy` CLI verbs.

**Deferred to Phase 2:**
- Org-scoped device tags (`tag:*`) and `tagOwners` (projected onto
  `node_grants.tags`).
- Tailscale v2 `grants` syntax (`ip` + `app` / `CapGrant` passthrough).
- Typed 6net service selectors (`service:<kind>`, e.g. `dst: ["*:service:db"]`).

**Out of scope:**
- `autoApprovers` for subnet routes or WireGuard exit nodes (`headscale`
  `registry-v2` deliberately strips all non-`/128` `AllowedIPs`; 6net egress
  uses its explicit `OrgEgress` HTTP/CONNECT relay).
- Tailscale SSH (`ssh` block) and `nodeAttrs` (can be added later as separate
  `World` fields).
- Cross-organisation or cross-tenant rules.

---

## Core Architectural Decision: Render-Time Compilation, Unioned with `reach_grants`

Today, every allowed edge in 6net comes strictly from a `reach_grants` row
(`grantee_node_id → service_id`, targeting a single port of an approved
`NodeService`), rendered by `Sixnet.Overlay.Render.filters_for/1`.

**Decision:** JSON ACLs are **compiled at render time** inside
`Sixnet.Overlay.Render` and **unioned** with live `reach_grants`, rather than
materialised as `reach_grants` rows.

Why not materialise into `reach_grants`:
- `reach_grants` structurally requires a pre-declared, approved `NodeService`
  row on one port (`node_services` has a fixed 9-kind enum and single integer
  `port`). Tailscale ACLs routinely express port ranges (`8000-8100`), `*:*`,
  protocol filters (`tcp` vs `udp` vs `icmpv6`), and arbitrary host ports
  without pre-declaring every port as a service.
- Materialising `* → *:*` across $N$ nodes would generate $O(N^2)$ ledger
  events on every member join, leave, or policy edit.

Why union with `reach_grants` instead of replacing it:
- Platform edges (`platform_default` node↔gateway on 443 and gateway→node `api`),
  `org_egress_selection` relay paths, gateway-only `site_runtime`/`vmrunner`
  doors, and Gentility's time-bounded `db_grant`, `preview_share`, `explicit`,
  and `machine_operator` reach grants must keep working unchanged.
- An organisation with **no policy** (or an empty policy) stays 100% compatible
  with today's default-deny + `reach_grants` behaviour.
- `World` rendering (`Render.world_for/6`) and inspection
  (`Inspection.network/1`, `Inspection.check/4`) continue to share one single
  filter builder (`Render.filters_for/1`), preserving 6net's "never a parallel
  model" invariant.

### Hard Platform Invariants (Never Overridden by User Policy)

1. **Org `/64` boundary.** Every selector in a network's policy resolves
   exclusively to active `NodeGrant` `/128` addresses inside that network's
   `overlay_prefix`. Any IP literal or CIDR outside `overlay_prefix` is
   rejected at validation time and ignored by the compiler.
2. **Gateway-only service protection.** `site_runtime` and `vmrunner` listeners
   (the kinds whose `reach` in `Sixnet.Overlay.Kinds` is `gateway`; this was
   `ReachGrants.gateway_only_kinds/0` when this was written) must never become reachable by
   non-gateway nodes via a broad ACL rule such as `* → *:*`. For any node
   hosting an approved `site_runtime` or `vmrunner` service on port $P$, the
   compiler subtracts port $P$ from any ACL-derived edge targeting that node
   from a non-gateway source (splitting a port range `[0, 65535]` around $P$
   into `[0, P-1]` and `[P+1, 65535]`).
3. **Gateway reachability.** `platform_default` edges are always unioned in,
   so a malformed or empty user ACL can never lock a node out of its gateway
   or prevent it from pulling updated config/worlds.
4. **Gateway `leasable` and `egress` config remain `reach_grants`-driven.**
   User ACLs open direct overlay packet filters between nodes; they do not add
   entries to the gateway's `leasable` directory or alter `egress.via`.

---

## 1. Policy Format & Semantics (HuJSON)

### Document shape

Policies are written in **HuJSON** (JSON plus `//` line comments, `/* */` block
comments, and trailing commas). Raw text is stored verbatim so comments and
formatting survive round-trips.

```jsonc
{
  // Named sets of users (or other groups, non-cyclic)
  "groups": {
    "group:eng": ["ada@example.com", "bob@example.com"],
    "group:ops": ["ada@example.com"]
  },

  // Optional human aliases for IPv6 addresses or CIDRs within this org's /64
  "hosts": {
    "staging-db": "fd06:6e7:0:1::12"
  },

  // Additive L3/L4 accept rules (default-deny; no deny rules)
  "acls": [
    {
      "action": "accept",
      "src": ["autogroup:self"],
      "dst": ["autogroup:self:*"]
    },
    {
      "action": "accept",
      "proto": "tcp",
      "src": ["group:eng"],
      "dst": ["staging-db:5432", "web-1:80,443,8000-8100"]
    },
    {
      "action": "accept",
      "proto": "icmpv6",
      "src": ["autogroup:member"],
      "dst": ["autogroup:member:*"]
    }
  ],

  // Assertions evaluated on every write; any failure rejects the update
  "tests": [
    {
      "src": "ada@example.com",
      "proto": "tcp",
      "accept": ["staging-db:5432"],
      "deny": ["staging-db:22"]
    }
  ]
}
```

### Supported top-level keys (Phase 1)

Unknown top-level keys are **rejected** (fail-closed) rather than silently
ignored, so a user pasting a Tailscale feature we do not enforce yet (such as
`ssh` or `autoApprovers`) gets an explicit diagnostic instead of a false sense
of enforcement.

| Key | Type | Notes |
|---|---|---|
| `groups` | `%{String.t() => [String.t()]}` | Keys must match `^group:[a-z0-9][a-z0-9._-]{0,62}$`. Values are user identifiers (no nested groups in v1, matching Tailscale). |
| `hosts` | `%{String.t() => String.t()}` | Keys must match `^[a-z0-9][a-z0-9._-]{0,62}$` and must not collide with reserved prefixes (`group:`, `tag:`, `autogroup:`, `user:`). Values are IPv6 addresses or CIDRs inside the org's `/64`. |
| `acls` | `[acl_rule]` | Each rule requires `"action": "accept"`, non-empty `"src"` list, non-empty `"dst"` list, and optional `"proto"`. |
| `tests` | `[acl_test]` | Optional list of assertions (`src`, optional `proto`, `accept`, `deny`). |

### Selectors

Within a network $O$ (prefix $P_O/64$):

| Selector | Allowed in | Resolves to |
|---|---|---|
| `*` | `src`, `dst` | Every active non-gateway `NodeGrant` in $O$ (gateway edges remain governed by `platform_default`). |
| `autogroup:member` | `src`, `dst` | Every active `NodeGrant` in $O$ whose node has a live `user` claim in $O$ (via `NodeClaims.live_in(O)`). |
| `autogroup:self` | `src`, `dst` (paired) | Same-owner pairs: for each user $u$, every pair of distinct active `NodeGrant`s owned by $u$ in $O$. Only valid when paired (`src` and `dst` both constrain the same user; cannot appear solely on `src` or solely on `dst` with a non-self opposite end, matching Tailscale). |
| `group:<name>` | `src`, `dst` | Active `NodeGrant`s in $O$ owned by any user listed in `groups["group:<name>"]`. |
| User identifier | `src`, `dst` | Active `NodeGrant`s in $O$ owned by that user (`Subject` of kind `"user"`). See Section 4 for the `control/` vs `accounts/` identity seam. |
| `<host>` / `<dns_label>` | `src`, `dst` | Explicit entry in `hosts`, or (if absent from `hosts`) the active `NodeGrant` in $O$ with matching `dns_label`. Ambiguous collisions are rejected on validation if a `hosts` alias differs from an existing `dns_label` (or `hosts` wins with a clear rule: explicit `hosts` takes precedence). |
| IPv6 literal or CIDR | `src`, `dst` | Must parse as valid IPv6 (`addr` or `addr/prefixlen`, `64 <= prefixlen <= 128`) and fall strictly within $P_O/64$. Matches any active `NodeGrant` in $O$ whose rendered `/128` is contained in that prefix. |

**Note on `dst` parsing with IPv6 colons:**
Because IPv6 addresses contain `:`, parsing `<target>:<ports>` splits on the
**last** `:` only when the target is a hostname/selector, and requires bracket
notation `[fd06:6e7:0:1::12]:5432` or `[fd06:6e7:0:1::12/128]:*` for raw IPv6
literals in `dst` (matching Tailscale's HuJSON parser). Unbracketed bare IPv6
in `dst` is a validation error with a clear hint.

### Ports and protocols

- **Port expressions** (comma-separated after the target in `dst`):
  - `*` → `{0, 65535}`
  - `<n>` (`1..65535`) → `{n, n}`
  - `<start>-<end>` (`1 <= start <= end <= 65535`) → `{start, end}`
- **Protocol (`proto`)**:
  - Omitted or `""` → `nil` (TCP + UDP + ICMPv6, matching Tailscale `FilterRule.IPProto == nil`)
  - Named: `"tcp"` (6), `"udp"` (17), `"icmp"` / `"icmpv6"` (58), `"sctp"` (132)
  - Numeric string or integer in `1..255`
  - When `proto` is a portless protocol (e.g. `icmpv6`), `dst` port must be `*` (rejected otherwise, matching Tailscale).

### Inline `tests` semantics

Each test entry has:
- `src`: one source selector (user, `dns_label`, `hosts` alias, or IPv6 literal in $P_O/64$).
- `proto`: optional protocol (default: `"tcp"`).
- `accept`: list of `<dst>:<port>` targets that **must** be allowed by the compiled policy.
- `deny`: list of `<dst>:<port>` targets that **must not** be allowed by the compiled policy.

Tests evaluate against the **ACL policy alone** (plus org hosts/groups/current
grants), not `platform_default` edges, so tests verify what the policy itself
says. A test failure rejects `PUT /policy` with HTTP `422` and a structured list
of failing assertions (test index, `src`, target, expected vs actual).

### Interaction with `OwnerReach` (`same_owner`)

Today, `Sixnet.Overlay.OwnerReach` automatically creates `same_owner`
`reach_grants` for a person's approved `ssh`, `desk`, and `api` services across
their own devices.

**Recommended default (see Sign-Off #2):** Keep `OwnerReach` active regardless
of whether a JSON policy exists—the JSON policy is strictly additive on top of
`reach_grants` (so `6net share` continues to work identically whether or not an
org has written an ACL). Optionally, a per-policy boolean or future opt-in can
disable implicit `same_owner` derivation once an org wants pure ACL control.

---

## 2. `World` v2 Wire Contract & `headscale` (`registry-v2`)

### Why `World` v1 is not enough

In `control/lib/sixnet/overlay/render.ex` and
`headscale` (`registry-v2:hscontrol/registry/world.go`), `World` v1 is:

```json
{
  "renderer_version": 1,
  "filters": [
    { "src": "fd06:6e7:0:1::1/128", "dst": "fd06:6e7:0:1::2/128", "ports": [22, 443] }
  ]
}
```

- `ports` is `[]int` (one single-port `NetPortRange` per integer). There is no
  way to represent `0-65535` or `8000-8100` without listing every port.
- There is no `protos` field; `applyWorldFilters` always leaves
  `tailcfg.FilterRule.IPProto` as `nil`.
- `headscale`'s `supportedWorld()` strictly rejects any `renderer_version != 1`.

### `World` v2 filter shape

Bump `World.renderer_version` to `2`. All top-level fields remain identical
except `filters`:

```json
{
  "renderer_version": 2,
  "revision": 42,
  "head_node_id": "17",
  "base_domain": "6node.net",
  "addresses": ["fd06:6e7:0:1::2"],
  "names": [{ "org": "acme-k7q2x", "label": "laptop.ada", "fqdn": "laptop.ada.acme-k7q2x.6node.net." }],
  "dns": [...],
  "filters": [
    {
      "src": "fd06:6e7:0:1::2/128",
      "dst": "fd06:6e7:0:1::12/128",
      "port_ranges": [[80, 80], [443, 443], [8000, 8100]],
      "protos": [6]
    },
    {
      "src": "fd06:6e7:0:1::2/128",
      "dst": "fd06:6e7:0:1::1/128",
      "port_ranges": [[443, 443]]
    }
  ],
  "derp_map": { ... }
}
```

Rules for `World` v2 `filters`:
- `src` and `dst` are canonical `/128` IPv6 prefixes (unchanged from v1).
- `port_ranges` is a non-empty, sorted, coalesced list of `[first, last]` pairs
  (`0 <= first <= last <= 65535`). Adjacent/overlapping ranges are merged in
  `Render` before serialization so identical semantics produce identical bytes.
- `protos` is omitted when empty (meaning TCP + UDP + ICMPv6, matching
  `tailcfg.FilterRule.IPProto`), or a sorted, deduplicated list of IP protocol
  numbers (`1..255`).
- Rules are collapsed by `{src, dst, protos}` and sorted deterministically by
  `{src, dst, protos, port_ranges}`.
- **Empty `port_ranges` renders nothing** (fail-closed, preserving the v1 rule
  that a missing/empty port list never widens to `PortRangeAny`).

### `headscale` (`registry-v2`) changes

1. **`hscontrol/registry/world.go`**:
   - Add `RendererVersion2 = 2`.
   - Extend `Filter` struct with `PortRanges [][2]int `json:"port_ranges,omitempty"`` and `Protos []int `json:"protos,omitempty"`` (keeping `Ports []int `json:"ports,omitempty"`` for v1).
2. **`hscontrol/mapper/registry_rewrite.go`**:
   - `supportedWorld(world)` accepts `RendererVersion1` and `RendererVersion2`.
   - `applyWorldFilters`:
     - On v1: uses `f.Ports` as today.
     - On v2: converts each `[first, last]` in `f.PortRanges` (validating `0 <= first <= last <= 65535`, dropping/logging invalid entries) to `tailcfg.NetPortRange{IP: f.Dst, Ports: tailcfg.PortRange{First: uint16(first), Last: uint16(last)}}`, and validates `f.Protos` (`1 <= p <= 255`) into `tailcfg.FilterRule.IPProto`.
   - `visibleAddresses` and `visibleThrough`: **unchanged!** Because `f.Src` and `f.Dst` remain `/128` prefixes, peer derivation and multi-org peer filtering keep working with zero changes.
   - `registry_cache.go`: JSON round-trip preserves `port_ranges` and `protos` automatically.

### Zero-downtime rollout order

1. Deploy `headscale` (`registry-v2`) understanding both `renderer_version: 1` and `2`.
2. Deploy `control/` emitting `renderer_version: 2` (or behind an env flag `OVERLAY_WORLD_VERSION=2` defaulted to `2` once headscale is rolled out).
3. `ReconcileWorker` (or a one-time flag flip) re-renders nodes to v2; cached v1 worlds continue serving cleanly in the meantime.

### `genscale` (client engine)

No changes needed. `genscale/tailcfg/tailcfg.go` (`FilterRule`) and
`genscale/wgengine/filter` already enforce IPv6 `/128`s, arbitrary `PortRange`s
(`0..65535`), and `IPProto` (`TCP`, `UDP`, `ICMPv6`, etc.).
`client/internal/tsnode/refusal.go` continues to fire only when no filter rule
admitted an inbound TCP SYN.

---

## 3. Control Plane (`control/`)

### Database schema & event ledger

Modeled directly on `Sixnet.Overlay.OrgEgress` / `OrgEgressEvent` (subject is
`organization_id`, one projection row per network):

1. **`network_policies` (projection table):**
   - `organization_id` (PK / unique FK → `networks.id`)
   - `raw_policy` (`:text`, nullable — `nil` when cleared/absent)
   - `parsed_policy` (`:map` / `jsonb`, nullable — canonical parsed JSON)
   - `etag` (`:string`, SHA-256 hex of `raw_policy`, or `"empty"` when absent)
   - `revision` (`:integer`, monotonically increasing per org, starts at 0)
   - `timestamps()`

2. **`network_policy_events` (append-only `Sixnet.Ledger`, key `:overlay_network_policies`):**
   - Columns matching `OrgEgressEvent`: `organization_id`, `kind` (`"policy_set"` | `"policy_cleared"`), `seq`, `org_seq`, `occurred_at`, `payload` (`%{"raw_policy" => ..., "parsed_policy" => ..., "etag" => ..., "revision" => ...}`), `actor_principal`, `actor_kind`, `actor_subject_id`, `correlation_id`, `causation_id`, `inserted_at`.
   - Indexes: unique `(organization_id, seq)`, unique `(organization_id, org_seq)`, plus `inserted_at` index for `Renders.stale_node_ids/1`.
   - `mix ledger.rebuild --ledger overlay_network_policies` re-projects `network_policies` from the stream.

3. **Lock order (`Sixnet.Overlay.Grants`):**
   Extend `@lock_order` to:
   ```elixir
   @lock_order [
     NodeGrantEvent,
     NodeServiceEvent,
     ReachGrantEvent,
     OrgEgressEvent,
     NetworkPolicyEvent
   ]
   ```
   A policy write takes only the `NetworkPolicyEvent` org lock (via `Ledger.append`),
   never acquiring an earlier lock afterwards, so deadlocks are impossible.

4. **Phase 2 tags (no extra ledger needed):**
   Add `tags {:array, :string}, default: []` to `node_grants` and a fourth
   event kind `"tags_set"` to `Sixnet.Overlay.NodeGrantEvent`. Because
   `NodeGrant` is already `node × org`, tags are automatically org-scoped,
   audited in `node_grant_events`, included in `Inspection.timeline/2`, and
   loaded wherever `NodeGrant`s are loaded.

### Pure policy modules (`control/lib/sixnet/overlay/policy/`)

| Module | Responsibility |
|---|---|
| `Policy.HuJSON` | Pure preprocessor: strips `//` and `/* */` comments and trailing commas while preserving line numbers for syntax error messages; decodes via `Jason`. Enforces max document size (e.g. 256 KiB). |
| `Policy.Validator` | Pure schema & semantic validation against a network's `overlay_prefix`: validates top-level keys, group/host names, CIDR bounds (`within_prefix?/2`), port/proto syntax, `autogroup:self` pairing, unknown references, and limits (max 256 groups, 1,000 hosts, 1,000 ACL rules, 256 tests). |
| `Policy.Compiler` | Pure compiler: takes `(parsed_policy, network, active_grants, claims_by_node, gateway_only_ports_by_node)` and emits normalized `%{src, dst, protos, port_ranges}` edges. Subtracts `site_runtime`/`vmrunner` ports for non-gateway sources. |
| `Policy.Tester` | Pure evaluator for the `tests` block: resolves each test's `src` and `accept`/`deny` targets against `Policy.Compiler` output and returns `{:ok, count}` or `{:error, [failure]}`. |
| `Policies` | Context module: `get/1`, `set/4` (with `expected_etag` optimistic concurrency, validation, inline tests, ledger append, `RenderWorker.enqueue_organization/1`, `ResourceChanges.announce(org_id, "network_policies", nil)`), `clear/3`, `validate/2` (dry-run). |

### Renderer, `RenderWorker`, and Staleness Reconciler

1. **`Sixnet.Overlay.Render`**:
   - Bump `@renderer_version` to `2`.
   - Extend `filters_for/1` input map with optional `policies: %{org_id => parsed_policy}` and `claims: %{org_id => %{node_id => owner_user_id}}` (defaulting to `%{}` so existing callers and unit tests keep working).
   - `filters_for/1` produces:
     - `reach_grants` edges (`{src/128, dst/128, nil, {port, port}}`), **unioned with**
     - `Policy.Compiler` edges for each org present in `policies`, filtered to edges touching `node_id` (when called from `world_for/6`) or all edges in the org (when called from `Inspection.network/1`),
     - collapsed by `{src, dst, protos}` with sorted, merged `port_ranges`.
   - `world_for/6` emits `"port_ranges"` and optional `"protos"` on each filter.

2. **`Sixnet.Overlay.RenderWorker`** (`control/lib/sixnet/overlay/render_worker.ex`):
   - In `inputs/2`, load `NetworkPolicy` rows for all open orgs in `places`.
   - For any org in `places` that has a non-nil `parsed_policy`, load **all** active `NodeGrant`s and live `NodeClaim`s in that org (not just peers referenced by `reach_grants`) so `Policy.Compiler` can resolve org-wide selectors (`*`, `group:*`, `autogroup:member`, `hosts`, etc.).
   - For orgs with **no policy**, keep the existing narrow load unchanged (zero overhead for policy-free networks).
   - **Peer fan-out on mutation**: When an org has a live `NetworkPolicy`, granting/deactivating/reactivating a `NodeGrant` (or changing its `dns_label` or `tags`) in that org must call `RenderWorker.enqueue_organization(org_id)` inside the same transaction so existing peers learn about the new/removed `/128` in their `PacketFilters` and `visibleAddresses`.

3. **`Sixnet.Overlay.Renders.stale_node_ids/1`** (`control/lib/sixnet/overlay/renders.ex`):
   Add two arms to `@stale_sql`:
   - `network_policy_events` joined to `node_grants` on `organization_id` (mirroring `org_egress_events`).
   - Org-wide `node_grant_events` for orgs that have a non-nil `network_policies.parsed_policy` row, so a missed fan-out render after a peer joins/leaves a policy-bearing org is caught within one minute by `ReconcileWorker`.

4. **`Sixnet.Overlay.Inspection` & `ResourceChanges`**:
   - `Inspection.network/1` and `Inspection.check/4` pass the org's `NetworkPolicy` and `NodeClaim`s into `Render.filters_for/1`.
   - `Inspection.check/4` accepts an optional `proto` (default `"tcp"`), checks port containment in `port_ranges` + protocol match, and reports `basis: :acl_policy` (with matched rule index) when allowed by the JSON policy rather than a `reach_grant`.
   - `Inspection.timeline/2` adds `network_policy_events` (excluded under a `node:` filter, same as `org_egress_events`).
   - `ResourceChanges` adds `"network_policies" => "policy"` to `@resources` so `/api/v1/events` notifies tenants on policy changes.

### Control API (`/api/v1`)

Added to `SixnetWeb.Router` under `/api/v1` (tenant-authenticated, `Idempotency-Key` supported on writes):

| Method & Path | Behaviour |
|---|---|
| `GET /api/v1/networks/:network_id/policy` | Returns `200 {policy: raw_hujson \| null, revision: int, etag: string, updated_at: iso8601 \| null}` plus `ETag` header. |
| `PUT /api/v1/networks/:network_id/policy` | Body `{"policy": "<hujson string>"}`. Optional `If-Match: "<etag>"` header (returns `409 etag_mismatch` if stale). Parses, validates, runs inline `tests`, persists, enqueues org renders. Returns `200 {policy, revision, etag, tests_passed: int}` or `422 {error: "invalid_policy", diagnostics: [...]}`. |
| `DELETE /api/v1/networks/:network_id/policy` | Optional `If-Match`. Clears the org's policy (reverts to default-deny + `reach_grants`), enqueues org renders. Returns `200`. |
| `POST /api/v1/networks/:network_id/policy/validate` | Body `{"policy": "<hujson string>"}`. Dry-run parse + validate + run `tests` against current org state; writes nothing. Returns `200 {valid: true, tests_passed: int, compiled_rules: int}` or `422 {valid: false, diagnostics: [...]}`. |

---

## 4. Identity Seam, `accounts/`, and `client/` CLI

### The identity seam between `control/` and tenants (`accounts/`, Gentility)

`control/` deliberately does not store emails or usernames—a person is only an
opaque UUID (`Subject.id`) and a non-unique `label` (e.g. `"ada"`).

Two ways to bridge human-readable user selectors in JSON ACLs:

- **Option A (Recommended): Optional unique `handle` on `Subject` (per tenant).**
  - Extend `PUT /api/v1/people/:person_id` to accept an optional `handle`
    (e.g. `"ada@example.com"` for `accounts/`, or whatever unique login/email a
    client product uses), unique per `(tenant_id, handle)`.
  - `control/` treats `handle` as an opaque, lowercased string used purely to
    resolve user selectors in `groups`, `acls`, and `tests` (never emailed or
    interpreted). Both `user:<uuid>` and `<handle>` resolve to the same
    `Subject.id`.
  - Why this is cleaner than rewriting JSON in `accounts/`: HuJSON comments,
    formatting, `ETag` hashes, `tests`, and error line numbers stay identical
    between the user's editor, `accounts/`, and `control/`. If a user is
    deleted in `accounts/`, `control/` removes the `Subject` and the handle
    stops resolving cleanly.
- **Option B (Alternative): `accounts/` rewrites emails ↔ `user:<uuid>` on read/write.**
  - Keeps emails completely out of `control/`, at the cost of fragile
    comment-preserving HuJSON AST rewriting and two different `ETag`s.

### `accounts/` (Native 6net service)

- **Authorization**: Only an organisation **owner** (`role == "owner"`) may
  edit or clear the policy. Any member may view it (or owners-only—see Sign-Off #3).
- **Storage / Delivery**:
  - Unlike memberships (which are authored in `accounts/` and reconciled to
    `control/` via `control_commands`), the policy document's validation and
    `tests` depend on live overlay state (`NodeGrant`s, `overlay_prefix`).
  - Therefore `accounts/` proxies `GET`/`PUT`/`DELETE`/`POST validate` directly
    to `control/`'s `/api/v1/networks/:id/policy` through
    `SixnetAccounts.Control.Client` (passing the acting account in the actor
    headers and forwarding `If-Match` and `422` diagnostics verbatim), after
    checking the account is active, the org is open and has a `prefix`, and the
    caller is an owner.
- **Web UI** (plain server-rendered HTML, matching `accounts/`'s no-npm/no-LiveView rules):
  - `GET /orgs/:slug/policy` — displays the HuJSON `<textarea>`, current
    `revision`/`etag` (in a hidden field for `If-Match`), and a reference panel
    showing the org's `/64`, active members (`handle`), and active device
    `dns_label`s.
  - `POST /orgs/:slug/policy/validate` and `POST /orgs/:slug/policy` — shows
    structured diagnostics inline on `422` without losing the user's draft text.
- **CLI endpoints** (`/cli/v1`):
  - `GET /cli/v1/orgs/:slug/policy`
  - `PUT /cli/v1/orgs/:slug/policy`
  - `DELETE /cli/v1/orgs/:slug/policy`
  - `POST /cli/v1/orgs/:slug/policy/validate`

### `client/` (`6net` CLI)

Add a `policy` command family in `client/cmd/6net/account.go` + `client/internal/accountscli/`:
- `6net policy get --org <slug>` — prints raw HuJSON (and `ETag` on stderr or `--json`).
- `6net policy validate --org <slug> <file | ->` — runs dry-run validation + `tests`, exits non-zero with formatted diagnostics on failure.
- `6net policy set --org <slug> <file | ->` — sends `PUT` with `If-Match` (optional `--force` to omit `If-Match`).
- `6net policy edit --org <slug>` — fetches current policy + `ETag`, opens `$EDITOR`, validates, and `PUT`s with `If-Match`.

### Relationship with `6net share`

`6net share --org <slug> --kind ssh 22` remains the quick personal workflow: it
declares + approves a `NodeService` and opens `same_owner` reach. JSON ACLs
layer cleanly on top for cross-member access, groups, port ranges, and non-TCP
protocols without requiring every port to be declared as a `NodeService`.

---

## 5. Security, Isolation & Scaling Bounds

- **Multi-org / multi-tenant isolation:**
  - Policies live strictly under `network_id`; tenant auth in `/api/v1` scopes
    every read/write to `tenant.id == network.tenant_id`.
  - `Policy.Compiler` only ever receives `NodeGrant`s and `NodeClaim`s for that
    single `organization_id` and rejects any IP/CIDR outside `network.overlay_prefix`.
  - A device in org A and org B receives the union of org A's filters (all
    inside A's `/64`) and org B's filters (all inside B's `/64`). `headscale`'s
    `visibleThrough` continues to show each peer only under the org it shares
    with the viewer.
- **Document & CPU bounds:**
  - Max raw policy size: `256 KiB`.
  - Max groups: `256`; max hosts: `1,000`; max ACL rules: `1,000`; max tests: `256`.
  - Per-node filter count in `World` v2 stays $O(N)$ per org (at most one
    collapsed rule per `{peer, proto}` pair in each direction), well inside
    `headscale`'s memory cap (`0e7c4e39`).
- **Gateway-only door invariant:**
  - Tested explicitly with a regression test: a policy with `src: ["*"], dst: ["*:*"]`
    must **not** emit a filter allowing a member node to reach a `site_runtime`
    (port 7471) or `vmrunner` port, while the org's gateway retains its
    `platform_default` edge to that port.
- **Optimistic concurrency:**
  - `If-Match` prevents two org owners (or a CLI script and browser tab) from
    silently overwriting each other's policy edits.

---

## 6. Phased Delivery Plan

1. **PR 1 — `headscale` (`registry-v2`): `World` v2 reader**
   - Support `RendererVersion1` and `RendererVersion2` (`port_ranges`, `protos`).
   - Unit tests for range validation, protocol mapping, empty `port_ranges`
     fail-closed, cache round-trip, and `visibleAddresses` / `visibleThrough`
     unchanged.
2. **PR 2 — `control/`: Policy ledger + HuJSON parser, validator, compiler, and `tests`**
   - Migration for `network_policies` and `network_policy_events`.
   - `Policy.HuJSON`, `Policy.Validator`, `Policy.Compiler`, `Policy.Tester`,
     `Policies` context, ledger rebuild test, and comprehensive pure unit tests
     (including IPv6 bracket parsing, CIDR boundary checks, port-range
     splitting around `site_runtime`/`vmrunner` ports, and inline `tests`).
3. **PR 3 — `control/`: Renderer v2, `RenderWorker`, reconciler, inspection & `/api/v1` API**
   - Bump `Render` to v2 (`port_ranges`, `protos`), integrate `Policy.Compiler`
     into `filters_for/1`.
   - Update `RenderWorker` (load org policies + org-wide grants/claims when a
     policy exists; fan-out enqueues on grant/claim mutations in policy orgs).
   - Update `Renders.stale_node_ids/1`, `Inspection` (`network/1`, `check/4`,
     `timeline/2`), `ResourceChanges`, and `/api/v1/networks/:id/policy`
     endpoints + optional `handle` on `Subject`.
4. **PR 4 — `accounts/`: Web UI & `/cli/v1` policy endpoints**
   - Sync canonical email as `Subject.handle` on `PUT /people/:id`.
   - Owner-gated `/orgs/:slug/policy` web editor and `/cli/v1/orgs/:slug/policy`
     endpoints with `If-Match` and structured validation error display.
5. **PR 5 — `client/`: `6net policy` CLI verbs + E2E test**
   - `6net policy get/validate/set/edit`.
   - End-to-end test: two orgs, one shared device, policy written with inline
     `tests`, verifying allowed port/range passes, denied port is refused, and
     org B sees nothing of org A's policy.
6. **PR 6 (Phase 2) — Org-scoped `tag:*`, `tagOwners`, and Tailscale v2 `grants`**
   - `node_grants.tags` + `NodeGrantEvent` `"tags_set"`, `tagOwners` validation,
     and optional `grants` / `CapGrant` passthrough in `World`.

---

## 7. Decided

1. **User handles in `control/` (Section 4):** Add an optional, tenant-scoped
   unique `handle` on `Subject` (`UNIQUE (tenant_id, lower(handle)) WHERE
   removed_at IS NULL`, cleared on `DELETE /people/:id`), which `accounts/`
   sets to the canonical email so HuJSON comments, formatting, `ETag`s, and
   error line numbers stay intact end-to-end.
2. **Interaction with `OwnerReach` (`same_owner`) when a policy is set (Section 1):**
   Keep `OwnerReach` active (strictly additive on top of `reach_grants` so
   `6net share` and Gentility owner reach keep working identically).
3. **Policy read visibility in `accounts/` (Section 4):** Any org member may
   read (`GET`) the org's policy; only owners may write (`PUT`/`DELETE`) it.
4. **Protocol support in `Inspection.check/4` (Section 3):** Keep
   `GET /api/v1/networks/:id/check?src=&dst=&port=` backwards-compatible by
   defaulting `proto` to `tcp` when omitted.
