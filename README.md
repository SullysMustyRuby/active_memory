<h1 style="color: green">ActiveMemory</h1>

[![CI](https://github.com/SullysMustyRuby/active_memory/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/SullysMustyRuby/active_memory/actions/workflows/ci.yml)
[![Hex version](https://img.shields.io/hexpm/v/active_memory.svg)](https://hex.pm/packages/active_memory)
[![Docs](https://img.shields.io/badge/docs-hexdocs-purple)](https://hexdocs.pm/active_memory)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://github.com/SullysMustyRuby/active_memory/blob/main/LICENSE)

## **The typed, attribute-queryable in-memory store for ETS and Mnesia**

## Overview 

In most applications, a huge share of database load is reads of data that barely changes: **reference data** (countries, currencies, tax tables), **configuration** (feature flags, plans, tenant settings), **authorization** (admin users, roles, permissions), and **catalog data** (products, pricing, shipping classes). Every request re-asks the database questions whose answers changed last Tuesday.

ActiveMemory exists to take that load off the database: load those tables into memory **once at boot**, serve every read *for those tables* from RAM, and write back only when something actually changes. For those datasets the database simply disappears from the hot request path, and the connection pool is freed for queries that earn their round trip.

It's a cache with no cache to manage — no keys to design, no TTLs on data that shouldn't expire, no cold misses, no invalidation dance. The in-memory copy serves the reads, while the database remains the durable source of truth.

The reason plain ETS isn't enough is that this data gets read by **attribute**, not by key:

```elixir
# permission check on every request, without a database round trip
AdminStore.one(%{email: email, active?: true})

# reference data, queried by any combination of fields
ProductStore.select(%{category: "electronics", in_stock?: true})

# one-time token, claimed atomically: exactly one concurrent caller wins
TokenStore.withdraw(%{value: submitted_token})
```

Define a `Table` and you get typed structs queryable by any combination of fields — no ETS match specs to hand-write. And since 0.8.0 a table can literally be an Ecto `embedded_schema` that happens to live entirely in memory: the same Ecto-flavored interface runs on ETS or Mnesia, with built-in [boot-time seeding](#seeding), [record expiry (TTL)](#expiry-ttl), [crash resilience](#resilience), and [atomic take-once reads](#store-api).

ActiveMemory abstracts the ETS and Mnesia specifics behind a common interface called a [`Store`](#store-api), or an [`ActiveRepo`](#multiple-tables-with-an-activerepo) when you need multiple tables.

### What it's for

Three jobs ActiveMemory does well today:

- **One-time tokens and codes.** Password resets, magic links, 2FA codes, invite links. `withdraw/1` finds and deletes a token in one atomic step, so it is redeemed exactly once even under concurrent requests, and a `ttl` expires the tokens nobody redeems. See [One-time tokens and codes](#one-time-tokens-and-codes).
- **Reference data, queried by any field.** Plans, products, countries, tenant settings: loaded once at boot, read on every request, changed on human timescales. Query any combination of fields without writing a match spec. See [Products, plans, and reference data](#products-plans-and-reference-data).
- **Permission and auth checks.** Admins, roles, permission matrices and API keys, checked on every authenticated request without waiting for a database connection. See [Admin users, roles, and permissions](#admin-users-roles-and-permissions).

### When to reach for ActiveMemory

| You need | Reach for |
|---|---|
| To cache computed values by key, with eviction policies and hit/miss stats | A cache: [Cachex](https://github.com/whitfin/cachex), [Nebulex](https://github.com/elixir-nebulex/nebulex) |
| Durable, relational data | A database with [Ecto](https://github.com/elixir-ecto/ecto) |
| Raw ETS speed with access patterns you fully control, no schema layer | [`:ets`](https://www.erlang.org/doc/apps/stdlib/ets.html) directly |
| Shared state for services **outside** your BEAM cluster | [Redis](https://redis.io)/Valkey |
| **Structured records in memory, queried by their attributes** | **ActiveMemory** |

The sweet spot is any small-to-medium dataset that is read constantly but changes rarely — reference data, configuration, authorization, catalog data — plus short-lived records that benefit from TTL and atomic take-once reads, like one-time tokens and 2FA codes. See [Potential Use Cases](#potential-use-cases).

#### Why not Redis?
If the state only exists to serve your application, a Redis round trip costs a network hop, serialization, and an infrastructure dependency — for data that could live in the same memory as the code using it. An ETS read is an in-process memory access; even localhost Redis is orders of magnitude away. Where Redis genuinely earns its place is state shared with things that are not your BEAM cluster, or state that must outlive it. For sharing *within* a cluster, a replicated Mnesia table covers many cases — see [Running on more than one node](#running-on-more-than-one-node-and-surviving-a-partition) for the trade-offs, which are real.

#### Why not `:ets` directly?
You always can — ActiveMemory is ETS/Mnesia underneath, and raw `:ets` is the right call when you control the access patterns and want zero overhead. What the schema layer buys: typed structs instead of tuples, queries on any attribute without hand-written match specs, changeset validation, TTL, a supervised lifecycle, and a table that survives its owner crashing. The cost is the translation layer on each operation; if you are counting microseconds on a hot path, measure both.

#### Why not Mnesia directly (or [memento](https://github.com/sheharyarn/memento))?
Mnesia's power comes wrapped in an API from 1999 — records, match specs, transaction ceremony — and memento wraps that nicely for Mnesia specifically. ActiveMemory gives one API across **both** backends, so a table can start on ETS and move to replicated Mnesia by changing one option, and adds what neither has built in: Ecto changeset integration, TTL expiry, and atomic take-once reads (`withdraw/1`). The Mnesia-specific options are still there when you need them — passed through, not hidden.

## Example setup
1. Define a `Table` with attributes.
2. Define a `Store` or an `ActiveRepo` with configuration settings or accept the defaults (most applications should be fine with defaults). 
3. Add the `Store` or `ActiveRepo` to your application supervision tree.

Your app is ready!

Example Table:
```elixir
defmodule MyApp.People.Person do
  use ActiveMemory.Table, type: :ets

  attributes do
    field(:email)
    field(:first)
    field(:last)
    field(:hair_color)
    field(:age)
    field(:cylon?)
  end
end
```
`type: :ets` stores the table in ETS. Leave it out, or pass `type: :mnesia`, for a Mnesia table. The type belongs to the `Table`; a `Store` works the same way with either.

There is also optional auto-generation of a `uuid`:
```elixir
  attributes auto_generate_uuid: true do
    field(:email)
    # other fields
  end
```

Example Store:
```elixir
defmodule MyApp.People.Store do
  use ActiveMemory.Store,
    table: MyApp.People.Person
end
```

Add the `Store` to your application supervision tree:
```elixir
defmodule MyApp.Application do
  # code..
  def start(_type, _args) do
    children = [
      # other children
      MyApp.People.Store,
      # other children
    ]
    # code..
  end
end
```

Now you have the default `Store` methods available!

## Field types and Ecto Changesets
Fields accept an optional [Ecto type](https://hexdocs.pm/ecto/Ecto.Schema.html#module-types-and-casting) (defaulting to `:any` when omitted). Types are not enforced by the table itself — ETS and Mnesia store any term — they power `Ecto.Changeset` casting and validation, which works directly on the table struct:

```elixir
defmodule MyApp.Planet do
  use ActiveMemory.Table, type: :ets

  attributes auto_generate_uuid: true do
    field(:name, :string)
    field(:gravity, :float)
    field(:moons, :integer, default: 0)
  end
end

{:ok, planet} =
  %MyApp.Planet{}
  |> Ecto.Changeset.cast(params, [:name, :gravity, :moons])
  |> Ecto.Changeset.validate_required([:name])
  |> MyApp.Planet.Store.write()
```

`write/1` accepts a changeset directly, the way `c:Ecto.Repo.insert/2` does — no `Ecto.Changeset.apply_changes/1` step of your own. This works the same on a `Store` and on an [`ActiveRepo`](#activerepo-api), which infers the table from the changeset's data. An invalid changeset is returned as `{:error, changeset}` with its `action` set to `:insert`, so a Phoenix form renders the errors:

```elixir
def create_planet(attrs) do
  %MyApp.Planet{}
  |> MyApp.Planet.changeset(attrs)
  |> MyApp.Planet.Store.write()
end
```

## Using an Ecto schema as a Table
A table can skip the `attributes` block entirely and define an Ecto `embedded_schema`. All table metadata is derived from the schema, and since the module is a real Ecto schema every changeset function works out of the box:

```elixir
defmodule MyApp.Comet do
  use ActiveMemory.Table, type: :ets

  use Ecto.Schema

  embedded_schema do
    field(:name, :string)
    field(:orbit_years, :integer)
  end
end
```

Autogenerated fields are honored: `write/1` fills any field the schema declares as autogenerated when it is still `nil`. That covers the default `embedded_schema` primary key (an autogenerated `binary_id`), an explicit uuid key such as `@primary_key {:uuid, Ecto.UUID, autogenerate: true}`, and `timestamps()`. An autogenerated *integer* primary key cannot be generated in memory and raises when the table is created.

With `@primary_key false` the first declared field becomes the table key. Virtual fields are never stored, and a table with a `ttl` must declare its own `field(:expires_at, :integer)`. See the `ActiveMemory.Table` docs for details.

## Store API
- `Store.all/1` Get all records stored, optionally ordered and paged — see [Reading, counting, ordering](#reading-counting-ordering)
- `Store.count/1` Count the records stored without reading them (O(1))
- `Store.delete/1` Delete the record provided, matched in full — see [Deleting a record](#deleting-a-record)
- `Store.delete_all/0` Delete all records stored
- `Store.exists?/2` Whether any record matches an attributes search or `match` query
- `Store.get/1` and `Store.get!/1` Get the record with the given primary key; the bang variant raises `ActiveMemory.NotFoundError`
- `Store.get_by/1` and `Store.get_by!/1` Get the single record matching an attributes search
- `Store.one/1` Get one record matching either an attributes search or `match` query. Raises `ActiveMemory.MultipleResultsError` when several match, as `c:Ecto.Repo.one/2` does
- `Store.one!/1` Like `one/1` but raises `ActiveMemory.NotFoundError`
- `Store.reload/1` and `Store.reload!/1` Re-read a record by its primary key
- `Store.select/2` Get all records matching either an attributes search or `match` query, optionally ordered and paged
- `Store.withdraw/1` Atomically get one record matching either an attributes search or `match` query, delete the record and return it. The find-and-delete is a single atomic operation (`:ets.select_delete/2` for ETS, a `:mnesia.transaction/1` for Mnesia), so under concurrent access exactly one caller receives `{:ok, record}` for a given record and any others receive `{:error, :not_found}`. This makes `withdraw/1` safe for take-once workloads such as one time use tokens.
- `Store.write/1` Write a record into the memory table. Takes a struct or an `Ecto.Changeset`; an invalid changeset is returned as `{:error, changeset}` with its `action` set, exactly like `c:Ecto.Repo.insert/2`

A bang function (`get!`, `get_by!`, `one!`, `reload!`) raises `ActiveMemory.NotFoundError` when nothing matches, `ActiveMemory.StorageError` when ETS or Mnesia fails, and `ArgumentError` for a query naming a field the table lacks or a struct of another table. The functions that return `{:error, reason}` use the reasons listed under [Errors](https://hexdocs.pm/active_memory/ActiveMemory.html#module-errors): `:not_found`, `:invalid_query`, `:wrong_table` and `{:storage_error, term}`.

## Reading, counting, ordering
Reads by primary key, and the counts, come out the way an Ecto user expects. The primary key is the table's first field — `:uuid` on a table using `auto_generate_uuid: true`, an Ecto schema's declared key, or the first field declared:

```elixir
{:ok, person} = Store.get(uuid)
person = Store.get!(uuid)                    # raises ActiveMemory.NotFoundError
{:ok, person} = Store.get_by(%{email: email})

Store.count()                                 # O(1): asks the table for its size
Store.exists?(%{active?: true})
{:ok, person} = Store.reload(stale_person)    # re-read by key
```

A query meant to find one record that matches several raises `ActiveMemory.MultipleResultsError` from `one/1`, `one!/1`, `get_by/1` and `get_by!/1`, exactly as `c:Ecto.Repo.one/2` does. Use `select/2` when many records are expected.

Ordering and paging are options on the reads:

```elixir
Store.all(order_by: :last, limit: 20)
Store.all(order_by: [{:desc, :age}, :last], offset: 20, limit: 20)
Store.select(%{cylon?: true}, order_by: :last)
```

Neither ETS nor Mnesia can order a result, so this sorts after reading — `O(n log n)` over the matched records, not an index backed sort. `:limit` and `:offset` are **convenience pagination, not indexed pagination**: every matched record is read and sorted before the offset is thrown away, so `offset: 10_000, limit: 10` pays for all 10,010. Without an `:order_by` the order is whatever the table gives back, which for a `:set` table is unspecified. Values are compared with their own `compare/2` when they have one, so `Decimal`, `DateTime`, `NaiveDateTime`, `Date` and `Time` fields sort correctly rather than by Erlang term order.

> **`count/1` on a `ttl` table**
>
> The count comes from the table itself, so it includes records that have expired but have not been swept yet and can exceed what the reads return. Pass `sweep: true` to delete those first and get a count that agrees with the reads. `exists?/2` takes the option too, though its answer never depends on it — reads already ignore an expired record.

## Deleting a record
`delete/1` — on a `Store` or an [`ActiveRepo`](#activerepo-api) — removes an **exact** record match: the struct you pass is compared field for field against what is stored (`:ets.delete_object/2`, `:mnesia.delete_object/3`).

> **⚠️ A stale struct deletes nothing, and still returns `:ok`**
>
> Pass a struct that has diverged from the stored copy — a stale read, or one you modified in memory — and no record is removed, yet the call returns `:ok`: the same answer `delete/1` gives for a record that was never there. Deleting is idempotent and never reports whether a record was present.
>
> This is deliberate. Full record matching is the only correct behavior for a `:bag` table, where several records share a key, and on a `:set` table it means a delete never clobbers a newer version of a record written since you read it.
>
> When you hold an identifier rather than a record you know is current, use `withdraw/1` (`withdraw/2` on an `ActiveRepo`). It matches on a query, so staleness cannot affect it, it is atomic, and it reports what happened:
>
> ```elixir
> case MyApp.People.Store.withdraw(%{uuid: uuid}) do
>   {:ok, person} -> # removed, and here is the record that was stored
>   {:error, :not_found} -> # nothing matched
> end
> ```

## Concurrency
Both a `Store` and an `ActiveRepo` are `GenServer`s, but the data functions (`all`, `one`, `select`, `write`, `delete`, `delete_all`, `withdraw`) are **not** routed through that process and are **not** serialized by it. They are ordinary module functions that run in the **caller's** process and delegate straight to the table's adapter, so reads and writes execute with `:ets`/`:mnesia` concurrency — many processes operate in parallel and the single `GenServer` is **not** a bottleneck. Only lifecycle and metadata operations (`init`, `state`, `reload_seeds`) actually use the `GenServer`.

These functions live on the `GenServer` module purely for **organization**: it is the single place responsible for how the application talks to its table(s), following the Single Responsibility Principle. See the [S.T.O.N.E principles](https://www.hpt-consulting.org/blog/stone-principles) for the broader design philosophy.

## Query interface
This is where ActiveMemory earns its keep: records are found by their **attributes**, not by a key you had to design up front. Any field — or any combination of fields — is queryable. There are two query styles.
### The Attribute query syntax
Attribute matching allows you to provide a map of any subset of the table's fields to search by.
```elixir
Store.one(%{uuid: "a users uuid"})
Store.select(%{department: "accounting", admin?: false, active: true})
```
### The `match` query syntax
When equality isn't enough, the `match` macro adds comparisons and boolean logic.
```elixir
query = match(:department == "sales" or :department == "marketing" and :start_date > last_month)
Store.select(query)
```
Expressing either of these with a key/value cache would mean maintaining your own secondary indexes by hand; here the table's schema makes every field queryable for free.
## Seeding
When starting a `Store` there is an option to provide a valid seed file and have the `Store` auto load seeds contained in the file.
```elixir
defmodule MyApp.People.Store do
  use ActiveMemory.Store,
    table: MyApp.People.Person,
    seed_file: Path.expand("person_seeds.exs", __DIR__)
end
```

## Before `init`
All stores are `GenServers` and have `init` functions. While those are abstracted you can still specify methods to run during the `init` phase of the GenServer startup. Use the `before_init` keyword and add the methods as tuples with the arguments. The methods run in order; one that returns `{:error, reason}` stops the store from starting, `start_link` returns `{:error, {:before_init, method, reason}}`, and the remaining methods are skipped. Any other return value counts as success. When the table was recovered rather than created, a failing method is logged as a warning instead, and the store starts with the data the table already holds. A table counts as recovered when the table heir kept an ETS table through a crash (see below), or when a Mnesia table already exists as the store starts: that includes every boot of a table with `disc_copies`, and a node joining a cluster that already has the table.
```elixir
defmodule MyApp.People.Store do
  use ActiveMemory.Store,
    table: MyApp.People.Person,
    before_init: [{:run_me, ["arg1", "arg2", ...]}, {:run_me_too, []}]
end
```

A method that only warms up data the store can run without should not stop it from
starting. Log the failure and return `:ok`:
```elixir
def load_catalog do
  case MyApp.Catalog.fetch_all() do
    {:ok, products} -> Enum.each(products, &write/1)
    {:error, reason} -> Logger.warning("catalog warm-up skipped", reason: reason)
  end

  :ok
end
```

> **⚠️ `before_init` and table recovery**
>
> For ETS stores the table is preserved across a store crash/restart by the table heir (see [Resilience](#resilience)). On such a recovery seed files are **not** re-run, but `before_init` methods **always** run, including on recovery. If a `before_init` method writes records with unique or generated keys (for example a `uuid`), running it again on recovery can create duplicates.
>
> How to handle this is left to the implementer. One option is to make any `before_init` write follow a "find or create" pattern — check with `one/1` before calling `write/1` — so the method is idempotent across restarts:
>
> ```elixir
> def run_me(args) do
>   record = build_record(args)
>
>   case one(%{key: record.key}) do
>     {:ok, existing} -> {:ok, existing}
>     {:error, :not_found} -> write(record)
>   end
> end
> ```

##  Initial State
All stores are `GenServers` and thus have a state. The default state is an array as such:
```elixir
%{started_at: "date time when first started", table_name: MyApp.People.Store}
```
This default state can be overwritten with a new state structure or values by supplying a method and arguments as a tuple to the keyword `initial_state`. The method must return `{:ok, new_state}`. `{:error, reason}` is returned from `start_link` as is; any other value stops the store with `{:error, {:invalid_initial_state, value}}`.

```elixir
defmodule MyApp.People.Store do
  use ActiveMemory.Store,
    table: MyApp.People.Person,
    initial_state: {:initial_state_method, ["arg1", "arg2", ...]}
end
```

## Resilience
An ETS table is owned by the process that creates it, so if a `Store` were to crash the table — and all of its data — would normally be destroyed and recreated empty when the supervisor restarts the `Store`.

`ActiveMemory` guards against this automatically. The library starts a small, stable process, the table heir, and registers it as the ETS [`:heir`](https://www.erlang.org/doc/man/ets.html#new-2) for every table a `Store` creates. When a `Store` process terminates, ETS transfers the table to the heir instead of destroying it. When the supervisor restarts the `Store`, it reclaims the table from the heir with the data intact.

This requires **no configuration and no API changes**: the heir is started as part of the `:active_memory` application, and the `Store` functions behave exactly as before. When the heir is not running, stores fall back to creating a fresh table.

```elixir
# A store crashes...               the table survives (held by the heir)
# ...the supervisor restarts it...  the store reclaims the table, data intact
```

A few things to be aware of:
- **Seeds are skipped on recovery.** A recovered table already holds its data, so a configured `seed_file` is not re-run. `before_init` methods, however, always run — see the warning in [Before `init`](#before-init).
- **Mnesia stores are unaffected.** Mnesia tables are owned by the Mnesia subsystem rather than the `Store` process, so they already survive a `Store` crash; the heir is purely an ETS concern.
- **Scope is process crashes, not node restarts.** The heir protects against `Store` crashes and supervisor restarts. It does **not** protect against a full node/BEAM restart, which clears all ETS regardless. For data that must survive a restart, use a Mnesia store with `disc_copies`.

## Running on more than one node (and surviving a partition)
An ETS table is node-local: each node has its own, and nothing is shared. A Mnesia table can be replicated across nodes with `ram_copies`/`disc_copies`, which is where network partitions become a concern.

Mnesia's partition behavior is the most common reason teams walk away from it, and the mitigation is one table option that is **off by default**:

```elixir
defmodule MyApp.Sessions.Session do
  use ActiveMemory.Table,
    options: [
      majority: true,
      ram_copies: [:"node1@host", :"node2@host", :"node3@host"]
    ]

  attributes do
    field(:token, :string)
    field(:user_id, :integer)
  end
end
```

`majority: true` requires a **majority of that table's replicas to be reachable before a transactional write commits**. On the minority side of a partition writes are aborted instead of accepted, so the two sides do not silently diverge.

**Why the default hurts.** With `majority: false`, each side of a partition keeps accepting writes against its own replicas. Mnesia does not merge conflicting histories, and it does not stop you from creating them. When the nodes reconnect and each has logged the other as down, Mnesia emits an `{inconsistent_database, running_partitioned_network, node}` system event — and the default handler **logs an error and carries on**, serving whichever replica a given node reads from.

That is deliberate: there is no correct automatic merge without knowing what the data means. But it means divergence is not loud, and recovery is operator work — choose an authoritative replica with [`:mnesia.set_master_nodes/1,2`](https://www.erlang.org/doc/apps/mnesia/mnesia.html#set_master_nodes/1) and restart the nodes that should resynchronise from it, or restore from a backup.

**What it costs.**
- Writes on the minority side fail: availability traded for consistency.
- You want an **odd** number of replicas. With two, neither side of a split holds a majority and writes stop on both.
- It gates **updates**, not reads. ActiveMemory's Mnesia reads run in a transaction but commit nothing, so they still succeed on the minority side and return that replica's contents — which may be behind the majority's.
- It is per table, so one table can opt in without changing the rest.

**If that is not enough.** Quorum writes reduce divergence; they do not make Mnesia partition tolerant. If the data genuinely cannot tolerate a partition, keep the system of record in a database and treat the ActiveMemory table as derived, or reach for a consensus backed store such as [Khepri](https://hexdocs.pm/khepri) when the data model suits a leader and quorum. Khepri is not a drop-in for arbitrary Mnesia tables — it is a tree structured store built for strongly consistent state, and the RabbitMQ team adopted it for their metadata rather than as a general replacement.

**On a single node none of this applies.** The only replica is always a majority, so `majority: true` adds no availability constraint.

## Expiry (TTL)
Give a `Table` a `ttl` (time-to-live, in milliseconds) and its records expire automatically — ideal for the one-time tokens, 2FA codes, magic links and short-lived API keys in [Potential Use Cases](#potential-use-cases).

```elixir
defmodule MyApp.Tokens.Token do
  use ActiveMemory.Table,
    type: :ets,
    ttl: :timer.hours(1)

  attributes do
    field(:token)
    field(:user_id)
  end
end
```

A `ttl` adds an `expires_at` field (appended last, so it never becomes the table key) and stamps it on each write as `now + ttl`. Expiry is then enforced in two complementary ways:

- **Lazy filter on read** — `one`, `select`, `all` and `withdraw` never return an expired record. This is immediate and exact: a record is unreadable the instant it expires.
- **Periodic sweep** — the owning `Store`/`ActiveRepo` deletes expired records on a timer to reclaim memory. The cadence defaults to one minute and is configurable per process:

```elixir
use ActiveMemory.Store, table: MyApp.Tokens.Token, sweep_interval: :timer.seconds(30)
```

Notes:
- The sweep only runs when a table declares a `ttl`; non-TTL tables are untouched and incur zero overhead.
- `expires_at` is plain data, so it survives [`Resilience`](#resilience) recovery — TTL keeps working after a crash.
- Works the same for `:ets` and `:mnesia`, and for both a `Store` and an `ActiveRepo` (where each table can have its own `ttl`).

## Multiple tables with an ActiveRepo
A `Store` manages a single `Table`. When you want one supervised entry point over **several** tables, use an `ActiveMemory.ActiveRepo` — the multi-table counterpart to a `Store`. (It is named `ActiveRepo` rather than `Repo` so it does not collide with an application's `Ecto.Repo`.)

```elixir
defmodule MyApp.ActiveRepo do
  use ActiveMemory.ActiveRepo,
    tables: [
      MyApp.People.Person,
      {MyApp.Dogs.Dog, seed_file: Path.expand("dog_seeds.exs", __DIR__), before_init: [{:warm, []}]}
      ..other Table
    ]
end
```

Add it to your supervision tree like any other process (`children = [MyApp.ActiveRepo]`). Tables may freely mix `:ets` and `:mnesia`; each call dispatches to the adapter configured on the given table.

### ActiveRepo API
Every operation a [`Store`](#store-api) offers is available on an `ActiveRepo`, with the same behavior — only the arities differ. Reads and `withdraw` take the table module as the first argument, while `write` and `delete` infer the table from the struct (or from a changeset's data):
```elixir
MyApp.ActiveRepo.write(%Person{...})          # table inferred from the struct
MyApp.ActiveRepo.write(Person.changeset(%Person{}, attrs))  # or from a changeset
MyApp.ActiveRepo.withdraw(Dog, query)         # reads take the table explicitly
MyApp.ActiveRepo.all(Person)
MyApp.ActiveRepo.one(Dog, %{name: "gem"})
MyApp.ActiveRepo.select(Person, query)
MyApp.ActiveRepo.delete(%Dog{} = dog)
MyApp.ActiveRepo.delete_all(Person)
```
- `ActiveRepo.all/2` Get all records stored in a table, optionally ordered and paged
- `ActiveRepo.count/2` Count the records in a table without reading them (O(1))
- `ActiveRepo.delete/1` Delete the record provided, matched in full — see [Deleting a record](#deleting-a-record)
- `ActiveRepo.delete_all/1` Delete all records stored in a table
- `ActiveRepo.exists?/3` Whether any record in a table matches an attributes search or `match` query
- `ActiveRepo.get/2` and `ActiveRepo.get!/2` Get the record with the given primary key
- `ActiveRepo.get_by/2` and `ActiveRepo.get_by!/2` Get the single record in a table matching an attributes search
- `ActiveRepo.one/2` Get one record from a table matching either an attributes search or `match` query. Raises `ActiveMemory.MultipleResultsError` when several match
- `ActiveRepo.one!/2` Like `one/2` but raises `ActiveMemory.NotFoundError`
- `ActiveRepo.reload/1` and `ActiveRepo.reload!/1` Re-read a record by its primary key, inferring the table
- `ActiveRepo.select/3` Get all records from a table matching either an attributes search or `match` query, optionally ordered and paged
- `ActiveRepo.withdraw/2` Atomically get one record from a table matching either an attributes search or `match` query, delete the record and return it — the same take-once guarantee as `Store.withdraw/1`
- `ActiveRepo.write/1` Write a record into its table. Takes a struct or an `Ecto.Changeset`; an invalid changeset is returned as `{:error, changeset}` with its `action` set, exactly like `c:Ecto.Repo.insert/2`
- An operation for a struct or table that is not part of the `ActiveRepo` raises `ArgumentError`.

### Per-table options
Each `tables:` entry is a table module or a `{table, opts}` tuple. Per-table `seed_file` and `before_init` work exactly as they do for a `Store`; `initial_state` is an `ActiveRepo`-level option (one process, one state). Seeding, the [query interface](#query-interface) and [Resilience](#resilience) all behave the same as for a `Store` — including the [`before_init` recovery caveat](#before-init).

## Testing
A table's module name **is** its ETS/Mnesia table name, and a `Store` registers itself under its own module name. So isolation between tests comes down to whether they share a table.

### Tests that own their table can be `async: true`
Give a test module its own table and store and it runs concurrently with every other test module, no configuration required:

```elixir
defmodule MyApp.CacheTest.Table do
  use ActiveMemory.Table, type: :ets

  attributes do
    field(:key, :string)
    field(:value, :string)
  end
end

defmodule MyApp.CacheTest.Store do
  use ActiveMemory.Store, table: MyApp.CacheTest.Table
end

defmodule MyApp.CacheTest do
  use ExUnit.Case, async: true

  alias MyApp.CacheTest.{Store, Table}

  setup_all do
    {:ok, _pid} = Store.start_link()

    on_exit(fn ->
      case :ets.whereis(Table) do
        :undefined -> :ok
        _ref -> :ets.delete(Table)
      end
    end)

    :ok
  end

  setup do
    :ok = Store.delete_all()
  end

  test "stores a value" do
    {:ok, _record} = Store.write(%Table{key: "a", value: "1"})
    assert {:ok, %Table{value: "1"}} = Store.get("a")
  end
end
```

Tests **within** a module always run sequentially, so a `setup` calling `delete_all/0` is enough to isolate them from each other.

### Tests that share your application's store: `ActiveMemory.Sandbox`
Testing a context function that reaches for your application's singleton store — `MyApp.Planets.create_planet/1` writing through `MyApp.Planets.Store` — means every such test writes to the same global table. The sandbox gives each test process its own empty copy of the table instead, one no other test can see, so those tests can run `async: true` with no change to application code.

Start it once in `test/test_helper.exs`:

```elixir
ActiveMemory.Sandbox.start()
ExUnit.start()
```

Then check out the stores a test uses:

```elixir
defmodule MyApp.PlanetsTest do
  use ExUnit.Case, async: true

  setup do
    ActiveMemory.Sandbox.checkout(MyApp.Planets.Store)
  end

  test "creates a planet" do
    {:ok, _planet} = MyApp.Planets.create_planet(%{name: "Caprica"})
    assert {:ok, %{name: "Caprica"}} = MyApp.Planets.Store.one(%{name: "Caprica"})
  end
end
```

- `checkout/1` takes a `Store`, an `ActiveRepo` (all its tables) or a `Table`. An ETS checkout is a new table that is deleted when the test process exits. A Mnesia checkout is a real Mnesia table from a pool the sandbox keeps, so Mnesia tests run with Mnesia semantics; it is cleared and returned to the pool once the test and every process sharing it (through `$callers` or `allow/2`) have exited, so a process that outlives its test can never write into another test's checkout.
- Processes the test starts with `Task`, and LiveView test processes, use the test's checkout automatically. For any other process, call `ActiveMemory.Sandbox.allow(MyApp.Planets.Store, pid)` from the test. An ETS checkout is always `:public`, whatever access the table declares, so those processes can write to it.
- A process with no checkout raises `ActiveMemory.Sandbox.NoCheckoutError`, so a test that forgot to check out fails instead of reading another test's records. To adopt the sandbox gradually, start it with `ActiveMemory.Sandbox.start(on_missing_checkout: :shared)`: a process with no checkout then uses the real table. Switch back to the default once every test that writes through a store checks out.
- The sandbox is built and tested for a test suite on one node. Mnesia checkouts are local `ram_copies`, and a node only ever deletes pool tables it created itself, so nodes sharing a Mnesia schema never delete each other's.
- The `Store` and `ActiveRepo` processes always use the real tables, so seeds, `before_init`, `reload_seeds` (`/0` on a `Store`, `/1` on an `ActiveRepo`), `state/0` and the TTL sweep act on the real tables. A test that needs the real table calls `ActiveMemory.Sandbox.shared(MyApp.Planets.Store)` and runs `async: false`. Reads in a checkout still never return an expired record.

### Mnesia tables in tests
Mnesia tables are owned by the Mnesia subsystem rather than the `Store`, so clean them up with `:mnesia.delete_table/1` instead of `:ets.delete/1`. Running `mix test --no-start` (as this project does) keeps the application from starting its own stores while the suite manages them.

## Installation

The package can be installed
by adding `active_memory` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:active_memory, "~> 0.10.1"}
  ]
end
```

To try it before adding it, run the tour in [Livebook](https://livebook.dev): [![Run in Livebook](https://livebook.dev/badge/v1/blue.svg)](https://livebook.dev/run?url=https%3A%2F%2Fgithub.com%2FSullysMustyRuby%2Factive_memory%2Fblob%2Fmain%2Fguides%2Ftour.livemd)

Check out the [documentation on hexdocs](https://hexdocs.pm/active_memory), the [Coming from Ecto](https://hexdocs.pm/active_memory/coming_from_ecto.html) guide, and the [changelog](https://hexdocs.pm/active_memory/changelog.html).

### Upgrading from 0.9
0.10.0 gives every function one documented set of error reasons, and raises where a function returns a plain value. Search your code for the old atoms:

| 0.9 | 0.10 |
|---|---|
| `{:error, :bad_schema}` (a struct of another table) | `{:error, :wrong_table}` |
| `{:error, :query_schema_mismatch}`, `{:error, :bad_select_query}` | `{:error, :invalid_query}` |
| a Mnesia error term, such as `{:error, {:no_exists, MyApp.Person}}` | `{:error, {:storage_error, term}}`, with the same term inside |
| an ETS `ArgumentError` on a table that is gone | `{:error, {:storage_error, {:no_exists, MyApp.Person}}}`, as on Mnesia |
| `{:error, :unknown_table}` from an `ActiveRepo` | raises `ArgumentError` |
| `all/1` crashing on a table that is gone, and `count/1` crashing (Mnesia) or returning `:undefined` (ETS) | raises `ActiveMemory.StorageError` |
| `exists?/2` returning `false` for a query naming a field the table lacks | raises `ArgumentError` |
| a bang read raising `CaseClauseError` for an error other than not found | raises `ArgumentError` for an invalid query or a struct of another table, `ActiveMemory.StorageError` for a storage failure |

`{:error, :not_found}` and the `Ecto.Changeset` returned by an invalid `write` are unchanged.

From 0.10.1, an unknown option on `use ActiveMemory.Table`, `Store` or `ActiveRepo`, on `attributes`, or on a table's entry in an `ActiveRepo` raises an `ArgumentError` at compile time. Earlier versions ignored it, so the option the error names was doing nothing: correct it or remove it.

### Upgrading from 0.7
Two behavior changes in 0.8.0 can require code updates:

1. **`one/1` and `withdraw/1` raise `ActiveMemory.MultipleResultsError`** when a query matches more than one record, instead of returning `{:error, :more_than_one_result}` — matching `c:Ecto.Repo.one/2`. Update any caller matching on that tuple; a query that legitimately matches many records should use `select/2`.
2. **An Ecto schema table whose declared primary key is not its first field, or is composite, raises when the table is created.** The first field is the physical table key, so the previous behavior would have read the wrong field.

See the [changelog](https://hexdocs.pm/active_memory/changelog.html) for the full list.

## Potential Use Cases
The common thread: data that is expensive to keep asking the database for, but changes rarely enough that a resident in-memory copy makes sense. Several of these are hit on **every authenticated request** — roles and permissions, tenant settings, feature flags, plan entitlements — and can account for multiple database queries before an application starts its real work.

### One-time tokens and codes
Password reset tokens, 2FA codes, magic links (passwordless login), email verification and invite links. Store each token with the data it unlocks in a table with a `ttl`, and redeem it with `withdraw/1`: the fetch and the delete are one atomic operation, so even under concurrent requests a token can only be redeemed once, and tokens nobody redeems expire on their own. None of this touches your database. On a multi-node deployment, use a replicated Mnesia table so a token can be redeemed from any node.

### Products, plans, and reference data
Catalog data (products, SKUs, pricing tiers, shipping classes), subscription plans and their entitlements, and static reference tables (countries, currencies, tax codes) are read on nearly every request and change on human timescales. Load them from the database at boot with a `before_init` function, serve every lookup from memory, and write back through the store when they change.

### Admin users, roles, and permissions
Authorization data is checked constantly and edited rarely. Keep admins, role mappings, and permission matrices in a store so auth checks never queue for a database connection. The same applies to a fixed or modest set of client API keys (up to a few thousand), along with whatever each key is allowed to do.

### Other uses

#### Config settings and application secrets
Instead of hard-coding secrets and settings across your config files, keep them in an in-memory table. Give your application a small UI over that table and settings can change while it runs, in seconds.

#### JWT signing keys
Applications using JWTs can keep their signing keys in a store, for fast signing and for publishing the public keys on an endpoint that clients use to verify tokens.

**and many many many more...**

### Find the candidates in your own app
You don't have to guess which tables fit: your database already keeps the numbers. `mix active_memory.candidates` reads them through your application's own Ecto repo (PostgreSQL and MySQL/MariaDB) and reports every table's read/write ratio and size:

```bash
mix active_memory.candidates
```

```text
table    rows   size    reads    writes  ratio    verdict
----------------------------------------------------------------
plans    20     32 KB   182,340  14      13024:1  ** strong candidate
country  249    128 KB  98,220   0       inf      ** strong candidate
users    98,113 220 MB  530,001  98,200  5.4:1    write heavy
```

Statistics are cumulative, so run it against a database that has seen production-like traffic. Thresholds are tunable with `--min-ratio` and `--max-rows`; see `mix help active_memory.candidates`.

## Demo Application
A demo application built on the current release — showing catalog data served from memory instead of the database, one-time tokens with `withdraw/1` and `ttl`, and feature flags — is in progress and will be linked here. Until then, the [Coming from Ecto](https://hexdocs.pm/active_memory/coming_from_ecto.html) guide has complete, current examples.

## Planned Enhancements

0.10.0 made ActiveMemory safe to test and predictable to handle: `ActiveMemory.Sandbox` isolates each test's tables so suites run `async: true`, and every function now returns one documented set of error reasons (see Upgrading from 0.9, under Installation). See the [Changelog](https://hexdocs.pm/active_memory/changelog.html) for what each release shipped.

### 0.11.0 — safe to keep
0.8.0 made ActiveMemory easy to start; 0.11.0 is to make it safe to keep as tables grow and writers multiply.

- **Secondary indexes the reads use.** Attribute queries are full scans today, and the Mnesia `index:` option builds indexes no read path consults — writes pay for maintenance, reads get nothing. Shadow index tables for ETS, `:mnesia.index_read/3` for Mnesia, so querying by attribute stays fast as tables grow. Also what makes `order_by` and pagination affordable.
- **`update/1` and atomic counters.** `write/1` is a whole-record upsert, so concurrent field updates are last-write-wins and `updated_at` never refreshes. An `update/1` that requires the record to exist, plus an `update_counter`-style atomic increment (`:ets.update_counter/3`) — which unlocks rate limiting as a use case.
- **Telemetry.** `[:active_memory, :write | :one | :select | :withdraw]` events with duration, table, and result, so the usual observability tooling can see the library.
- **Introspection and memory bounds.** `Store.info/0` (record count, memory bytes) and a documented story for tables that grow unbounded — today a `ttl` is the only limit.
- **Cluster tests in CI.** The distributed migration tests are currently excluded; `local_cluster` 2.x (`:peer` based) makes running them cheap. Includes fixing the `create_table` retry loop when a configured replica node is permanently unreachable, and partition tests documenting behavior with and without `majority: true`.

### Exploring
Ideas under consideration once 0.11.0 lands — feedback welcome:

- A replicated, partition-safe backend (Raft based, e.g. [Khepri](https://hexdocs.pm/khepri)) alongside ETS and Mnesia, for tables that must stay consistent across nodes.
- Broadcast writes for node-local tables — an ETS table on every node, updated by publishing each write over `Phoenix.PubSub`. Eventually consistent rather than transactional, for configuration data that every node reads but that does not need a replicated Mnesia table.
- Reactive reads — subscribe to changes on a table without polling.
- Write-behind sync to an external store (a database or Redis) for durability and cold starts, keeping reads at memory speed.

Any suggestions appreciated.
