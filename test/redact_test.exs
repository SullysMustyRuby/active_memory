defmodule ActiveMemory.RedactTest do
  use ExUnit.Case, async: true

  doctest ActiveMemory.Redact

  alias ActiveMemory.Redact

  @secret "s3cret-token"

  describe "message_shape/1" do
    test "never shows a value, at any depth" do
      for message <- [
            {:token, @secret},
            {:token, %{value: @secret}},
            {@secret, :tag},
            %{token: @secret},
            [@secret],
            @secret
          ] do
        refute Redact.message_shape(message) =~ @secret
      end
    end

    test "shows a binary's size, not its bytes" do
      assert "a binary of 12 bytes" == Redact.message_shape(@secret)
    end
  end

  describe "query_shape/1" do
    test "shows an attributes map's fields, sorted, and none of its values" do
      shape = Redact.query_shape(%{used: false, token: @secret})

      assert "fields [:token, :used]" == shape
      refute shape =~ @secret
    end

    test "counts keys that are not atoms and never shows them" do
      shape = Redact.query_shape(%{@secret => 1, {:tuple, @secret} => 2, token: 3})

      assert "fields [:token] and 2 other keys" == shape
      refute shape =~ @secret
    end
  end

  describe "record_shape/1" do
    test "shows a struct's module and none of its fields" do
      shape = Redact.record_shape(%URI{host: @secret})

      assert "%URI{}" == shape
      refute shape =~ @secret
    end

    test "shows a map that is not a struct as its type" do
      assert "a map" == Redact.record_shape(%{token: @secret})
    end
  end
end
