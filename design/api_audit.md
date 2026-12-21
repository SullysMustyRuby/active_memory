# Public API audit (roadmap step 11)

Audited on `main` at `363e81e` (0.9.0 plus the unreleased sandbox), 20 Dec 2026, against
ElixirStandards (error_handling.md, contracts.md, file_format.md) and SystemArchitectureStandards
(contracts.md, adoption.md). 0.10.0 is the last release where breaking changes are cheap: every
one listed here goes in 0.10.0 with an upgrade note, or not at all before 2.0.

## 1. What the docs show

ExDoc publishes every module without `@moduledoc false`. Today that is 15 modules. Only these
are the API people should build on:

| Module | Keep public | Why |
|---|---|---|
| `ActiveMemory` | yes | Overview |
| `ActiveMemory.Table` | yes | Defines tables |
| `ActiveMemory.Store` | yes | Single-table API |
| `ActiveMemory.ActiveRepo` | yes | Multi-table API |
| `ActiveMemory.Query` | yes | `match/1` |
| `ActiveMemory.Sandbox` | yes | Test isolation |
| `ActiveMemory.NotFoundError`, `MultipleResultsError`, `Sandbox.NoCheckoutError` | yes | Raised to callers |
| `Mix.Tasks.ActiveMemory.Candidates` | yes | `mix active_memory.candidates` |
| `ActiveMemory.Adapters.Ets`, `ActiveMemory.Adapters.Mnesia` | **hide** | Called only through `Operations`; their doc examples call Store functions with the wrong arity and the wrong return (`PeopleStore.delete(%Person{}, Person)`, `create_table/1` returning `:ok`) |
| `ActiveMemory.Adapters.Mnesia.Migration` | **hide** | Runs at startup; the `ActiveMemory.Table` docs already cover every option it describes, correctly (its own copy misspells three of them, `ram_copes` among them) |
| `ActiveMemory.Operations` | **hide** | Plumbing behind `Store` and `ActiveRepo`; public only so the generated code can call it |
| `ActiveMemory.TableHeir`, `ActiveMemory.Application` | **hide** | Internal processes |
| `ActiveMemory.Candidates` | **hide** | Engine behind the mix task; the task is the interface, and its docs take over how reads and writes are counted |

Every `use ActiveMemory.Store` module also gets a public, undocumented `create_table/0`, and
`state/0` and `reload_seeds/0` with no `@spec`, where every other generated function has one.
`create_table/0` is called only by the store's own `init`: make it `@doc false`. `state/0` and
`reload_seeds/0` (and `ActiveRepo.reload_seeds/1` and `state/0`) get a `@spec`. The generated
functions carry no `@doc`; the `Store` and `ActiveRepo` moduledocs and the README document them.

Hiding a module removes it from the docs, not from the code: nobody calling it breaks. It does say
it is no longer part of the contract, so it goes in the changelog.

## 2. Error reasons

`{:error, any()}` is in nearly every spec. ElixirStandards asks for a tagged tuple with a
documented reason atom, and for a library's error to stay at its boundary
([error_handling.md, Translate at boundaries]). The reasons a caller can get today:

| Reason | From | Note |
|---|---|---|
| `:not_found` | everything that reads one record | Keep |
| `:unknown_table` | `ActiveRepo`, a table not in the repo | Raises instead (decision B) |
| `:bad_schema` | `write`, `delete`, `reload` with a struct of another table | Unclear name |
| `:query_schema_mismatch` | an attributes query naming a field the table lacks | Same kind of mistake as the next |
| `:bad_select_query` | `select` with a query that is neither a map nor `match/1` | |
| `:write_fail`, `:delete_failure`, `:create_table_failed` | ETS adapter | Three spellings of "the backend refused" |
| any Mnesia abort term (`{:no_exists, Person}`, …) | Mnesia adapter | Mnesia's vocabulary leaks to the caller |

Proposal (decision A):

- `:not_found` stays.
- `:wrong_table` replaces `:bad_schema`: the struct belongs to another table.
- `:invalid_query` replaces `:query_schema_mismatch` and `:bad_select_query`.
- A backend failure becomes `{:storage_error, term}` on both adapters: one shape to match on, with
  Mnesia's or ETS's term kept inside it for logs.
- Each public function's `@spec` lists its reasons instead of `any()`, and its `@doc` says when
  each happens.

## 3. Bugs found while auditing

These are wrong today, whatever is decided above.

1. **The bang functions crash on any error but `:not_found`.** `one!/2`, `get!/2` and `get_by!/2`
   match only `{:ok, _}` and `{:error, :not_found}`, so a misspelled field or a Mnesia abort raises
   `CaseClauseError` instead of a clear error. `reload!/2` has no clause for a struct of another
   table, so it raises `FunctionClauseError`. Fix: raise `ArgumentError` naming the reason.
2. **`all/1` on Mnesia can return `{:error, _}` though its spec says a list.** The adapter turns an
   abort into `{:error, message}`, and `Operations.all/2` then passes that tuple to
   `reject_expired/2` and `arrange/2`, which expect a list. Fix: decide what `all/1` does on a
   backend failure (decision C) and make the spec say it.
3. **`ActiveRepo.all/2` and `count/2` specs union `list` with `{:error, :unknown_table}`**, so a
   caller that pattern-matches a list gets a tuple for a typo. Follows from decision B.
4. **Mnesia `one` and `select` crash on a transaction abort.** Their `with` handles
   `{:atomic, _}` and `{:error, _}` but not `{:aborted, _}`, so reading a table that does not exist
   raises `WithClauseError`. `write`, `delete` and `withdraw` already return `{:error, reason}`.
   Fix: the same for `one` and `select`.
5. **The `ActiveMemory.Table` docs say an index helps "the qlc query compiler".** ActiveMemory
   does not use qlc, and no read consults a Mnesia index (README, Planned Enhancements). Fix: say so.
6. **Exceptions and log lines print values.** `NotFoundError` and `MultipleResultsError` put the
   query's values in their message, so a failed `get_by!(%{token: t})` logs `t` in the crash
   report; the sandbox server logged an unexpected message whole. SystemArchitectureStandards
   puts "a secret, token, or payload in a log" at P0. Fix: show shapes only (a query's fields, a
   struct's module, a message's tag), through one internal module, `ActiveMemory.Redact`.

## 4. Found along the way (not API)

- `Store`, `ActiveRepo` and `TableHeir` each have a `handle_info/2` catch-all that drops unknown
  messages without a trace. ElixirStandards' review checklist asks for a catch-all that logs
  ([contracts.md, Events and messages]). Fix: log at `:debug`, as the sandbox server does.

## 5. Kept as they are

- `all/1` returns a list and `select/2` returns `{:ok, list}`. They differ, but `all` matches
  `Ecto.Repo.all/2` and `select` can fail on its query; changing either breaks most callers for
  little gain.
- `delete/1` returns `:ok` whether or not the record was there: documented, idempotent, and
  `withdraw/1` is the call that reports a miss.
- `MultipleResultsError` from `one`, `get_by` and `withdraw` on an unselective query: matches Ecto.

## 6. Upgrade notes and deprecation policy

- Every breaking change in 0.10.0 gets an "Upgrading from 0.9" section in the README and the
  changelog, as 0.8.0 had for 0.7: what changed, what to search for, what to write instead.
- A renamed error reason is a breaking change: there is no way to warn on a pattern match, so the
  note lists the old and new atom.
- From 0.10.0 on, a function that is going away is marked `@deprecated` with what to call instead
  and keeps working for at least one minor release before 1.0, and until the next major after 1.0.
- Hidden modules may change in any release; the changelog says when a module is hidden.

## Decisions (20 Dec 2026)

- **A. Error reasons: renamed.** The documented set is `:not_found`, `:wrong_table` (was
  `:bad_schema`), `:invalid_query` (was `:query_schema_mismatch` and `:bad_select_query`) and
  `{:storage_error, term}` for any ETS or Mnesia failure. Every `@spec` lists its reasons.
- **B. An `ActiveRepo` asked about a table it does not hold raises `ArgumentError`.** So
  `:unknown_table` leaves the set, and `ActiveRepo.all/2` and `count/2` specs return a plain list and
  integer.
- **C. `all/1` and `count/1` raise when the backend fails**, and keep returning a list and an integer.
- **D. All seven internal modules are hidden** from the docs: both adapters, `Mnesia.Migration`,
  `Operations`, `TableHeir`, `Application` and `Candidates`. The public docs name the table heir
  in words rather than linking to its module.

## Decided for PR 2 (21 Dec 2026)

- **E. A storage failure raises `ActiveMemory.StorageError`** wherever a function cannot return a
  tagged tuple: `all/1`, `count/1`, `exists?/2` and the bang reads. `ArgumentError` stays for
  `:invalid_query` and `:wrong_table`, which really are bad arguments. Raised in the external
  review of PR #34.
- **F. `exists?/2` raises instead of returning `false`.** It returned `false` for any error, so a
  misspelled field or a storage failure read as "no such record": a discarded error, P0 in
  SystemArchitectureStandards adoption.md. It returns a boolean like `count/1`, so it follows the
  same rule: `ArgumentError` for an invalid query, `StorageError` for a storage failure.
- **G. ETS reports a table that is gone as Mnesia does.** Every ETS call on a missing table
  raised `ArgumentError` from inside the adapter, where Mnesia returned `{:no_exists, table}`. The
  ETS adapter now returns `{:error, {:no_exists, table}}` for exactly that case, and re-raises any
  other `ArgumentError`, so both backends give the same `{:storage_error, {:no_exists, _}}`. Two
  Mnesia gaps are closed with it: `all/1` read the table's pattern outside its transaction, so a
  missing table exited the caller; and `count/1` used `table_info(name, :size)`, which answers `0`
  for a table Mnesia does not know, so a missing table counted as empty. `count/1` now asks for
  `:arity` first, which aborts for a missing table. A table deleted by another process between
  those two calls still counts as 0; deleting a table under a running store is not a supported
  lifecycle, so this is documented rather than closed.
- **H. The TTL sweep raises `StorageError`** when it cannot read the table or delete an expired
  record. It piped `all/1`'s result into `Enum.each/2`, so an error tuple raised
  `Protocol.UndefinedError`, and it ignored each delete's result. Raised in the external review
  of PR #35.
- **Kept:** `reload_seeds` returns whatever error the seed file's evaluation gives, since a seed
  file is the application's own code; `create_table/1`'s errors stay internal, surfacing as a
  store that fails to start.

## Delivery

Two pull requests, so the breaking one is small enough to review on its own:

1. **Non-breaking:** hide the seven modules and the generated `create_table/0`; a `@spec` for
   `state/0` and `reload_seeds`; the bang functions raise `ArgumentError` on reasons other than
   `:not_found`; Mnesia `one` and `select` return `{:error, reason}` on an abort; the three silent
   `handle_info/2` catch-alls log at `:debug`; the index docs say reads don't use indexes;
   exceptions and log lines show shapes, never values (bug 6).
2. **Breaking, for 0.10.0:** decisions A to C and E to G, with the "Upgrading from 0.9" section in
   the README and changelog.
