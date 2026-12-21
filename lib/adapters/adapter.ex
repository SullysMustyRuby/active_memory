defmodule ActiveMemory.Adapters.Adapter do
  @moduledoc false
  # The contract each storage backend implements. An adapter returns its own error
  # terms; ActiveMemory.Operations translates them into the public reasons.

  @callback all(atom()) :: list(map()) | {:error, any()}

  @callback count(atom()) :: non_neg_integer() | {:error, any()}

  @callback create_table(atom()) :: {:ok, :created | :recovered} | {:error, any()}

  @callback delete(map(), atom()) :: :ok | {:error, any()}

  @callback delete_all(atom()) :: :ok | {:error, any()}

  @callback one(map(), atom()) :: {:ok, map()} | {:error, any()}

  @callback one(list(any()), atom()) :: {:ok, map()} | {:error, any()}

  @callback select(map(), atom()) :: {:ok, list(map())} | {:error, any()}

  @callback select(list(any()), atom()) :: {:ok, list(map())} | {:error, any()}

  @callback withdraw(map(), atom()) :: {:ok, map()} | {:error, any()}

  @callback withdraw(list(any()), atom()) :: {:ok, map()} | {:error, any()}

  @callback write(map(), atom()) :: {:ok, map()} | {:error, any()}
end
