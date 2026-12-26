defmodule ActiveMemory.OptionsTest do
  use ExUnit.Case, async: true

  doctest ActiveMemory.Options

  # Each module is defined inside the test, so its options are checked when the test runs.
  describe "an unknown option" do
    test "on a Table raises, naming the option and the ones it knows" do
      error =
        assert_raise ArgumentError, ~r/unknown option :tll for `use ActiveMemory.Table`/, fn ->
          defmodule MisspelledTtl do
            use ActiveMemory.Table, type: :ets, tll: 60_000

            attributes do
              field(:name)
            end
          end
        end

      assert error.message =~ "Known options: :options, :ttl, :type."
      refute error.message =~ "60000"
    end

    test "that belongs inside a Table's options: says so" do
      assert_raise ArgumentError, ~r/unknown option :index .* go inside `options:`/, fn ->
        defmodule MisplacedIndex do
          use ActiveMemory.Table, index: [:name]

          attributes do
            field(:name)
          end
        end
      end
    end

    test "on attributes raises" do
      assert_raise ArgumentError, ~r/unknown option :auto_generate_uid for `attributes`/, fn ->
        defmodule MisspelledUuid do
          use ActiveMemory.Table, type: :ets

          attributes auto_generate_uid: true do
            field(:name)
          end
        end
      end
    end

    test "on a Store raises, and a table option is sent to the table" do
      assert_raise ArgumentError, ~r/unknown option :type .* go on the table module/, fn ->
        defmodule TypeOnStore do
          use ActiveMemory.Store, table: SomeTable, type: :ets
        end
      end
    end

    test "on an ActiveRepo raises, and a per-table option is sent beside its table" do
      assert_raise ArgumentError, ~r/unknown option :seed_file .* are set per table/, fn ->
        defmodule SeedFileOnRepo do
          use ActiveMemory.ActiveRepo, tables: [SomeTable], seed_file: "seeds.exs"
        end
      end
    end

    test "on one of an ActiveRepo's tables raises, naming the table" do
      assert_raise ArgumentError, ~r/unknown option :seeds for `tables: \[\{SomeTable/, fn ->
        defmodule MisspelledSeedFile do
          use ActiveMemory.ActiveRepo, tables: [{SomeTable, seeds: "seeds.exs"}]
        end
      end
    end
  end

  test "options that are not a keyword list raise" do
    assert_raise ArgumentError, ~r/must be a keyword list/, fn ->
      defmodule TableAsOption do
        use ActiveMemory.Store, [SomeTable]
      end
    end
  end
end
