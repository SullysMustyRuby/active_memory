defmodule ActiveMemory.Sandbox.Server do
  @moduledoc false
  # Owns the sandbox registry, which maps `{pid, table}` to the physical table
  # that pid uses, and the pool of Mnesia tables that Mnesia checkouts come from.
  # Started by `ActiveMemory.Sandbox.start/1` under `ActiveMemory.Supervisor`;
  # production never starts it.
  #
  # A lent Mnesia table has one owner, the process that checked it out, and a set
  # of holders: the owner, every process given `allow/2`, and every task that has
  # reached it through `$callers`. It goes back to the pool only when its last
  # holder exits, so a process that outlives its test keeps an orphaned table
  # nobody else is given, and can never write into another test's checkout.
  #
  # Everything slow runs in the caller's process. The registry is read and
  # written through `register/1` and `lookup/2`, and `checkout_mnesia/2` only asks
  # this process to reserve a table name, then creates and clears the table
  # itself. The callbacks here are map updates, plus one clear_table per table
  # returned when its last holder exits, and deleting stale pool tables at start.
  #
  # Every pool table carries the Mnesia user property {:active_memory_sandbox,
  # node()}, naming the node that created it, and this module deletes only tables
  # that carry it with its own node. An application table is never deleted,
  # whatever it is called, and neither is another node's pool table: table
  # definitions live in the schema every node shares, so a node starting its
  # sandbox sees, and could delete, a pool table another node is lending. Pool
  # names hold a number unique to each server run,
  # `Person.ActiveMemorySandbox.<run>_<n>`, so a name a test cached before a
  # restart never names a table lent after it.

  use GenServer

  require Logger

  @dropped_event [:active_memory, :sandbox, :pool_table_dropped]
  @exit_wait_timeout 1_000
  @registry ActiveMemory.Sandbox.Registry
  @table_wait_timeout 5_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Return once this server has handled `pid`'s exit, or at once if it is not
  watching `pid`. For tests: the server learns of an exit from a monitor, and no
  message a test sends is ordered after that `:DOWN`, so the reply is the only
  way to know the exit has been handled. Exits the caller if `pid` has not exited
  within a second.
  """
  @spec await_exit_handled(pid()) :: :ok
  def await_exit_handled(pid),
    do: GenServer.call(__MODULE__, {:await_exit_handled, pid}, @exit_wait_timeout)

  @doc """
  Lend `owner_pid` a cleared Mnesia table for `table`, from the pool or newly
  created, until it and every holder have exited. Runs in the caller's process:
  only the name is reserved through the server.
  """
  @spec checkout_mnesia(module(), pid()) :: atom()
  def checkout_mnesia(table, owner_pid) do
    {action, name} = GenServer.call(__MODULE__, {:reserve_mnesia, table, owner_pid})

    with {:create, :ok} <- {:create, prepare(action, %{name: name, table: table})},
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
  Make `:pid` a holder of the Mnesia table `:physical` that `:owner` checked out,
  and record that `:pid` uses it for `:table`. Returns `:gone` when that table is
  no longer lent to `:owner`, which happens when the owner and every holder have
  exited, so a late lookup can never be handed another test's table.
  """
  @spec hold(%{pid: pid(), owner: pid(), table: module(), physical: atom()}) :: :ok | :gone
  def hold(holding), do: GenServer.call(__MODULE__, {:hold, holding})

  @doc """
  The physical table `pid` uses for `table`, and the pid that checked it out.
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
  def monitor(pid), do: GenServer.call(__MODULE__, {:monitor, pid})

  @doc """
  Record that `:pid` uses `:physical` for `:table`, checked out by `:owner`. Runs
  in the caller's process; the caller also calls `monitor/1`. Not for a Mnesia
  table used by anyone but its owner: that goes through `hold/1`.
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
    run = System.unique_integer([:positive])
    state = %{free: %{}, lent: %{}, monitored: MapSet.new(), next: %{}, run: run, waiting: %{}}
    {:ok, state, {:continue, :delete_stale_pool_tables}}
  end

  # This node's pool tables left by an earlier server, after a crash or `stop/0`,
  # or by an earlier VM on a node that keeps its schema on disc, are deleted
  # before any checkout, so their records are not left in memory. A test from
  # before the restart that still writes to one gets {:error, _}, and its name is
  # never reused, because this run's names carry a new run number.
  @impl true
  def handle_continue(:delete_stale_pool_tables, state) do
    if :mnesia.system_info(:is_running) == :yes do
      :tables
      |> :mnesia.system_info()
      |> Enum.filter(&pool_table?/1)
      |> Enum.each(&discard_pool_table/1)
    end

    {:noreply, state}
  end

  @impl true
  def handle_call({:await_exit_handled, pid}, from, state) do
    case MapSet.member?(state.monitored, pid) do
      true ->
        waiting = Map.update(state.waiting, pid, [from], &[from | &1])
        {:noreply, %{state | waiting: waiting}}

      false ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:reserve_mnesia, table, owner_pid}, _from, state) do
    state = watch(state, owner_pid)

    {reply, state} =
      case Map.get(state.free, table, []) do
        [name | rest] ->
          {{:reuse, name}, %{state | free: Map.put(state.free, table, rest)}}

        [] ->
          number = Map.get(state.next, table, 1)
          name = Module.concat([table, ActiveMemorySandbox, "#{state.run}_#{number}"])
          {{:create, name}, %{state | next: Map.put(state.next, table, number + 1)}}
      end

    {_action, name} = reply
    lending = %{table: table, owner: owner_pid, holders: MapSet.new([owner_pid])}

    {:reply, reply, %{state | lent: Map.put(state.lent, name, lending)}}
  end

  def handle_call({:drop_mnesia, %{pool_table: name} = drop}, _from, state) do
    report_dropped(drop)
    # Map.delete, not Map.fetch!: after a restart this server no longer knows the
    # name, and it still reports the drop rather than crashing.
    {:reply, :ok, %{state | lent: Map.delete(state.lent, name)}}
  end

  # The row is written here, in the same callback that checks the lending, so no
  # owner exit can slip between the check and the write.
  def handle_call({:hold, holding}, _from, state) do
    %{pid: pid, owner: owner_pid, table: table, physical: name} = holding

    case Map.fetch(state.lent, name) do
      {:ok, %{owner: ^owner_pid, holders: holders} = lending} ->
        true = :ets.insert(@registry, {{pid, table}, name, owner_pid})
        lent = Map.put(state.lent, name, %{lending | holders: MapSet.put(holders, pid)})
        {:reply, :ok, %{watch(state, pid) | lent: lent}}

      _not_lent_to_owner ->
        {:reply, :gone, state}
    end
  end

  def handle_call({:monitor, pid}, _from, state) do
    {:reply, :ok, watch(state, pid)}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    # The exited process's own rows go, and so do rows it handed to others for an
    # ETS table (deleted with it) or the real table. Rows for a Mnesia table it
    # owned stay with their holders, who keep using it.
    :ets.match_delete(@registry, {{pid, :_}, :_, :_})

    :ets.select_delete(@registry, [
      {{:_, :"$1", pid}, [{:orelse, {:is_reference, :"$1"}, {:==, :"$1", :shared}}], [true]}
    ])

    {free, lent} =
      Enum.reduce(state.lent, {state.free, %{}}, fn {name, lending}, {free, lent} ->
        holders = MapSet.delete(lending.holders, pid)

        case MapSet.size(holders) do
          0 -> {return_to_pool(%{name: name, table: lending.table}, free), lent}
          _held -> {free, Map.put(lent, name, %{lending | holders: holders})}
        end
      end)

    {waiters, waiting} = Map.pop(state.waiting, pid, [])
    Enum.each(waiters, &GenServer.reply(&1, :ok))

    monitored = MapSet.delete(state.monitored, pid)
    {:noreply, %{state | free: free, lent: lent, monitored: monitored, waiting: waiting}}
  end

  def handle_info(message, state) do
    Logger.debug("ActiveMemory.Sandbox.Server ignored an unexpected message",
      unexpected_message: ActiveMemory.Redact.message_shape(message)
    )

    {:noreply, state}
  end

  # A pool table that already exists under this name is a leftover of a failed
  # creation: replace it rather than trust its configuration. A table under this
  # name that the sandbox did not create is left alone and fails the checkout.
  defp create_table(%{name: name, table: table} = pool) do
    attributes = table.__attributes__(:query_fields)

    case :mnesia.create_table(name, pool_options(table, attributes)) do
      {:atomic, :ok} -> wait_for(name)
      {:aborted, {:already_exists, ^name}} -> replace_existing(pool)
      {:aborted, reason} -> {:error, reason}
    end
  end

  # Only a table carrying the pool property is deleted, so a failed checkout or a
  # name collision can never delete an application's table.
  defp delete_pool_table(name) do
    case pool_table?(name) do
      true -> :mnesia.delete_table(name)
      false -> {:aborted, {:not_a_pool_table, name}}
    end
  end

  # A stale or half-made pool table that can't be deleted stays in memory until
  # the next server start. Nothing else would show it, so it is logged. One that
  # is already gone, or turns out not to be this node's, needs nothing.
  defp discard_pool_table(name) do
    case delete_pool_table(name) do
      {:atomic, :ok} ->
        :ok

      {:aborted, {:no_exists, ^name}} ->
        :ok

      {:aborted, {:not_a_pool_table, ^name}} ->
        :ok

      {:aborted, error} ->
        Logger.warning("ActiveMemory.Sandbox could not delete a Mnesia pool table",
          pool_table: inspect(name),
          error: inspect(error)
        )
    end
  end

  # Runs in the checking-out process: deletes the table if it was made, reports
  # the drop through the server, which forgets the reserved name, then fails the
  # checkout.
  defp drop_and_raise(%{table: table, pool_table: name, reason: reason, error: error} = drop) do
    :ok = discard_pool_table(name)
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
    |> Keyword.merge(
      attributes: attributes,
      record_name: table,
      ram_copies: [node()],
      user_properties: [pool_property()]
    )
  end

  # Read in one step rather than "listed, then read": a table can be deleted
  # between the two, and table_info/2 exits for a missing table, which would
  # crash this process and every running test's checkouts with it. A table that
  # no longer exists is not a pool table to delete.
  defp pool_table?(name) do
    pool_property() in :mnesia.table_info(name, :user_properties)
  catch
    :exit, {:aborted, {:no_exists, ^name, :user_properties}} -> false
  end

  defp pool_property, do: {:active_memory_sandbox, node()}

  defp prepare(:reuse, _pool), do: :ok

  # A pool table that fails part-way is deleted, so the name it leaves behind is
  # not a half-made table.
  defp prepare(:create, %{name: name} = pool) do
    case create_table(pool) do
      :ok ->
        :ok

      {:error, reason} ->
        :ok = discard_pool_table(name)
        {:error, reason}
    end
  end

  defp replace_existing(%{name: name} = pool) do
    case delete_pool_table(name) do
      {:atomic, :ok} -> create_table(pool)
      {:aborted, reason} -> {:error, reason}
    end
  end

  # A dropped pool table is logged with its name and counted with a telemetry
  # event, so a test suite that keeps losing pool tables can be seen and alerted on.
  # :reason is a fixed set (:create_failed or :clear_failed), safe to tag a metric
  # with; :error is Mnesia's own term, for the log and for debugging only.
  defp report_dropped(%{table: table, pool_table: name, reason: reason, error: error}) do
    Logger.warning(
      "ActiveMemory.Sandbox dropped a Mnesia pool table it could not create or clear",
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
  # clears it again. A table that can't be cleared is dropped from the pool and
  # deleted rather than crashing this process, which would take every running
  # test's checkouts with it.
  defp return_to_pool(%{name: name, table: table}, free) do
    case :mnesia.clear_table(name) do
      {:atomic, :ok} ->
        Map.update(free, table, [name], &[name | &1])

      {:aborted, error} ->
        report_dropped(%{table: table, pool_table: name, reason: :clear_failed, error: error})
        :ok = discard_pool_table(name)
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

  defp watch(%{monitored: monitored} = state, pid) do
    case MapSet.member?(monitored, pid) do
      true ->
        state

      false ->
        Process.monitor(pid)
        %{state | monitored: MapSet.put(monitored, pid)}
    end
  end
end
