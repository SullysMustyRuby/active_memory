defmodule ActiveMemory.TourNotebookTest do
  # Runs every cell of guides/tour.livemd against this repository's code, so the
  # notebook cannot drift from the API. The setup cell installs the published package,
  # so it is skipped, and Kino, which is not a dependency, is replaced by ExUnit's
  # supervisor.
  use ExUnit.Case, async: false

  @notebook Path.expand("../guides/tour.livemd", __DIR__)
  @tables [Demo.Admin, Demo.Currency, Demo.Token]

  setup do
    on_exit(fn ->
      # The table heir keeps an ETS table after its store stops.
      for table <- @tables, :ets.whereis(table) != :undefined, do: :ets.delete(table)
    end)
  end

  test "every cell runs and shows what the text around it says" do
    [setup_cell | cells] = cells()
    assert setup_cell =~ "Mix.install"

    results = run(cells)

    assert {{:ok, 42}, {:error, :not_found}} in results
    assert %{won: 1, lost: 999} in results
    assert ["Indian rupee", "Thai baht"] in results
    assert ["JPY", "KRW", "KWD", "TND"] in results
    assert [ada: true, bob: false] in results
    assert false == List.last(results)
  end

  defp cells do
    ~r/^```elixir\n(.*?)^```$/ms
    |> Regex.scan(File.read!(@notebook), capture: :all_but_first)
    |> List.flatten()
  end

  # Bindings, imports and aliases carry from one cell to the next, as in Livebook.
  defp run(cells) do
    {results, _state} =
      Enum.map_reduce(cells, {[], Code.env_for_eval([])}, fn cell, {binding, env} ->
        {result, binding, env} =
          cell
          |> String.replace("Kino.start_child!(", "ExUnit.Callbacks.start_supervised!(")
          |> Code.string_to_quoted!()
          |> Code.eval_quoted_with_env(binding, env)

        {result, {binding, env}}
      end)

    results
  end
end
