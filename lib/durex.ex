defmodule Durex do
  @moduledoc """
  GenServer state checkpointing to external stores.

  Durex extracts crash recovery and node-migration resilience into a reusable
  package with a macro-based API, pluggable storage backends, optimistic
  concurrency fencing, and built-in graceful degradation.

  ## Usage

      defmodule MyApp.SessionServer do
        use GenServer
        use Durex,
          store: Durex.Store.Redis,
          interval: 30_000,
          ttl: 300,
          version: 1,
          checkpoint_on_terminate: true

        def init(args) do
          state = %__MODULE__{session_id: args[:session_id], data: %{}}
          state = Durex.start_sync(__MODULE__, state)

          case Durex.maybe_restore(__MODULE__, state) do
            {:ok, nil} -> {:ok, state}
            {:ok, restored} -> {:ok, struct!(state, restored)}
          end
        end

        @impl Durex
        def serialize(state), do: Map.take(state, [:session_id, :data])

        @impl Durex
        def deserialize(data) do
          Map.new(data, fn {k, v} -> {String.to_existing_atom(k), v} end)
        end

        @impl Durex
        def checkpoint_key(state), do: state.session_id
      end

  ## State & Bookkeeping

  State may be any map or struct — Durex stores periodic sync bookkeeping in
  the process dictionary under `{Durex, module}` and never mutates your state.
  Use `Durex.sync_info/1` to inspect sync status and `Durex.stop_sync/1` to
  cancel periodic checkpointing.

  `serialize/1` must return a plain map (not a struct or non-map).

  ## Deserialization Note

  JSON round-tripping converts atom keys to strings. Your `deserialize/1`
  callback must handle this. Use `String.to_existing_atom/1` (never
  `String.to_atom/1`) to convert keys back safely.

  ## Telemetry Events

  Durex emits the following telemetry events:

  - `[:durex, :checkpoint, :write]` — successful checkpoint write.
    Measurements: `%{duration: native_time}`. Metadata: `%{module: module}`.
  - `[:durex, :checkpoint, :write_failed]` — checkpoint write failed.
    Metadata: `%{module: module, reason: term}`.
  - `[:durex, :checkpoint, :conflict]` — CAS checkpoint conflict detected.
    Metadata: `%{module: module, key: String.t(), policy: :halt | :stop}`.
  - `[:durex, :checkpoint, :skipped]` — checkpoint skipped.
    Metadata: `%{module: module, reason: :unchanged | :payload_too_large | :encode_failed}`.
  - `[:durex, :restore, :ok]` — successful restore.
    Metadata: `%{module: module, found: boolean, recovered: boolean}`.
  - `[:durex, :restore, :failed]` — restore failed.
    Metadata: `%{module: module, reason: term}`.
  """

  alias Durex.Checkpoint
  alias Durex.CheckpointError
  alias Durex.Key
  alias Durex.Store

  require Logger

  @type conflict_policy :: :overwrite | :halt | :stop

  @type sync_info :: %{
          interval: pos_integer(),
          timer_ref: reference() | nil,
          last_checkpoint_at: integer() | nil,
          last_synced_hash: binary() | nil,
          last_token: Store.token() | :none
        }

  @doc """
  Serializes the GenServer state into a plain map for storage.
  """
  @callback serialize(state :: map()) :: map()

  @doc """
  Deserializes stored data back into a form suitable for merging into state.

  Note: JSON round-tripping converts atom keys to strings. Use
  `String.to_existing_atom/1` to safely convert keys back.
  """
  @callback deserialize(data :: map()) :: map()

  @doc """
  Returns a string key identifying this specific process instance.

  Must return a non-empty binary.
  """
  @callback checkpoint_key(state :: map()) :: String.t()

  @typedoc """
  Structured reason describing why a checkpoint restore could not produce data.

  - `:missing_checkpoint` — no checkpoint exists for the key.
  - `{:version_mismatch, expected, actual}` — stored version differs from the module's configured version.
  - `{:invalid_envelope, decoded}` — stored JSON doesn't match the `%{"v" => _, "d" => _}` envelope.
    **Security note:** `decoded` contains the raw parsed JSON from the store.
    If the store is a shared or untrusted resource, treat this data as untrusted input.
  - `{:corrupted_json, reason}` — stored binary is not valid JSON.
  - `{:store_read_error, reason}` — the store returned an error during read.
  """
  @type restore_conflict_reason ::
          :missing_checkpoint
          | {:version_mismatch, expected :: pos_integer(), actual :: term()}
          | {:invalid_envelope, term()}
          | {:corrupted_json, term()}
          | {:store_read_error, term()}

  @doc """
  Migrates stored JSON data from an older checkpoint version into the current
  schema format before `deserialize/1` is invoked.

  Return a migrated map (which will be passed to `deserialize/1`), or `nil` to
  fall through to `restore_conflicted/3`.
  """
  @callback migrate(old_version :: term(), data :: map()) :: map() | nil

  @doc """
  Called when a checkpoint restore encounters a conflict.

  Receives the conflict reason, the fully built checkpoint key, and an options
  keyword list. On `:version_mismatch`, `opts` contains `[data: stored_data]`
  with the decoded payload from the older version; otherwise `opts` is `[]`.
  Return a map to recover with that data, or `nil` to preserve the default
  `{:ok, nil}` behavior.

  Maps returned from this callback are used **directly** — they bypass
  `deserialize/1`. Returning any value that is not a map or `nil` raises
  `ArgumentError`.
  """
  @callback restore_conflicted(restore_conflict_reason(), key :: String.t(), opts :: keyword()) ::
              map() | nil

  @doc """
  Called inline after a checkpoint write succeeds.

  Not invoked when a checkpoint is skipped (e.g., unchanged state) or fails.
  """
  @callback after_checkpoint(state :: map(), key :: String.t()) :: term()

  @doc """
  Called when a CAS-fenced checkpoint write fails due to a concurrent writer.

  Return `:ok` to follow the configured `:conflict` policy (`:halt` or `:stop`),
  or `{:stop, reason}` to stop the GenServer with a custom reason during
  periodic sync.
  """
  @callback checkpoint_conflicted(state :: map(), key :: String.t()) :: :ok | {:stop, term()}

  @optional_callbacks migrate: 2,
                      restore_conflicted: 3,
                      after_checkpoint: 2,
                      checkpoint_conflicted: 2

  defmacro __using__(opts) do
    store = Keyword.get(opts, :store) || raise ArgumentError, "use Durex requires :store option"
    interval = Keyword.get(opts, :interval, 30_000)
    ttl = Keyword.get(opts, :ttl, nil)
    version = Keyword.get(opts, :version, 1)
    conflict = Keyword.get(opts, :conflict, :overwrite)
    checkpoint_on_terminate = Keyword.get(opts, :checkpoint_on_terminate, false)

    validate_using_opts!(interval, ttl, version, conflict, checkpoint_on_terminate)

    terminate_ast = maybe_terminate_ast(checkpoint_on_terminate)

    quote do
      @behaviour Durex

      @__durex_store__ unquote(store)
      _ = Durex.Store.normalize_spec(@__durex_store__)
      @__durex_interval__ unquote(interval)
      @__durex_ttl__ unquote(ttl)
      @__durex_version__ unquote(version)
      @__durex_conflict__ unquote(conflict)
      @__durex_checkpoint_on_terminate__ unquote(checkpoint_on_terminate)

      @impl Durex
      def migrate(_old_version, _data), do: nil

      @impl Durex
      def restore_conflicted(_reason, _key, _opts), do: nil

      @impl Durex
      def after_checkpoint(_state, _key), do: :ok

      @impl Durex
      def checkpoint_conflicted(_state, _key), do: :ok

      defoverridable migrate: 2,
                     restore_conflicted: 3,
                     after_checkpoint: 2,
                     checkpoint_conflicted: 2

      @doc false
      @spec __durex_config__() :: keyword()
      def __durex_config__ do
        [
          store: @__durex_store__,
          interval: @__durex_interval__,
          ttl: @__durex_ttl__,
          version: @__durex_version__,
          conflict: @__durex_conflict__,
          checkpoint_on_terminate: @__durex_checkpoint_on_terminate__
        ]
      end

      @doc false
      @impl GenServer
      def handle_info(:__durex_sync__, state) do
        Durex.handle_sync(__MODULE__, state)
      end

      @doc false
      @impl GenServer
      def handle_info({:__durex_sync_and_stop__, reason}, state) do
        Durex.handle_sync_and_stop(__MODULE__, reason, state)
      end

      unquote(terminate_ast)
    end
  end

  @spec validate_using_opts!(term(), term(), term(), term(), term()) :: :ok
  defp validate_using_opts!(interval, ttl, version, conflict, checkpoint_on_terminate) do
    validate_ttl!(ttl)
    validate_positive_int!(:interval, interval)
    validate_positive_int!(:version, version)
    validate_conflict!(conflict)
    validate_boolean!(:checkpoint_on_terminate, checkpoint_on_terminate)
  end

  @spec validate_ttl!(term()) :: :ok
  defp validate_ttl!(nil), do: :ok
  defp validate_ttl!(ttl) when is_integer(ttl) and ttl >= 1, do: :ok

  defp validate_ttl!(ttl) do
    raise ArgumentError, "use Durex :ttl must be a positive integer or nil, got: #{inspect(ttl)}"
  end

  @spec validate_positive_int!(atom(), term()) :: :ok
  defp validate_positive_int!(_key, value) when is_integer(value) and value >= 1, do: :ok

  defp validate_positive_int!(key, value) do
    raise ArgumentError, "use Durex :#{key} must be a positive integer, got: #{inspect(value)}"
  end

  @spec validate_conflict!(term()) :: :ok
  defp validate_conflict!(policy) when policy in [:overwrite, :halt, :stop], do: :ok

  defp validate_conflict!(policy) do
    raise ArgumentError,
          "use Durex :conflict must be :overwrite, :halt, or :stop, got: #{inspect(policy)}"
  end

  @spec validate_boolean!(atom(), term()) :: :ok
  defp validate_boolean!(_key, value) when is_boolean(value), do: :ok

  defp validate_boolean!(key, value) do
    raise ArgumentError, "use Durex :#{key} must be a boolean, got: #{inspect(value)}"
  end

  @spec maybe_terminate_ast(boolean()) :: Macro.t()
  defp maybe_terminate_ast(false), do: nil

  defp maybe_terminate_ast(true) do
    quote do
      @impl GenServer
      def terminate(_reason, state) do
        Durex.checkpoint(__MODULE__, state, skip_unchanged: true)
      end

      defoverridable terminate: 2
    end
  end

  @doc """
  Starts periodic checkpointing for `module` in the current process and returns
  `state` unchanged.

  Bookkeeping is kept in the process dictionary under `{Durex, module}`, so
  `state` may be any map or struct. When `checkpoint_on_terminate: true` is
  configured, this also enables `Process.flag(:trap_exit, true)`.
  """
  @spec start_sync(module(), state) :: state when state: map()
  def start_sync(module, state) when is_map(state) do
    existing = Process.get({__MODULE__, module})

    if is_map(existing) and is_reference(existing.timer_ref) do
      raise ArgumentError,
            "Durex.start_sync/2 called while periodic sync is already running for #{inspect(module)}. " <>
              "Call Durex.stop_sync/1 first or avoid calling start_sync more than once."
    end

    config = module.__durex_config__()
    interval = config[:interval]

    if config[:checkpoint_on_terminate] do
      Process.flag(:trap_exit, true)
    end

    timer_ref = Process.send_after(self(), :__durex_sync__, interval)

    info =
      existing
      |> default_sync_info(interval)
      |> Map.merge(%{interval: interval, timer_ref: timer_ref})

    Process.put({__MODULE__, module}, info)
    state
  end

  @doc """
  Cancels the periodic sync timer and clears bookkeeping for `module` in the
  current process.
  """
  @spec stop_sync(module()) :: :ok
  def stop_sync(module) do
    case Process.delete({__MODULE__, module}) do
      %{timer_ref: ref} when is_reference(ref) ->
        Process.cancel_timer(ref)
        :ok

      _other ->
        :ok
    end
  end

  @doc """
  Returns the current process's sync bookkeeping map for `module`, or `nil` if
  sync has not been initialized.
  """
  @spec sync_info(module()) :: sync_info() | nil
  def sync_info(module) do
    Process.get({__MODULE__, module})
  end

  @doc """
  Validates configuration and optionally probes backend readiness for `module`'s
  configured store.

  Pass `probe: true` to perform a live backend connectivity check.
  """
  @spec ensure_ready(module(), keyword()) :: :ok | {:error, term()}
  def ensure_ready(module, opts \\ []) do
    config = module.__durex_config__()
    Store.ensure_ready(config[:store], opts)
  end

  @doc """
  Writes a checkpoint of the current state to the configured store.

  ## Options

  - `:strict` — when `true`, returns `:ok | {:error, reason}` instead of
    swallowing failures (default: `false`).
  - `:skip_unchanged` — when `true`, hashes serialized state and skips the
    store write if unchanged and TTL refresh is not due (default: `false`;
    enabled automatically during periodic sync ticks).
  - `:force` — when `true`, always writes even if `:skip_unchanged` is set
    (default: `false`).

  Emits `[:durex, :checkpoint, :write]` on success,
  `[:durex, :checkpoint, :write_failed]` on store error,
  `[:durex, :checkpoint, :conflict]` on CAS conflict, and
  `[:durex, :checkpoint, :skipped]` when skipped.
  """
  @spec checkpoint(module(), map(), keyword()) :: :ok | {:error, term()}
  def checkpoint(module, state, opts \\ []) when is_map(state) and is_list(opts) do
    strict? = Keyword.get(opts, :strict, false)

    case perform_checkpoint(module, state, opts) do
      {:ok, _status} -> :ok
      {:error, reason, _key, _action} when strict? -> {:error, reason}
      {:error, _reason, _key, _action} -> :ok
    end
  end

  @doc """
  Strict variant of `checkpoint/3` that raises `Durex.CheckpointError` on
  failure.
  """
  @spec checkpoint!(module(), map(), keyword()) :: :ok
  def checkpoint!(module, state, opts \\ []) when is_map(state) and is_list(opts) do
    case perform_checkpoint(module, state, Keyword.put(opts, :strict, true)) do
      {:ok, _status} ->
        :ok

      {:error, reason, key, _action} ->
        raise CheckpointError,
          module: module,
          key: key,
          operation: :checkpoint,
          reason: reason
    end
  end

  @doc """
  Attempts to restore a checkpoint from the configured store.

  Returns `{:ok, deserialized_data}` if a valid checkpoint exists (or was
  migrated/recovered), or `{:ok, nil}` if no checkpoint is found, version
  mismatches without migration/recovery, or a store error occurs.

  Emits `[:durex, :restore, :ok]` on success (with `found` and `recovered`
  flags) and `[:durex, :restore, :failed]` on unrecovered store read errors.
  """
  @spec maybe_restore(module(), map()) :: {:ok, map() | nil}
  def maybe_restore(module, state) when is_map(state) do
    config = module.__durex_config__()
    store = config[:store]
    version = config[:version]
    key = Key.build(module, module.checkpoint_key(state))

    case read_from_store(store, key, config[:conflict]) do
      {:ok, nil, token} ->
        record_token(module, config[:interval], token)
        handle_conflict(module, :missing_checkpoint, key, [])

      {:ok, binary, token} ->
        record_token(module, config[:interval], token)
        decode_and_restore(module, binary, version, key)

      {:error, reason} ->
        Logger.warning("[Durex] Checkpoint read failed: #{inspect(reason)}")
        handle_conflict(module, {:store_read_error, reason}, key, [])
    end
  end

  @doc """
  Deletes the checkpoint for the given module and state from the configured store.

  Pass `strict: true` to receive `:ok | {:error, reason}` instead of swallowing
  store errors.
  """
  @spec delete(module(), map(), keyword()) :: :ok | {:error, term()}
  def delete(module, state, opts \\ []) when is_map(state) and is_list(opts) do
    strict? = Keyword.get(opts, :strict, false)
    config = module.__durex_config__()
    key = Key.build(module, module.checkpoint_key(state))

    case Store.delete(config[:store], key) do
      :ok ->
        clear_synced_state(module)
        :ok

      {:error, reason} ->
        Logger.warning("[Durex] Checkpoint delete failed: #{inspect(reason)}")
        if strict?, do: {:error, reason}, else: :ok
    end
  end

  @doc """
  Strict variant of `delete/3` that raises `Durex.CheckpointError` on failure.
  """
  @spec delete!(module(), map(), keyword()) :: :ok
  def delete!(module, state, opts \\ []) when is_map(state) and is_list(opts) do
    config = module.__durex_config__()
    key = Key.build(module, module.checkpoint_key(state))

    case Store.delete(config[:store], key) do
      :ok ->
        clear_synced_state(module)
        :ok

      {:error, reason} ->
        Logger.warning("[Durex] Checkpoint delete failed: #{inspect(reason)}")

        raise CheckpointError,
          module: module,
          key: key,
          operation: :delete,
          reason: reason
    end
  end

  @doc """
  Handles a periodic `:__durex_sync__` tick for `module`.

  Invoked automatically by the `handle_info/2` clause injected by `use Durex`.
  """
  @spec handle_sync(module(), map()) :: {:noreply, map()} | {:stop, term(), map()}
  def handle_sync(module, state) when is_map(state) do
    case sync_info(module) do
      %{timer_ref: ref} when is_reference(ref) ->
        run_periodic_sync(module, state)

      _inactive ->
        {:noreply, state}
    end
  end

  @doc """
  Handles a `{:__durex_sync_and_stop__, reason}` drain message for `module`.

  Cancels the periodic timer, runs a final checkpoint (skipping if unchanged),
  and returns `{:stop, reason, state}`.
  """
  @spec handle_sync_and_stop(module(), term(), map()) :: {:stop, term(), map()}
  def handle_sync_and_stop(module, reason, state) when is_map(state) do
    cancel_active_timer(module)
    checkpoint(module, state, skip_unchanged: true)
    {:stop, reason, state}
  end

  @spec run_periodic_sync(module(), map()) :: {:noreply, map()} | {:stop, term(), map()}
  defp run_periodic_sync(module, state) do
    case perform_checkpoint(module, state, skip_unchanged: true) do
      {:error, :conflict, key, callback_result} ->
        handle_periodic_conflict(module, state, key, callback_result)

      _ok_or_other_error ->
        reschedule_timer(module)
        {:noreply, state}
    end
  end

  @spec handle_periodic_conflict(module(), map(), String.t(), :ok | {:stop, term()}) ::
          {:noreply, map()} | {:stop, term(), map()}
  defp handle_periodic_conflict(module, state, key, callback_result) do
    cancel_active_timer(module)
    policy = module.__durex_config__()[:conflict]

    case callback_result do
      {:stop, reason} -> {:stop, reason, state}
      _other when policy == :stop -> {:stop, {:durex_conflict, key}, state}
      _other -> {:noreply, state}
    end
  end

  @spec perform_checkpoint(module(), map(), keyword()) ::
          {:ok, :written | :skipped} | {:error, term(), String.t(), :ok | {:stop, term()}}
  defp perform_checkpoint(module, state, opts) do
    config = module.__durex_config__()
    serialized = state |> module.serialize() |> validate_serialized!(module)
    key = Key.build(module, module.checkpoint_key(state))
    hash = Checkpoint.hash(serialized)
    now_ms = System.monotonic_time(:millisecond)

    if skip_unchanged?(module, hash, config[:ttl], now_ms, opts) do
      :telemetry.execute([:durex, :checkpoint, :skipped], %{}, %{
        module: module,
        reason: :unchanged
      })

      {:ok, :skipped}
    else
      encode_and_write(module, state, serialized, key, hash, now_ms, config)
    end
  end

  @spec encode_and_write(module(), map(), map(), String.t(), binary(), integer(), keyword()) ::
          {:ok, :written} | {:error, term(), String.t(), :ok | {:stop, term()}}
  defp encode_and_write(module, state, serialized, key, hash, now_ms, config) do
    case Checkpoint.encode(serialized, config[:version]) do
      {:ok, payload} ->
        write_payload(module, state, key, payload, hash, now_ms, config)

      {:error, reason} ->
        :telemetry.execute([:durex, :checkpoint, :skipped], %{}, %{
          module: module,
          reason: reason
        })

        {:error, reason, key, :ok}
    end
  end

  @spec write_payload(module(), map(), String.t(), binary(), binary(), integer(), keyword()) ::
          {:ok, :written} | {:error, term(), String.t(), :ok | {:stop, term()}}
  defp write_payload(module, state, key, payload, hash, now_ms, config) do
    ttl = config[:ttl]
    store_opts = if ttl, do: [ttl: ttl], else: []
    start_time = System.monotonic_time()

    case write_to_store(module, config, key, payload, store_opts) do
      {:ok, new_token} ->
        duration = System.monotonic_time() - start_time
        record_write_success(module, config[:interval], hash, now_ms, new_token)

        :telemetry.execute([:durex, :checkpoint, :write], %{duration: duration}, %{module: module})

        module.after_checkpoint(state, key)
        {:ok, :written}

      {:error, :conflict} ->
        policy = config[:conflict]
        Logger.warning("[Durex] Checkpoint CAS conflict for #{key} (policy: #{policy})")

        :telemetry.execute([:durex, :checkpoint, :conflict], %{}, %{
          module: module,
          key: key,
          policy: policy
        })

        action = module.checkpoint_conflicted(state, key)
        {:error, :conflict, key, action}

      {:error, reason} ->
        Logger.warning("[Durex] Checkpoint write failed: #{inspect(reason)}")

        :telemetry.execute([:durex, :checkpoint, :write_failed], %{}, %{
          module: module,
          reason: reason
        })

        {:error, reason, key, :ok}
    end
  end

  @spec write_to_store(module(), keyword(), String.t(), binary(), keyword()) ::
          {:ok, Store.token() | :none} | {:error, term()}
  defp write_to_store(module, config, key, payload, store_opts) do
    store = config[:store]

    if config[:conflict] == :overwrite do
      with :ok <- Store.write(store, key, payload, store_opts) do
        {:ok, current_token(module)}
      end
    else
      Store.write_cas(store, key, payload, current_token(module), store_opts)
    end
  end

  @spec read_from_store(Store.store_spec(), String.t(), conflict_policy()) ::
          {:ok, binary() | nil, Store.token() | :none} | {:error, term()}
  defp read_from_store(store, key, :overwrite) do
    case Store.read(store, key) do
      {:ok, binary} -> {:ok, binary, :none}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_from_store(store, key, _cas_policy) do
    case Store.read_with_token(store, key) do
      {:ok, nil} -> {:ok, nil, :none}
      {:ok, {binary, token}} -> {:ok, binary, token}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec decode_and_restore(module(), binary(), pos_integer(), String.t()) :: {:ok, map() | nil}
  defp decode_and_restore(module, binary, version, key) do
    case Checkpoint.decode_envelope(binary, version) do
      {:ok, data} ->
        :telemetry.execute([:durex, :restore, :ok], %{}, %{
          module: module,
          found: true,
          recovered: false
        })

        {:ok, module.deserialize(data)}

      {:conflict, {:version_mismatch, _expected, actual} = reason, [data: stored_data] = opts} ->
        migrate_or_conflict(module, actual, stored_data, reason, key, opts)

      {:conflict, reason, opts} ->
        handle_conflict(module, reason, key, opts)
    end
  end

  @spec migrate_or_conflict(
          module(),
          term(),
          map(),
          restore_conflict_reason(),
          String.t(),
          keyword()
        ) :: {:ok, map() | nil}
  defp migrate_or_conflict(module, old_version, stored_data, reason, key, opts) do
    case module.migrate(old_version, stored_data) do
      nil ->
        handle_conflict(module, reason, key, opts)

      migrated when is_map(migrated) ->
        :telemetry.execute([:durex, :restore, :ok], %{}, %{
          module: module,
          found: true,
          recovered: true
        })

        {:ok, module.deserialize(migrated)}

      other ->
        raise ArgumentError,
              "migrate/2 must return a map or nil, got: #{inspect(other)}"
    end
  end

  @spec handle_conflict(module(), restore_conflict_reason(), String.t(), keyword()) ::
          {:ok, map() | nil}
  defp handle_conflict(module, reason, key, opts) do
    case module.restore_conflicted(reason, key, opts) do
      nil ->
        emit_unrecovered_telemetry(module, reason)
        {:ok, nil}

      data when is_map(data) ->
        :telemetry.execute([:durex, :restore, :ok], %{}, %{
          module: module,
          found: false,
          recovered: true
        })

        {:ok, data}

      other ->
        raise ArgumentError,
              "restore_conflicted/3 must return a map or nil, got: #{inspect(other)}"
    end
  end

  @spec emit_unrecovered_telemetry(module(), restore_conflict_reason()) :: :ok
  defp emit_unrecovered_telemetry(module, {:store_read_error, reason}) do
    :telemetry.execute([:durex, :restore, :failed], %{}, %{module: module, reason: reason})
  end

  defp emit_unrecovered_telemetry(module, _reason) do
    :telemetry.execute([:durex, :restore, :ok], %{}, %{
      module: module,
      found: false,
      recovered: false
    })
  end

  @spec validate_serialized!(term(), module()) :: map()
  defp validate_serialized!(%struct{}, module) do
    raise ArgumentError,
          "#{inspect(module)}.serialize/1 must return a plain map, got struct: #{inspect(struct)}"
  end

  defp validate_serialized!(data, _module) when is_map(data), do: data

  defp validate_serialized!(other, module) do
    raise ArgumentError,
          "#{inspect(module)}.serialize/1 must return a plain map, got: #{inspect(other)}"
  end

  @spec skip_unchanged?(module(), binary(), pos_integer() | nil, integer(), keyword()) ::
          boolean()
  defp skip_unchanged?(module, hash, ttl, now_ms, opts) do
    skip? = Keyword.get(opts, :skip_unchanged, false) and not Keyword.get(opts, :force, false)

    if skip? do
      case sync_info(module) do
        %{last_synced_hash: ^hash, last_checkpoint_at: last_at} when is_integer(last_at) ->
          not ttl_refresh_due?(last_at, ttl, now_ms)

        _other ->
          false
      end
    else
      false
    end
  end

  @spec ttl_refresh_due?(integer(), pos_integer() | nil, integer()) :: boolean()
  defp ttl_refresh_due?(_last_at, nil, _now_ms), do: false

  defp ttl_refresh_due?(last_at, ttl, now_ms) when is_integer(ttl) and ttl > 0 do
    half_life_ms = div(ttl * 1_000, 2)
    now_ms - last_at >= half_life_ms
  end

  @spec default_sync_info(sync_info() | nil, pos_integer()) :: sync_info()
  defp default_sync_info(%{} = existing, _interval), do: existing

  defp default_sync_info(nil, interval) do
    %{
      interval: interval,
      timer_ref: nil,
      last_checkpoint_at: nil,
      last_synced_hash: nil,
      last_token: :none
    }
  end

  @spec current_token(module()) :: Store.token() | :none
  defp current_token(module) do
    case sync_info(module) do
      %{last_token: token} -> token
      _other -> :none
    end
  end

  @spec record_token(module(), pos_integer(), Store.token() | :none) :: :ok
  defp record_token(module, interval, token) do
    info =
      module
      |> sync_info()
      |> default_sync_info(interval)
      |> Map.put(:last_token, token)

    Process.put({__MODULE__, module}, info)
    :ok
  end

  @spec record_write_success(module(), pos_integer(), binary(), integer(), Store.token() | :none) ::
          :ok
  defp record_write_success(module, interval, hash, now_ms, token) do
    info =
      module
      |> sync_info()
      |> default_sync_info(interval)
      |> Map.merge(%{
        last_checkpoint_at: now_ms,
        last_synced_hash: hash,
        last_token: token
      })

    Process.put({__MODULE__, module}, info)
    :ok
  end

  @spec clear_synced_state(module()) :: :ok
  defp clear_synced_state(module) do
    case sync_info(module) do
      %{} = info ->
        Process.put({__MODULE__, module}, %{
          info
          | last_synced_hash: nil,
            last_token: :none
        })

        :ok

      nil ->
        :ok
    end
  end

  @spec cancel_active_timer(module()) :: :ok
  defp cancel_active_timer(module) do
    case sync_info(module) do
      %{timer_ref: ref} = info when is_reference(ref) ->
        Process.cancel_timer(ref)
        Process.put({__MODULE__, module}, %{info | timer_ref: nil})
        :ok

      _other ->
        :ok
    end
  end

  @spec reschedule_timer(module()) :: :ok
  defp reschedule_timer(module) do
    case sync_info(module) do
      %{} = info ->
        interval = module.__durex_config__()[:interval]
        timer_ref = Process.send_after(self(), :__durex_sync__, interval)
        Process.put({__MODULE__, module}, %{info | interval: interval, timer_ref: timer_ref})
        :ok

      nil ->
        :ok
    end
  end
end
