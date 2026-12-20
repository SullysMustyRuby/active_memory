defmodule ActiveMemory.Sandbox.ServerTest do
  # Starts and stops the sandbox, which is VM-wide.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ActiveMemory.Sandbox
  alias ActiveMemory.Sandbox.Server

  setup do
    :ok = Sandbox.start()
    on_exit(&Sandbox.stop/0)
    :ok
  end

  describe "register/4 and lookup/2" do
    test "lookup/2 returns what register/4 recorded" do
      owner_pid = self()
      :ok = Server.register(owner_pid, SomeTable, :a_physical_table, owner_pid)

      assert {:ok, :a_physical_table, ^owner_pid} = Server.lookup(owner_pid, SomeTable)
    end

    test "lookup/2 returns :error for a pid and table never registered" do
      assert :error = Server.lookup(self(), SomeTable)
    end
  end

  describe "handle_info/2" do
    test "keeps running, with its registry, after an unexpected message" do
      owner_pid = self()
      :ok = Server.register(owner_pid, SomeTable, :a_physical_table, owner_pid)
      server_pid = Process.whereis(Server)

      log =
        capture_log(fn ->
          send(server_pid, :unexpected)
          # A call from this process is handled after the message it sent first.
          _state = :sys.get_state(server_pid)
        end)

      assert log =~ "ignored an unexpected message"

      assert server_pid == Process.whereis(Server)
      assert {:ok, :a_physical_table, ^owner_pid} = Server.lookup(owner_pid, SomeTable)
    end
  end
end
