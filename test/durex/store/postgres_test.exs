defmodule Durex.Store.PostgresTest do
  use ExUnit.Case, async: false

  alias Durex.Store.Postgres

  defmodule Repo do
    use Ecto.Repo, otp_app: :durex, adapter: Ecto.Adapters.Postgres
  end

  defmodule Install do
    use Ecto.Migration

    def up, do: Postgres.Migration.up(version: 1, prefix: prefix())
    def down, do: Postgres.Migration.down(version: 0, prefix: prefix())
  end

  defmodule MockRepo do
    @moduledoc false

    def query(sql, params) do
      handler = Process.get({__MODULE__, :handler})
      handler.(sql, params)
    end
  end

  describe "unit tests (mock repo)" do
    setup do
      previous = Application.fetch_env(:durex, Postgres)

      on_exit(fn ->
        Process.delete({MockRepo, :handler})

        case previous do
          {:ok, config} -> Application.put_env(:durex, Postgres, config)
          :error -> Application.delete_env(:durex, Postgres)
        end
      end)

      :ok
    end

    test "returns :repo_not_configured when repo is missing" do
      Application.delete_env(:durex, Postgres)

      assert {:error, :repo_not_configured} = Postgres.read("k1")
      assert {:error, :repo_not_configured} = Postgres.write("k1", "v1")
      assert {:error, :repo_not_configured} = Postgres.delete("k1")
      assert {:error, :repo_not_configured} = Postgres.ensure_ready()
    end

    test "supports per-call :repo and :prefix overrides" do
      Application.delete_env(:durex, Postgres)
      test_pid = self()

      Process.put({MockRepo, :handler}, fn sql, params ->
        send(test_pid, {:query, sql, params})
        {:ok, %{rows: [["stored"]]}}
      end)

      assert {:ok, "stored"} = Postgres.read("k1", repo: MockRepo, prefix: "custom_schema")
      assert_receive {:query, sql, ["k1"]}
      assert sql =~ ~s("custom_schema".checkpoints)
    end

    test "read_with_token/2 returns sha256 hex token" do
      Process.put({MockRepo, :handler}, fn _sql, _params ->
        {:ok, %{rows: [["hello"]]}}
      end)

      expected = :crypto.hash(:sha256, "hello") |> Base.encode16(case: :lower)
      assert {:ok, {"hello", ^expected}} = Postgres.read_with_token("k1", repo: MockRepo)
    end

    test "write_cas/4 with :none handles create success and conflict" do
      test_pid = self()

      Process.put({MockRepo, :handler}, fn sql, params ->
        send(test_pid, {:query, sql, params})
        {:ok, %{rows: [["k1"]]}}
      end)

      expected = :crypto.hash(:sha256, "v1") |> Base.encode16(case: :lower)
      assert {:ok, ^expected} = Postgres.write_cas("k1", "v1", :none, repo: MockRepo, ttl: 30)
      assert_receive {:query, sql, ["k1", "v1", 30]}
      assert sql =~ "ON CONFLICT (key) DO UPDATE"
      assert sql =~ "RETURNING key"

      Process.put({MockRepo, :handler}, fn _sql, _params -> {:ok, %{rows: []}} end)
      assert {:error, :conflict} = Postgres.write_cas("k1", "v1", :none, repo: MockRepo)
    end

    test "write_cas/4 with expected token matches sha256 and detects conflicts" do
      test_pid = self()

      Process.put({MockRepo, :handler}, fn sql, params ->
        send(test_pid, {:query, sql, params})
        {:ok, %{rows: [["k1"]]}}
      end)

      expected_new = :crypto.hash(:sha256, "v2") |> Base.encode16(case: :lower)

      assert {:ok, ^expected_new} =
               Postgres.write_cas("k1", "v2", "old_token", repo: MockRepo, ttl: 60)

      assert_receive {:query, sql, ["k1", "v2", 60, "old_token"]}
      assert sql =~ "encode(sha256(payload), 'hex') = $4"

      Process.put({MockRepo, :handler}, fn _sql, _params -> {:ok, %{rows: []}} end)
      assert {:error, :conflict} = Postgres.write_cas("k1", "v2", "stale", repo: MockRepo)
    end

    test "ensure_ready/1 validates config and probes table when probe: true" do
      assert :ok = Postgres.ensure_ready(repo: MockRepo)

      test_pid = self()

      Process.put({MockRepo, :handler}, fn sql, params ->
        send(test_pid, {:probe, sql, params})
        {:ok, %{rows: []}}
      end)

      assert :ok = Postgres.ensure_ready(repo: MockRepo, prefix: "p1", probe: true)
      assert_receive {:probe, sql, []}
      assert sql =~ ~s(SELECT 1 FROM "p1".checkpoints LIMIT 1)
    end
  end

  describe "live postgres integration" do
    @tag skip: is_nil(System.get_env("DUREX_POSTGRES_TEST_URL"))
    test "migrates, stores checkpoint bytes, respects expiration, supports CAS, and rolls back" do
      start_supervised!({Repo, url: System.fetch_env!("DUREX_POSTGRES_TEST_URL")})
      prefix = "durex_test_#{System.unique_integer([:positive])}"
      Repo.query!("CREATE SCHEMA " <> prefix)
      previous = Application.fetch_env(:durex, Postgres)

      on_exit(fn ->
        case previous do
          {:ok, config} -> Application.put_env(:durex, Postgres, config)
          :error -> Application.delete_env(:durex, Postgres)
        end
      end)

      Application.put_env(:durex, Postgres, repo: Repo, prefix: prefix)

      try do
        assert :ok = Ecto.Migrator.up(Repo, 1, Install, prefix: prefix)
        assert :ok = Postgres.ensure_ready(probe: true)
        assert {:ok, nil} = Postgres.read("key")
        assert :ok = Postgres.write("key", <<255, 0>>, ttl: 60)
        assert {:ok, <<255, 0>>} = Postgres.read("key")
        assert {:ok, {<<255, 0>>, token1}} = Postgres.read_with_token("key")
        assert {:error, :conflict} = Postgres.write_cas("key", "nope", :none)
        assert {:ok, token2} = Postgres.write_cas("key", "cas_v2", token1, ttl: 60)
        assert {:error, :conflict} = Postgres.write_cas("key", "stale", token1)
        assert {:ok, {"cas_v2", ^token2}} = Postgres.read_with_token("key")

        assert %{rows: [[true]]} =
                 Repo.query!(
                   "SELECT expires_at > statement_timestamp() FROM #{prefix}.checkpoints"
                 )

        Repo.query!("UPDATE #{prefix}.checkpoints SET expires_at = now() - interval '1 second'")
        assert {:ok, nil} = Postgres.read("key")
        assert {:ok, _token3} = Postgres.write_cas("key", "after_expiry", :none)
        assert {:ok, "after_expiry"} = Postgres.read("key")
        assert :ok = Postgres.write("key", "replacement", [])
        assert {:ok, "replacement"} = Postgres.read("key")
        assert :ok = Postgres.delete("key")
        assert :ok = Postgres.delete("key")
        assert {:ok, nil} = Postgres.read("key")
        assert :ok = Ecto.Migrator.down(Repo, 1, Install, prefix: prefix)

        assert {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} =
                 Postgres.read("key")
      after
        Repo.query!("DROP SCHEMA #{prefix} CASCADE")
      end
    end
  end
end
