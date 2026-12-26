defmodule ActiveMemory.Options do
  @moduledoc false
  # Checks the options given to `use ActiveMemory.Table`, `Store` and `ActiveRepo` while
  # the using module compiles. An option nobody reads is a mistake that would otherwise
  # be silent: `tll: 60_000` on a table leaves records that never expire.

  @doc """
  Return `opts` when every key is in `:allowed`, and raise `ArgumentError` otherwise.

  `:used` names where the options were written and `:module` the module being
  compiled; `:hint` says where a misplaced option belongs. The message shows option
  names only, never their values.

      iex> spec = %{used: "use MyLib", module: MyApp.Thing, allowed: [:ttl], hint: "See the docs."}
      iex> ActiveMemory.Options.validate!([ttl: 50], spec)
      [ttl: 50]
      iex> ActiveMemory.Options.validate!([tll: 50], spec)
      ** (ArgumentError) unknown option :tll for `use MyLib` in MyApp.Thing. Known options: :ttl. See the docs.
  """
  @spec validate!(term(), %{
          used: String.t(),
          module: module(),
          allowed: [atom()],
          hint: String.t()
        }) :: keyword()
  def validate!(opts, %{used: used, module: module, allowed: allowed, hint: hint}) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError,
            "the options for `#{used}` in #{inspect(module)} must be a keyword list"
    end

    case opts |> Keyword.keys() |> Enum.uniq() |> Enum.reject(&(&1 in allowed)) do
      [] ->
        opts

      unknown ->
        raise ArgumentError,
              "unknown option #{names(unknown)} for `#{used}` in #{inspect(module)}. " <>
                "Known options: #{names(allowed)}. #{hint}"
    end
  end

  defp names(options), do: Enum.map_join(options, ", ", &inspect/1)
end
