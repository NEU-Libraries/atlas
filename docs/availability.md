# Availability: the maintenance window, health, and reset

The repository-wide read-only window, the health and liveness routes, and the
destructive bootstrap endpoint that sits beside them.

Source files:

- `app/models/maintenance_mode.rb` — the flag
- `app/controllers/maintenance_controller.rb` — the endpoints
- `app/services/repository_reset.rb` and `lib/tasks/reset.rake` — the reset
- `app/lib/system_health.rb` and `app/controllers/health_controller.rb` — `GET /health`
- `config/database.yml` — the connect and statement timeouts
- `app/lib/statement_timeout.rb` — lifting the statement timeout for one block

The floors that enforce the window live in `ApplicationController#authorize!` —
see [`authentication.md`](authentication.md). The 503 shape is
[`error-contract.md`](error-contract.md).

## Where the flag lives, and why

**In the database, not an environment variable.** A deploy replaces the
containers, so an env var would be reset by the very deploy that set it.

**In Atlas, not Cerberus.** A Cerberus-held flag is bypassed by any direct API
caller, including a personal access token minted by `POST /nuid`.

It is a single row, created on first read so callers never handle a nil.

## `source` is load-bearing, not decoration

Three doors open the same window: the Cerberus admin hub, the `maintenance:`
rake task, and the deploy orchestrator.

**A deploy that finishes must not close a window a human opened by hand.**

| `source` | Which doors | May close |
|---|---|---|
| `operator` | The admin hub, the rake task | Either kind of window — a human is deciding |
| `deploy` | The deploy orchestrator | A `deploy`-opened window only |

`close!` on a `deploy` source against an `operator` window **leaves the window
standing and returns the unchanged row**, so the caller sees the real state
rather than a false "closed".

An unnamed door defaults to `operator`: that is a human at the hub or the
console. The deploy orchestrator names itself, and is the only door whose close
is restricted.

### Re-opening takes ownership

`open!` on an already-open window re-stamps it with the new source and message,
**so a deploy that starts inside an operator window takes ownership of it.** The
alternative would let the deploy's own close be refused by a source it never set.

## The per-request memo

`ApplicationController#authorize!` consults the flag on **every authorized
action**, so an uncached read would add a query per action.

`MaintenanceMode::Cache` is an `ActiveSupport::CurrentAttributes`, which resets
itself between requests. **So a window opened by another process is seen on the
next request** rather than at process restart.

## The endpoints

### `GET /maintenance`

The window's state, on the authenticated read floor and deliberately so. **If
this were refused during maintenance, Cerberus could never see the flag it is
meant to be honouring.**

### `PUT /maintenance`

Opens or closes the window. `:system` plus admin, matching how the token
endpoints gate an operator action.

**It stays reachable while the window is open.** `read_only_exempt?` returns
true here — without it, an open window would refuse the very request that closes
it. The only other exemption is `DELETE /nuid`: a revoke rotates a credential and
changes no repository content, and a token its owner is revoking must not keep
reading until the window closes.

It also emits its own audit row. `PUT /maintenance` is `:system`-gated, so
without that the ledger would record the system principal flipping the flag and
not who asked. **"Who put the repository into maintenance mode, and when" is
exactly the sort of fact the ledger should hold.** It mirrors
`Users::TokensController#audit_token_event`, which has the same
system-gated-but-human-driven shape.

## Health and liveness

Two routes, because an orchestrator and a monitor ask different questions.

| Route | Question | Touches | Called by |
|---|---|---|---|
| `GET /up` | Has the app booted? | Nothing | The compose and Swarm healthchecks |
| `GET /health` | Can Atlas serve its contract? | Postgres, Solr, storage, Redis | Cerberus's `/health`, and Nagios through it |

**Liveness must not probe a dependency.** An orchestrator restarts a container
that fails its healthcheck. If `/up` probed Solr, a Solr outage would restart
every Atlas replica, which fixes nothing and drops the requests that could still
be served.

`/up` is Rails's own `Rails::HealthController`. It inherits
`ActionController::Base`, so neither `require_auth` nor `check_authorization`
applies to it.

### `GET /health`

It answers each dependency as `ok` or `unavailable`, and the cache can also be
`disabled`. The response schema is in `openapi/public/openapi.yaml`.

| `status` | When | HTTP |
|---|---|---|
| `ok` | Everything answers | 200 |
| `degraded` | Only the cache is down | 200 |
| `degraded` | The index or the storage is down | 503 |
| `unavailable` | The database is down, so no request can even authenticate | 503 |

**It is unauthenticated, and has to be.** Resolving even the guest principal
reads the database, so a probe behind `require_auth` could never report the
database down. It skips `require_auth` and overrides `public_endpoint?`, the
hook that excuses it from `check_authorization`. Because anyone can call it,
the body names no host, version or error text. The detail of each failed check
goes to the log at `error` level, prefixed `health:`.

**The result is memoized for five seconds per process.** A poller cannot turn
it into load on the services it probes. The memo is in process memory, not in
`Rails.cache`, because the cache is one of the things being probed. Its lock
also makes concurrent callers share one probe.

### What each check proves

| Check | Passes when | Bounded by |
|---|---|---|
| `database` | `SELECT 1` answers | The pool's checkout timeout |
| `index` | The core's `admin/ping` answers `OK` | Its own connection: 1s to connect, 2s to read |
| `storage` | See below | No network call |
| `cache` | Redis answers `PING` | The store's 1s connect and 0.2s read timeouts |

The index check builds its own Solr connection because the persister's carries
no timeouts. A hung Solr would otherwise hold the probe past a poller's deadline.

### The storage check, and what it cannot see

Every storage root must be a writable directory. **The first root must also carry
the OCFL marker `0=ocfl_1.1` once anything is deposited.** The first root takes
the repository's first object, and the adapter writes the marker before it.

That second rule is what catches a volume that did not mount. The `Dockerfile`
creates every root's path, so an unmounted volume leaves an empty directory that
exists and is writable. Without the marker rule, the check would pass while
writes landed in the container layer and vanished on restart.

**A later root is checked for the directory alone.** It can legitimately be
empty and unmarked, so the probe cannot tell "new" from "not mounted". A read
that names it still answers `503 backend_unavailable`, through the
`StorageUnavailable` guard in the adapter (see
[`error-contract.md`](error-contract.md)).

If the database is down, the probe cannot ask whether anything is deposited. It
then treats the repository as empty rather than failing storage on the
database's behalf.

## `GET /reset` and `rake reset:clean`

The test and dev bootstrap escape hatch, and the most destructive write Atlas
has. It deletes the handles Atlas minted, wipes every table, empties Solr,
purges the OCFL storage roots, clears the response cache, and re-seeds the
fixture users and fixture Persons.

**Both doors run one service, `RepositoryReset`.** The route calls it from a
request; the rake task calls it in-process, so a reset needs no running Puma.
`rake reset:data` runs `reset:clean` and then adds a sample Community,
Collection and Work.

**A reset must never be written a second way.** A wipe that clears Postgres
and Solr but skips the storage rewinds the minter and leaves every object in
place, so the reseed's reminted NOIDs stack onto other resources' objects. One
service is what keeps every door doing every step.

### It skips the normal auth path, and staging checks the system token

`skip_before_action :require_auth` plus `skip_authorization_check`. Two gates
run inside the action instead:

1. **`RESETTABLE_ENVS`.** Production never resets.
2. **The system token, in staging only.** The caller sends
   `Authorization: Bearer <system_token>`. Staging holds shared data and the
   handles it minted, so a reset there must come from the operator.
   Development and test stay open.

The normal auth path would break a bootstrap chicken-and-egg: the action wipes
and re-seeds the fixture users, so **the very first call against a fresh
container has nobody to authenticate as.** So the staging check compares the
token with the credential directly. It needs no `User: NUID` header and no
`users` row. An unset `system_token` leaves staging closed.

**Every refusal is a 404,** whether the environment is closed, the token is
missing or the token is wrong. A caller without the credential learns nothing
about the route.

`rake reset:clean` has no token check. It runs in-process, so
whoever can run it already has the container.

`skip_authorization_check` is what stops the `check_authorization` hook from
tripping on an action that never calls `authorize!`.

### It still refuses during maintenance

Because the route skips `authorize!` entirely, the maintenance floor never sees
it, and a rake task never meets the floor at all. So `RepositoryReset#call`
checks the window itself, before anything is deleted, for every caller. The env
guard is a separate concern.

### Why the storage purge is not optional

**The DB wipe resets the NOID minter, so the next seed re-mints the same NOID
sequence** — and without a purge those reminted ids resolve to the *same* on-disk
OCFL objects as prior runs.

OCFL state is cumulative. So each run's `descMetadata.xml` and binaries would
stack onto the prior run's object, **polluting a resource's MODS history with
other resources' content across runs.** Emptying the storage root makes every
reseeded object start at v1 with only its own content.

### Why the minted handles are deleted

The handle server is a separate service with its own data store, so the wipe
never reaches it. **Without a delete, every handle the last run minted
survives, and the rewound minter hands its NOID to a new Work.** The old record
then resolves to the wrong Work, a check that "nothing was minted" fails
although nothing was, and the next mint silently re-points the record.

`delete_minted_handles!` runs first, because it reads the Work rows that the
wipe deletes. It follows these rules:

| Rule | Why |
|---|---|
| Delete only a handle equal to `<HANDLE_PREFIX>/<noid>` whose `handle_source` is not `supplied` | A supplied handle is a v1 identity ([`handles.md`](handles.md#a-work-can-bring-its-own-handle)). The prefix-and-NOID match also protects one whose source is wrong |
| Skip the step when `HandleClient#configured?` is false | Nothing was minted, and a test run is never configured |
| Log each failed delete and the total, and carry on | A dev handle server that is down must not block a reset |
| Read every Work in one jsonb query | A staging reset can cover many Works |

The step cannot see a record whose Work an earlier reset already wiped. Clear
those once by recreating the handle server's data volume. Do that on dev only,
unless staging's handle server is known to hold nothing but staging's own
minted handles.

### Why the response cache is cleared

The reminted NOIDs collide with the response cache too. `ResponseCache` keys are
`<namespace>/<scope>/<noid>/<audience>` and carry no version, so an entry cannot
tell that its NOID now names a different resource. **Without a clear, a reused
NOID serves the prior run's body — its metadata and its `resources.permissions`
ACL — until the TTL expires.** Atlas's own authorization is unaffected, because
it runs against the live resource before the cache is read.

The normal write path evicts through `CacheEvictingPersister`, but the reset
deletes rows directly and never reaches it. So the action calls
`ResponseCache.clear!`, which deletes only the keys under `ResponseCache::NAMESPACE`.
`Rails.cache.clear` would also work, but it empties the whole `atlas` Redis
namespace rather than the entries this class owns.

The clear is a no-op wherever `ResponseCache.enabled?` is false, which covers test
and a development checkout without `tmp/caching-dev.txt`. Staging always runs
Redis, so staging is where a missing clear shows.

`purge_storage!` removes each root's **children** rather than the root itself,
because the root is a container mount point and the adapter's path has to stay
valid for the re-seed.

An absent root just means nothing to purge — the OCFL adapter creates it lazily
on first write, so test's ephemeral `tmp/files` may not exist on a freshly booted
container. It is created so the guard's directory check passes and the re-seed
has a valid empty store, and that is a no-op when the root already exists.

### Two guards that repeat themselves on purpose

**`delete_all_rows!` re-checks the environment** independently of its caller,
mirroring `purge_storage!`. It empties every table Atlas has, so it must never be
reachable outside a resettable env even if a future caller forgets to check.

**`guard_storage_root!` runs per root**, because one misconfigured entry in the
pool must not be reached through a sibling. It refuses a missing,
non-directory, or dangerously shallow root. The real roots —
`/home/atlas/storage` and `<app>/tmp/files` — are absolute and several segments
deep, **so a root with fewer than two path segments signals a misconfiguration
that must not be `rm_rf`'d against.**

### It lifts the statement timeout for its own wipe

Each `DELETE` in the wipe empties a whole table, which on a staging-sized
repository can outlast the 30-second statement timeout (see
[below](#database-timeouts)), so `delete_all_rows!` runs the wipe inside
`StatementTimeout.lifted`.

### Why not `database_cleaner`

Reset is reachable in **staging**, and that gem sits in the `:development, :test`
bundle group. `Bundler.require` loads only the running environment's groups,
**leaving the constant undefined in staging.**

The wipe uses `DELETE` rather than `TRUNCATE`, with referential integrity
disabled, so it is order-independent across the tables' foreign keys.

## The fixture users

`seed_fixture_users!` creates one user per tier the specs and dev need, plus the
non-human fixtures: `:system`, `:anonymous` and the `:fixity_checker` the
rolling checker authenticates as ([`fixity.md`](fixity.md)). Without the last,
every sweep after a reset would answer 400 until someone recreated it. One
human fixture is worth calling out: `User, Standard` (NUID `000000005`) is the plain Northeastern
depositor tier — no Grouper groups, and not an owner of the seed tree. **It
isolates the standard-versus-staff boundary**, for controls that appear only to a
non-editor and non-owner of a Work.

### The fixture Persons

`seed_fixture_people!` gives the staff fixture (`000000002`, Jane Doe) and the
admin fixture (`000000004`) a Person each. **A Person is what carries a personal
root**, and a client shows a depositor a workspace to create collections in only
when that root exists. `PersonCreator` mints the root, and with it the singleton
People Community.

- **The Persons live here, beside their users, so the two cannot drift.** A
  client seed that layers content on top must look these Persons up, not create
  them: Atlas answers a second Person for the same NUID with a 409.
- **The seed spends NOIDs.** The minter restarts at the wipe, so every NOID a
  later seed mints comes after the Persons, their roots and the People
  Community.
- **`000000005` gets no Person, on purpose.** It stays the control for a
  depositor with no workspace.
- **The rswag example for `GET /reset` wipes after itself.** The Persons reach
  Solr and OCFL, which the fixture transaction does not roll back.

## Database timeouts

`config/database.yml` sets two limits for every environment:

| Setting | Value | What it bounds |
|---|---|---|
| `connect_timeout` | 5 seconds | Opening a connection to Postgres |
| `statement_timeout` | 30 seconds | Any one SQL statement |

**Without them, a wedged database holds a request until the client gives up.**
A connect attempt to an unresponsive server waits on the operating system rather
than on the pool's `checkout_timeout`, and a statement can run for as long as the
caller stays connected. With them, the request fails fast, and the database
probe in `GET /health` fails within five seconds instead of hanging.

The values match Cerberus's. Thirty seconds bounds one statement, not one task:
a reindex or a fixity sweep runs many short statements, so the limit does not
reach it. The heaviest single statements on the request path are the storage
footprint's recursive query (see [`binaries.md`](binaries.md)) and the batched
containment lookups (see [`read-performance.md`](read-performance.md)).

**A statement that legitimately runs longer lifts the limit for itself:** the
reset's wipe, above, and a migration that changes an index concurrently, which
waits for every open transaction on the table. Application code does this with
`StatementTimeout.lifted { ... }`. It sets the timeout to zero for the block,
then puts the configured value back, because the connection returns to the pool
and the next request on it must still be bounded. It restores the value it read
rather than issuing `RESET`, which would restore the server's default of no
limit. A migration carries its own copy of the same steps, because a migration
must not depend on application code that can later change. Lift the limit for
one block rather than raising it for everyone.
