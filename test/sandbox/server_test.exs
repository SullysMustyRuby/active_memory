defmodule ActiveMemory.Sandbox.ServerTest do
  # Starts and stops the sandbox, which is VM-wide.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ActiveMemory.Adapters.Mnesia
  alias ActiveMemory.Sandbox
  alias ActiveMemory.Sandbox.Server
  alias Test.Support.People.Person
  alias Test.Support.SandboxHelper

  setup do
    :ok = Sandbox.start()
    on_exit(&Sandbox.stop/0)
    :ok
  end

  describe "register/1 and lookup/2" do
    test "lookup/2 returns what register/1 recorded" do
      owner_pid = self()
      :ok = register(owner_pid, :a_physical_table)

      assert {:ok, :a_physical_table, ^owner_pid} = Server.lookup(owner_pid, SomeTable)
    end

    test "lookup/2 returns :error for a pid and table never registered" do
      assert :error = Server.lookup(self(), SomeTable)
    end
  end

  describe "handle_continue/2" do
    test "deletes pool tables left by an earlier server, so none is handed out again" do
      :ok = Sandbox.checkout(Person)
      stale = Sandbox.resolve(Person)

      restart_server()

      refute stale in :mnesia.system_info(:tables)
    end

    test "leaves a table the sandbox did not create, whatever it is called" do
      lookalike = Module.concat([Person, ActiveMemorySandbox, "0_1"])
      create_foreign_table(lookalike)

      restart_server()

      assert lookalike in :mnesia.system_info(:tables)
    end

    test "leaves a pool table another node created" do
      others = Module.concat([Person, ActiveMemorySandbox, "0_2"])
      create_foreign_table(others, user_properties: [{:active_memory_sandbox, :other@host}])

      restart_server()

      assert others in :mnesia.system_info(:tables)
    end

    test "a process holding a table from before a restart gets an error, and the name is not lent again" do
      test_pid = self()

      {:ok, worker} =
        Task.start(fn ->
          Process.delete(:"$callers")
          :ok = Sandbox.checkout(Person)
          send(test_pid, {:checked_out, Sandbox.resolve(Person)})

          receive do
            :write ->
              written = Mnesia.write(%Person{first: "orphan", last: "sandboxed"}, Person)
              send(test_pid, {:wrote, written})
          end
        end)

      on_exit(fn -> Process.exit(worker, :kill) end)
      assert_receive {:checked_out, old_name}

      restart_server()

      :ok = Sandbox.checkout(Person)
      refute Sandbox.resolve(Person) == old_name

      send(worker, :write)
      assert_receive {:wrote, {:error, _no_table}}
      assert [] == Mnesia.all(Person)
    end
  end

  describe "checkout_mnesia/2" do
    test "fails, leaving the table, when its name is taken by a table it did not create" do
      %{run: run} = :sys.get_state(Server)
      taken = Module.concat([Person, ActiveMemorySandbox, "#{run}_1"])
      create_foreign_table(taken)

      # capture_log keeps the drop warning out of the test output.
      capture_log(fn ->
        assert_raise RuntimeError, ~r/create_failed/, fn -> Sandbox.checkout(Person) end
      end)

      assert taken in :mnesia.system_info(:tables)
    end
  end

  describe "hold/1" do
    test "replies :gone for a table lent to another owner, and records nothing" do
      :ok = Sandbox.checkout(Person)
      name = Sandbox.resolve(Person)
      stranger = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(stranger, :kill) end)

      holding = %{pid: stranger, owner: stranger, table: Person, physical: name}

      assert :gone = Server.hold(holding)
      assert :error = Server.lookup(stranger, Person)
    end
  end

  describe "handle_info/2" do
    test "removes an exited process's own registry rows" do
      :ok = Sandbox.checkout(Person)
      {:ok, worker} = Task.start(fn -> receive(do: (:stop -> :ok)) end)
      :ok = Sandbox.allow(Person, worker)
      assert {:ok, _name, _owner} = Server.lookup(worker, Person)

      send(worker, :stop)
      :ok = SandboxHelper.await_exit_handled(worker)

      assert :error = Server.lookup(worker, Person)
    end

    test "keeps running, with its registry, after an unexpected message" do
      owner_pid = self()
      :ok = register(owner_pid, :a_physical_table)
      server_pid = Process.whereis(Server)

      # capture_log keeps the server's debug line out of the output; it comes from
      # another process, so the assertions below don't depend on capturing it.
      capture_log(fn ->
        send(server_pid, :unexpected)
        # A call from this process is handled after the message it sent first.
        _state = :sys.get_state(server_pid)
      end)

      assert server_pid == Process.whereis(Server)
      assert {:ok, :a_physical_table, ^owner_pid} = Server.lookup(owner_pid, SomeTable)
    end

    test "drops a pool table it cannot clear, with a telemetry event" do
      test_pid = self()
      handler = {__MODULE__, :pool_table_dropped}

      :ok =
        :telemetry.attach(
          handler,
          [:active_memory, :sandbox, :pool_table_dropped],
          &__MODULE__.forward_dropped/4,
          test_pid
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      # The owner deletes its pool table, so returning it on exit fails to clear.
      task =
        Task.async(fn ->
          :ok = Sandbox.checkout(Person)
          name = Sandbox.resolve(Person)
          {:atomic, :ok} = :mnesia.delete_table(name)
          name
        end)

      # The telemetry event is the assertion: the server's warning comes from
      # another process, and capturing that isn't reliable on every Elixir/OTP
      # version. capture_log only keeps the warning out of the test output.
      capture_log(fn ->
        dropped_name = Task.await(task)

        assert_receive {:dropped, %{count: 1},
                        %{table: Person, pool_table: ^dropped_name, reason: :clear_failed}}

        send(self(), {:dropped_name, dropped_name})
      end)

      assert_received {:dropped_name, dropped_name}

      :ok = Sandbox.checkout(Person)
      refute Sandbox.resolve(Person) == dropped_name
    end
  end

  # A named function, so :telemetry doesn't warn about a local handler.
  def forward_dropped(_event, measurements, metadata, test_pid) do
    send(test_pid, {:dropped, measurements, metadata})
  end

  # A table this node's sandbox did not create: by default with no pool
  # property, as an application's own table would be.
  defp create_foreign_table(name, options \\ []) do
    options = Keyword.merge([attributes: [:key, :value], ram_copies: [node()]], options)
    {:atomic, :ok} = :mnesia.create_table(name, options)
    on_exit(fn -> :mnesia.delete_table(name) end)
  end

  defp restart_server do
    :ok = Supervisor.terminate_child(ActiveMemory.Supervisor, Server)
    {:ok, _pid} = Supervisor.restart_child(ActiveMemory.Supervisor, Server)
    # A call is handled only after handle_continue/2 has run.
    :ok = Server.monitor(self())
  end

  defp register(owner_pid, physical) do
    Server.register(%{pid: owner_pid, owner: owner_pid, table: SomeTable, physical: physical})
  end
end
