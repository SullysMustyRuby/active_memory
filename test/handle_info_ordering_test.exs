defmodule ActiveMemory.HandleInfoOrderingTest do
  # Regression: the `use ActiveMemory.Store` catch-all handle_info used to be
  # injected above the using module's own handle_info clauses, so custom
  # messages (timer ticks, monitors) were silently swallowed and the clauses
  # were dead code. The catch-all now lands via @before_compile, after them.
  use ExUnit.Case

  alias Test.Support.LogProbe

  defmodule PingTable do
    use ActiveMemory.Table, type: :ets

    attributes do
      field(:name)
    end
  end

  defmodule PingStore do
    use ActiveMemory.Store, table: PingTable

    def handle_info({:ping, from}, state) do
      send(from, :pong)
      {:noreply, state}
    end
  end

  describe "user-defined handle_info clauses" do
    test "receive their messages instead of being swallowed by the catch-all" do
      pid = start_supervised!(PingStore)

      send(pid, {:ping, self()})

      assert_receive :pong, 1_000
    end

    @tag :capture_log
    test "unknown messages still fall through to the library catch-all" do
      pid = start_supervised!(PingStore)

      send(pid, :message_no_clause_handles)

      # The store must survive the unknown message and stay responsive.
      assert %{} = PingStore.state()
      assert Process.alive?(pid)
    end

    # The probe sees the event; :capture_log keeps it out of the test output.
    @tag :capture_log
    test "an unknown message is logged at :debug, naming the store" do
      pid = start_supervised!(PingStore)
      :ok = LogProbe.attach(:store_unexpected_message)

      send(pid, {:token, "s3cret"})
      # A call from this process is handled after the message it sent first.
      _state = PingStore.state()

      # The message's tag, never its contents.
      assert_received {:logged,
                       %{
                         level: :debug,
                         meta: %{
                           store: "ActiveMemory.HandleInfoOrderingTest.PingStore",
                           unexpected_message: "{:token, _}"
                         }
                       }}
    end
  end
end
