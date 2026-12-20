# JSON Access Control Phase 2: `grants`, Orthogonal Tags, Warnings, and Bilateral Org Links

Status: approved, 2026-12-21.
Builds on [2026-12-21-json-access-control-design.md](2026-12-21-json-access-control-design.md).

## Outcome

Four upgrades that address Tailscale's most painful ACL pitfalls while adding
first-class cross-org links with full MagicDNS ergonomics:

1. **Modern `grants` syntax** (`src`, `dst`, `ip: ["tcp:5432", "udp:53", "icmpv6:*"]`)
   alongside `acls`—no IPv6 colon bracketing Gymnastics, mixed protocols per
   rule, and clear separation of destination selector from port/protocol.
2. **Orthogonal org-scoped tags (`node_grants.tags` + `tagOwners`)**:
   Tagging a device in one org **never** strips its `user` owner (`NodeClaim`)
   and never leaks to other orgs. `autogroup:self` and member-removal revocation
   keep working intact.
3. **High-signal non-fatal validation warnings**:
   `/policy/validate` and `PUT /policy` return a `warnings` list for unmatched
   handles, unmatched `dns_label`s, empty groups, or `exports` targeting an
   org with no accepted link—catching typos without blocking pre-staged rules.
4. **Bilateral Org Links (`org_links` + projected guest `NodeGrant`s + MagicDNS)**:
   A provider org offers a link and declares `exports` (nodes/tags + max `ip`
   ceiling). A consumer org accepts the link and references exported nodes as
   `link:<provider-slug>/<label>` or `link:<provider-slug>/*`. `control/`
   projects scoped guest `NodeGrant`s inside the consumer's `/64` (so RFC 6724
   OS source-address selection and `tsnode.SourceFor` work identically on
   macOS, Linux, iOS, and userspace mode without policy-routing hacks), and
   exposes MagicDNS names (`<label>.<provider-slug>.<consumer-slug>.<base>`
   plus `<label>.<provider-slug>.<base>` for nodes not already directly in the
   provider org).

---

## 1. Policy Syntax Additions (HuJSON)

Allowed top-level keys become: `groups`, `hosts`, `tagOwners`, `acls`,
`grants`, `exports`, `tests`.

```jsonc
{
  "groups": {
    "group:eng": ["ada@example.com"],
    "group:ops": ["ada@example.com"]
  },
  "tagOwners": {
    "tag:db": ["group:ops"],
    "tag:shared-api": ["group:ops"]
  },
  "grants": [
    {
      "src": ["group:eng"],
      "dst": ["tag:db", "link:partner-x7q2k/staging-db"],
      "ip": ["tcp:5432", "icmpv6:*"]
    },
    {
      "src": ["autogroup:member"],
      "dst": ["autogroup:self"],
      "ip": ["*"]
    }
  ],
  "exports": [
    {
      "to": "acme-k7q2x",
      "dst": ["staging-db", "tag:shared-api"],
      "ip": ["tcp:5432", "tcp:443"]
    }
  ],
  "tests": [
    {
      "src": "ada@example.com",
      "proto": "tcp",
      "accept": ["tag:db:5432"]
    }
  ]
}
```

### `grants` rules
- Required keys: `src` (non-empty list of selectors), `dst` (non-empty list of
  **pure selectors**—no `:ports` suffix!), `ip` (non-empty list of
  `[<proto>:]<port|start-end|*>` specs, e.g. `"*"`, `"443"`, `"8000-8100"`,
  `"tcp:5432"`, `"udp:53"`, `"icmpv6:*"`).
- Unlike `acls`, `grants` supports raw IPv6 literals/CIDRs directly in `dst`
  without brackets (`"fd06:6e7:0:1::12"`, `"fd06:6e7:0:1::/120"`).
- `autogroup:self` in `dst` pairs with `src` identically to `acls`.

### `tagOwners` and `tag:<name>` selectors
- Tag names match `^tag:[a-z0-9][a-z0-9._-]{0,62}$`.
- `tagOwners` maps each `tag:<name>` to a list of owners (`group:*`, user
  handles/UUIDs, or `"*"` for any org owner/admin).
- `tag:<name>` is valid in `src`, `dst`, `exports.dst`, and `tests`.
- A `tag:<name>` referenced in `acls`/`grants`/`exports` must be declared in
  `tagOwners` (fail-closed typo protection).
- **Orthogonality invariant:** Assigning `tag:prod` to a node's `NodeGrant`
  never mutates `nodes.user_id` or `node_claims`. A user's tagged device still
  belongs to that user, still matches `autogroup:self`, and is still withdrawn
  when the user leaves the org.

### `exports` rules (Provider ceiling)
- `exports` is a list of `{to: <consumer_slug>, dst: [<selector>, ...], ip: [<ip_spec>, ...]}`.
- `to` names a consumer org slug. Selectors in `dst` resolve strictly within
  the provider org's own non-guest `NodeGrant`s (never transitive: you cannot
  re-export a `link:` guest grant from a third org!).
- `ip` defines the **maximum protocol/port ceiling** that the provider consents
  to expose to that consumer org.

### `link:<provider-slug>/<label>` and `link:<provider-slug>/*` (Consumer side)
- Valid in `dst` of `grants` and `acls` (and `tests`), never in `src` unless
  explicitly permitted—wait: in Phase 2, `link:*` is allowed in `dst` so
  consumer nodes can dial exported provider services (TCP replies return
  statefully; provider nodes get zero unsolicited reach into the consumer org).
- **Intersection invariant:** Every compiled edge targeting a link-guest grant
  is intersected with the provider org's matching `exports` ceiling
  (`provider_export_ranges ∩ consumer_rule_ranges`, per protocol). If the
  provider stops exporting a node or port—or either side revokes the link—the
  effective edge drops immediately.

### Validation Warnings (Non-fatal)
Returned as `"warnings": [%{path, code, message}]` on `POST /policy/validate`
and `PUT /policy`:
- `empty_group`: a `group:*` has no members.
- `unmatched_selector`: a handle or `dns_label` in `groups`, `acls`, `grants`,
  or `exports` does not match any live member or active `NodeGrant` in the org.
- `unlinked_export_target`: an `exports` rule names a `to` slug that does not
  currently have an active `org_links` record with this org.
- `unlinked_consumer_selector`: a `link:<slug>/...` selector names a provider
  slug with no active `org_links` record.

---

## 2. Database & Ledger Changes (`control/`)

1. **`node_grants` + `NodeGrantEvent`:**
   - Add `tags {:array, :string}, default: []` to `node_grants`.
   - Add `link_id` (nullable FK → `org_links.id`, `on_delete: :nilify_all`) to
     `node_grants`.
   - Add `"tags_set"` event kind to `NodeGrantEvent` (payload `%{"tags" => [...]}`).
   - Extend `"granted"` event payload with optional `"link_id"` (carried through
     `NodeGrantReducer`—immutable once set, just like `node_id` and `host_index`).
   - Guest grant invariants:
     - `is_nil(grant.link_id)` distinguishes regular member/machine grants from
       link-guest grants.
     - Link-guest grants do **not** get `platform_default` gateway reach, do
       **not** participate in `OwnerReach`, and never become a node's `home`
       org in `RenderWorker.home_first/2`.
     - Link-guest grants are excluded from `*`, `autogroup:member`, and
       `autogroup:self` in `Policy.Compiler`.

2. **`org_links` table:**
   - `id` (UUIDv7 PK)
   - `provider_org_id` (FK → `networks.id`, not null)
   - `consumer_org_id` (FK → `networks.id`, not null)
   - `status` (`:pending` | `:active` | `:revoked`)
   - `token_hash` (`:string`, SHA-256 of the offer token so a provider can offer
     a link to a consumer org across tenants or within native `accounts/`)
   - `accepted_at`, `revoked_at`, `timestamps(type: :utc_datetime_usec)`
   - Partial unique index on `(provider_org_id, consumer_org_id) WHERE status IN ('pending', 'active')`.
   - Constraint: `provider_org_id <> consumer_org_id`.

3. **Guest Grant Reconciliation (`OrgLinks.sync_link/2`):**
   Whenever:
   - a link is accepted (`:active`),
   - the provider org updates or clears its policy (`exports`),
   - a provider org node is granted, deactivated, tagged, or revoked,
   - a link is revoked (`:revoked`),
   `OrgLinks` reconciles the projected guest `NodeGrant`s in `consumer_org_id`:
   - For each active provider node matched by provider's `exports` targeting
     `consumer.slug`: ensure an active guest `NodeGrant` exists in
     `consumer_org_id` with `link_id: link.id` and
     `dns_label: "<provider_dns_label>.<provider_slug>"` (reusing/reactivating
     the existing slot if previously granted—host indices are never recycled).
   - For any guest `NodeGrant` with `link_id == link.id` no longer exported (or
     when the link is revoked): deactivate that guest grant!
   - Enqueue renders for affected nodes in both `consumer_org_id` and the
     exported provider nodes.

---

## 3. MagicDNS Niceties for Linked Nodes

When node $P$ from `partner` (`dns_label: "staging-db"`) is projected into
`acme` as a guest `NodeGrant` with `dns_label: "staging-db.partner"` and
address `fd06:6e7:0:1::99`:

1. **In `acme`'s search domain (automatic via `World.Names`):**
   - `fqdn` = `staging-db.partner.acme.6node.net.`
   - Because `acme.6node.net` is in every `acme` device's search domain, `acme`
     members can reach it simply as **`staging-db.partner`** or
     **`staging-db.partner.acme.6node.net`**.
2. **Canonical provider FQDN alias (via `World.DNS` `ExtraRecords`):**
   - For any viewer node $V$ in `acme` that has a compiled filter edge to
     `fd06:6e7:0:1::99` **and** does not already hold its own direct active
     grant in `partner`, `Render.world_for/6` adds a `World.DNS` record:
     ```json
     {"name": "staging-db.partner.6node.net", "addr": "fd06:6e7:0:1::99"}
     ```
   - Result: `ssh staging-db.partner.6node.net` resolves straight to the
     consumer-`/64` address (`fd06:6e7:0:1::99`), so RFC 6724 picks $V$'s `acme`
     source IP deterministically! And if $V$ *is* already directly in `partner`,
     no conflicting record is added so $V$ uses its direct `partner` address.

---

## 4. API & CLI Surfaces

### `control/` (`/api/v1`)
- `PUT /api/v1/networks/:network_id/nodes/:node_id/tags` — body `{"tags": ["tag:db"]}` (validates tag format; if the org has a policy, enforces `tagOwners` unless system actor).
- `GET /api/v1/networks/:network_id/links` — lists outgoing (`provider`) and incoming (`consumer`) links.
- `POST /api/v1/networks/:network_id/links` — creates a pending link offer to `consumer_slug` (returns link + one-time `token` if cross-tenant, or activates directly if caller passes `consumer_network_id` they own? Keep bilateral: always `offer` then `accept`!).
- `POST /api/v1/networks/:network_id/links/accept` — consumer accepts an offer using `{"token": "..."}` (or `link_id`).
- `DELETE /api/v1/networks/:network_id/links/:link_id` — either provider or consumer revokes the link immediately.
- `POST /api/v1/networks/:network_id/policy/validate` & `PUT /api/v1/networks/:network_id/policy` — include `"warnings": [...]` in responses.

### `accounts/` & `client/` (`6net` CLI)
- `accounts/` exposes owner-only web UI + `/cli/v1/orgs/:slug/tags` and `/cli/v1/orgs/:slug/links` (offer/accept/list/revoke), plus displays policy `warnings` inline in the web editor.
- `client/` adds:
  - `6net policy validate/set` now prints non-fatal `warnings` cleanly.
  - `6net tag set --org SLUG NODE_ID TAG...` (and `6net tag clear --org SLUG NODE_ID`).
  - `6net link list --org SLUG`, `6net link offer --org SLUG --to TARGET_SLUG`, `6net link accept --org SLUG` (reads token from stdin, never positional arg!), `6net link revoke --org SLUG LINK_ID`.
