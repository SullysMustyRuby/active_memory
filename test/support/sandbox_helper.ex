defmodule Test.Support.SandboxHelper do
  @moduledoc """
  Test helpers that read `ActiveMemory.Sandbox.Server`'s state.
  """

  alias ActiveMemory.Sandbox.Server

  @doc """
  The server's record of the Mnesia table `:pool_table`, lent for `:table`:
  `{:lent, holders}`, `:free` or `:unknown`. Call it after
  `Server.await_exit_handled/1` when it should reflect an exit.
  """
  @spec lending(%{pool_table: atom(), table: module()}) ::
          {:lent, MapSet.t(pid())} | :free | :unknown
  def lending(%{pool_table: name, table: table}) do
    state = :sys.get_state(Server)

    case Map.fetch(state.lent, name) do
      {:ok, %{holders: holders}} -> {:lent, holders}
      :error -> if name in Map.get(state.free, table, []), do: :free, else: :unknown
    end
  end
end
