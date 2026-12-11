defmodule Durex.Store do
  @moduledoc """
  Behaviour and dispatch helpers for Durex checkpoint storage backends.

  Stores operate on raw binaries (JSON-encoded by Durex core). TTL and
  per-module store options are passed in `opts` — stores that don't support
  particular options can ignore them.

  Stores may optionally implement `read/2`, `delete/2`, `read_with_token/2`,
  `write_cas/4`, and `ensure_ready/1` to support per-module configuration,
  optimistic concurrency (CAS) fencing, and startup readiness checks.
  """

  @typedoc "Opaque concurrency token (e.g., ETag or content hash) returned by CAS-capable stores."
  @type token :: String.t()

  @typedoc "A store module or a `{module, opts}` tuple for per-module store configuration."
  @type store_spec :: module() | {module(), keyword()}

  @doc """
  Writes a binary payload at the given key.

  The `opts` keyword list may contain `:ttl` (seconds) and store-specific overrides.
  Returns `:ok` or `{:error, reason}`.
  """
  @callback write(key :: String.t(), payload :: binary(), opts :: keyword()) ::
              :ok | {:error, term()}

  @doc """
  Reads a binary payload from the given key.

  Returns `{:ok, binary}` when the key exists, `{:ok, nil}` when it does not,
  or `{:error, reason}` on failure.
  """
  @callback read(key :: String.t()) :: {:ok, binary() | nil} | {:error, term()}

  @doc """
  Reads a binary payload from the given key using store-specific options.
  """
  @callback read(key :: String.t(), opts :: keyword()) :: {:ok, binary() | nil} | {:error, term()}

  @doc """
  Removes the given key from the store.

  Deleting a non-existent key returns `:ok`.
  Returns `:ok` or `{:error, reason}`.
  """
  @callback delete(key :: String.t()) :: :ok | {:error, term()}

  @doc """
  Removes the given key from the store using store-specific options.
  """
  @callback delete(key :: String.t(), opts :: keyword()) :: :ok | {:error, term()}

  @doc """
  Reads a binary payload along with its concurrency token for CAS updates.

  Returns `{:ok, {binary, token}}` when the key exists, `{:ok, nil}` when missing,
  or `{:error, reason}` on failure.
  """
  @callback read_with_token(key :: String.t(), opts :: keyword()) ::
              {:ok, {binary(), token()} | nil} | {:error, term()}

  @doc """
  Conditionally writes a binary payload only if the stored token matches `expected_token`.

  Pass `:none` as `expected_token` to perform a create-only write that fails with
  `{:error, :conflict}` if the key already exists.
  """
  @callback write_cas(
              key :: String.t(),
              payload :: binary(),
              expected_token :: token() | :none,
              opts :: keyword()
            ) :: {:ok, token()} | {:error, :conflict | term()}

  @doc """
  Validates configuration and optionally probes backend readiness at startup.
  """
  @callback ensure_ready(opts :: keyword()) :: :ok | {:error, term()}

  @optional_callbacks read: 2,
                      delete: 2,
                      read_with_token: 2,
                      write_cas: 4,
                      ensure_ready: 1

  @doc """
  Normalizes a store specification into `{module, store_opts}`.
  """
  @spec normalize_spec(store_spec()) :: {module(), keyword()}
  def normalize_spec(module) when is_atom(module), do: {module, []}

  def normalize_spec({module, opts}) when is_atom(module) and is_list(opts), do: {module, opts}

  def normalize_spec(other) do
    raise ArgumentError,
          "expected store to be a module or {module, keyword}, got: #{inspect(other)}"
  end

  @doc """
  Returns `true` if the store supports compare-and-swap (`read_with_token/2` and `write_cas/4`).
  """
  @spec supports_cas?(store_spec()) :: boolean()
  def supports_cas?(store_spec) do
    {module, _opts} = normalize_spec(store_spec)

    Code.ensure_loaded?(module) and
      function_exported?(module, :read_with_token, 2) and
      function_exported?(module, :write_cas, 4)
  end

  @doc """
  Dispatches a write to `store_spec`, merging store options with call options.
  """
  @spec write(store_spec(), String.t(), binary(), keyword()) :: :ok | {:error, term()}
  def write(store_spec, key, payload, opts \\ []) do
    {module, store_opts} = normalize_spec(store_spec)
    module.write(key, payload, Keyword.merge(store_opts, opts))
  end

  @doc """
  Dispatches a read to `store_spec`, using `read/2` when exported or falling back to `read/1`.
  """
  @spec read(store_spec(), String.t(), keyword()) :: {:ok, binary() | nil} | {:error, term()}
  def read(store_spec, key, opts \\ []) do
    {module, store_opts} = normalize_spec(store_spec)
    merged = Keyword.merge(store_opts, opts)

    if Code.ensure_loaded?(module) and function_exported?(module, :read, 2) do
      module.read(key, merged)
    else
      module.read(key)
    end
  end

  @doc """
  Dispatches a delete to `store_spec`, using `delete/2` when exported or falling back to `delete/1`.
  """
  @spec delete(store_spec(), String.t(), keyword()) :: :ok | {:error, term()}
  def delete(store_spec, key, opts \\ []) do
    {module, store_opts} = normalize_spec(store_spec)
    merged = Keyword.merge(store_opts, opts)

    if Code.ensure_loaded?(module) and function_exported?(module, :delete, 2) do
      module.delete(key, merged)
    else
      module.delete(key)
    end
  end

  @doc """
  Dispatches a token-aware read to `store_spec` if CAS is supported.
  """
  @spec read_with_token(store_spec(), String.t(), keyword()) ::
          {:ok, {binary(), token()} | nil} | {:error, term()}
  def read_with_token(store_spec, key, opts \\ []) do
    {module, store_opts} = normalize_spec(store_spec)
    merged = Keyword.merge(store_opts, opts)

    if Code.ensure_loaded?(module) and function_exported?(module, :read_with_token, 2) do
      module.read_with_token(key, merged)
    else
      {:error, :cas_not_supported}
    end
  end

  @doc """
  Dispatches a compare-and-swap write to `store_spec` if CAS is supported.
  """
  @spec write_cas(store_spec(), String.t(), binary(), token() | :none, keyword()) ::
          {:ok, token()} | {:error, :conflict | term()}
  def write_cas(store_spec, key, payload, expected_token, opts \\ []) do
    {module, store_opts} = normalize_spec(store_spec)
    merged = Keyword.merge(store_opts, opts)

    if Code.ensure_loaded?(module) and function_exported?(module, :write_cas, 4) do
      module.write_cas(key, payload, expected_token, merged)
    else
      {:error, :cas_not_supported}
    end
  end

  @doc """
  Dispatches `ensure_ready/1` to `store_spec` if exported, otherwise returns `:ok`.
  """
  @spec ensure_ready(store_spec(), keyword()) :: :ok | {:error, term()}
  def ensure_ready(store_spec, opts \\ []) do
    {module, store_opts} = normalize_spec(store_spec)
    merged = Keyword.merge(store_opts, opts)

    if Code.ensure_loaded?(module) and function_exported?(module, :ensure_ready, 1) do
      module.ensure_ready(merged)
    else
      :ok
    end
  end
end
