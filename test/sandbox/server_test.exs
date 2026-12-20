defmodule ActiveMemory.Sandbox.ServerTest do
  # Starts and stops the sandbox, which is VM-wide.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ActiveMemory.Sandbox
  alias ActiveMemory.Sandbox.Server
  alias Test.Support.People.Person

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

      :ok = Supervisor.terminate_child(ActiveMemory.Supervisor, Server)
      {:ok, _pid} = Supervisor.restart_child(ActiveMemory.Supervisor, Server)
      # A call is handled only after handle_continue/2 has run.
      :ok = Server.monitor(self())

      refute stale in :mnesia.system_info(:tables)
    end
  end

  describe "handle_info/2" do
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

  defp register(owner_pid, physical) do
    Server.register(%{pid: owner_pid, owner: owner_pid, table: SomeTable, physical: physical})
  end
end
