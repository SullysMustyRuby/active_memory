defmodule ActiveMemory.Sandbox do
  @moduledoc """
  Per-test table isolation, so tests that write through an application's store
  can run `async: true`.

  Start the sandbox once, in `test/test_helper.exs`:

      ActiveMemory.Sandbox.start()
      ExUnit.start()

  Then check out the tables a test uses:

      setup do
        ActiveMemory.Sandbox.checkout(MyApp.Tokens.Store)
      end

  A checkout is a private, empty table owned by the test process: a new ETS
  table, or a Mnesia table from a pool the sandbox keeps, so Mnesia tests run
  against real Mnesia. Every call the test makes through the normal API
  (`MyApp.Tokens.Store.write/1`, `MyApp.ActiveRepo.one/2`, and so on) goes to
  it. When the test process exits, an ETS checkout is deleted and a Mnesia
  checkout is cleared and returned to the pool.

  Processes started from the test with `Task`, and LiveView test processes,
  carry the test's pid in `$callers` and use the same checkout. Any other
  process needs `allow/2`. A process that uses a Mnesia checkout keeps it until
  it exits, even after the test that checked it out has finished: the table only
  goes back to the pool when every process that used it is gone, so it is never
  shared with another test. An ETS checkout is always `:public`, whatever access
  the table declares, so those processes can write to it.

  ## A process with no checkout

  By default it raises `ActiveMemory.Sandbox.NoCheckoutError`, so a test that
  forgot to check out fails instead of reading another test's records. To adopt
  the sandbox gradually, start it with `on_missing_checkout: :shared`: a process
  with no checkout then uses the real table, as it would without the sandbox.

  A test that needs the real table, for example to exercise the running `Store`
  process, calls `shared/1` and runs `async: false`.

  ## What stays shared

  The `Store` and `ActiveRepo` processes always use the real tables, so seeds,
  `before_init`, `reload_seeds/0`, `state/0` and the TTL sweep act on them, not on
  a checkout. Reads in a checkout still never return an expired record.

  ## Telemetry

  `[:active_memory, :sandbox, :pool_table_dropped]` is emitted, with measurement
  `%{count: 1}`, when a Mnesia pool table could not be created or cleared and was
  taken out of the pool. Metadata: `:table` (the table module), `:pool_table`
  (the pool table's name), `:reason` (`:create_failed` or `:clear_failed`, a
  fixed set that is safe to tag a metric with) and `:error` (Mnesia's own error
  term). The checkout that hit it raises; later checkouts use a new pool table.

  Projects that never call `start/1` see no change.
  """

  alias ActiveMemory.Sandbox.{NoCheckoutError, Server}

  @mode_key {__MODULE__, :on_missing_checkout}
  @ets_access [:public, :protected, :private]
  @modes [:raise, :shared]

  @doc false
  # Called by a Store or ActiveRepo process as it starts: the process that owns
  # the real tables keeps using them whatever the sandbox does.
  @spec __use_shared__(list(module())) :: :ok
  def __use_shared__(tables) do
    Enum.each(tables, &Process.put({__MODULE__, &1}, :shared))
  end

  @doc """
  Let `allowed_pid` use the calling process's checkout of `target`.

  For processes that don't carry the caller's pid in `$callers`. `target` is a
  `Store`, an `ActiveRepo` or a `Table`, and the caller must have checked it out.
  The allowance ends when the caller exits.

      ActiveMemory.Sandbox.allow(MyApp.Tokens.Store, worker_pid)
  """
  @spec allow(module(), pid()) :: :ok
  def allow(target, allowed_pid) do
    ensure_started!()
    owner_pid = self()
    # Monitored first, so the rows are cleaned up even if a later table raises.
    :ok = Server.monitor(owner_pid)

    Enum.each(tables!(target), fn table ->
      grant = %{pid: allowed_pid, owner: owner_pid, table: table}
      :ok = share_checkout(grant, checkout_of!(owner_pid, table))
    end)
  end

  @doc """
  Give the calling process a private, empty copy of each table of `target`.

  `target` is a `Store`, an `ActiveRepo` (all its tables) or a `Table`. Returns
  `:ok`, so it can be the last expression of a `setup` block.
  """
  @spec checkout(module()) :: :ok
  def checkout(target) do
    ensure_started!()
    owner_pid = self()
    # Monitored first, so a checkout made before a later table raises is still
    # cleaned up when the owner exits.
    :ok = Server.monitor(owner_pid)

    Enum.each(tables!(target), fn table ->
      physical = new_table(table)
      Process.put({__MODULE__, table}, physical)
      :ok = Server.register(%{pid: owner_pid, owner: owner_pid, table: table, physical: physical})
    end)
  end

  @doc false
  # The physical table that `table` names for the calling process. Without the
  # sandbox this is `table` itself.
  @spec resolve(module()) :: module() | :ets.tid()
  def resolve(table) do
    case :persistent_term.get(@mode_key, nil) do
      nil -> table
      mode -> find(table, mode)
    end
  end

  @doc """
  Make the calling process use the real tables of `target`, not a checkout.

  For a test that exercises the running `Store` process or the shared seeds.
  Such a test module runs `async: false`.
  """
  @spec shared(module()) :: :ok
  def shared(target) do
    ensure_started!()
    owner_pid = self()
    :ok = Server.monitor(owner_pid)

    Enum.each(tables!(target), fn table ->
      Process.put({__MODULE__, table}, :shared)
      :ok = Server.register(%{pid: owner_pid, owner: owner_pid, table: table, physical: :shared})
    end)
  end

  @doc """
  Turn the sandbox on for this VM. Call it once, from `test/test_helper.exs`.

  ## Options

    * `:on_missing_checkout` - `:raise` (the default) raises
      `ActiveMemory.Sandbox.NoCheckoutError` when a process uses a table it has
      not checked out; `:shared` uses the real table instead.
  """
  @spec start(keyword()) :: :ok
  def start(opts \\ []) do
    mode = Keyword.get(opts, :on_missing_checkout, :raise)

    unless mode in @modes do
      raise ArgumentError,
            "expected :on_missing_checkout to be one of #{inspect(@modes)}, got: #{inspect(mode)}"
    end

    :ok = start_server()
    :persistent_term.put(@mode_key, mode)
  end

  @doc false
  # Turns the sandbox off again. For the sandbox's own tests, which must leave
  # the VM as they found it.
  @spec stop() :: :ok
  def stop do
    :persistent_term.erase(@mode_key)
    _ = Supervisor.terminate_child(ActiveMemory.Supervisor, Server)
    _ = Supervisor.delete_child(ActiveMemory.Supervisor, Server)
    :ok
  end

  defp checkout_of!(owner_pid, table) do
    case Server.lookup(owner_pid, table) do
      {:ok, physical, ^owner_pid} ->
        physical

      _none ->
        raise ArgumentError,
              "#{inspect(owner_pid)} has no checkout of #{inspect(table)} to allow; " <>
                "call ActiveMemory.Sandbox.allow/2 from the process that checked it out"
    end
  end

  defp ensure_started! do
    unless :persistent_term.get(@mode_key, nil) do
      raise ArgumentError,
            "the ActiveMemory sandbox is not started; call ActiveMemory.Sandbox.start/1 " <>
              "in test/test_helper.exs"
    end
  end

  defp find(table, mode) do
    case Process.get({__MODULE__, table}) do
      nil -> find_registered(table, [self() | Process.get(:"$callers", [])], mode)
      found -> physical(found, table)
    end
  end

  defp find_registered(table, [], :raise), do: raise(NoCheckoutError, table: table)

  defp find_registered(table, [], :shared), do: table

  defp find_registered(table, [pid | pids], mode) do
    case Server.lookup(pid, table) do
      {:ok, found, owner_pid} ->
        case reach(table, %{pid: pid, owner: owner_pid, physical: found}) do
          {:ok, reached} -> physical(reached, table)
          :gone -> find_registered(table, pids, mode)
        end

      :error ->
        case uses_shared?(pid, table) do
          true -> table
          false -> find_registered(table, pids, mode)
        end
    end
  end

  defp new_table(table) do
    case table.__attributes__(:adapter) do
      ActiveMemory.Adapters.Ets ->
        # Unnamed and without an heir: the table id is all the sandbox needs, and
        # a checkout must die with its test. Always :public: the test process owns
        # the checkout, so under :protected or :private the tasks it starts could
        # not write to it, where the real table's owner is the Store.
        options = Enum.reject(table.__attributes__(:table_options), &(&1 in @ets_access))
        :ets.new(table, [:public | options])

      ActiveMemory.Adapters.Mnesia ->
        Server.checkout_mnesia(table, self())

      adapter ->
        raise ArgumentError,
              "the sandbox does not support the #{inspect(adapter)} adapter: #{inspect(table)}"
    end
  end

  defp physical(:shared, table), do: table

  defp physical(physical, _table), do: physical

  # A Mnesia checkout's table, named by an atom. An ETS checkout is a table id,
  # and :shared means the real table.
  defp pool_table?(physical), do: is_atom(physical) and physical != :shared

  # The caller found `row` in the registry under `row.pid`. Its own row, an ETS
  # table or the real table can be used as it is. A Mnesia table reached through
  # another process makes the caller a holder first, which fails if the table is
  # no longer lent to the same owner.
  defp reach(_table, %{pid: pid, physical: found}) when pid == self(), do: {:ok, found}

  defp reach(table, %{owner: owner_pid, physical: found}) do
    case pool_table?(found) do
      false ->
        {:ok, found}

      true ->
        holding = %{pid: self(), owner: owner_pid, table: table, physical: found}

        case Server.hold(holding) do
          :ok ->
            Process.put({__MODULE__, table}, found)
            {:ok, found}

          :gone ->
            :gone
        end
    end
  end

  defp restart_server do
    case Supervisor.restart_child(ActiveMemory.Supervisor, Server) do
      {:ok, _pid} -> :ok
      {:error, :running} -> :ok
      {:error, reason} -> raise "could not start the ActiveMemory sandbox: #{inspect(reason)}"
    end
  end

  # allow/2 for one table: a Mnesia table makes the allowed process a holder, so
  # the table stays out of the pool until it exits too.
  defp share_checkout(grant, physical) do
    case pool_table?(physical) do
      true ->
        case Server.hold(Map.put(grant, :physical, physical)) do
          :ok -> :ok
          :gone -> raise ArgumentError, "the checkout of #{inspect(grant.table)} has ended"
        end

      false ->
        Server.register(Map.put(grant, :physical, physical))
    end
  end

  defp start_server do
    case Supervisor.start_child(ActiveMemory.Supervisor, Server) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, :already_present} -> restart_server()
      {:error, reason} -> raise "could not start the ActiveMemory sandbox: #{inspect(reason)}"
    end
  end

  defp tables!(target) do
    Code.ensure_loaded!(target)

    cond do
      function_exported?(target, :__tables__, 0) -> target.__tables__()
      function_exported?(target, :__table__, 0) -> [target.__table__()]
      function_exported?(target, :__attributes__, 1) -> [target]
      true -> raise ArgumentError, "not a Store, an ActiveRepo or a Table: #{inspect(target)}"
    end
  end

  # A Store or ActiveRepo process marks itself shared in its own dictionary, which
  # can start before the sandbox and its registry exist. Tasks it spawns (seeding
  # runs in tasks) carry it in $callers, so look in its dictionary too. Reached
  # only when the registry has nothing for `pid`, so only in sandboxed tests.
  # Process.info/2 raises for a pid on another node, and a store on another node
  # does not own this node's tables, so such a caller is skipped.
  defp uses_shared?(pid, _table) when node(pid) != node(), do: false

  defp uses_shared?(pid, table) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> {{__MODULE__, table}, :shared} in dictionary
      nil -> false
    end
  end
end
