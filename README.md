# Durex

GenServer state checkpointing to external stores for crash recovery and node migration.

Durex provides a macro-based API that injects periodic state checkpointing into any GenServer, with pluggable storage backends, dirty-state skipping, optimistic concurrency (CAS) fencing, dual-backend mirroring, graceful shutdown draining, per-module versioning/migrations, and built-in graceful degradation.

## Installation

Add `durex` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:durex, github: "agoodway/durex"}
  ]
end
```

If you use `Durex.Store.Tigris`, also add `:req` because Durex declares it as an optional dependency:

```elixir
def deps do
  [
    {:durex, github: "agoodway/durex"},
    {:req, "~> 0.5"}
  ]
end
```

## Configuration

```elixir
# config/config.exs
config :durex, :app_name, :my_app

config :durex, Durex.Store.Redis,
  connection: MyApp.Redis  # Named Redix process started by your app

# Optional Tigris object storage backend
config :durex, Durex.Store.Tigris,
  bucket: "my-bucket",
  access_key_id: "tid_xxx",
  secret_access_key: "tsec_xxx",
  prefix: "checkpoints",
  consistent: true,         # sends x-tigris-consistent: true (default)
  max_retries: 2,           # bounded transient retries (default)
  retry_timeout_ms: 10_000  # monotonic retry budget in ms (default)

# Optional: custom max payload size (default 1MB)
# config :durex, :max_payload_bytes, 2_097_152
```

For production, source Tigris credentials from your host application's `runtime.exs` or equivalent runtime configuration. Required keys are `:bucket`, `:access_key_id`, and `:secret_access_key`. Optional keys are `:endpoint` (defaults to `"https://t3.storage.dev"`), `:region` (defaults to `"auto"`), `:prefix`, `:consistent` (defaults to `true`), `:max_retries` (defaults to `2`), `:retry_timeout_ms` (defaults to `10_000`), and advanced `:req_options` for safe transport options such as `:adapter`, `:connect_options`, `:receive_timeout`, and `:pool_timeout`.

Tigris endpoints must be HTTPS origin URLs with a scheme, host, and optional port only, such as `"https://objects.example.com:8443"`. Paths, query strings, fragments, userinfo, and plain HTTP endpoints are rejected. Bucket names must be DNS-compatible because they are used in virtual-hosted object URLs. Credentials are excluded from `Inspect` output and redacted from returned or rescued errors.

### Per-Module Store Overrides & Readiness Checks

Any store can be configured per module by passing a `{StoreModule, opts}` tuple to `use Durex`:

```elixir
use Durex,
  store: {Durex.Store.Tigris, bucket: "sessions-bucket", prefix: "v2"},
  interval: 30_000
```

Validate store configuration (and optionally probe live backend connectivity) at startup with `Durex.ensure_ready/2`:

```elixir
:ok = Durex.ensure_ready(MyApp.SessionServer)
:ok = Durex.ensure_ready(MyApp.SessionServer, probe: true)
```

## PostgreSQL Checkpoint Store

Add `:ecto_evolver` (`~> 0.1.0`), `:ecto_sql` and `:postgrex` to your application and configure an existing PostgreSQL repo:

```elixir
config :durex, Durex.Store.Postgres, repo: MyApp.Repo
```

Generate a host migration with `mix ecto.gen.migration add_durex_checkpoints` and delegate its callbacks to the version shipped by Durex:

```elixir
defmodule MyApp.Repo.Migrations.AddDurexCheckpoints do
  use Ecto.Migration

  def up, do: Durex.Store.Postgres.Migration.up(version: 1)
  def down, do: Durex.Store.Postgres.Migration.down(version: 0)
end
```

Run `mix ecto.migrate` and select `store: Durex.Store.Postgres` in your `use Durex` options. The default table is `durex.checkpoints`. For a custom schema, pass the same `:prefix` to both migration callbacks and the store configuration. Rolling back the initial migration drops the checkpoint table.

Each write replaces the payload and expiration for its key. Reads treat expired rows as missing. Applications that need to reclaim expired rows can periodically run `DELETE FROM durex.checkpoints WHERE expires_at <= statement_timestamp()`.

## Dual-Backend Mirroring (`Durex.Store.Mirror`)

Use `Durex.Store.Mirror` to migrate between storage backends with zero downtime (for example Redis -> Tigris):

```elixir
config :durex, Durex.Store.Mirror,
  primary: Durex.Store.Tigris,
  secondary: Durex.Store.Redis,
  read_preference: :primary,
  write_target: :primary,
  fallback_reads: true,
  promote_on_fallback: true,
  mirror_writes: true,
  mirror_mode: :best_effort,
  secondary_required: false
```

When `promote_on_fallback: true` and the preferred store supports CAS, fallback hits are promoted via create-only `write_cas/4` (`:none`) and re-read on concurrent conflict so newer writes are never clobbered.

## Redis Connection Ownership

Durex does **not** start or manage Redis connections. Your application must start a named Redix process in its supervision tree:

```elixir
# application.ex
children = [
  {Redix, name: MyApp.Redis, host: "localhost"}
]
```

## Usage

Add `use Durex` to your GenServer and implement three callbacks. State can be any map or struct:

```elixir
defmodule MyApp.SessionServer do
  use GenServer
  use Durex,
    store: Durex.Store.Redis,
    interval: 30_000,               # checkpoint every 30s (skips unchanged state)
    ttl: 300,                       # expire after 5 minutes (auto-refreshed at half-life)
    version: 1,                     # bump when serialization format changes
    checkpoint_on_terminate: true   # traps exits and checkpoints on shutdown

  defstruct [:session_id, data: %{}]

  def init(args) do
    state = %__MODULE__{session_id: args[:session_id]}

    # Start periodic sync timer (bookkeeping lives in the process dictionary)
    state = Durex.start_sync(__MODULE__, state)

    # Restore from checkpoint if available
    case Durex.maybe_restore(__MODULE__, state) do
      {:ok, nil}      -> {:ok, state}
      {:ok, restored} -> {:ok, struct!(state, restored)}
    end
  end

  # --- Durex callbacks ---

  @impl Durex
  def serialize(%__MODULE__{session_id: id, data: data}), do: %{session_id: id, data: data}

  @impl Durex
  def deserialize(data) do
    # JSON round-trips atom keys to strings — convert back safely
    Map.new(data, fn {k, v} -> {String.to_existing_atom(k), v} end)
  end

  @impl Durex
  def checkpoint_key(state), do: state.session_id
end
```

### Dirty-State Skipping & Immediate Syncs

Periodic `:__durex_sync__` ticks hash the output of `serialize/1` and skip writing when the serialized state has not changed (emitting `[:durex, :checkpoint, :skipped]` with `reason: :unchanged`), unless half of `:ttl` has elapsed since the last write.

Call `Durex.checkpoint/2,3` directly to write immediately, or use `strict: true` / `Durex.checkpoint!/2,3` when you need a strict durability boundary (raising `Durex.CheckpointError` on failure):

```elixir
# Best-effort immediate write (swallows errors, returns :ok)
Durex.checkpoint(__MODULE__, state)

# Strict write (returns :ok | {:error, reason})
:ok = Durex.checkpoint(__MODULE__, state, strict: true)

# Bang variant (raises Durex.CheckpointError on failure)
Durex.checkpoint!(__MODULE__, state)
```

Implement `after_checkpoint/2` to react only after a real checkpoint write succeeds (for example, acknowledging an upstream message or updating metrics).

### Delete a Checkpoint

Remove a stored checkpoint when the process is done and no longer needs crash recovery:

```elixir
Durex.delete(__MODULE__, state)
Durex.delete(__MODULE__, state, strict: true)
Durex.delete!(__MODULE__, state)
```

### Optimistic Concurrency (CAS) Fencing

All built-in stores (`Redis`, `Postgres`, `Tigris`, and `Mirror`) implement `read_with_token/2` and `write_cas/4`. Enable CAS fencing to prevent split-brain overwrites:

```elixir
use Durex,
  store: Durex.Store.Tigris,
  conflict: :halt # or :stop (default is :overwrite)
```

- `:overwrite` — unconditional writes (default).
- `:halt` — cancels periodic sync on CAS conflict while keeping the GenServer alive.
- `:stop` — stops the GenServer with `{:durex_conflict, key}` on CAS conflict during periodic sync.

Override `checkpoint_conflicted/2` to log, alert, or return `{:stop, custom_reason}` on conflict.

### Schema Migrations & Version Bumping

When your serialization format changes, bump `:version` and optionally implement `migrate/2` to upgrade stored payloads before `deserialize/1`:

```elixir
use Durex, store: Durex.Store.Redis, version: 2

@impl Durex
def migrate(1, %{"name" => name} = data) do
  data |> Map.delete("name") |> Map.put("full_name", name)
end

def migrate(_old_version, _data), do: nil
```

If `migrate/2` returns `nil`, Durex falls back to `restore_conflicted({:version_mismatch, expected, actual}, key, data: stored_data)`.

### Graceful Shutdown Draining (`Durex.Terminator`)

For dynamic pools of stateful workers, place `Durex.Terminator` **after** your `DynamicSupervisor` in your supervision tree:

```elixir
children = [
  {DynamicSupervisor, name: MyApp.SessionSupervisor, strategy: :one_for_one},
  {Durex.Terminator,
   supervisor: MyApp.SessionSupervisor,
   max_concurrency: 50,
   child_timeout_ms: 10_000,
   total_timeout_ms: 55_000}
]
```

On shutdown, `Durex.Terminator` terminates first and concurrently sends `{:__durex_sync_and_stop__, :shutdown}` to all live children. Workers that `use Durex` checkpoint (skipping if unchanged) and stop cleanly — even without trapping exits.

### Recovering from Restore Conflicts

By default, `maybe_restore/2` returns `{:ok, nil}` when a checkpoint is missing, has a version mismatch (unhandled by `migrate/2`), is corrupted, or can't be read from the store. Override `restore_conflicted/3` to recover:

```elixir
@impl Durex
def restore_conflicted(:missing_checkpoint, _key, _opts) do
  %{counter: MyApp.Repo.get_counter()}
end

def restore_conflicted({:version_mismatch, _expected, _actual}, _key, opts) do
  old_data = Keyword.fetch!(opts, :data)
  %{counter: old_data["counter"] || 0}
end

def restore_conflicted(_reason, _key, _opts), do: nil
```

> **Note:** Maps returned from `restore_conflicted/3` bypass `deserialize/1` — return data in the format your `init/1` expects.

#### Conflict Reasons

| Reason | When |
|---|---|
| `:missing_checkpoint` | No checkpoint exists for the key |
| `{:version_mismatch, expected, actual}` | Stored version differs from module's configured version (`opts` includes `[data: stored_data]`) |
| `{:invalid_envelope, decoded}` | Stored JSON doesn't match the `%{"v" => _, "d" => _}` envelope |
| `{:corrupted_json, reason}` | Stored binary is not valid JSON |
| `{:store_read_error, reason}` | The store returned an error during read |

## Callbacks

| Callback | Purpose |
|---|---|
| `serialize/1` | Convert state to a plain map for storage (structs and non-maps raise `ArgumentError`). |
| `deserialize/1` | Convert stored map back for merging into state. JSON round-trips atom keys to strings — use `String.to_existing_atom/1` (never `String.to_atom/1`). |
| `checkpoint_key/1` | Return a non-empty string identifying this process instance (e.g., a session ID). |
| `migrate/2` | *(optional)* Transform stored data from an older version before `deserialize/1`. Default returns `nil`. |
| `restore_conflicted/3` | *(optional)* Called when restore encounters a conflict. Return a map to recover, or `nil` to preserve default behavior. Default returns `nil`. |
| `after_checkpoint/2` | *(optional)* Called inline after a real checkpoint write succeeds. Default returns `:ok`. |
| `checkpoint_conflicted/2` | *(optional)* Called when a CAS checkpoint write conflicts. Return `:ok` or `{:stop, reason}`. Default returns `:ok`. |

## Options

| Option | Default | Description |
|---|---|---|
| `:store` | (required) | Store module or `{module, opts}` tuple implementing `Durex.Store` |
| `:interval` | `30_000` | Milliseconds between periodic checkpoints |
| `:ttl` | `nil` | TTL in seconds for stored checkpoints (auto-refreshed at half-life) |
| `:version` | `1` | Schema version; bump to trigger `migrate/2` or invalidate stale checkpoints |
| `:conflict` | `:overwrite` | CAS conflict policy: `:overwrite`, `:halt`, or `:stop` |
| `:checkpoint_on_terminate` | `false` | When `true`, traps exits in `start_sync/2` and injects an overridable `terminate/2` checkpoint |

## Telemetry

| Event | When |
|---|---|
| `[:durex, :checkpoint, :write]` | Successful checkpoint write (includes `:duration`) |
| `[:durex, :checkpoint, :write_failed]` | Store returned an error (includes `:reason`) |
| `[:durex, :checkpoint, :conflict]` | CAS conflict detected (includes `:key` and `:policy`) |
| `[:durex, :checkpoint, :skipped]` | Checkpoint skipped (includes `:reason`: `:unchanged`, `:payload_too_large`, or `:encode_failed`) |
| `[:durex, :restore, :ok]` | Restore completed (includes `:found` and `:recovered` booleans) |
| `[:durex, :restore, :failed]` | Unrecovered store error during restore (includes `:reason`) |
| `[:durex, :terminator, :shutdown]` | `Durex.Terminator` finished draining (includes `:duration`, `:total`, `:stopped`, `:timed_out`) |

## Constraints

- **State must be a map or struct.** Keyword lists and tuples are not supported. Bookkeeping is stored in the process dictionary (`Durex.sync_info/1`), so no state keys are reserved and structs do not need to implement `Access`.
- **Place `use Durex` before your own `handle_info` clauses.** Durex injects `handle_info(:__durex_sync__, ...)` and `handle_info({:__durex_sync_and_stop__, reason}, ...)` clauses. If you have a catch-all `handle_info/2`, it must come after `use Durex`.
