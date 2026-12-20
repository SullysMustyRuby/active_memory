defmodule ActiveMemory.NotFoundError do
  @moduledoc """
  Raised by the bang variants of the read functions (`get!/1`, `get_by!/1`,
  `one!/1`, `reload!/1`) when no record matches.

  The non-bang variants return `{:error, :not_found}` instead. Mirrors
  `Ecto.NoResultsError`.

  The message names only the query's fields, never its values, since it ends up in
  crash logs. The `:query` field holds the query as given: treat the exception as
  you would the query when you log or serialize it.
  """

  defexception [:message, :table, :query]

  @impl true
  def exception(opts) do
    table = Keyword.fetch!(opts, :table)
    query = Keyword.get(opts, :query)

    %__MODULE__{
      message:
        "no record found in #{inspect(table)} matching #{ActiveMemory.Redact.query_shape(query)}",
      table: table,
      query: query
    }
  end
end

defmodule ActiveMemory.MultipleResultsError do
  @moduledoc """
  Raised by `one/1`, `one!/1`, `get_by/1` and `get_by!/1` when a query intended to
  match a single record matches more than one.

  Use `select/1` when many records are expected. Mirrors
  `Ecto.MultipleResultsError`.

  The message names only the query's fields, never its values, since it ends up in
  crash logs. The `:query` field holds the query as given: treat the exception as
  you would the query when you log or serialize it.
  """

  defexception [:message, :table, :query, :count]

  @impl true
  def exception(opts) do
    table = Keyword.fetch!(opts, :table)
    query = Keyword.get(opts, :query)
    count = Keyword.get(opts, :count)

    %__MODULE__{
      message:
        "expected at most one record in #{inspect(table)} matching " <>
          "#{ActiveMemory.Redact.query_shape(query)} " <>
          "but got #{count || "several"}. Use select/1 when many records are expected.",
      table: table,
      query: query,
      count: count
    }
  end
end

defmodule ActiveMemory.Sandbox.NoCheckoutError do
  @moduledoc """
  Raised when the sandbox is started and a process uses a table it has not
  checked out.

  Call `ActiveMemory.Sandbox.checkout/1` in the test's `setup`, `allow/2` for a
  process the test starts, or `shared/1` for a test that needs the real table.
  `ActiveMemory.Sandbox.start(on_missing_checkout: :shared)` makes the real table
  the fallback instead of raising.
  """

  defexception [:message, :table]

  @impl true
  def exception(opts) do
    table = Keyword.fetch!(opts, :table)

    %__MODULE__{
      message:
        "#{inspect(self())} has no sandbox checkout of #{inspect(table)}. " <>
          "Call ActiveMemory.Sandbox.checkout/1 in the test setup, allow/2 for a process " <>
          "the test starts, or shared/1 for the real table.",
      table: table
    }
  end
end
