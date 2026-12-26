# Changelog

All notable changes to ActiveMemory are documented here. Versions follow
[Semantic Versioning](https://semver.org); while the package is pre-1.0 a minor
bump may carry a behavior change, and those are called out below.

## 0.10.1

A misspelled or misplaced option now fails the build, as the `Table` docs already said.
An app that has one stops compiling after this update; see the second fix below.

### Added

- **A Livebook tour**, `guides/tour.livemd`: redeem a one-time token exactly once,
  query reference data by any field, and check a permission, in a notebook you can run
  from the README. A test runs its cells against the current code.

### Fixed

- **The README's "Example ETS Store" created a Mnesia table.** It passed `type: :ets`
  to the `Store`, which ignored it. The type belongs on the `Table`, and the example
  now puts it there.
- **An unknown option on `use ActiveMemory.Table`, `Store` or `ActiveRepo` raises
  `ArgumentError` at compile time.** It was silently ignored, so a table with `tll:`
  instead of `ttl:` never expired its records, though the docs said a typo fails the
  build. The same goes for `attributes` and for an `ActiveRepo`'s per-table options.
  If an app stops compiling, the option the error names was doing nothing: correct it
  or remove it. The error says where a misplaced option belongs.

## 0.10.0

### Added

- **`ActiveMemory.StorageError`**, raised when ETS or Mnesia fails in a function
  that returns a plain value. Its message names the table and the reason's shape;
  its `:reason` field holds the backend's term.
- **A `LICENSE` file**, the MIT text the package has always declared, now included
  in the Hex package.
- **The `t:ActiveMemory.storage_error/0` and `t:ActiveMemory.read_error/0` types**, and
  an Errors section in the `ActiveMemory` docs listing every reason.
- **`ActiveMemory.Sandbox`, per-test table isolation.** Start it in
  `test/test_helper.exs` with `ActiveMemory.Sandbox.start()` and call
  `ActiveMemory.Sandbox.checkout(MyApp.Store)` in a test's setup: the test gets
  its own empty copy of the table, one no other test can see, and every call it
  makes through the normal `Store` and `ActiveRepo` API goes to it, so tests that share an application's
  store can run `async: true`. ETS checkouts are new tables deleted when the
  test exits, and always `:public` so tasks the test starts can write to them;
  Mnesia checkouts are real Mnesia tables from a pool, returned to it only once
  the test and every process sharing it have exited, so a process that
  outlives its test never reaches another test's checkout. Processes started with
  `Task` use the test's checkout through `$callers`; others need `allow/2`. A
  Mnesia pool table that can't be created or cleared is dropped from the pool,
  deleted, logged, and reported with the
  `[:active_memory, :sandbox, :pool_table_dropped]` telemetry event (`:reason`
  is `:create_failed` or `:clear_failed`). The sandbox deletes only Mnesia
  tables it created on the same node, which it tags with a user property naming
  that node, never an application table, whatever its name, or another node's
  pool table. It is built and tested for a single test node. A process with no
  checkout raises
  `ActiveMemory.Sandbox.NoCheckoutError` unless the sandbox was started with
  `on_missing_checkout: :shared`. Projects that never call `start/1` see no
  change.

### Changed

- **Breaking: one documented set of error reasons.** Functions that return
  `{:error, reason}` now return `:not_found`, `:invalid_query`, `:wrong_table`,
  `{:storage_error, term}`, or an invalid `Ecto.Changeset` from `write`, and their
  `@spec`s say which. `:bad_schema` is now `:wrong_table`; `:query_schema_mismatch`
  and `:bad_select_query` are now `:invalid_query`; a Mnesia error term, or ETS
  failing on a table that is gone, is now `{:storage_error, term}`. The README's
  Upgrading from 0.9 section, under Installation, lists what to search for.
- **Breaking: an `ActiveRepo` given a table, or a struct of a table, it does not
  hold raises `ArgumentError`** instead of returning `{:error, :unknown_table}`. Its
  bang functions raised `FunctionClauseError`; they raise `ArgumentError` too.
- **Breaking: functions that return a plain value raise when they cannot.** `all/1`,
  `count/1` and `exists?/2` raise `ActiveMemory.StorageError` when ETS or Mnesia
  fails, and `exists?/2` raises `ArgumentError` for a query naming a field the table
  lacks, where it returned `false`.
- **Internal modules are no longer in the published docs:** ActiveMemory.Operations,
  ActiveMemory.Adapters.Ets, ActiveMemory.Adapters.Mnesia,
  ActiveMemory.Adapters.Mnesia.Migration, ActiveMemory.TableHeir,
  ActiveMemory.Application and ActiveMemory.Candidates. Code that calls them
  still works, but they are not part of the API and may change in any release.
  How `mix active_memory.candidates` counts reads and writes is now documented on
  the task. A store's generated `create_table/0` is hidden too.
- **A bang read raises a clear error for anything but `:not_found`.** `get!`,
  `get_by!`, `one!` and `reload!` raised `CaseClauseError` or `FunctionClauseError`
  for a query naming a field the table lacks, a struct of another table, or a
  storage failure. They now raise `ArgumentError` for the first two and
  `ActiveMemory.StorageError` for a storage failure.
- **`Store`, `ActiveRepo` and the table heir log an unexpected message** at
  `:debug` instead of dropping it silently. The log line shows the message's tag
  (`{:token, _}`), never its contents.

### Security

- **Error messages and log lines no longer show record or query values.**
  `ActiveMemory.NotFoundError` and `ActiveMemory.MultipleResultsError` put the
  query's values in their message, so a failed `get_by!(%{token: token})` wrote the
  token to the crash log. Their messages now name the query's fields
  (`fields [:token]`). The exception's `:query` field still holds the query as
  given, so code that logs or serializes the exception struct handles it as it
  would the query. `ActiveMemory.StorageError`, and the `ArgumentError`s raised by
  the bang reads and by an `ActiveRepo`, show only a struct's module and an error's
  tag. The sandbox server's unexpected-message log shows only the message's tag.

### Fixed

- **A Mnesia `one`, `get`, `get_by` or `select` whose transaction aborts** (for
  example, the table does not exist) returns `{:error, {:storage_error, reason}}`
  instead of raising `WithClauseError`, and Mnesia `all/1` on a table that does not
  exist raises `ActiveMemory.StorageError` instead of exiting the caller.
- **The TTL sweep raises `ActiveMemory.StorageError`** when it cannot read its table
  or delete an expired record, instead of raising `Protocol.UndefinedError` or
  ignoring the failed delete.
- **The `ActiveMemory.Table` docs no longer say a Mnesia index speeds up reads.**
  ActiveMemory's reads do not use indexes yet.

## 0.9.0

### Changed

- **Table options are checked at compile time.** An unknown option, an invalid
  value, or an option ActiveMemory sets itself (ETS `named_table`, `keypos` and
  `heir`; Mnesia `attributes` and `record_name`) now raises `ArgumentError` when
  the table module compiles. Before, it was dropped, or replaced by the default:
  `type: :protected` silently made a `:set`, and `disc_copies: node()` left a
  Mnesia table RAM-only. A table that compiled before may now fail to; the
  message names the option to fix.
- **A failing `before_init` method stops the store.** A method that returns
  `{:error, reason}` now ends startup, the methods after it are skipped, and
  `start_link` returns `{:error, {:before_init, method, reason}}`. Any other
  return value still counts as success. On a table recovered after a crash the
  failure is logged as a warning instead and the store starts with its data, so
  a transient failure cannot keep a supervisor from restarting it. A warm-up
  that should never block startup can log its own failure and return `:ok`;
  the `ActiveMemory.Store` docs show the pattern.
- **An `initial_state` must return `{:ok, state}`.** Any other value now makes
  `start_link` return `{:error, {:invalid_initial_state, value}}`. Before,
  `:ignore` left the store unstarted with no error, and other values crashed
  with `bad_return_value`.

### Added

- Mnesia tables accept `local_content`, `storage_properties` and
  `user_properties`, applied when the table is created.

### Fixed

- The ETS example in the `ActiveMemory.Table` docs used `type: :protected`; it
  is `access: :protected`.

## 0.8.3

### Security

Published as [GHSA-f8h6-g9wm-6xw6](https://github.com/SullysMustyRuby/active_memory/security/advisories/GHSA-f8h6-g9wm-6xw6)
(moderate). All versions before 0.8.3 are affected and have been retired on Hex.

- Query values are always matched as values. In an attributes query, `:_`, an
  atom such as `:"$1"`, or a map was read as match syntax, so
  `one(%{token: :_})` could return, and `withdraw/1` could delete, a record the
  caller never named. In a `match/1` query an atom such as `:"$2"` was read as
  another field. A value taken from user input now matches only an equal term,
  and key and index lookups are unchanged.
- ETS `withdraw/1` deletes only the record it returns. A record holding a map
  or `:_` could take other records with it.

### Changed

- A map value in an attributes query now matches only an equal map, not any map
  that contains its keys.

### Fixed

- `match/1` accepts a tuple bound to a variable, such as a `{year, month, day}`
  date. It raised before.

## 0.8.2

### Fixed

- `use ActiveMemory.Store` and `use ActiveMemory.ActiveRepo` no longer swallow
  the using module's own `handle_info` clauses. The injected unknown-message
  catch-all is now added via `@before_compile` — after user-defined clauses —
  instead of at the `use` site above them, where it made every custom clause
  unreachable: timer ticks and monitor messages sent to a store were silently
  discarded, and Elixir 1.19's type checker flags the dead clauses as
  redundant. Library-owned messages (`:sweep`, `:"ETS-TRANSFER"`) keep
  priority; unknown messages still no-op.

## 0.8.1

### Added

- `mix active_memory.candidates` — reads table statistics through the
  application's own Ecto repo (PostgreSQL via `pg_stat_user_tables`,
  MySQL/MariaDB via `performance_schema`) and reports each table's read/write
  ratio, row count and size, flagging the high-read, low-write tables that are
  candidates for an ActiveMemory table. Thresholds are tunable with
  `--min-ratio`, `--max-rows` and `--min-reads`, and `--timeout` covers schemas
  whose statistics views are slow to answer.

  The task does **not** start your application: only its configuration is
  loaded, and the one repo you name is started with a two connection pool, so
  it is safe to point at a production database with read-only credentials. It
  runs only read-only queries against statistics views, never application
  tables. Known infrastructure tables (job queues, migration bookkeeping) are
  reported as such rather than as candidates, and tables with too little
  recorded traffic are not judged at all.

  Validated against PostgreSQL and against a production Aurora MySQL database.

### Changed

- ActiveMemory now requires Elixir 1.15 or later, matching the versions CI
  tests against. Earlier Elixirs may continue to work but are no longer
  resolved for or verified.

## 0.8.0

Ecto compatibility. A `Table` can now be typed or defined as an Ecto schema, and
the read API covers what `Ecto.Repo` offers.

### Added

- `field/3` in an `attributes` block takes an optional Ecto type —
  `field :name, :string` — defaulting to `:any`. Types are not enforced on write;
  they power `Ecto.Changeset` casting and validation. Available as
  `__attributes__(:types)`.
- A `Table` can skip `attributes` entirely and define an Ecto `embedded_schema`.
  All table metadata is derived from the schema, so the module is a real Ecto
  schema and every changeset function works on it.
- Autogenerated schema fields are honored on write: an `:id`/`:binary_id` primary
  key, a custom key such as `@primary_key {:uuid, Ecto.UUID, autogenerate: true}`,
  and `timestamps()`.
- `write/1` accepts an `Ecto.Changeset` as well as a struct, like
  `c:Ecto.Repo.insert/2`. An invalid changeset returns `{:error, changeset}` with its
  `action` set to `:insert`, which is what a Phoenix form needs to render errors.
- `get/1`, `get!/1`, `get_by/1`, `get_by!/1`, `one!/1`, `reload/1` and `reload!/1`.
  The bang variants raise `ActiveMemory.NotFoundError`.
- `count/1`, which asks the table for its size rather than copying records out, so
  it is O(1). On a `ttl` table it takes `sweep: true` to exclude expired but
  unswept records.
- `exists?/2`.
- `:order_by`, `:limit` and `:offset` on `all/1` and `select/2`. Sorting happens
  after reading, and uses a value's own `compare/2` when it has one, so `Decimal`
  and the calendar types order correctly rather than by Erlang term order.
- `ActiveMemory.NotFoundError` and `ActiveMemory.MultipleResultsError`.
- `__attributes__(:primary_key)`, the table's first field — what ETS and Mnesia
  key a record on.

### Changed

- **`one/1` now raises `ActiveMemory.MultipleResultsError`** when a query matches
  more than one record, instead of returning `{:error, :more_than_one_result}`.
  This matches `c:Ecto.Repo.one/2`. `withdraw/1` raises there too, since deleting an
  arbitrary one of several matches would be wrong. Callers matching on
  `{:error, :more_than_one_result}` need updating.
- An Ecto schema table that declares a primary key somewhere other than its first
  field, or a composite primary key, raises when the table is created. An in memory
  table keys a record on its first field, so neither can be honored, and the
  previous behavior would have read the wrong field.

### Fixed

- An Ecto schema table with an autogenerating primary key of a custom type
  (`@primary_key {:uuid, Ecto.UUID, autogenerate: true}`) generated no key, so
  every record was written under a `nil` key and collapsed onto one entry.
- Reconciling a recovered Mnesia table's options could crash the store's startup:
  an option change Mnesia refused raised out of `init/1`, and a table naming more
  than one copy type (`ram_copies` plus `disc_copies`, for instance) crashed the
  reconciliation even when the configuration was valid. A refused change is now
  logged as a warning and skipped, so the store starts and the table keeps its
  current setting. A copy configuration that is wrong in the code itself — the same
  node under two copy types — raises `ArgumentError`, since it would fail on every
  boot.
- Compile warnings from the test dependency `local_cluster` (deprecated `:slave`
  usage, charlist syntax) are gone with the upgrade to 2.1.

### Documentation

- A "Deleting a record" section explaining that `delete/1` matches a record in
  full, that a stale struct therefore removes nothing while still returning `:ok`,
  and that `withdraw/1` is the query based alternative.
- A `ttl` on an Ecto schema table needs an explicit `field :expires_at, :integer`;
  the `attributes` DSL still adds it for you.
- `Store` and `ActiveRepo` documentation now describes the same behavior for the
  operations they share.
- A "Testing" section covering which test modules can run `async: true` — a module
  owning its own table and store runs concurrently today — and which need
  `async: false`, namely modules sharing the application's store, since a table's
  module name is its physical table name.
- The `majority` option, Mnesia's quorum writes, is documented as the mitigation for
  partition behavior rather than one line in a list of options.

## 0.7.4

### Fixed

- `use ActiveMemory.Store` and `use ActiveMemory.ActiveRepo` read the table's `ttl`
  while the caller's module compiled, making every table a compile time dependency
  of its store. Tooling that compiles a store's file without the table module
  loaded — a language server, for one — raised `UndefinedFunctionError` on code
  that compiles and runs correctly. The lookup happens at runtime now.

## 0.7.3

### Fixed

- Removed an unreachable `ttl` clause that newer Elixir type checkers flagged in
  any project defining a store on a table without a `ttl`.
- Removed unreachable clauses in the ETS adapter's `select/2`.

## 0.7.2

### Changed

- `delete_all/0` returns `:ok` on success. The ETS adapter had returned the raw
  `true` from `:ets.delete_all_objects/1` and the Mnesia adapter `{:atomic, :ok}`,
  neither matching the documented `:ok | {:error, any()}` spec, so
  `:ok = Store.delete_all()` raised a `MatchError`.

## 0.7.1 and earlier

See the [commit history](https://github.com/SullysMustyRuby/active_memory/commits/main)
for releases before this changelog was kept. Notable additions were record expiry
(`ttl`), `ActiveMemory.ActiveRepo` for managing several tables from one process,
a table heir process so an ETS table survives its store crashing, and making
`withdraw/1` a single atomic operation.
