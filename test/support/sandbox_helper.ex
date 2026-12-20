defmodule Test.Support.SandboxHelper do
  @moduledoc """
  Test helpers that read `ActiveMemory.Sandbox.Server`'s state.

  The server learns of an exit from a monitor, and no message the test can send
  is ordered after that `:DOWN`, so `await_exit_handled/1` re-reads the state
  until the server has handled it, failing after a fixed bound.
  """

  import ExUnit.Assertions, only: [flunk: 1]

  alias ActiveMemory.Sandbox.Server

  @attempts 200
  @interval_ms 5

  @doc """
  Return once the server has handled `pid`'s exit. `pid` must have exited, or be
  about to, and must have been monitored by the server.
  """
  @spec await_exit_handled(pid()) :: :ok
  def await_exit_handled(pid), do: await_exit_handled(pid, @attempts)

  @doc "The server's record of the Mnesia table `name`: `{:lent, holders}`, `:free` or `:unknown`."
  @spec lending(atom(), module()) :: {:lent, MapSet.t(pid())} | :free | :unknown
  def lending(name, table) do
    state = :sys.get_state(Server)

    case Map.fetch(state.lent, name) do
      {:ok, %{holders: holders}} -> {:lent, holders}
      :error -> if name in Map.get(state.free, table, []), do: :free, else: :unknown
    end
  end

  defp await_exit_handled(pid, 0),
    do: flunk("the sandbox server did not handle the exit of #{inspect(pid)}")

  defp await_exit_handled(pid, attempts) do
    case MapSet.member?(:sys.get_state(Server).monitored, pid) do
      false ->
        :ok

      true ->
        Process.sleep(@interval_ms)
        await_exit_handled(pid, attempts - 1)
    end
  end
end
