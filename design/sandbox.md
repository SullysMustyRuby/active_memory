# Design: test sandbox

Status: draft for review. Roadmap step 10 (v0.10).

## Problem

A table's module name is also its physical ETS or Mnesia table name. Every test
that writes through the application's store shares one table, so those test
modules must run `async: false` and clean up after each other. The README
already says this is "the one case ActiveMemory cannot isolate for you yet".

## Goal

A test process checks out a private, empty copy of a table. Every call it makes
through the normal API (`MyApp.Tokens.Store.write/1`, `ActiveRepo.one/2`, and so
on) goes to that copy. Tests that share the application's store can then run
`async: true`, with no changes to application code.

## Public API

```elixir
# config/test.exs
config :active_memory, sandbox: true

# test_helper.exs needs nothing extra

# in a test or setup block
setup do
  ActiveMemory.Sandbox.checkout(MyApp.Tokens.Store)
end
```

- `checkout(target, opts \\ [])`: `target` is a `Store`, an `ActiveRepo` (all
  its tables) or a `Table`. Creates a private, empty table for each, owned by
  the calling process. Returns `:ok`. Options:
  - `seed: true` runs the store's seeds into the checkout, for tests that need
    the boot-time data.
- `allow(target, owner_pid, allowed_pid)`: lets another process use the
  owner's checkout, for processes that don't inherit the test's `$callers`.
- No `checkin` call: a checkout ends when the owning process exits.

Processes started from the test with `Task`, and LiveView test processes,
carry the test pid in `$callers` and find the checkout without `allow/3`.

A process with no checkout uses the shared table, as today. Existing
`async: false` tests keep working unchanged.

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

1. the calling process's own checkout (process dictionary)
2. checkouts of the pids in `$callers`, nearest first
3. the allowances registry (a public ETS table owned by the sandbox)
4. otherwise the table module itself, the shared table

The adapters call `resolve/1` before every `:ets` and `:mnesia` call. There are
about 35 such calls today, in `Adapters.Ets`, `Adapters.Mnesia` and a few in
`Operations`, `TableHeir` and `Store`. Schema lookups and struct building keep
using the module, unchanged.

### Zero cost when off

`resolve/1` reads `Application.compile_env(:active_memory, :sandbox, false)`.
When it's false, `resolve/1` compiles to the identity function, so production
pays nothing. Mix compiles dependencies per environment, so setting it in
`config/test.exs` only affects test builds.

### ETS

A checkout is an unnamed table from `:ets.new/2`, owned by the test process,
with the same options as the shared table. All `:ets` functions accept a table
id, so no atoms are created. The table is deleted when the test process exits.
No heir: a checkout should die with its test.

### Mnesia

Mnesia needs atom table names, and creating a table runs a schema transaction,
which is slow. So Mnesia checkouts come from a pool:

- Names look like `:"Elixir.MyApp.Person.Sandbox.3"`.
- Each is created once with `record_name: MyApp.Person`, so records still start
  with the table module and every existing match pattern works unchanged.
- On checkout a table is taken from the pool and cleared. When the owner exits,
  a monitor returns it to the pool.
- The pool grows to the largest number of concurrent tests and no further, so
  the atom count stays bounded.
- Tables are `ram_copies` on the local node only, whatever the shared table
  uses.

### TTL

Reads already filter expired records, so a checkout honours `ttl` exactly. The
periodic sweep only runs on shared tables: a checkout is too short-lived to need
it, and the owning `Store` process doesn't know about checkouts.

### What stays shared

`Store.state/0`, `reload_seeds/0` and the sweep act on the shared table. The
sandbox doesn't start a `Store` process per test. The docs need to say this.

## Breaking changes

None to the public API. The adapter behaviour is internal (`@moduledoc false`).
Code that calls `:ets` directly on a table module name still reaches the shared
table. So the sandbox can ship before the API audit or with it.

## Open questions

1. Name: `ActiveMemory.Sandbox` (proposed) or `ActiveMemory.Test` (in the README
   today)?
2. Fallback: should a process with no checkout use the shared table (proposed,
   keeps existing tests working) or raise, to catch tests that forgot to check
   out? Could be a `mode: :strict` option later.
3. Should Mnesia checkouts use real Mnesia tables (proposed, same semantics as
   production) or private ETS tables (faster, but transactions differ)?
4. Is `seed: true` wanted in the first version?

## Test plan

- Two async test modules write the same key to the same store and each sees
  only its own record.
- A `Task` started in a test sees the checkout through `$callers`.
- A process given `allow/3` sees the checkout; one not given it sees the shared
  table.
- The checkout is empty to start, and gone after the owning process exits
  (ETS), or back in the pool and cleared (Mnesia).
- `ttl` and `withdraw/1` behave the same in a checkout as on the shared table.
- With `sandbox: false`, `resolve/1` returns the table module (no lookup).
- The existing suite passes unchanged with the sandbox off and on.
