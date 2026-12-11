defmodule Durex.CheckpointTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Durex.Checkpoint

  setup do
    original = Application.get_env(:durex, :max_payload_bytes)

    on_exit(fn ->
      if original do
        Application.put_env(:durex, :max_payload_bytes, original)
      else
        Application.delete_env(:durex, :max_payload_bytes)
      end
    end)

    :ok
  end

  describe "encode/2" do
    test "encodes map to JSON envelope with version" do
      {:ok, payload} = Checkpoint.encode(%{"count" => 42}, 1)
      decoded = Jason.decode!(payload)

      assert decoded["v"] == 1
      assert decoded["d"] == %{"count" => 42}
    end

    test "does not merge version into user data" do
      {:ok, payload} = Checkpoint.encode(%{"v" => "user_value"}, 1)
      decoded = Jason.decode!(payload)

      assert decoded["v"] == 1
      assert decoded["d"]["v"] == "user_value"
    end

    test "returns error when payload exceeds size limit" do
      Application.put_env(:durex, :max_payload_bytes, 10)

      {result, _log} =
        with_log(fn ->
          Checkpoint.encode(%{"data" => String.duplicate("x", 100)}, 1)
        end)

      assert result == {:error, :payload_too_large}
    end

    test "returns error for non-JSON-encodable data" do
      {result, log} =
        with_log(fn ->
          Checkpoint.encode(%{"pid" => self()}, 1)
        end)

      assert result == {:error, :encode_failed}
      assert log =~ "Failed to JSON-encode"
    end

    test "uses default 1MB limit" do
      data = %{"small" => "value"}
      assert {:ok, _} = Checkpoint.encode(data, 1)
    end

    test "raises on invalid max_payload_bytes config" do
      Application.put_env(:durex, :max_payload_bytes, "1mb")

      assert_raise ArgumentError, ~r/must be a positive integer/, fn ->
        Checkpoint.encode(%{"a" => 1}, 1)
      end
    end
  end

  describe "decode/2" do
    test "decodes valid envelope with matching version" do
      payload = Jason.encode!(%{"v" => 1, "d" => %{"count" => 42}})
      assert {:ok, %{"count" => 42}} = Checkpoint.decode(payload, 1)
    end

    test "returns user data without envelope keys" do
      payload = Jason.encode!(%{"v" => 1, "d" => %{"key" => "val"}})
      {:ok, data} = Checkpoint.decode(payload, 1)
      refute Map.has_key?(data, "v")
      assert data == %{"key" => "val"}
    end

    test "returns nil for version mismatch" do
      payload = Jason.encode!(%{"v" => 1, "d" => %{"count" => 42}})

      {result, log} =
        with_log(fn ->
          Checkpoint.decode(payload, 2)
        end)

      assert result == {:ok, nil}
      assert log =~ "Version mismatch"
    end

    test "returns nil for invalid envelope format" do
      payload = Jason.encode!(%{"count" => 42})

      {result, log} =
        with_log(fn ->
          Checkpoint.decode(payload, 1)
        end)

      assert result == {:ok, nil}
      assert log =~ "invalid envelope"
    end

    test "returns nil for corrupted JSON" do
      {result, log} =
        with_log(fn ->
          Checkpoint.decode("not json{{{", 1)
        end)

      assert result == {:ok, nil}
      assert log =~ "Failed to decode"
    end

    test "returns nil for nil input" do
      assert {:ok, nil} = Checkpoint.decode(nil, 1)
    end
  end

  describe "decode_detailed/2" do
    test "returns {:ok, data} for valid envelope with matching version" do
      payload = Jason.encode!(%{"v" => 1, "d" => %{"count" => 42}})
      assert {:ok, %{"count" => 42}} = Checkpoint.decode_detailed(payload, 1)
    end

    test "returns {:conflict, :missing_checkpoint} for nil input" do
      assert {:conflict, :missing_checkpoint} = Checkpoint.decode_detailed(nil, 1)
    end

    test "returns {:conflict, {:version_mismatch, expected, actual}} for version mismatch" do
      payload = Jason.encode!(%{"v" => 1, "d" => %{"count" => 42}})

      {result, log} =
        with_log(fn ->
          Checkpoint.decode_detailed(payload, 2)
        end)

      assert {:conflict, {:version_mismatch, 2, 1}} = result
      assert log =~ "Version mismatch"
    end

    test "returns {:conflict, {:invalid_envelope, decoded}} for missing envelope keys" do
      payload = Jason.encode!(%{"count" => 42})

      {result, log} =
        with_log(fn ->
          Checkpoint.decode_detailed(payload, 1)
        end)

      assert {:conflict, {:invalid_envelope, %{"count" => 42}}} = result
      assert log =~ "invalid envelope"
    end

    test "returns {:conflict, {:invalid_envelope, decoded}} for matching version with non-map data" do
      payload = Jason.encode!(%{"v" => 1, "d" => "not_a_map"})

      {result, log} =
        with_log(fn ->
          Checkpoint.decode_detailed(payload, 1)
        end)

      assert {:conflict, {:invalid_envelope, _decoded}} = result
      assert log =~ "invalid envelope"
    end

    test "returns {:conflict, {:corrupted_json, reason}} for invalid JSON" do
      {result, log} =
        with_log(fn ->
          Checkpoint.decode_detailed("not json{{{", 1)
        end)

      assert {:conflict, {:corrupted_json, _reason}} = result
      assert log =~ "Failed to decode"
    end
  end

  describe "decode_envelope/2" do
    test "returns stored data in opts on version mismatch" do
      payload = Jason.encode!(%{"v" => 1, "d" => %{"count" => 42}})

      {result, log} =
        with_log(fn ->
          Checkpoint.decode_envelope(payload, 2)
        end)

      assert {:conflict, {:version_mismatch, 2, 1}, [data: %{"count" => 42}]} = result
      assert log =~ "Version mismatch"
    end

    test "returns empty opts for non-version conflicts" do
      assert {:conflict, :missing_checkpoint, []} = Checkpoint.decode_envelope(nil, 1)
    end
  end

  describe "hash/1" do
    test "produces deterministic SHA-256 digests regardless of map construction order" do
      map_a = Map.new([{:a, 1}, {:b, 2}, {:c, %{x: 10, y: 20}}])
      map_b = Map.new([{:c, %{y: 20, x: 10}}, {:b, 2}, {:a, 1}])

      assert Checkpoint.hash(map_a) == Checkpoint.hash(map_b)
      assert byte_size(Checkpoint.hash(map_a)) == 32
      refute Checkpoint.hash(map_a) == Checkpoint.hash(%{a: 1, b: 3})
    end
  end
end
