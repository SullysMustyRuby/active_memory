defmodule ActiveMemory.Sandbox.Server do
  @moduledoc false
  # Owns the sandbox registry, which maps `{pid, table}` to the physical table
  # that pid uses, and the pool of Mnesia tables that Mnesia checkouts come from.
  # When a checkout's owner exits, it removes the owner's registry rows and
  # returns the owner's Mnesia tables to the pool. Started by
  # `ActiveMemory.Sandbox.start/1` under `ActiveMemory.Supervisor`; production
  # never starts it.
  #
  # The registry is read and written only through `register/4` and `lookup/2`,
  # which run in the caller's process, so a checkout or a lookup never waits on
  # this process. Mnesia checkouts go through it because creating a Mnesia table
  # is a schema transaction and the pool is shared state.

  use GenServer

  require Logger

  @registry ActiveMemory.Sandbox.Registry
  @table_wait_timeout 5_000
  # Creating a pool table is a schema transaction followed by a wait of up to
  # @table_wait_timeout, so the caller waits longer than that.
  @checkout_timeout 15_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Take a cleared Mnesia table for `table` from the pool, creating one when the
  pool has none free, and lend it to `owner_pid` until it exits.
  """
  @spec checkout_mnesia(module(), pid()) :: atom()
  def checkout_mnesia(table, owner_pid) do
    case GenServer.call(__MODULE__, {:checkout_mnesia, table, owner_pid}, @checkout_timeout) do
      {:ok, name} ->
        name

      {:error, reason} ->
        raise "could not check out a Mnesia table for #{inspect(table)}: #{inspect(reason)}"
    end
  end

  @doc """
  The physical table `pid` uses for `table`, and the pid whose exit ends it.
  Runs in the caller's process.
  """
  @spec lookup(pid(), module()) :: {:ok, atom() | :ets.tid() | :shared, pid()} | :error
  def lookup(pid, table) do
    case :ets.lookup(@registry, {pid, table}) do
      [{_key, physical, owner_pid}] -> {:ok, physical, owner_pid}
      [] -> :error
    end
  end

  @spec monitor(pid()) :: :ok
  def monitor(owner_pid), do: GenServer.call(__MODULE__, {:monitor, owner_pid})

  @doc """
  Record that `pid` uses `physical` for `table` until `owner_pid` exits. Runs in
  the caller's process; the caller also calls `monitor/1` for `owner_pid`.
  """
  @spec register(pid(), module(), atom() | :ets.tid() | :shared, pid()) :: :ok
  def register(pid, table, physical, owner_pid) do
    true = :ets.insert(@registry, {{pid, table}, physical, owner_pid})
    :ok
  end

  @impl true
  def init(:ok) do
    :ets.new(@registry, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{free: %{}, lent: %{}, monitored: MapSet.new(), next: %{}}}
  end

  @impl true
  def handle_call({:checkout_mnesia, table, owner_pid}, _from, state) do
    state = watch(state, owner_pid)

    case Map.get(state.free, table, []) do
      [name | _rest] -> lend(state, name, table, owner_pid)
      [] -> create_and_lend(state, table, owner_pid)
    end
  end

  def handle_call({:monitor, owner_pid}, _from, state) do
    {:reply, :ok, watch(state, owner_pid)}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, owner_pid, _reason}, state) do
    :ets.match_delete(@registry, {:_, :_, owner_pid})

    {returned, lent} =
      Enum.split_with(state.lent, fn {_name, {_table, pid}} -> pid == owner_pid end)

    free = Enum.reduce(returned, state.free, &return_to_pool/2)
    monitored = MapSet.delete(state.monitored, owner_pid)

    {:noreply, %{state | free: free, lent: Map.new(lent), monitored: monitored}}
  end

  def handle_info(message, state) do
    Logger.debug("ActiveMemory.Sandbox.Server ignored an unexpected message",
      unexpected_message: inspect(message)
    )

    {:noreply, state}
  end

  defp create_and_lend(state, table, owner_pid) do
    number = Map.get(state.next, table, 1)
    name = Module.concat([table, Sandbox, Integer.to_string(number)])
    state = %{state | next: Map.put(state.next, table, number + 1)}

    case ensure_table(name, table) do
      :ok -> lend(state, name, table, owner_pid)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp drop_from_pool(state, name, table, reason) do
    log_dropped(name, reason)
    %{state | free: Map.update(state.free, table, [], &List.delete(&1, name))}
  end

  # A pool table can outlive the VM that made it when the node keeps its schema
  # on disc, so one that already exists is reused only if its fields still match.
  defp ensure_table(name, table) do
    attributes = table.__attributes__(:query_fields)

    case :mnesia.create_table(name, pool_options(table, attributes)) do
      {:atomic, :ok} ->
        wait_for(name)

      {:aborted, {:already_exists, ^name}} ->
        case :mnesia.table_info(name, :attributes) do
          ^attributes -> wait_for(name)
          _changed -> recreate_table(name, table)
        end

      {:aborted, reason} ->
        {:error, reason}
    end
  end

  # A table leaves the free list only once it has been cleared, so a failed
  # clear never hands out a table that still holds another test's records.
  defp lend(state, name, table, owner_pid) do
    case :mnesia.clear_table(name) do
      {:atomic, :ok} ->
        free = Map.update(state.free, table, [], &List.delete(&1, name))
        lent = Map.put(state.lent, name, {table, owner_pid})
        {:reply, {:ok, name}, %{state | free: free, lent: lent}}

      {:aborted, reason} ->
        {:reply, {:error, reason}, drop_from_pool(state, name, table, reason)}
    end
  end

  defp log_dropped(name, reason) do
    Logger.warning("ActiveMemory.Sandbox dropped a Mnesia pool table it could not clear",
      table: inspect(name),
      reason: inspect(reason)
    )
  end

  # Local RAM copies only, whatever the real table uses, with the real table's
  # type and indexes. record_name keeps records tagged with the table module, so
  # every match pattern the adapter builds works unchanged.
  defp pool_options(table, attributes) do
    table.__attributes__(:table_options)
    |> Keyword.take([:index, :type])
    |> Keyword.merge(attributes: attributes, record_name: table, ram_copies: [node()])
  end

  defp recreate_table(name, table) do
    case :mnesia.delete_table(name) do
      {:atomic, :ok} -> ensure_table(name, table)
      {:aborted, reason} -> {:error, reason}
    end
  end

  # Cleared now so the records don't sit in memory until the next checkout. A
  # table that can't be cleared is dropped from the pool rather than crashing
  # this process, which would take every running test's checkouts with it.
  defp return_to_pool({name, {table, _owner_pid}}, free) do
    case :mnesia.clear_table(name) do
      {:atomic, :ok} ->
        Map.update(free, table, [name], &[name | &1])

      {:aborted, reason} ->
        log_dropped(name, reason)
        free
    end
  end

  defp wait_for(name) do
    case :mnesia.wait_for_tables([name], @table_wait_timeout) do
      :ok -> :ok
      {:timeout, tables} -> {:error, {:timeout, tables}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp watch(%{monitored: monitored} = state, owner_pid) do
    case MapSet.member?(monitored, owner_pid) do
      true ->
        state

      false ->
        Process.monitor(owner_pid)
        %{state | monitored: MapSet.put(monitored, owner_pid)}
    end
  end
end
