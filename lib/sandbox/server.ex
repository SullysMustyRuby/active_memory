defmodule ActiveMemory.Sandbox.Server do
  @moduledoc false
  # Owns the sandbox registry, which maps `{pid, table}` to the physical table
  # that pid uses, and the pool of Mnesia table names that Mnesia checkouts come
  # from. When a checkout's owner exits, it removes the owner's registry rows and
  # returns the owner's Mnesia tables to the pool. Started by
  # `ActiveMemory.Sandbox.start/1` under `ActiveMemory.Supervisor`; production
  # never starts it.
  #
  # Everything slow runs in the caller's process. The registry is read and
  # written through `register/1` and `lookup/2`, and `checkout_mnesia/2` only asks
  # this process to reserve a table name, then creates and clears the table
  # itself. The callbacks here are map updates, plus one clear_table per returned
  # table on an owner's exit.

  use GenServer

  require Logger

  @dropped_event [:active_memory, :sandbox, :pool_table_dropped]
  @registry ActiveMemory.Sandbox.Registry
  @table_wait_timeout 5_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Lend `owner_pid` a cleared Mnesia table for `table`, from the pool or newly
  created, until it exits. Runs in the caller's process: only the name is
  reserved through the server.
  """
  @spec checkout_mnesia(module(), pid()) :: atom()
  def checkout_mnesia(table, owner_pid) do
    {action, name} = GenServer.call(__MODULE__, {:reserve_mnesia, table, owner_pid})

    with {:create, :ok} <- {:create, prepare(action, name, table)},
         {:clear, {:atomic, :ok}} <- {:clear, :mnesia.clear_table(name)} do
      name
    else
      {:create, {:error, error}} ->
        drop_and_raise(%{table: table, pool_table: name, reason: :create_failed, error: error})

      {:clear, {:aborted, error}} ->
        drop_and_raise(%{table: table, pool_table: name, reason: :clear_failed, error: error})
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
  Record that `:pid` uses `:physical` for `:table` until `:owner` exits. Runs in
  the caller's process; the caller also calls `monitor/1` for the owner.
  """
  @spec register(%{
          pid: pid(),
          owner: pid(),
          table: module(),
          physical: atom() | :ets.tid() | :shared
        }) :: :ok
  def register(%{pid: pid, owner: owner_pid, table: table, physical: physical}) do
    true = :ets.insert(@registry, {{pid, table}, physical, owner_pid})
    :ok
  end

  @impl true
  def init(:ok) do
    :ets.new(@registry, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{free: %{}, lent: %{}, monitored: MapSet.new(), next: %{}}}
  end

  @impl true
  def handle_call({:reserve_mnesia, table, owner_pid}, _from, state) do
    state = watch(state, owner_pid)

    {reply, state} =
      case Map.get(state.free, table, []) do
        [name | rest] ->
          {{:reuse, name}, %{state | free: Map.put(state.free, table, rest)}}

        [] ->
          number = Map.get(state.next, table, 1)
          name = Module.concat([table, Sandbox, Integer.to_string(number)])
          {{:create, name}, %{state | next: Map.put(state.next, table, number + 1)}}
      end

    {_action, name} = reply
    {:reply, reply, %{state | lent: Map.put(state.lent, name, {table, owner_pid})}}
  end

  def handle_call({:drop_mnesia, %{pool_table: name} = drop}, _from, state) do
    report_dropped(drop)
    # Map.delete, not Map.fetch!: after a restart this server no longer knows the
    # name, and it still reports the drop rather than crashing.
    {:reply, :ok, %{state | lent: Map.delete(state.lent, name)}}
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

  # A pool table can outlive the VM that made it when the node keeps its schema
  # on disc, so one that already exists is reused only if its fields still match.
  defp create_table(name, table) do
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

  # Runs in the checking-out process: reports the drop through the server, which
  # forgets the reserved name, then fails the checkout.
  defp drop_and_raise(%{table: table, reason: reason, error: error} = drop) do
    :ok = GenServer.call(__MODULE__, {:drop_mnesia, drop})

    raise "could not check out a Mnesia table for #{inspect(table)}: " <>
            "#{reason} #{inspect(error)}"
  end

  # Local RAM copies only, whatever the real table uses, with the real table's
  # type and indexes. record_name keeps records tagged with the table module, so
  # every match pattern the adapter builds works unchanged.
  defp pool_options(table, attributes) do
    table.__attributes__(:table_options)
    |> Keyword.take([:index, :type])
    |> Keyword.merge(attributes: attributes, record_name: table, ram_copies: [node()])
  end

  defp prepare(:reuse, _name, _table), do: :ok

  # A table that fails part-way is deleted, so the name it leaves behind is not a
  # half-made table the next run would have to recreate.
  defp prepare(:create, name, table) do
    case create_table(name, table) do
      :ok ->
        :ok

      {:error, reason} ->
        _ = :mnesia.delete_table(name)
        {:error, reason}
    end
  end

  defp recreate_table(name, table) do
    case :mnesia.delete_table(name) do
      {:atomic, :ok} -> create_table(name, table)
      {:aborted, reason} -> {:error, reason}
    end
  end

  # A dropped pool table is logged with its name and counted with a telemetry
  # event, so a test suite that keeps losing pool tables can be seen and alerted on.
  # :reason is a fixed set (:create_failed or :clear_failed), safe to tag a metric
  # with; :error is Mnesia's own term, for the log and for debugging only.
  defp report_dropped(%{table: table, pool_table: name, reason: reason, error: error}) do
    Logger.warning("ActiveMemory.Sandbox dropped a Mnesia pool table it could not prepare",
      pool_table: inspect(name),
      reason: reason,
      error: inspect(error)
    )

    :telemetry.execute(@dropped_event, %{count: 1}, %{
      table: table,
      pool_table: name,
      reason: reason,
      error: error
    })
  end

  # Cleared now so the records don't sit in memory until the next checkout, which
  # clears it again. A table that can't be cleared is dropped from the pool rather
  # than crashing this process, which would take every running test's checkouts
  # with it.
  defp return_to_pool({name, {table, _owner_pid}}, free) do
    case :mnesia.clear_table(name) do
      {:atomic, :ok} ->
        Map.update(free, table, [name], &[name | &1])

      {:aborted, error} ->
        report_dropped(%{table: table, pool_table: name, reason: :clear_failed, error: error})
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
