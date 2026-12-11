defmodule Durex.Store.Redis do
  @moduledoc """
  Redis-backed storage backend for Durex using a named Redix connection.

  The host application owns the Redix connection. Configure the connection name:

      config :durex, Durex.Store.Redis,
        connection: MyApp.Redis

  You can also override `:connection` per module using
  `use Durex, store: {Durex.Store.Redis, connection: MyApp.OtherRedis}`.
  """

  @behaviour Durex.Store

  @compile {:no_warn_undefined, Redix}

  @cas_update_script """
  local current = redis.call('GET', KEYS[1])
  if not current then
    return 0
  end
  if redis.sha1hex(current) ~= ARGV[1] then
    return 0
  end
  if ARGV[3] ~= '' then
    redis.call('SET', KEYS[1], ARGV[2], 'EX', tonumber(ARGV[3]))
  else
    redis.call('SET', KEYS[1], ARGV[2])
  end
  return 1
  """

  @impl Durex.Store
  @spec write(String.t(), binary(), keyword()) :: :ok | {:error, term()}
  def write(key, payload, opts \\ []) do
    with {:ok, conn} <- connection(opts) do
      command = set_command(key, payload, opts)

      case Redix.command(conn, command) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @impl Durex.Store
  @spec read(String.t()) :: {:ok, binary() | nil} | {:error, term()}
  def read(key), do: read(key, [])

  @impl Durex.Store
  @spec read(String.t(), keyword()) :: {:ok, binary() | nil} | {:error, term()}
  def read(key, opts) do
    with {:ok, conn} <- connection(opts) do
      case Redix.command(conn, ["GET", key]) do
        {:ok, nil} -> {:ok, nil}
        {:ok, binary} when is_binary(binary) -> {:ok, binary}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @impl Durex.Store
  @spec delete(String.t()) :: :ok | {:error, term()}
  def delete(key), do: delete(key, [])

  @impl Durex.Store
  @spec delete(String.t(), keyword()) :: :ok | {:error, term()}
  def delete(key, opts) do
    with {:ok, conn} <- connection(opts) do
      case Redix.command(conn, ["DEL", key]) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @impl Durex.Store
  @spec read_with_token(String.t(), keyword()) ::
          {:ok, {binary(), Durex.Store.token()} | nil} | {:error, term()}
  def read_with_token(key, opts \\ []) do
    case read(key, opts) do
      {:ok, nil} -> {:ok, nil}
      {:ok, binary} -> {:ok, {binary, token(binary)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl Durex.Store
  @spec write_cas(String.t(), binary(), Durex.Store.token() | :none, keyword()) ::
          {:ok, Durex.Store.token()} | {:error, :conflict | term()}
  def write_cas(key, payload, expected_token, opts \\ [])

  def write_cas(key, payload, :none, opts) do
    with {:ok, conn} <- connection(opts) do
      command = set_command(key, payload, opts) ++ ["NX"]

      case Redix.command(conn, command) do
        {:ok, "OK"} -> {:ok, token(payload)}
        {:ok, nil} -> {:error, :conflict}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def write_cas(key, payload, expected_token, opts) when is_binary(expected_token) do
    with {:ok, conn} <- connection(opts) do
      ttl_arg =
        case Keyword.get(opts, :ttl) do
          ttl when is_integer(ttl) and ttl > 0 -> Integer.to_string(ttl)
          _other -> ""
        end

      command = ["EVAL", @cas_update_script, 1, key, expected_token, payload, ttl_arg]

      case Redix.command(conn, command) do
        {:ok, 1} -> {:ok, token(payload)}
        {:ok, 0} -> {:error, :conflict}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @impl Durex.Store
  @spec ensure_ready(keyword()) :: :ok | {:error, term()}
  def ensure_ready(opts \\ []) do
    with {:ok, conn} <- connection(opts) do
      if Keyword.get(opts, :probe, false) do
        probe_connection(conn)
      else
        :ok
      end
    end
  end

  @spec probe_connection(term()) :: :ok | {:error, term()}
  defp probe_connection(conn) do
    case Redix.command(conn, ["PING"]) do
      {:ok, "PONG"} -> :ok
      {:ok, other} -> {:error, {:unexpected_response, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec token(binary()) :: Durex.Store.token()
  defp token(binary) do
    :sha
    |> :crypto.hash(binary)
    |> Base.encode16(case: :lower)
  end

  @spec set_command(String.t(), binary(), keyword()) :: [String.t() | binary() | integer()]
  defp set_command(key, payload, opts) do
    case Keyword.get(opts, :ttl) do
      ttl when is_integer(ttl) and ttl > 0 -> ["SET", key, payload, "EX", ttl]
      _other -> ["SET", key, payload]
    end
  end

  @spec connection(keyword()) :: {:ok, term()} | {:error, :connection_not_configured}
  defp connection(opts) do
    merged = Keyword.merge(Application.get_env(:durex, __MODULE__, []), opts)

    case Keyword.fetch(merged, :connection) do
      {:ok, name} -> {:ok, name}
      :error -> {:error, :connection_not_configured}
    end
  end
end
