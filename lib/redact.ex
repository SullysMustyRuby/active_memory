defmodule ActiveMemory.Redact do
  @moduledoc false
  # Describes a term for a log line or an exception message without its contents.
  # Records, queries and messages can hold tokens and personal data, and an
  # exception's message ends up in the crash log, so these show the shape a reader
  # needs to find the cause (a message's tag, a struct's module, a query's fields)
  # and never a value. SystemArchitectureStandards observability.md: log the
  # identifier, not the content.

  @doc """
  A message's shape: an atom as it is, a tuple as its leading atom and one `_` per
  other element, anything else as its type.

      iex> ActiveMemory.Redact.message_shape(:sweep)
      ":sweep"

      iex> ActiveMemory.Redact.message_shape({:token, "secret", 3})
      "{:token, _, _}"

      iex> ActiveMemory.Redact.message_shape(%{token: "secret"})
      "a map"
  """
  @spec message_shape(term()) :: String.t()
  def message_shape(message) when is_atom(message), do: inspect(message)

  def message_shape(message) when is_tuple(message) and tuple_size(message) > 0 do
    case elem(message, 0) do
      tag when is_atom(tag) ->
        "{" <> inspect(tag) <> String.duplicate(", _", tuple_size(message) - 1) <> "}"

      _untagged ->
        "a tuple of #{tuple_size(message)} elements"
    end
  end

  def message_shape(message), do: type(message)

  @doc """
  A query's shape: an attributes map as its field names, a `match/1` query as such.

  Field names are atoms written in code. A key that is not an atom could be data,
  so it is counted, never shown.

      iex> ActiveMemory.Redact.query_shape(%{token: "secret", used: false})
      "fields [:token, :used]"

      iex> ActiveMemory.Redact.query_shape(%{"secret" => 1, token: "secret"})
      "fields [:token] and 1 other key"

      iex> ActiveMemory.Redact.query_shape({:==, :token, "secret"})
      "a match/1 query"
  """
  @spec query_shape(term()) :: String.t()
  def query_shape(query) when is_map(query) do
    {fields, others} = query |> Map.keys() |> Enum.split_with(&is_atom/1)
    "fields #{inspect(Enum.sort(fields))}" <> other_keys(length(others))
  end

  def query_shape(query) when is_tuple(query), do: "a match/1 query"
  def query_shape(query), do: type(query)

  @doc """
  A record's shape: a struct as its module, anything else as its type.

      iex> ActiveMemory.Redact.record_shape(%URI{host: "secret.example"})
      "%URI{}"
  """
  @spec record_shape(term()) :: String.t()
  def record_shape(%{__struct__: module}), do: "%#{inspect(module)}{}"
  def record_shape(record), do: type(record)

  defp other_keys(0), do: ""
  defp other_keys(1), do: " and 1 other key"
  defp other_keys(count), do: " and #{count} other keys"

  defp type(term) when is_map(term), do: "a map"
  defp type(term) when is_list(term), do: "a list"
  defp type(term) when is_binary(term), do: "a binary of #{byte_size(term)} bytes"
  defp type(term) when is_number(term), do: "a number"
  defp type(term) when is_pid(term), do: "a pid"
  defp type(term) when is_reference(term), do: "a reference"
  defp type(term) when is_tuple(term), do: "a tuple of #{tuple_size(term)} elements"
  defp type(_term), do: "a term"
end
