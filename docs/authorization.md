# Authorization

How Atlas decides whether a principal may read or write a resource, once
`require_auth` has established who they are. Authentication — which credential
proved the identity — is [`authentication.md`](authentication.md).

Source files:

- `app/models/ability.rb` — the cancancan matrix every action consults
- `app/models/concerns/permissions.rb` — the ACL envelope on a Valkyrie resource
- `app/models/compilation/acl.rb` — the ActiveRecord mirror of that envelope
- `app/services/permissions_write_guard.rb` — vets an incoming ACL edit
- `app/models/concerns/tier_visibility.rb` — per-asset download visibility

## Atlas is the boundary; Cerberus is the experience

Both apps have an `Ability`. Cerberus's decides whether a button renders. Atlas's
decides whether the request succeeds, and it is the system of record.

Divergence between them is recoverable rather than a privilege escalation. If
Atlas denies what Cerberus allowed, the user sees an actionable element that 403s
when clicked. If Cerberus denies what Atlas allows, a direct API caller still
reaches Atlas, and Atlas's answer is the effective one. So a rule that must hold
belongs here, and a rule that only tidies a screen belongs there.

`ApplicationController`'s `check_authorization` hook raises
`CanCan::AuthorizationNotPerformed` when an action forgets to call `authorize!`.
A new write action therefore cannot silently skip the gate.

## Class checks and instance checks

The distinction decides whether a rule can run at all, so it is a correctness
matter rather than a style one.

| Check | When | Examples |
|---|---|---|
| Class — `authorize! :create, Work` | The decision does not depend on resource state | `:create`, admin-only `:destroy`, verbs on models with no per-row ACL (`User`, `AuditEvent`) |
| Instance — `authorize! :update, @work` | The decision reads the resource's own ACL | `:read`, `:update`, `:tombstone`, `:create_child` |

**A block-form rule cannot evaluate against a class.** cancancan lets
`authorize! :read, Work` through, because there is no instance for the block to
inspect. On `:read` that is the difference between a gate and no gate at all, so
a controller resolves the record first and authorizes the instance:

```ruby
authorize! :read, work || Work
```

The `|| Work` fallback keeps an unresolvable id on the 404 path instead of
tripping the `check_authorization` hook. A list endpoint cannot do this per row,
so it either filters the rows or is restricted to `:index_all`, which only
`:admin` holds. `spec/models/ability_spec.rb` fails if the `:read` rule ever
loses its condition.

## Creating takes two checks

A create is authorized twice, because it asks two different questions:

1. `:create` on the **class** — may this principal author this type at all? This
   is a role question. `:system` may author containers but never a `Work`.
2. `:create_child` on the resolved **parent** — may they write into this
   container? This is an ACL question.

The child has no state to inspect yet, but the container it lands in does.
Writing into a container you do not control is the same class of structural
mutation as `:reparent`. `ParentScopedCreate` is the controller half.

A parentless Community sits at the top of the tree and has no container to
consult, so the class check is the whole gate there.

## Verbs that travel with `:update`

`UPDATE_ALIASES` aliases the machine-set derived-metadata verbs to `:update`:
`update_thumbnails`, `update_image_derivatives`, `update_derivative_permissions`,
`update_iiif_service`, `update_full_text`, `complete`, `mark_incomplete` and
`clear_incomplete`. They all mutate resource state, and a caller who can
`:update` can do all of them, which keeps the group-ACL rules to one `:update`
declaration per class.

`mark_incomplete` and `clear_incomplete` sit here rather than on the operator
tier because the same Cerberus job that deposits a Work is the one that reports
its pipeline gave up, and that job already holds `:update`.

**Five verbs are deliberately not aliased**, and non-admin humans get none of
them through edit rights:

| Verb | Why it is not an edit-rights verb |
|---|---|
| `:reparent` | Structural mutation of the content graph |
| `:link_member` | Same, with one narrow `:system` exception below |
| `:restore` | Reversing a tombstone is an operator action, though `:tombstone` does ride edit rights |
| `:associate` | The claim renders on **both** Works, including a target the asserter may hold no rights over |
| `:supply_handle` | A handle is an identity claim the outside world cites, and Atlas does not check it with the handle server |
| `:supply_legacy_pid` | A v1 pid binds an old public URL to the new object. Admin only, through `manage :all`: the migration runs as an admin, and no human deposit has one ([`legacy-pids.md`](legacy-pids.md)) |

`:associate` is the subtlest. Edit rights on the asserting Work would otherwise
let anyone hang an inbound link off a well-known Work whose owner never asked for
it.

## The role tiers

`apply_role_abilities` switches on `User#role`.

### `:system`

A backend-to-backend credential held only by Cerberus, never a human. Tightly
enumerated, and everything outside the list is denied — it cannot author Works,
mutate any resource, or tombstone, restore or destroy anything.

It holds `:provision`, `:mint_token` and `:choose_account` on `User` for the SSO
path, `:read_directory`, `:maintain` on `:maintenance`, `:reindex` on
`Resource`, and `:release` on `:embargo`. Reindex is a side-effect-free Solr
re-projection: no Postgres write, no lifecycle transition, no audit row. Release
writes audit rows and re-indexes each released Work, but never changes a
resource — see [`write-safety.md`](write-safety.md).

`:system` also holds `%i[create update update_profile]` on `Person`, because name
authority and affiliations are curatorial. The one self-service carve-out is a
person's own profile, described in [`people.md`](people.md#a-person-may-edit-their-own-profile).

### `:fixity_checker`

The rolling fixity checker, a third non-human fixture. Its ability is not
`Ability` at all: `ApplicationController#current_ability` gives it
`FixityCheckerAbility`, which holds `:read_due` and `:record` on
`:fixity_check` and nothing else, and `Ability` returns empty for it. A rule
added to `Ability` later therefore cannot reach the checker. See
[`fixity.md`](fixity.md).

**`:system` is the one principal that reads past the per-resource gate.** The
work it does on a depositor's behalf — showcase publishing, provisioning,
operational reindexes — needs to read resources it shares no group with, and it
renders the result of its own writes. Linking a Work into a featured showcase
answers with the membership list, which it could not see under the gate. The
grant is declared inside the role branch rather than in the base rule so that it
comes last and wins. Cerberus is the layer that decides what a *person* may see,
and this token never reaches one.

**The container carve-out is a pair.** `can :create, [Community, Collection]`
says which types `:system` may author; `can :create_child, [Community,
Collection]` says which containers it may write into, unconditionally, because
the seed task bootstraps a tree it has no ACL foothold in. The pair is what keeps
Works out of reach: a Work create still fails the class-level `:create, Work`
check even though its parent Collection passes `:create_child`.

**Showcase publishing** is scoped on both sides, so a Cerberus bug cannot become
worse than "linked the wrong Work into a showcase":

```ruby
can :link_member, Collection, &:featured
can :link_member, Work do |work|
  @on_behalf_of.present? && work.depositor == @on_behalf_of
end
```

`:system` still cannot mutate Collection metadata, tombstone, or touch a
non-featured Collection, and can only link a Work owned by the asserted
`on_behalf_of` target rather than an arbitrary or private one.

### `:guest`

`GET /user` only — a guest may look up the principal it is already acting as. It
gets no resource-modifying ability.

**Not `:read_directory`.** The user directory answers name-and-NUID for any
fragment, and NEU IT Security treats NUID disclosure as an enumeration risk, so
it takes a real credential.

### `:standard`, `:loader`, `:privileged`

All three authenticate as standard humans at Atlas's wire, and Atlas's endpoints
do not distinguish them. Their role-derived differences — the batch-ingest
surface, the proxy-upload control — live in Cerberus's `Ability`. Split the case
out only when an Atlas-side rule actually keys on one of them.

They hold `:read`, `:read_directory` and `:choose_account` on `User`, `:preview`
on `Resource`, and `:create` on `Work`, `Community`, `Collection` and
`Compilation`. `:choose_account` sets a person's preferred account, and
`UsersController` narrows it to the caller's own NUID. It is a write verb so
that a read-only token and the maintenance window refuse it, as they refuse
every other write. Any signed-in
human may curate their own Sets; guests may not.

**A `FileSet` or `Blob` write needs an edit grant on the Work.** A leaf's own ACL
is a copy taken at creation and never refreshed, so `:update` on a leaf is a
block rule that asks `leaf.read_authority`, the same walk the read gate makes
(see [`read_authority`](#reading-a-resource-read_authority)). It covers
`PATCH /files/:id`, `POST /files/:id/rollback`, `PATCH /file_sets/:id` and
`PATCH /file_sets/:id/iiif_service`, and each of them authorizes the instance.
A create has no leaf yet, so `POST /files` and `POST /file_sets` authorize
`:update` on the Work named by `work_id`. A role gate at Work creation is not
enough: anyone who may author a Work would otherwise hold `:update` on every
Blob in the repository.

The devolved-admin tier gets no leaf write from this, matching the Work-level
`:update` it also lacks. It may tombstone any FileSet, so an unsafe file it
tombstones is repaired by an admin, or by a delegate who also holds the Work's
edit grant. `:destroy` is absent on both leaves — admin only.

### `:admin`

`can :manage, :all`. Minimal membership by design. It bypasses both role
enumeration and group ACLs.

Some verbs exist only to be held through this wildcard. `:index_all` is one.
`:search` on `Person` is another: `GET /people?q=` matches on NUID and account
email, so it is an enumeration tool, and only `:admin` may hold it. Both are
reads, so both are on `READ_ONLY_TOKEN_ACTIONS` (see
[`authentication.md`](authentication.md)).

## The group ACL axis

`apply_group_abilities` grants `%i[update tombstone]` on `Work`, `Collection` and
`Community` to anyone with an edit grant, and `:create_child` on `Collection` and
`Community` on the same test.

`:create_child`'s subject is always the **container**, never the child. A Work is
never a container of Works or Collections, so only those two types can be the
subject.

An edit grant is `edit_grants?`: a group ACL match **or** ownership.

```ruby
group_acl_grants?(resource, user) ||
  (resource.depositor.present? && resource.depositor == user.nuid)
```

**Ownership has to count separately, because it is not in the ACL.** A personal
root and everything beneath it carries `edit: [repository:staff]` with the owner
recorded only as `depositor`. A non-staff owner would otherwise be locked out of
their own workspace. So a depositor may edit, tombstone and deposit into their own
resource independent of Grouper membership. `:restore` is deliberately not one of
those verbs.

`group_acl_grants?` is the ACL half alone: the caller's NUID in `edit_users`, or
any of the caller's groups intersecting `edit_groups`. Its shape mirrors the
Cerberus-side check, and both layers consult the same envelope.

## Reading a resource: `read_authority`

A resource is readable when its own access controls say so — public, a read-group
match, or any edit grant, since edit implies read.

**Leaves do not answer for themselves.** `FileSet`, `Blob` and `Delegate`
delegate to `read_authority`, which walks up to the Work or container above them.
Every creator copies the parent's ACL down at creation, but nothing rewrites that
copy afterwards, and Cerberus's narrowing cascade walks Works and containers
only. A leaf privatised after its FileSets existed still carries
`read: ['public']` on them. Reading a leaf's own copy would serve the bytes of a
Work that has since been closed, which is the failure this gate exists to stop.

**Leaves sit at varying depth, so the walk has no depth limit.** A Blob sits two
levels below its Work (Blob › FileSet › Work). A page's Service File Delegate
sits three: `PATCH /file_sets/:id/iiif_service` nests it in a derivative FileSet
under the page, so the chain is Delegate › derivative FileSet › page FileSet ›
Work. The walk stops at the first Work or container. Its hop cap exists only to
end a corrupt parent chain that loops, and such a chain answers nil.

**A nil authority denies.** That covers an unresolvable resource and an
unattached leaf with nobody to answer for it, and deny is the safe answer for
both.

**Embargo is not consulted here.** An embargo withholds a Work's file bytes, not
its record: metadata stays public under embargo, and neither Cerberus's discovery
layer nor `WorkDigestQuery` gates on it. The bytes have their own gate, below.

## Withholding file bytes: embargo and tier

No caller below the bypass gets a Work's file bytes by any route while the Work
is embargoed, or while the file's tier is reserved to an audience the caller is
not in. The two byte routes, `GET /files/:id/content` and
`GET /files/:id/versions/:version_id/content`, call `WithheldBytesGate` after the
read check and the tombstone gate, and answer **403** before anything streams.

- **Embargo.** An active `embargo_release_date` on the Work refuses every caller
  except an `:admin` and a member of `northeastern:drs:repository:staff`. That
  pair is Cerberus's `User#can_bypass_embargo?`. The depositor and an editor get
  no bypass of their own. Change both apps together, or they disagree on who sees
  embargoed bytes.
- **Tier.** The caller must be in `Work#derivative_gate_for(blob)`: the audience
  holds `public`, or one of the caller's groups. An edit grant on the Work
  admits its holder too, because edit implies read here as it does at the read
  gate: an edit user, an edit group or the depositor, and so staff, who hold the
  staff edit group on every Work. A reader outside the reserved group is still
  refused, which is what a reservation is for. The gate asks
  `can?(:update, work)`, and for a Work that rule grants nothing wider than an
  edit grant. Cerberus's download gate must admit the same callers, or the two
  apps disagree on who may download a reserved file.
- **A revision is gated as the file it is.** A Blob's `mime_type` is its head
  revision's, so the revision route passes the served revision's own type to
  the gate. A TIFF replaced by a PDF keeps the `original` tier's audience for
  its earlier revision, though the PDF head is open.
- **A reserved text file withholds the full text.** The Work's
  `full_text_tesimv` answers searches and Cerberus's snippet under the Work's
  own read gate, and the stored text does not record which file it came from.
  So `FullTextIndexer` leaves it out while any file in a text-bearing tier is
  reserved narrower than the Work, as it does under an embargo. The image, audio
  and video tiers carry no text and do not count.

`:system` gets no carve-out: nothing fetches bytes as `:system`. The fixity
checker reads bytes from disk, not through these routes. Descriptive-metadata
Blobs (`Blob#metadata?`) are exempt, because the same XML is public through
`/mods`.

### What else an embargo withholds

The byte bypass is an `:admin` and a member of the staff group
(`WithheldBytesGate#embargo_withholds?`). The URLs below admit one more caller.

- **The gated image URLs.** Every image has two IIIF copies: an `open-` copy
  capped at 500 pixels, which serves the thumbnail and preview, and a `gated-`
  full-resolution copy, from which the small, medium, large and service-file
  Delegates are cut. Cantaloupe serves a `gated-` identifier only with a token
  Cerberus signs. For an embargoed Work, Cerberus's download routes sign only for
  staff and admins. Its multipage manifest signs whatever service-file URI Atlas
  returns, so withholding the URI is what keeps a signed URL from the other
  callers: `/works/:id/assets`, `/works/:id/file_sets` and `/delegates/:id`
  answer `uri: null` for those roles.
  The thumbnail and preview stay, so an embargoed Work still shows its cover.

  Anyone with an edit grant on the Work still receives these URLs: an edit user,
  an edit group or the depositor (`WithheldBytesGate#uri_withheld?`). Cerberus
  builds a depositor's chosen sizes from the service-file URL after the deposit
  form saves, and a student who embargoes a thesis is not staff. The grant
  admits the URL only. The byte gate above still refuses the depositor and the
  editors, so the two rules are separate predicates and must stay separate.

  Every asset element names its model in `kind`, `Blob` or `Delegate`. A client
  must match on `kind`, because a withheld Delegate has no `uri` to tell it from
  a Blob.

  The asset listings are cached, so the cache audience carries the URL
  condition (`asset_audience`, `ResponseCache::AUDIENCES`). An editor, staff and
  the admins all receive the URLs, so they share the unwithheld bucket.
- **The full text.** `FullTextIndexer` leaves `full_text_tesimv` out of the Work's
  Solr document while the embargo holds. A search could otherwise report which
  words an embargoed file contains, one query at a time, and Cerberus builds its
  "Full Text Match" snippet from the same field in the same core. The text
  returns when the release sweep re-projects the Work (see
  [`write-safety.md`](write-safety.md#embargo-release-rows)). The bypass does not
  apply here: an index holds one document for every caller, so nobody can
  full-text search an embargoed Work.

atlas_rb's `Blob.content` passes only 2xx chunks to its block and returns the
status, so a refusal does not reach a Cerberus visitor as the file. Cerberus still
refuses first, in its own download, media and zip paths; this gate is the one a
direct API caller meets.

## Compilations carry their own visibility

A `Compilation` is an ActiveRecord row, not a `Resource`, so it does not ride the
resource gate. `compilation_readable?` answers public, owned, a read-group match,
or any edit grant.

`:read` is granted to `:guest` too, because `public?` is what anonymous traffic
rides on. On the write side there is deliberately **no staff default**: owner plus
explicit grants, with `:admin` covering the rest through the wildcard.

## What a guest is not told

**No guest is told who deposited or may edit a resource, which Grouper groups
it names, or where its bytes sit in storage, by any route.** The read gate
decides whether a guest sees a resource at all; this decides how much of it.
`GuestRedaction` (`app/lib/guest_redaction.rb`) applies one rule in every view
that renders these fields:

| What | For a guest | Where |
|---|---|---|
| `depositor`, `proxy_uploader` | null | Work, Collection, Community, a Set's `depositor`, `/resources/{id}/permissions` |
| `edit_users` | empty | `/resources/{id}/permissions`, a Set |
| `read`, `edit`, a Set's `read_groups` and `edit_groups` | only `public` | `/resources/{id}/permissions`, a Set |
| A Work's `derivative_permissions` | each tier keeps only `public` | Work |
| A Blob's `file_identifiers` | empty | `/files/{id}` |

A group list keeps `public` rather than going empty, because a guest can hold
no other group and an anonymous read check needs nothing more. Cerberus's
`Ability` admits an anonymous visitor through `public` alone, so every answer it
computes from these responses for a guest is unchanged. The asset listings
already withheld the `permission` group list from guests on the same reasoning.

A guest never sees a non-null `tombstoned_by`: a tombstoned record answers a
guest with the stub, which carries no NUID. A Person's `nuid` is not redacted; it
is the key the people routes and the directory are addressed by.

The read and Set matrices hold this on every route: no guest response may carry
a fixture account's NUID or any group but `public` (`MatrixTree::GUEST_UNTOLD`).
`spec/requests/guest_redaction_spec.rb` covers the storage paths and the cache.

## The devolved-admin tier

`apply_admin_delegate_abilities` keys on `User#admin_delegate?`, which requires
the `:privileged` role **and** `Permissions::ADMIN_GROUP` jointly — neither alone
is sufficient. `:admin` already passes everything below through the wildcard, so
this method only covers the narrower delegate case.

Each grant is a named carve-out beneath the wildcard, not a promotion:

- **`:reparent` on `Work`, `Collection` and `Community`.** All three, because this
  matrix never distinguished resource types for `:reparent`, so the grant covers
  everything `Reparentable` exposes rather than whatever subset a caller's screen
  happens to show. Unconditional and system-wide, not scoped to the delegate's own
  `edit_groups`.
- **`:restore` on the same three.** Beside `:reparent` for the same reason.
- **`:tombstone` and `:restore` on `FileSet`.** Delegates remove a caption or other
  attached file reversibly, and put it back. Standard users get neither, because
  Atlas cannot cheaply trace a FileSet to the Work whose edit rights would apply.
- **`:read_tombstoned` on every resource type.**
  `GET /works/:id/tombstoned_assets`, the listing that names a tombstoned FileSet
  so it can be restored, and everything else a tombstone withholds from other
  callers: the bytes, the file lists, the metadata and the full record (see
  [`resource-graph.md`](resource-graph.md#a-tombstone-withholds-the-resource-below-the-operator-tiers)).
  It goes to the tiers that can act on what it shows; edit rights on the Work do
  not reach it, because they do not reach `:restore` either.
- **`:read_health` on `Work`.** `GET /works/:id/health_check`, the
  green/yellow/red grade ([`work-health.md`](work-health.md)). Same reasoning:
  the findings describe damage that only these tiers can repair, so edit rights
  on the Work do not reach it.
- **`:associate` on `Work`.** See the alias table above.
- **`:supply_handle` on `Work`.** `POST /works` with a `handle`, the migration's
  way to keep a v1 Work's existing handle ([`handles.md`](handles.md#a-work-can-bring-its-own-handle)).
  The caller also needs the usual `:create_child` on the parent Collection.
- **`:create` on `AuditEvent`.** Unblocks Cerberus's impersonation session-start
  write; view-as and acting-as both call it before establishing a session.
  Unscoped rather than conditioned on `mode`, because `POST /audit_events` has
  exactly one caller system-wide, and Cerberus's own admin-only acting-as gate is
  what prevents a delegate reaching acting-as.
- **`:read_versions` on `Blob`, `Work`, `Collection` and `Community`.** The
  per-object version lists: File versions for a `Blob`, MODS versions for the
  three Modsable types. A narrower verb than `:read_history`, because a version
  list shows who edited the MODS, not every change. A delegate can already
  edit MODS and fetch any single MODS version on the read gate, so the list adds
  only who made each edit.
- **`:read_history` on `Work`, `Collection` and `Community`.**
  `GET /resources/:id/history`, the audit history Cerberus shows on those types'
  edit pages. A verb of its own rather than `:read, AuditEvent`, which is
  class-wide: that grant would open every audit read Atlas has or adds later.
  The endpoint also checks `:read` on the resource, because the rows carry the
  before/after access lists. A resource that no longer resolves has no class to
  grant on, so only an admin reads its history.
- **`:read_index` on every indexed type.** `GET /resources/:id/solr` and
  `GET /resources/:id/search_explanation`, the two Solr debugging endpoints, and
  `GET /resources/:id/children`, which inspects a tombstoned container. A
  verb of its own rather than `:read_versions`, which means "who edited what":
  sharing one verb would tie two unrelated grants together. All three endpoints
  also check `:read` on the object, so the grant opens no object the delegate
  could not already read. See [`solr-indexing.md`](solr-indexing.md#reading-a-document-back-get-resourcesidsolr).

### The tier depends on two different Grouper groups

**This matters when debugging a 403 on an admin surface, because the group that
opens the door is not the group that delivers the data.**

| What | Comes from | Checked by |
|---|---|---|
| The operator verbs above | `repository:admin`, with the `:privileged` role | `User#admin_delegate?`, in Atlas and in Cerberus |
| Read and edit access to resources | `repository:staff` | The resource's own `edit_groups`, through `edit_grants?` |

`admin_delegate?` requires **only** the admin group. It says nothing about
`STAFF_EDIT_GROUP`, and neither does Cerberus's identical definition.

So a person in `repository:admin` but **not** `repository:staff` satisfies every
gate that guards an admin screen and can still read nothing. Cerberus's
`require_admin_or_delegate` lets them in; the first `atlas_rb` call on the page
raises `ForbiddenError`. The symptom looks like a broken button and is actually a
group-membership gap.

**The Grouper configuration has to keep `repository:admin` a subset of
`repository:staff`.** Atlas cannot see that and does not enforce it. If that
assumption ever needs to stop being an assumption, the change is to require both
groups in `admin_delegate?` — in both repositories together, since it narrows who
reaches an admin surface.

### Why the tier reads every Work

`permissions=` prepends `STAFF_EDIT_GROUP` whenever the incoming list omits it,
and `delete_edit_group` refuses to remove it. `WorkCreator`, `CollectionCreator`,
`FileSetCreator`, `BlobCreator` and `DelegateCreator` all assign
`parent.permissions` through that setter, so the prepend lands even when the
parent's own list is empty.

The consequence is easy to miss: **every Work carries
`edit: [repository:staff]`, and edit implies read**, so a delegate holding the
staff group reads and edits every Work in the repository — including a Work with
no read groups at all. That is deliberate, and it is what makes the admin
surfaces work without a repo-wide read grant.

Three resources sit outside that guarantee, none of them on the Work path:

- A **root Community**. `CommunityCreator` guards the copy with
  `if community.parent.present?`, so a root keeps an empty `edit_groups`. Its
  descendants are unaffected, because the setter prepends on copy regardless.
- A **Person**. `PersonCreator` calls `publicize` rather than `permissions=`, so
  a Person is world-readable and carries no staff edit grant.
- An **orphan Blob**. `BlobCreator` copies permissions only when it has a
  `work_id`, and `read_authority` answers nil for a leaf with no parent, which
  callers read as deny.

## The ACL envelope

`Permissions` defines the ACL on a Valkyrie resource, and
`Preservable` projects its `permissions` hash to disk, which is why the envelope
shape is a preservation concern and not only an access one.

`AUDITED_ACL_KEYS` is `%i[read edit edit_users embargo]` — the before/after
payload of a `permissions` audit event. **Embargo belongs in the diff** because it
is a rights decision a human makes and revises, and nothing else records who
moved it. The provenance slots stay out, being write-once rather than part of a
rights diff.

### Provenance

| Field | Meaning |
|---|---|
| `depositor` | The intellectual owner. May point at the seeded `:anonymous` user for batch loads. |
| `proxy_uploader` | The hands-on-keyboard actor for the most recent ownership-affecting write. Equals `depositor` on self-deposit; differs on a librarian-on-behalf deposit. |

Both are single NUID strings, denormalized so they read as O(1) Solr fields
(`depositor_ssi`, `proxy_uploader_ssi`). The append-only history lives in
`AuditEvent`.

**Both slots are write-once, and the setter enforces that by omission.** The
ACL PATCH passes only ACL keys through `permissions=`: `PermissionsWriteGuard`
drops `depositor` and `proxy_uploader` from the payload, because a depositor
holds edit rights. A missing `:depositor` key must therefore not nil an
existing stamp. Creators copying
`parent.permissions` always include both keys, so they still write through, and
the copy-then-stamp invariant holds.

**Naming a depositor on create is a grant, so it is limited.** Every create
takes an optional `depositor`, and Cerberus sends one on every Work deposit.
The admin and `:system` may name anyone. Every other caller may name only an
owner the deposit could have had anyway (`DepositorParam`):

- their own NUID, which is a self-deposit;
- the parent's depositor, which is the proxy deposit Cerberus offers to admins
  and privileged users, who are standard at Atlas's wire;
- the unowned NUID `000000099`, which grants edit to no one and marks
  containers such as showcase Collections.

Anything else is `403`, raised before the creator runs, so nothing is
written. Without the limit, a caller could attribute a resource to someone
else.

### The staff auto-prepend

`permissions=` prepends `STAFF_EDIT_GROUP` to `edit_groups` when the incoming
list omits it, and `delete_edit_group` refuses to remove it. Repository staff
therefore always hold edit rights on a resource.

### Why `presence` on the embargo getter

`permissions` reads `embargo_release_date.presence&.to_s`. The setter normalizes a
blank date to `''`, but a resource never put through the setter — a root Community
— still holds `nil`. Without `presence`, the audited slice would read that
`nil → ''` step as a change and emit a `permissions` event in which nothing moved.

### Two envelopes, deliberately mirrored

`Compilation::ACL` mirrors the store-agnostic slice of `Permissions` rather than
including it. **Mirror, do not extract:** `Permissions` is welded to Valkyrie
attributes and sits on the preservation-envelope path, and refactoring it for one
ActiveRecord consumer is risk without payoff. Change one, check the other.

It is named `ACL` and not `Compilation::Permissions` because a nested
`Permissions` constant would shadow the top-level concern inside the namespace,
turning every `::Permissions` cross-reference into a constant-lookup trap.

It omits three things on purpose:

- No embargo and no `proxy_uploader` — Compilations carry neither.
- No staff auto-prepend, and no delete guard for it. A *personal* Set should not
  be staff-editable by default.
- `depositor` is write-once at create, stamped by the controller from the
  authenticated NUID, and `permissions=` never touches it.

`AUDITED_KEYS` is local rather than borrowed from `AUDITED_ACL_KEYS`, because that
constant also carries `:embargo`, and slicing a key that is never present is a
claim this mirror cannot honour.

## Editing an ACL: `PermissionsWriteGuard`

The guard vets an incoming envelope before it reaches `permissions=` and returns
what should actually be written. Both rules need context the setter does not
have: the structural parent, and the acting user.

### Rule 1 — containment

A resource may be no more visible than its container. The creators establish the
invariant by copying `parent.permissions`; the guard keeps it true across edits.

This matters because **gated discovery filters on the resource's own read groups
with no ancestry term**. A public Work inside a restricted Collection is
discoverable and downloadable by anyone while its parent 403s.

**The container's audience is its read groups plus its edit groups**
(`ContainmentBound`), because an edit grant reads too: `resource_readable?`
accepts any edit grant. A public container sets no bound. The same bound applies
to all three grants a child can carry:

- **`read`.** Every group must fall inside the bound.
- **`edit`.** Every group the PATCH adds must fall inside the bound.
  `STAFF_EDIT_GROUP` is exempt, because the setter puts it on every resource.
- **`edit_users`.** Every NUID the PATCH adds must already edit the container,
  as an edit user or its depositor, or hold an account whose groups meet the
  bound. The groups are the ones Cerberus last provisioned, so the check is a
  snapshot at grant time: a grant outlives a later change of membership, and
  nothing checks it again. A NUID with no account has no groups to judge, so it
  is refused; the person logs in once, then the grant succeeds.

Without the edit half, an editor who was refused a group as `read` could add the
same group as `edit` and give it the same read access.

A violation is refused with a 422 rather than silently clamped, because the caller
asked for an audience it may not have. A root Community has no parent and is
exempt.

`read` is checked against the payload **as submitted** — the caller's stated
intent — rather than the post-merge-back value, so a pre-existing violation
preserved by rule 2 cannot fail an otherwise legitimate write. **Edit grants are
checked only where the payload adds them.** Cerberus's narrowing cascade clamps
`read` alone, so a narrowed container leaves stale edit grants below it, and its
permissions form resends the whole envelope. A check on the full list would make
every later save of that form a 422.

A restore and a move clamp to the same bound instead of refusing; see
[`resource-graph.md`](resource-graph.md#a-restore-comes-back-no-wider-than-its-parent).

### Rule 2 — grant removal

A group grant may only be removed by a member of that group. `:admin` and the
devolved-admin tier are exempt; a nil actor is **not**, because it has no group
membership to appeal to.

Preserved grants are merged back rather than 403'd, mirroring the
`STAFF_EDIT_GROUP` treatment. The payload is a full-replacement list, so
"omitted because the caller's UI made the row read-only" and "deliberately
removed" are indistinguishable on the wire, and rejecting would break a
well-behaved client that renders those rows without a remove control. Merge-back
is also audit-clean: `Auditable` compares post-setter ACLs, so a preserved grant
writes no spurious row.

`public` is always removable. It is a visibility token rather than a Grouper
group, so nobody is a member of it and rule 2 would make it permanently
unremovable — which would stop a depositor making their own resource private.

A group outside the container's bound is removable by any caller who may edit
the resource. It already breaks rule 1, so protecting it would only keep the
leak open. This is what lets a stale edit grant left by a narrowing be cleared.

`edit_users` is absent from `GROUP_KEYS`: rule 2 is about group membership and
says nothing about individual grants.

Rule 2 applies only to the keys a PATCH carries. A key the payload omits keeps
its stored value, as `Permissions#permissions=` promises, so a PATCH that sends
only `read` leaves `edit_groups` alone, and the reverse. Applying the rule to an
omitted key would replace that slot with only its locked groups: a group editor
changing visibility would strip their own group's edit grant, and a curator
changing edit groups could drop `public` from a resource's read groups.

Adding grants is unconstrained by rule 2, which only bounds the destructive
direction, but still bounded by rule 1.

## Per-asset download visibility: `TierVisibility`

Departments reserve the higher-fidelity renditions — the original above all, and
non-image renditions second — to Grouper groups, while smaller access copies stay
public. Each download rendition has its own permissions.

The policy is a sparse `{ tier => [read groups] }` map, JSON-encoded on
`Work#derivative_permissions`. The tier vocabulary reuses the resource read-group
tokens (`public`, Grouper group names, `[]` for private) so the same groups apply
unchanged.

**Atlas enforces the gate on Blob bytes; it cannot on image Delegates.** The two
byte routes refuse a caller outside the asset's audience (see
[Withholding file bytes](#withholding-file-bytes-embargo-and-tier)). Image
Delegates hold only a IIIF `uri` and Atlas never proxies the pixels, so Cerberus
and the IIIF auth layer enforce those. Atlas's read path
(`GET /works/:id/assets`, `/file_sets`) surfaces `permission` and `gated` per
asset so those layers can act.

`gated` also turns true for every held binary and every gated image tier while the
Work is under an active embargo, whatever the tier's audience. The embargo
withholds exactly those assets, so a client that trusts `gated` never offers a
link that answers 403. `permission` still reports the tier's audience; the
embargo is not an audience.

### The image ladder cascades

`IMAGE_LADDER` is `%i[small medium large service original]`, ordered most-visible
to least, with `original` — the deposited image binary — as the floor.

Visibility must narrow as resolution grows (`original ⊆ service ⊆ large ⊆ medium ⊆
small ⊆ the Work`), so an absent tier inherits the next lower-resolution tier, and
`small` falls back to the Work's own `read_groups`. **This makes a sparse policy
monotonic by construction**: gating only `large` also gates `service` and
`original`, which closes the full-resolution leak.

**The floor was once keyed `master`.** `DerivativePermissionsUpdater` still
accepts `master` on write and stores it as `original`, so a Cerberus deployed a
little before or after Atlas keeps its policy writes accepted. The alias is
meant to last one release, and nothing is ever *read* under the old name.

Thumbnail and preview chrome is deliberately outside `TIER_FOR_ROLE`. It is the
open display pipe, public by construction, and never gated.

### Non-image media gate independently

`INDEPENDENT_MEDIA` is `%i[audio video pdf archive spreadsheet structured_text
presentation text generic]`. There is no meaningful resolution ordering across a
PDF, a spreadsheet and a video, so each is validated only against the Work
(`tier ⊆ resource`) and an absent key inherits the Work directly with no cascade.
A Work with no key for a tier therefore serves that file exactly as the Work does.

`media_tier` classifies a held Blob from its stored MIME type, in this order:

1. A caption (`text/vtt`, `application/x-subrip`) has no tier and rides the
   Work's own read gate. It serves the player, so restricting Documents or Other
   files must not strip a video of its captions.
2. `application/pdf` is `pdf`. A PDF classifies as `text`, so this check must
   come before the classification lookup. A Word file's PDF rendition is its own
   `application/pdf` Blob, so it rides `pdf`, not `text`.
3. An image original is `original`, and audio and video take their media type.
4. Anything else takes the tier named for its classification
   (`MimeHelper.classification_for`, the same rule that sets `FileSet#type`):
   `archive`, `spreadsheet`, `structured_text`, `presentation` or `text`.
   A file with any other classification is `generic`.

The classification is recomputed from the Blob's `mime_type` rather than read
from its FileSet, because `derivative_gate_for` runs once per asset on every
assets read and every index. Metadata FileSets never reach it: they are not
downloadable assets.

### The clamp

`derivative_gate_for` intersects the resolved tier gate with the Work's
**current** `read_groups`, so a later narrowing can never leave a stale tier
resolving broader than its Work.

The audience predicates treat `public` as the universal set. Group-name subset is
conservative-correct: if `inner ⊆ outer` as sets then `audience(inner) ⊆
audience(outer)`, whatever the unknown memberships are.

`derivative_permissions_map` degrades to `{}` on malformed JSON rather than
raising, because it sits on the read path and only the updater ever writes the
column.
