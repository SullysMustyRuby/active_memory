defmodule ActiveMemory.Sandbox.Server do
  @moduledoc false
  # Owns the sandbox registry, which maps `{pid, table}` to the physical table
  # that pid uses, and removes an owner's entries when the owner exits. Started
  # by `ActiveMemory.Sandbox.start/1` under `ActiveMemory.Supervisor`; production
  # never starts it.
  #
  # Checkouts write their own registry rows, so a checkout never waits on this
  # process except to have its owner monitored once.

  use GenServer

  @registry ActiveMemory.Sandbox.Registry

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @spec monitor(pid()) :: :ok
  def monitor(owner_pid), do: GenServer.call(__MODULE__, {:monitor, owner_pid})

  @impl true
  def init(:ok) do
    :ets.new(@registry, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{monitored: MapSet.new()}}
  end

  @impl true
  def handle_call({:monitor, owner_pid}, _from, %{monitored: monitored} = state) do
    case MapSet.member?(monitored, owner_pid) do
      true ->
        {:reply, :ok, state}

      false ->
        Process.monitor(owner_pid)
        {:reply, :ok, %{state | monitored: MapSet.put(monitored, owner_pid)}}
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, owner_pid, _reason}, %{monitored: monitored} = state) do
    :ets.match_delete(@registry, {:_, :_, owner_pid})
    {:noreply, %{state | monitored: MapSet.delete(monitored, owner_pid)}}
  end
end
