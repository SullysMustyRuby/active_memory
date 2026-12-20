defmodule ActiveMemory.Sandbox.Server do
  @moduledoc false
  # Owns the sandbox registry, which maps `{pid, table}` to the physical table
  # that pid uses, and the pool of Mnesia tables that Mnesia checkouts come from.
  # When a checkout's owner exits, it removes the owner's registry rows and
  # returns the owner's Mnesia tables to the pool. Started by
  # `ActiveMemory.Sandbox.start/1` under `ActiveMemory.Supervisor`; production
  # never starts it.
  #
  # ETS checkouts write their own registry rows and only call this process to
  # have their owner monitored. Mnesia checkouts go through it because creating
  # a Mnesia table is a schema transaction and the pool is shared state.

  use GenServer

  @registry ActiveMemory.Sandbox.Registry
  @table_wait_timeout 5_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Take a cleared Mnesia table for `table` from the pool, creating one when the
  pool has none free, and lend it to `owner_pid` until it exits.
  """
  @spec checkout_mnesia(module(), pid()) :: atom()
  def checkout_mnesia(table, owner_pid) do
    case GenServer.call(__MODULE__, {:checkout_mnesia, table, owner_pid}) do
      {:ok, name} ->
        name

      {:error, reason} ->
        raise "could not check out a Mnesia table for #{inspect(table)}: #{inspect(reason)}"
    end
  end

  @spec monitor(pid()) :: :ok
  def monitor(owner_pid), do: GenServer.call(__MODULE__, {:monitor, owner_pid})

  @impl true
  def init(:ok) do
    :ets.new(@registry, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{free: %{}, lent: %{}, monitored: MapSet.new(), next: %{}}}
  end

  @impl true
  def handle_call({:checkout_mnesia, table, owner_pid}, _from, state) do
    state = watch(state, owner_pid)

    case take_free(state, table) do
      {:ok, name, state} -> lend(state, name, table, owner_pid)
      :none -> create_and_lend(state, table, owner_pid)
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

    free =
      Enum.reduce(returned, state.free, fn {name, {table, _pid}}, free ->
        # Cleared now so the records don't sit in memory until the next checkout.
        {:atomic, :ok} = :mnesia.clear_table(name)
        Map.update(free, table, [name], &[name | &1])
      end)

    monitored = MapSet.delete(state.monitored, owner_pid)
    {:noreply, %{state | free: free, lent: Map.new(lent), monitored: monitored}}
  end

  defp create_and_lend(state, table, owner_pid) do
    number = Map.get(state.next, table, 1)
    name = Module.concat([table, Sandbox, Integer.to_string(number)])

    case ensure_table(name, table) do
      :ok ->
        lend(%{state | next: Map.put(state.next, table, number + 1)}, name, table, owner_pid)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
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
          ^attributes ->
            wait_for(name)

          _changed ->
            {:atomic, :ok} = :mnesia.delete_table(name)
            ensure_table(name, table)
        end

      {:aborted, reason} ->
        {:error, reason}
    end
  end

  defp lend(state, name, table, owner_pid) do
    case :mnesia.clear_table(name) do
      {:atomic, :ok} ->
        {:reply, {:ok, name}, %{state | lent: Map.put(state.lent, name, {table, owner_pid})}}

      {:aborted, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # Local RAM copies only, whatever the real table uses, with the real table's
  # type and indexes. record_name keeps records tagged with the table module, so
  # every match pattern the adapter builds works unchanged.
  defp pool_options(table, attributes) do
    table.__attributes__(:table_options)
    |> Keyword.take([:index, :type])
    |> Keyword.merge(attributes: attributes, record_name: table, ram_copies: [node()])
  end

  defp take_free(state, table) do
    case Map.get(state.free, table, []) do
      [] -> :none
      [name | rest] -> {:ok, name, %{state | free: Map.put(state.free, table, rest)}}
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
