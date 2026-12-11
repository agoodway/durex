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

  @moduletag skip: is_nil(System.get_env("DUREX_POSTGRES_TEST_URL"))

  test "migrates, stores checkpoint bytes, respects expiration, and rolls back" do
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
      assert {:ok, nil} = Postgres.read("key")
      assert :ok = Postgres.write("key", <<255, 0>>, ttl: 60)
      assert {:ok, <<255, 0>>} = Postgres.read("key")

      assert %{rows: [[true]]} =
               Repo.query!("SELECT expires_at > statement_timestamp() FROM #{prefix}.checkpoints")

      Repo.query!("UPDATE #{prefix}.checkpoints SET expires_at = now() - interval '1 second'")
      assert {:ok, nil} = Postgres.read("key")
      assert :ok = Postgres.write("key", "replacement", [])
      assert {:ok, "replacement"} = Postgres.read("key")
      assert :ok = Postgres.delete("key")
      assert :ok = Postgres.delete("key")
      assert {:ok, nil} = Postgres.read("key")
      assert :ok = Ecto.Migrator.down(Repo, 1, Install, prefix: prefix)
      assert {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} = Postgres.read("key")
    after
      Repo.query!("DROP SCHEMA #{prefix} CASCADE")
    end
  end
end
