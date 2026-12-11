defmodule Durex.Store.RedisTest do
  use ExUnit.Case, async: false

  alias Durex.Store.Redis

  setup do
    conn_name = :"durex_redis_store_test_#{System.unique_integer([:positive])}"
    {:ok, conn} = Redix.start_link(name: conn_name)
    Application.put_env(:durex, Durex.Store.Redis, connection: conn_name)

    test_key = "durex:test:redis:#{System.unique_integer([:positive])}"

    on_exit(fn ->
      if Process.alive?(conn) do
        Redix.command(conn, ["DEL", test_key])
        GenServer.stop(conn)
      end
    end)

    %{test_key: test_key, conn_name: conn_name}
  end

  describe "write/3" do
    test "writes a binary payload", %{test_key: key} do
      assert :ok = Redis.write(key, "hello")
    end

    test "writes with TTL", %{test_key: key, conn_name: conn_name} do
      assert :ok = Redis.write(key, "hello", ttl: 60)

      {:ok, ttl} = Redix.command(conn_name, ["TTL", key])
      assert ttl > 0 and ttl <= 60
    end
  end

  describe "read/1" do
    test "returns {:ok, nil} for missing key" do
      assert {:ok, nil} = Redis.read("durex:test:redis:nonexistent_#{System.unique_integer()}")
    end

    test "returns {:ok, binary} for existing key", %{test_key: key} do
      :ok = Redis.write(key, "stored_value")
      assert {:ok, "stored_value"} = Redis.read(key)
    end
  end

  describe "delete/1" do
    test "deletes an existing key", %{test_key: key} do
      :ok = Redis.write(key, "to_delete")
      assert :ok = Redis.delete(key)
      assert {:ok, nil} = Redis.read(key)
    end

    test "returns :ok for non-existent key" do
      assert :ok = Redis.delete("durex:test:redis:nonexistent_#{System.unique_integer()}")
    end
  end

  describe "per-call connection override" do
    test "uses opts[:connection] even when app env is unset", %{
      test_key: key,
      conn_name: conn_name
    } do
      Application.delete_env(:durex, Durex.Store.Redis)

      assert :ok = Redis.write(key, "override_val", connection: conn_name)
      assert {:ok, "override_val"} = Redis.read(key, connection: conn_name)
      assert :ok = Redis.delete(key, connection: conn_name)
      assert {:ok, nil} = Redis.read(key, connection: conn_name)
    end
  end

  describe "CAS operations" do
    test "read_with_token/2 returns nil for missing key and {binary, token} when present", %{
      test_key: key
    } do
      assert {:ok, nil} = Redis.read_with_token(key)

      :ok = Redis.write(key, "v1")
      assert {:ok, {"v1", token}} = Redis.read_with_token(key)
      assert is_binary(token) and byte_size(token) == 40
    end

    test "write_cas/4 with :none creates once and conflicts on duplicate", %{
      test_key: key,
      conn_name: conn_name
    } do
      assert {:ok, token1} = Redis.write_cas(key, "initial", :none, ttl: 60)
      assert {:error, :conflict} = Redis.write_cas(key, "duplicate", :none)

      {:ok, ttl} = Redix.command(conn_name, ["TTL", key])
      assert ttl > 0 and ttl <= 60

      assert {:ok, {"initial", ^token1}} = Redis.read_with_token(key)
    end

    test "write_cas/4 updates on matching token and conflicts on stale token or missing key", %{
      test_key: key,
      conn_name: conn_name
    } do
      assert {:error, :conflict} = Redis.write_cas(key, "v1", "nonexistent_token")

      {:ok, token1} = Redis.write_cas(key, "v1", :none)
      {:ok, token2} = Redis.write_cas(key, "v2", token1, ttl: 120)
      refute token1 == token2

      assert {:error, :conflict} = Redis.write_cas(key, "v3", token1)
      assert {:ok, {"v2", ^token2}} = Redis.read_with_token(key)

      {:ok, ttl} = Redix.command(conn_name, ["TTL", key])
      assert ttl > 0 and ttl <= 120
    end
  end

  describe "ensure_ready/1" do
    test "validates configuration and supports live PING probe", %{conn_name: conn_name} do
      assert :ok = Redis.ensure_ready()
      assert :ok = Redis.ensure_ready(probe: true)

      Application.delete_env(:durex, Durex.Store.Redis)
      assert {:error, :connection_not_configured} = Redis.ensure_ready()
      assert :ok = Redis.ensure_ready(connection: conn_name, probe: true)
    end
  end
end
