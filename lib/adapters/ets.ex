defmodule ActiveMemory.Adapters.Ets do
  @moduledoc false
  # The ETS adapter. Internal: `Store` and `ActiveRepo` reach it through
  # `ActiveMemory.Operations`, which takes the table module and picks its adapter.

  alias ActiveMemory.Adapters.Adapter
  alias ActiveMemory.Adapters.Ets.Helpers
  alias ActiveMemory.Query.{MatchGuards, MatchSpec}
  alias ActiveMemory.{Sandbox, TableHeir}

  @behaviour Adapter

  @doc """
  Return all structs stored in a table.
  """
  @spec all(atom()) :: list(map()) | {:error, {:no_exists, atom()}}
  def all(table) do
    on_table(table, fn name ->
      name
      |> :ets.tab2list()
      |> Task.async_stream(fn record -> to_struct(record, table) end)
      |> Enum.into([], fn {:ok, struct} -> struct end)
    end)
  end

  @doc """
  Count the records stored in a table without reading them.
  """
  @spec count(atom()) :: non_neg_integer() | {:error, {:no_exists, atom()}}
  def count(table) do
    case table |> Sandbox.resolve() |> :ets.info(:size) do
      :undefined -> {:error, {:no_exists, table}}
      size -> size
    end
  end

  @doc """
  Create the table in ETS, or recover it if it already exists, from its
  `ActiveMemory.Table` options. Returns `{:ok, :created}` or `{:ok, :recovered}`.
  """
  @spec create_table(atom()) :: {:ok, :created | :recovered} | {:error, any()}
  def create_table(table) do
    case :ets.whereis(table) do
      :undefined -> create_new_table(table)
      _table_ref -> recover_table(table)
    end
  end

  @doc """
  Delete a struct from a table.
  """
  @spec delete(map(), atom()) :: :ok | {:error, any()}
  def delete(struct, table) do
    on_table(table, fn name ->
      true = :ets.delete_object(name, to_tuple(struct))
      :ok
    end)
  end

  @doc """
  Delete all structs from a table.
  """
  @spec delete_all(atom()) :: :ok | {:error, {:no_exists, atom()}}
  def delete_all(table) do
    on_table(table, fn name ->
      true = :ets.delete_all_objects(name)
      :ok
    end)
  end

  @doc """
  Find the one struct matching an attributes map or a `match/1` query.
  """
  @spec one(map() | tuple(), atom()) :: {:ok, map()} | {:error, any()}
  def one(query, table), do: on_table(table, fn _name -> find_one(query, table) end)

  @doc """
  Find every struct matching an attributes map or a `match/1` query.
  """
  @spec select(map() | tuple(), atom()) :: {:ok, list(map())} | {:error, any()}
  def select(query, table), do: on_table(table, fn _name -> find_all(query, table) end)

  @doc """
  Atomically find a single struct matching the query, delete it, and return it.

  The delete is performed with `:ets.select_delete/2`, so the find-and-remove is a
  single atomic ETS operation. Under concurrent access exactly one caller receives
  `{:ok, struct}` for a given record; any others receive `{:error, :not_found}`.
  """
  @spec withdraw(map() | tuple(), atom()) :: {:ok, map()} | {:error, any()}
  def withdraw(query, table) do
    on_table(table, fn name ->
      with {:ok, struct} <- find_one(query, table),
           {pattern, guards} <- MatchGuards.exact(to_tuple(struct)),
           count when count >= 1 <- :ets.select_delete(name, [{pattern, guards, [true]}]) do
        {:ok, struct}
      else
        0 -> {:error, :not_found}
        {:error, message} -> {:error, message}
      end
    end)
  end

  @doc """
  Save a struct to a table.
  """
  @spec write(map(), atom()) :: {:ok, map()} | {:error, any()}
  def write(struct, table) do
    on_table(table, fn name ->
      true = :ets.insert(name, to_tuple(struct))
      {:ok, struct}
    end)
  end

  defp find_one(query_map, table) when is_map(query_map) do
    with {:ok, query} <- MatchGuards.build(table, query_map),
         [record | []] when is_tuple(record) <- match_query(query, table) do
      {:ok, to_struct(record, table)}
    else
      [] -> {:error, :not_found}
      records when is_list(records) -> {:error, :more_than_one_result}
      {:error, message} -> {:error, message}
    end
  end

  defp find_one(query, table) when is_tuple(query) do
    with [record | []] when is_tuple(record) <- select_query(query, table) do
      {:ok, to_struct(record, table)}
    else
      [] -> {:error, :not_found}
      records when is_list(records) -> {:error, :more_than_one_result}
      {:error, message} -> {:error, message}
    end
  end

  defp find_all(query_map, table) when is_map(query_map) do
    case MatchGuards.build(table, query_map) do
      {:ok, query} -> {:ok, to_struct(match_query(query, table), table)}
      {:error, message} -> {:error, message}
    end
  end

  defp find_all(query, table) when is_tuple(query) do
    {:ok, to_struct(select_query(query, table), table)}
  end

  defp create_new_table(table) do
    options = table.__attributes__(:table_options)

    try do
      :ets.new(table, [:named_table | heir_options(table) ++ options])
      {:ok, :created}
    rescue
      ArgumentError -> {:error, :create_table_failed}
    end
  end

  defp heir_options(table) do
    case TableHeir.whereis() do
      nil -> []
      heir_pid -> [{:heir, heir_pid, table}]
    end
  end

  defp match_query({pattern, guards}, table) do
    :ets.select(Sandbox.resolve(table), [{pattern, guards, [:"$_"]}])
  end

  # Every ETS call on a table that does not exist raises ArgumentError. That one case
  # is a storage failure the caller can handle, so it becomes the same
  # {:error, {:no_exists, table}} Mnesia returns. Any other ArgumentError is a bug
  # here, and is raised as it is.
  defp on_table(table, fun) do
    name = Sandbox.resolve(table)

    try do
      fun.(name)
    rescue
      error in ArgumentError ->
        case :ets.info(name) do
          :undefined -> {:error, {:no_exists, table}}
          _info -> reraise error, __STACKTRACE__
        end
    end
  end

  defp recover_table(table) do
    with heir_pid when is_pid(heir_pid) <- TableHeir.whereis(),
         :ok <- TableHeir.claim(table) do
      :ets.setopts(table, {:heir, heir_pid, table})
      {:ok, :recovered}
    else
      nil -> {:error, :create_table_failed}
      {:error, :not_held} -> {:error, :create_table_failed}
    end
  end

  defp select_query(query, table) do
    query_map = :erlang.apply(table, :__attributes__, [:query_map])
    match_head = :erlang.apply(table, :__attributes__, [:match_head])

    match_query = MatchSpec.build(query, query_map, match_head)
    :ets.select(Sandbox.resolve(table), match_query)
  end

  defp to_struct(records, table) when is_list(records) do
    Enum.into(records, [], fn record -> to_struct(record, table) end)
  end

  defp to_struct(record, table) when is_tuple(record), do: Helpers.to_struct(record, table)

  defp to_tuple(record), do: Helpers.to_tuple(record)
end
