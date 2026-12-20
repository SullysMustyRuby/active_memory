defmodule ActiveMemory.Application do
  @moduledoc false
  # Starts ActiveMemory.Supervisor with the table heir. In a test suite,
  # `ActiveMemory.Sandbox.start/1` adds the sandbox server under the same supervisor.

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      ActiveMemory.TableHeir
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: ActiveMemory.Supervisor)
  end
end
