defmodule ActiveMemory.PublishedDocsTest do
  # Which modules the published docs show is part of the contract: a hidden module may
  # change in any release, so one that should be public must not be hidden, and the
  # reverse.
  use ExUnit.Case, async: true

  @public [
    ActiveMemory,
    ActiveMemory.ActiveRepo,
    ActiveMemory.MultipleResultsError,
    ActiveMemory.NotFoundError,
    ActiveMemory.Query,
    ActiveMemory.Sandbox,
    ActiveMemory.Sandbox.NoCheckoutError,
    ActiveMemory.StorageError,
    ActiveMemory.Store,
    ActiveMemory.Table,
    Mix.Tasks.ActiveMemory.Candidates
  ]

  @hidden [
    ActiveMemory.Adapters.Ets,
    ActiveMemory.Adapters.Mnesia,
    ActiveMemory.Adapters.Mnesia.Migration,
    ActiveMemory.Application,
    ActiveMemory.Candidates,
    ActiveMemory.Operations,
    ActiveMemory.Options,
    ActiveMemory.Redact,
    ActiveMemory.TableHeir
  ]

  test "the API modules have a published moduledoc" do
    for module <- @public do
      assert {:docs_v1, _anno, :elixir, _format, %{"en" => _doc}, _meta, _docs} =
               Code.fetch_docs(module),
             "expected #{inspect(module)} to be documented"
    end
  end

  test "the internal modules are hidden" do
    for module <- @hidden do
      assert {:docs_v1, _anno, :elixir, _format, :hidden, _meta, _docs} = Code.fetch_docs(module),
             "expected #{inspect(module)} to be hidden"
    end
  end
end
