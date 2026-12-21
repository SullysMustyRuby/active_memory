defmodule ActiveMemory.Adapters.Mnesia do
  @moduledoc false
  # The Mnesia adapter. Internal: `Store` and `ActiveRepo` reach it through
  # `ActiveMemory.Operations`, which takes the table module and picks its adapter.

  alias ActiveMemory.Adapters.Adapter
  alias ActiveMemory.Adapters.Mnesia.{Helpers, Migration}
  alias ActiveMemory.Query.{MatchGuards, MatchSpec}
  alias ActiveMemory.Sandbox

  @behaviour Adapter

  @table_wait_timeout 5_000

  @doc """
  Return all structs stored in a table.
  """
  @spec all(atom()) :: list(map()) | {:error, any()}
  def all(table) do
    name = Sandbox.resolve(table)

    # The pattern is read inside the transaction, so a table that does not exist
    # aborts it rather than exiting the caller.
    read_all = fn ->
      :mnesia.match_object(name, :mnesia.table_info(name, :wild_pattern), :read)
    end

    case :mnesia.transaction(read_all) do
      {:atomic, []} -> []
      {:atomic, records} -> Enum.into(records, [], &to_struct(&1, table))
      {:aborted, message} -> {:error, message}
    end
  end

  @doc """
  Count the records stored in a table without reading them.
  """
  # table_info(name, :size) answers 0 for a table Mnesia does not know, rather than
  # aborting, so a missing table would count as empty. :arity aborts for it, so it
  # is asked first; the exit becomes the {:error, reason} the other reads return.
  # A table deleted by another process between the two calls still counts as 0:
  # the two reads are not one operation.
  @spec count(atom()) :: non_neg_integer() | {:error, any()}
  def count(table) do
    name = Sandbox.resolve(table)
    _arity = :mnesia.table_info(name, :arity)
    :mnesia.table_info(name, :size)
  catch
    :exit, {:aborted, reason} -> {:error, reason}
  end

  @doc """
  Create the table in Mnesia, or recover it if it already exists, from its
  `ActiveMemory.Table` options. Returns `{:ok, :created}` or `{:ok, :recovered}`.
  """
  @spec create_table(atom()) :: {:ok, :created | :recovered} | {:error, any()}
  def create_table(table) do
    options =
      [attributes: table.__attributes__(:query_fields)]
      |> Keyword.merge(table.__attributes__(:table_options))

    case :mnesia.create_table(table, options) do
      {:atomic, :ok} ->
        wait_for_table(table)

      {:aborted, {:not_active, _table, new_node}} ->
        :mnesia.change_config(:extra_db_nodes, [new_node])
        create_table(table)

      {:aborted, {:already_exists, _table}} ->
        Migration.migrate_table_options(table)
        {:ok, :recovered}

      {:aborted, {:already_exists, _table, _node}} ->
        Migration.migrate_table_options(table)
        {:ok, :recovered}

      {:aborted, message} ->
        {:error, message}
    end
  end

  @doc """
  Delete a struct from a table.
  """
  @spec delete(map(), atom()) :: :ok | {:error, any()}
  def delete(struct, table) do
    case delete_object(struct, table) do
      {:atomic, :ok} -> :ok
      {:aborted, message} -> {:error, message}
    end
  end

  @doc """
  Delete all structs from a table.
  """
  @spec delete_all(atom()) :: :ok | {:error, any()}
  def delete_all(table) do
    case table |> Sandbox.resolve() |> :mnesia.clear_table() do
      {:atomic, :ok} -> :ok
      {:aborted, message} -> {:error, message}
    end
  end

  @doc """
  Find the one struct matching an attributes map or a `match/1` query.
  """
  @spec one(map() | tuple(), atom()) :: {:ok, map()} | {:error, any()}
  def one(query_map, table) when is_map(query_map) do
    with {:ok, query} <- MatchGuards.build(table, query_map),
         {:atomic, record} when length(record) == 1 <- read_map_query(query, table) do
      {:ok, to_struct(hd(record), table)}
    else
      {:atomic, []} -> {:error, :not_found}
      {:atomic, records} when is_list(records) -> {:error, :more_than_one_result}
      {:error, message} -> {:error, message}
      {:aborted, message} -> {:error, message}
    end
  end

  def one(query, table) when is_tuple(query) do
    with match_spec = build_mnesia_match_spec(query, table),
         {:atomic, record} when length(record) == 1 <- select_object(match_spec, table) do
      {:ok, to_struct(hd(record), table)}
    else
      {:atomic, []} -> {:error, :not_found}
      {:atomic, records} when is_list(records) -> {:error, :more_than_one_result}
      {:error, message} -> {:error, message}
      {:aborted, message} -> {:error, message}
    end
  end

  @doc """
  Find every struct matching an attributes map or a `match/1` query.
  """
  @spec select(map() | tuple(), atom()) :: {:ok, list(map())} | {:error, any()}
  def select(query_map, table) when is_map(query_map) do
    with {:ok, query} <- MatchGuards.build(table, query_map),
         {:atomic, records} when is_list(records) <- read_map_query(query, table) do
      {:ok, to_struct(records, table)}
    else
      {:atomic, []} -> {:ok, []}
      {:error, message} -> {:error, message}
      {:aborted, message} -> {:error, message}
    end
  end

  def select(query, table) when is_tuple(query) do
    with match_spec = build_mnesia_match_spec(query, table),
         {:atomic, records} when records != [] <- select_object(match_spec, table) do
      {:ok, to_struct(records, table)}
    else
      {:atomic, []} -> {:ok, []}
      {:error, message} -> {:error, message}
      {:aborted, message} -> {:error, message}
    end
  end

  @doc """
  Atomically find a single struct matching the query, delete it, and return it.

  The find and delete run inside a single `:mnesia.transaction/1`, so under
  concurrent access exactly one caller receives `{:ok, struct}` for a given record;
  any others receive `{:error, :not_found}`.
  """
  @spec withdraw(map() | tuple(), atom()) :: {:ok, map()} | {:error, any()}
  def withdraw(query_map, table) when is_map(query_map) do
    with {:ok, query} <- MatchGuards.build(table, query_map),
         {:atomic, {:ok, record}} <- withdraw_map_query(query, table) do
      {:ok, to_struct(record, table)}
    else
      {:atomic, {:error, message}} -> {:error, message}
      {:error, message} -> {:error, message}
      {:aborted, message} -> {:error, message}
    end
  end

  def withdraw(query, table) when is_tuple(query) do
    with match_spec <- build_mnesia_match_spec(query, table),
         {:atomic, {:ok, record}} <- withdraw_select_object(match_spec, table) do
      {:ok, to_struct(record, table)}
    else
      {:atomic, {:error, message}} -> {:error, message}
      {:aborted, message} -> {:error, message}
    end
  end

  @doc """
  Save a struct to a table.
  """
  @spec write(map(), atom()) :: {:ok, map()} | {:error, any()}
  def write(struct, table) do
    case write_object(to_tuple(struct), table) do
      {:atomic, :ok} -> {:ok, struct}
      {:aborted, message} -> {:error, message}
    end
  end

  defp delete_object(struct, table) do
    name = Sandbox.resolve(table)

    :mnesia.transaction(fn ->
      :mnesia.delete_object(name, to_tuple(struct), :write)
    end)
  end

  defp map_match_spec(pattern, guards, table),
    do: [{Tuple.insert_at(pattern, 0, table), guards, [:"$_"]}]

  # The table is named explicitly: match_object/1 would take it from the record
  # name, which a sandbox checkout shares with the real table.
  defp match_object(name, query) do
    :mnesia.transaction(fn ->
      :mnesia.match_object(name, query, :read)
    end)
  end

  # A query that needs no guard keeps the match_object path it has always used; one
  # with guards needs select. Both turn a bound key or indexed field into a lookup.
  defp read_map_query({pattern, []}, table),
    do: match_object(Sandbox.resolve(table), Tuple.insert_at(pattern, 0, table))

  defp read_map_query({pattern, guards}, table),
    do: select_object(map_match_spec(pattern, guards, table), table)

  defp select_object(match_spec, table) do
    name = Sandbox.resolve(table)

    :mnesia.transaction(fn ->
      :mnesia.select(name, match_spec, :read)
    end)
  end

  defp wait_for_table(table) do
    case :mnesia.wait_for_tables([table], @table_wait_timeout) do
      :ok -> {:ok, :created}
      {:timeout, bad_tables} -> {:error, {:timeout, bad_tables}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp withdraw_map_query({pattern, []}, table),
    do: withdraw_match_object(Tuple.insert_at(pattern, 0, table), table)

  defp withdraw_map_query({pattern, guards}, table) do
    match_spec = map_match_spec(pattern, guards, table)
    name = Sandbox.resolve(table)

    :mnesia.transaction(fn ->
      delete_matched(:mnesia.select(name, match_spec, :write), name)
    end)
  end

  defp withdraw_match_object(match_query, table) do
    name = Sandbox.resolve(table)

    :mnesia.transaction(fn ->
      delete_matched(:mnesia.match_object(name, match_query, :write), name)
    end)
  end

  defp withdraw_select_object(match_spec, table) do
    name = Sandbox.resolve(table)

    :mnesia.transaction(fn ->
      delete_matched(:mnesia.select(name, match_spec, :read), name)
    end)
  end

  defp write_object(object, table) do
    name = Sandbox.resolve(table)

    :mnesia.transaction(fn ->
      :mnesia.write(name, object, :write)
    end)
  end

  defp delete_matched([record], name) do
    :ok = :mnesia.delete_object(name, record, :write)
    {:ok, record}
  end

  defp delete_matched([], _table), do: {:error, :not_found}

  defp delete_matched(records, _table) when is_list(records),
    do: {:error, :more_than_one_result}

  defp build_mnesia_match_spec(query, table) do
    query_map = :erlang.apply(table, :__attributes__, [:query_map])
    match_head = :erlang.apply(table, :__attributes__, [:match_head])

    MatchSpec.build(query, query_map, match_head)
  end

  defp to_struct(records, table) when is_list(records) do
    Enum.into(records, [], &to_struct(&1, table))
  end

  defp to_struct(record, table) when is_tuple(record),
    do: Helpers.to_struct(record, table)

  defp to_tuple(struct), do: Helpers.to_tuple(struct)
end
