defmodule Test.Support.LogProbe do
  @moduledoc """
  A `:logger` handler that sends every log event to the test process, so a test can
  assert on a log line written by another process. Capturing output across
  processes is not reliable on every Elixir/OTP version; a handler sees every event.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc """
  Attach a probe under `id` that sends `{:logged, event}` to the calling process,
  and remove it when the test exits.
  """
  @spec attach(atom()) :: :ok
  def attach(id) do
    :ok = :logger.add_handler(id, __MODULE__, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
  end

  @doc false
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:logged, event})
end
