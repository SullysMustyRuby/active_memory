# Design: test sandbox

Status: built on this branch. Roadmap step 10 (v0.10).

## Problem

A table's module name is also its physical ETS or Mnesia table name. Every test
that writes through the application's store shares one table, so those test
modules must run `async: false` and clean up after each other. The README
already says this is "the one case ActiveMemory cannot isolate for you yet".

## Goal

A test process checks out its own empty copy of a table, which no other test can see. Every call it makes
through the normal API (`MyApp.Tokens.Store.write/1`, `ActiveRepo.one/2`, and so
on) goes to that copy. Tests that share the application's store can then run
`async: true`, with no changes to application code.

## Public API

```elixir
# test/test_helper.exs
ActiveMemory.Sandbox.start()
ExUnit.start()

# in a test or setup block
setup do
  ActiveMemory.Sandbox.checkout(MyApp.Tokens.Store)
end
```

- `start(opts \\ [])`: turns the sandbox on for this VM and starts its server
  under `ActiveMemory.Supervisor`. Called once, from `test_helper.exs`. No
  application config: nothing outside the test helper has to know the sandbox
  exists, and production never starts it. Options:
  - `on_missing_checkout: :raise` (default) or `:shared`. See below.
- `checkout(target)`: `target` is a `Store`, an `ActiveRepo` (all
  its tables) or a `Table`. Gives the calling process its own empty copy of
  each: a new ETS table it owns, or a Mnesia table lent from the pool. Returns
  `:ok`.
- `shared(target)`: marks the target's tables as shared for the calling
  process, so it uses the real table instead of a checkout.
- `allow(target, allowed_pid)`: lets another process use the calling
  process's checkout, for processes that don't inherit the test's `$callers`.
  The caller must be the owner, so there is never a second pid to transpose.
- No `checkin` call. An ETS checkout ends when the owning process exits; a
  Mnesia checkout ends when the owner and every process sharing it have exited.

Processes started from the test with `Task`, and LiveView test processes,
carry the test pid in `$callers` and find the checkout without `allow/2`.

By default, once the sandbox is started, a process with no checkout for a
table raises `ActiveMemory.Sandbox.NoCheckoutError`, naming the table and
pointing at `checkout/1`. A test that forgot to check out then fails loudly
instead of quietly sharing state with other async tests. A test module that
really wants the shared table, for example one that exercises the running
`Store` process, calls `ActiveMemory.Sandbox.shared(target)` in its setup and
runs `async: false`.

`start(on_missing_checkout: :shared)` makes the shared table the fallback
instead, for a suite adopting the sandbox gradually: existing tests keep
working untouched while new tests check out. The cost is that a forgotten
checkout goes unnoticed, so the docs recommend switching back to `:raise` once
every test that writes through a store checks out.

Projects that never call `start/1` see no change at all.

Name: `ActiveMemory.Sandbox`, matching `Ecto.Adapters.SQL.Sandbox`, which every
Phoenix developer already knows. The README currently promises
`ActiveMemory.Test`; this design renames it.

## How it works

### Resolving the physical table

The table module keeps three jobs: it holds the schema (`__attributes__`), it
builds the struct, and it names the record. A fourth job, naming the physical
table, moves behind one function:

```elixir
ActiveMemory.Sandbox.resolve(table) :: :ets.tid() | atom()
```

Lookup order:

1. the calling process's dictionary: its own checkout, a Mnesia table it
   reached earlier, or a `shared/1` mark (the table module itself)
2. the registry, which holds checkouts and allowances alike, for the caller and
   then each pid in `$callers`, nearest first. A Mnesia table reached through
   another process makes the caller a holder first (`Server.hold/1`). A pid with
   no row whose own dictionary marks the table shared, such as a `Store`, gives
   the table module itself
3. otherwise, with `on_missing_checkout: :raise`, raise `NoCheckoutError`;
   with `:shared`, the table module itself

When the sandbox isn't started, `resolve/1` skips all of this and returns the
table module.

The adapters call `resolve/1` at the start of every data operation: 18 places,
all in `Adapters.Ets` and `Adapters.Mnesia`. Table creation, the heir and
migration keep using the real table, and schema lookups and struct building
keep using the module, unchanged.

### Cost when off

`start/1` sets a `:persistent_term` flag. `resolve/1` reads that flag first and,
when it isn't set, returns the table module straight away. That is one
`:persistent_term.get/2` per operation, a constant-time read with no copying,
small next to the ETS or Mnesia call it precedes. The benchmark in the test
plan checks this.

I considered `Application.compile_env/3`, which would make `resolve/1` the
identity function at compile time. ElixirStandards reserves `compile_env` for
values that must be fixed at compile time, and this isn't one: the runtime flag
costs almost nothing and keeps the sandbox out of application config entirely.

### ETS

A checkout is an unnamed table from `:ets.new/2`, owned by the test process,
with the same options as the shared table except access, which is always
`:public`. The test process owns the checkout, so under `:protected` or
`:private` the tasks it starts could not write to it, where on the real table
the owner is the `Store`. All `:ets` functions accept a table
id, so no atoms are created. The table is deleted when the test process exits.
No heir: a checkout should die with its test.

### Mnesia

Mnesia needs atom table names, and creating a table runs a schema transaction,
which is slow. So Mnesia checkouts come from a pool:

- Names look like `:"Elixir.MyApp.Person.ActiveMemorySandbox.5891_3"`: the
  table, a number unique to this server run, and a count.
- Each is created with the Mnesia user property
  `{:active_memory_sandbox, node()}`, naming the node that created it. The
  server deletes a table only if it carries that property with its own node.
  An application table is never deleted, whatever it is called, and a name
  collision, including with another node's pool table, fails the checkout
  instead. The node matters because table definitions live in the schema every
  node shares: without it, a node starting its sandbox would delete pool tables
  another node is lending.
- Each is created once with `record_name: MyApp.Person`, so records still start
  with the table module and every existing match pattern works unchanged.
- On checkout a table is taken from the pool and cleared.
- A lent table has one owner and a set of holders: the owner, every process
  given `allow/2`, and every task that has reached it through `$callers`. A
  task becomes a holder through the server, which checks that the table is
  still lent to the same owner, so a late lookup can't be handed a table that
  has since gone to another test.
- The table goes back to the pool only when its last holder exits. A process
  that outlives its test keeps the orphaned table, isolated from every other
  test, instead of reaching a table that has been lent again.
- A table is never reused across server lifetimes: when the server starts, it
  deletes every pool table this node created, left by an earlier server or an earlier VM,
  so a pool table's configuration always comes from the code that made it.
  Nor is a name: the run number changes, so a name a test cached before a
  restart names a deleted table, never one lent after it.
- The pool grows to the largest number of concurrent tests and no further
  within a server run, so the atom count is bounded by that times the number of
  server starts.
- Tables are `ram_copies` on the local node only, whatever the shared table
  uses.

### TTL

Reads already filter expired records, so a checkout honours `ttl` exactly. The
periodic sweep only runs on shared tables: a checkout is too short-lived to need
it, and the owning `Store` process doesn't know about checkouts.

### Who owns what

| State | Owner | Ends when | Cleaned up by |
|---|---|---|---|
| The on/off flag | `Sandbox.start/1` (`:persistent_term`) | The VM stops | Nothing needed |
| An ETS checkout | The test process | The test process exits | ETS, automatically |
| A process's checkout map | That process's dictionary | The process exits | The runtime |
| Allowances | `ActiveMemory.Sandbox.Server` (a public ETS table, read and written only through `Server.lookup/2`, `Server.register/1` and `Server.hold/1`) | ETS: the owner exits. Mnesia: the allowed process exits | The server, on that process's `:DOWN` |
| The Mnesia pool | `ActiveMemory.Sandbox.Server` | The VM stops | The server clears a table and returns it to the pool when its last holder's `:DOWN` arrives, and deletes every pool table this node created when it starts |

`ActiveMemory.Sandbox.Server` is one `GenServer`, started by `start/1` as a
child of `ActiveMemory.Supervisor`, so it is supervised and torn down with the
application. It monitors checkout owners rather than linking to them, because
it only needs to observe their exit. Its callbacks are map updates: a Mnesia
checkout asks it only to reserve a pool table name, then creates and clears the
table in the checking-out process. The one exception is clearing an owner's
returned tables on its `:DOWN`, a short transaction per table, and deleting
one that can't be cleared. A pool table that can't be created or cleared is
dropped from the pool and deleted, logged with its name, and counted with the `[:active_memory, :sandbox, :pool_table_dropped]`
telemetry event. Its `:reason` is a fixed set, `:create_failed` or
`:clear_failed`, so it is safe to tag a metric with; Mnesia's own error term
travels separately as `:error`.

The server does not crash on an unexpected message (it logs its tag at `:debug`)
or on a pool table it cannot clear (it logs a warning and drops that table from
the pool). If it does crash and restart, its registry table goes with it, and
the new server deletes every pool table this node created at start. Running tests then fail
loudly: an ETS `ArgumentError` from the missing registry for a lookup, or
`{:error, _}` from Mnesia for a table that no longer exists. None of them can
reach another test's table, because the new server's names carry a new run
number, so it never hands out a name that an earlier one lent.

### Tasks a store spawns

A `Store` or `ActiveRepo` process marks itself as using the real tables in its
own process dictionary when it starts, usually before the sandbox exists. Tasks
it spawns, such as the seeding tasks, carry it in `$callers`. So when the
registry has nothing for a caller, `resolve/1` also looks in that caller's
dictionary for the mark. That lookup only runs when nothing else matched.

### Naming the Mnesia table explicitly

A pool table shares its record name with the real table, so every Mnesia call
must name the physical table. The adapter's `match_object` helper used the
one-argument form, which takes the table from the record name; it now uses
`:mnesia.match_object/3`, which behaves the same on the real table.

### What stays shared

`Store.state/0`, `reload_seeds/0` and the sweep act on the shared table. The
sandbox doesn't start a `Store` process per test. The docs need to say this.

## Breaking changes

None to the public API. The adapter behaviour is internal (`@moduledoc false`).
Code that calls `:ets` directly on a table module name still reaches the shared
table. So the sandbox can ship before the API audit or with it.

## Decision lists

Answered against SystemArchitectureStandards and ElixirStandards `decisions.md`.

**Before you add a dependency.** `:telemetry` becomes a direct dependency, for
the dropped-pool-table event. It was already in every project's lock through
Ecto, which requires it, so nothing new is downloaded; the range matches
Ecto's (`~> 0.4 or ~> 1.0`). The new modules are inside ActiveMemory and only
test code calls them.

**Before you start a process.** `ActiveMemory.Sandbox.Server` holds the
allowances and the Mnesia pool, which several test processes share and which
must outlive any one of them, so it needs a process. It is supervised by
`ActiveMemory.Supervisor`, started only by `start/1`, and exits with the
application. Its callbacks are short: a map update, an ETS insert or a
monitor, plus one `clear_table` for each table returned to the pool and, once
at start, deleting stale pool tables. Arrivals are bounded by the number of
concurrent tests. Nothing correctness-critical lives in `terminate/2`. Tests
start it through `Sandbox.start/1` and stop it with `Sandbox.stop/0`, and wait
on messages with `assert_receive`. To wait for the server to handle a process's
exit, a test calls `Server.await_exit_handled/1`, which the server answers once
its `:DOWN` handling for that process has run, with a one-second deadline. No
test sleeps.

**Before you add configuration.** No application config. The sandbox and its
one option are set by calling `start/1` from the test helper, read once into
the `:persistent_term` flag.

**Before you change behavior that already exists.** Every `:ets` and `:mnesia`
call in the adapters, plus the few in `Operations`, `TableHeir` and `Store`,
now passes through `resolve/1`. With the sandbox off, `resolve/1` returns the
table module, so each of those calls receives the same argument as today. The
pull request enumerates every changed call site. `TableHeir` and the TTL sweep
only ever act on shared tables.

**Failure defaults.** A missing checkout raises by default, because the
alternative is a silent wrong answer: a test reading another test's records. A
wrong `NoCheckoutError` is visible and has one fix. `on_missing_checkout:
:shared` is an explicit opt-in for gradual adoption, chosen in the test helper
where a reader sees it.

**Before you change a library's public API.** Additive: a new module, no
changed callbacks, returns or defaults. The README's promised name changes from
`ActiveMemory.Test` to `ActiveMemory.Sandbox`; that name never shipped.

**Cost.** Atoms: one per Mnesia table per concurrent test, created once and
reused, so at most `async test concurrency × Mnesia tables`. Per-operation cost
with the sandbox off: one `:persistent_term` read.

## Decided

1. Name: `ActiveMemory.Sandbox`. The README's `ActiveMemory.Test` is updated
   with the sandbox.
2. Missing checkout: raise by default; `start(on_missing_checkout: :shared)`
   falls back to the shared table.
3. Mnesia checkouts are real Mnesia tables from the pool, so Mnesia tests run
   with production semantics.
4. `seed: true` is left out of the first version and added if someone asks.

## Test plan

- Two async test modules write the same key to the same store and each sees
  only its own record.
- A `Task` started in a test sees the checkout through `$callers`.
- A process given `allow/2` sees the checkout; one not given it sees the shared
  table.
- The checkout is empty to start, and gone after the owning process exits
  (ETS), or back in the pool and cleared (Mnesia).
- `ttl` and `withdraw/1` behave the same in a checkout as on the shared table.
- A process with no checkout raises `NoCheckoutError` once the sandbox is
  started; after `shared/1` it reaches the shared table; with
  `on_missing_checkout: :shared` it reaches the shared table without raising.
- Without `start/1`, `resolve/1` returns the table module.
- A Benchee run of `one/1` with the sandbox off, against `main`, shows no
  measurable difference.
- Each new test fails against a one-predicate mutant of the code it covers, per
  the verification pass.
- The existing suite passes unchanged.
