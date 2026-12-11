defmodule Durex.Store.Postgres do
  @moduledoc """
  PostgreSQL checkpoint storage using the host application's Ecto repo.

      config :durex, Durex.Store.Postgres, repo: MyApp.Repo

  Run the supplied migration before enabling the store. Set `:prefix` to
  the migration's schema if it differs from the default `"durex"`. Both `:repo`
  and `:prefix` can also be overridden per module using
  `use Durex, store: {Durex.Store.Postgres, repo: MyApp.OtherRepo, prefix: "custom"}`.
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

    with {:ok, _} <- query(sql, [key, payload, Keyword.get(opts, :ttl)], opts), do: :ok
  end

  @impl Durex.Store
  @spec read(String.t()) :: {:ok, binary() | nil} | {:error, term()}
  def read(key), do: read(key, [])

  @impl Durex.Store
  @spec read(String.t(), keyword()) :: {:ok, binary() | nil} | {:error, term()}
  def read(key, opts) do
    sql = """
    SELECT payload FROM $TABLE WHERE key = $1
    AND (expires_at IS NULL OR expires_at > statement_timestamp())
    """

    case query(sql, [key], opts) do
      {:ok, %{rows: []}} -> {:ok, nil}
      {:ok, %{rows: [[payload]]}} -> {:ok, payload}
      {:error, _} = error -> error
    end
  end

  @impl Durex.Store
  @spec delete(String.t()) :: :ok | {:error, term()}
  def delete(key), do: delete(key, [])

  @impl Durex.Store
  @spec delete(String.t(), keyword()) :: :ok | {:error, term()}
  def delete(key, opts) do
    with {:ok, _} <- query("DELETE FROM $TABLE WHERE key = $1", [key], opts), do: :ok
  end

  @impl Durex.Store
  @spec read_with_token(String.t(), keyword()) ::
          {:ok, {binary(), Durex.Store.token()} | nil} | {:error, term()}
  def read_with_token(key, opts \\ []) do
    case read(key, opts) do
      {:ok, nil} -> {:ok, nil}
      {:ok, payload} -> {:ok, {payload, token(payload)}}
      {:error, _} = error -> error
    end
  end

  @impl Durex.Store
  @spec write_cas(String.t(), binary(), Durex.Store.token() | :none, keyword()) ::
          {:ok, Durex.Store.token()} | {:error, :conflict | term()}
  def write_cas(key, payload, expected_token, opts \\ [])

  def write_cas(key, payload, :none, opts) do
    sql = """
    INSERT INTO $TABLE (key, payload, expires_at)
    VALUES ($1, $2, statement_timestamp() + $3::bigint * interval '1 second')
    ON CONFLICT (key) DO UPDATE
    SET payload = excluded.payload, expires_at = excluded.expires_at
    WHERE $TABLE.expires_at IS NOT NULL AND $TABLE.expires_at <= statement_timestamp()
    RETURNING key
    """

    case query(sql, [key, payload, Keyword.get(opts, :ttl)], opts) do
      {:ok, %{rows: [[_]]}} -> {:ok, token(payload)}
      {:ok, %{rows: []}} -> {:error, :conflict}
      {:error, _} = error -> error
    end
  end

  def write_cas(key, payload, expected_token, opts) when is_binary(expected_token) do
    sql = """
    UPDATE $TABLE
    SET payload = $2, expires_at = statement_timestamp() + $3::bigint * interval '1 second'
    WHERE key = $1
      AND (expires_at IS NULL OR expires_at > statement_timestamp())
      AND encode(sha256(payload), 'hex') = $4
    RETURNING key
    """

    case query(sql, [key, payload, Keyword.get(opts, :ttl), expected_token], opts) do
      {:ok, %{rows: [[_]]}} -> {:ok, token(payload)}
      {:ok, %{rows: []}} -> {:error, :conflict}
      {:error, _} = error -> error
    end
  end

  @impl Durex.Store
  @spec ensure_ready(keyword()) :: :ok | {:error, term()}
  def ensure_ready(opts \\ []) do
    with {:ok, _repo, _table} <- resolve_config(opts) do
      if Keyword.get(opts, :probe, false), do: probe_table(opts), else: :ok
    end
  end

  @spec probe_table(keyword()) :: :ok | {:error, term()}
  defp probe_table(opts) do
    with {:ok, _} <- query("SELECT 1 FROM $TABLE LIMIT 1", [], opts), do: :ok
  end

  @spec token(binary()) :: Durex.Store.token()
  defp token(payload) do
    :sha256
    |> :crypto.hash(payload)
    |> Base.encode16(case: :lower)
  end

  @spec query(String.t(), list(), keyword()) :: {:ok, term()} | {:error, term()}
  defp query(sql, params, opts) do
    with {:ok, repo, table} <- resolve_config(opts) do
      repo.query(String.replace(sql, "$TABLE", table), params)
    end
  end

  @spec resolve_config(keyword()) :: {:ok, module(), String.t()} | {:error, :repo_not_configured}
  defp resolve_config(opts) do
    merged = Keyword.merge(Application.get_env(:durex, __MODULE__, []), opts)

    case Keyword.fetch(merged, :repo) do
      {:ok, repo} ->
        prefix = Keyword.get(merged, :prefix, "durex")
        quoted_prefix = String.replace(prefix, ~s("), ~s(""))
        {:ok, repo, ~s("#{quoted_prefix}".checkpoints)}

      :error ->
        {:error, :repo_not_configured}
    end
  end
end
