defmodule Durex.Store.Postgres do
  @moduledoc """
  PostgreSQL checkpoint storage using the host application's Ecto repo.

      config :durex, Durex.Store.Postgres, repo: MyApp.Repo

  Run the supplied migration before enabling the store. Set `:prefix` to
  the migration's schema if it differs from the default `"durex"`.
  """
  @behaviour Durex.Store

  @impl Durex.Store
  @spec write(String.t(), binary(), keyword()) :: :ok | {:error, term()}
  def write(key, payload, opts \\ []) do
    sql = """
    INSERT INTO $TABLE (key, payload, expires_at)
    VALUES ($1, $2, statement_timestamp() + $3::bigint * interval '1 second')
    ON CONFLICT (key) DO UPDATE
    SET payload = excluded.payload, expires_at = excluded.expires_at
    """

    with {:ok, _} <- query(sql, [key, payload, Keyword.get(opts, :ttl)]), do: :ok
  end

  @impl Durex.Store
  @spec read(String.t()) :: {:ok, binary() | nil} | {:error, term()}
  def read(key) do
    sql = """
    SELECT payload FROM $TABLE WHERE key = $1
    AND (expires_at IS NULL OR expires_at > statement_timestamp())
    """

    case query(sql, [key]) do
      {:ok, %{rows: []}} -> {:ok, nil}
      {:ok, %{rows: [[payload]]}} -> {:ok, payload}
      {:error, _} = error -> error
    end
  end

  @impl Durex.Store
  @spec delete(String.t()) :: :ok | {:error, term()}
  def delete(key) do
    with {:ok, _} <- query("DELETE FROM $TABLE WHERE key = $1", [key]), do: :ok
  end

  defp query(sql, params) do
    config = Application.get_env(:durex, __MODULE__, [])

    case Keyword.fetch(config, :repo) do
      {:ok, repo} ->
        prefix = Keyword.get(config, :prefix, "durex")
        quoted_prefix = String.replace(prefix, ~s("), ~s(""))
        table = ~s("#{quoted_prefix}".checkpoints)
        repo.query(String.replace(sql, "$TABLE", table), params)

      :error ->
        {:error, :repo_not_configured}
    end
  end
end
