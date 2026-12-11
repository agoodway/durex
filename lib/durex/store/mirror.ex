defmodule Durex.Store.Mirror do
  @moduledoc """
  Dual-backend storage adapter for zero-downtime migrations and active mirroring.

  `Durex.Store.Mirror` delegates operations across a `:primary` and `:secondary`
  store so you can migrate between backends (for example Redis -> Tigris or
  Postgres -> Tigris) without losing active process state.

  ## Configuration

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

  Any option can also be supplied per module via
  `use Durex, store: {Durex.Store.Mirror, primary: ..., secondary: ...}`.
  """

  @behaviour Durex.Store

  alias Durex.Store

  require Logger

  @config_keys [
    :primary,
    :secondary,
    :read_preference,
    :write_target,
    :fallback_reads,
    :promote_on_fallback,
    :mirror_writes,
    :mirror_mode,
    :secondary_required
  ]

  @type role :: :primary | :secondary
  @type mirror_mode :: :best_effort | :required

  @type config :: %{
          primary: Store.store_spec(),
          secondary: Store.store_spec(),
          read_preference: role(),
          write_target: role(),
          fallback_reads: boolean(),
          promote_on_fallback: boolean(),
          mirror_writes: boolean(),
          mirror_mode: mirror_mode(),
          secondary_required: boolean()
        }

  @impl Durex.Store
  @spec write(String.t(), binary(), keyword()) :: :ok | {:error, term()}
  def write(key, payload, opts \\ []) do
    with {:ok, config} <- config(opts) do
      forward_opts = forward_opts(opts)
      {target, mirror} = write_stores(config)

      with :ok <- Store.write(target, key, payload, forward_opts) do
        maybe_mirror_write(config, mirror, key, payload, forward_opts)
      end
    end
  end

  @impl Durex.Store
  @spec read(String.t()) :: {:ok, binary() | nil} | {:error, term()}
  def read(key), do: read(key, [])

  @impl Durex.Store
  @spec read(String.t(), keyword()) :: {:ok, binary() | nil} | {:error, term()}
  def read(key, opts) do
    with {:ok, config} <- config(opts) do
      forward_opts = forward_opts(opts)
      {preferred, fallback} = read_stores(config)

      case Store.read(preferred, key, forward_opts) do
        {:ok, nil} when config.fallback_reads ->
          read_fallback(config, preferred, fallback, key, forward_opts)

        result ->
          result
      end
    end
  end

  @impl Durex.Store
  @spec delete(String.t()) :: :ok | {:error, term()}
  def delete(key), do: delete(key, [])

  @impl Durex.Store
  @spec delete(String.t(), keyword()) :: :ok | {:error, term()}
  def delete(key, opts) do
    with {:ok, config} <- config(opts) do
      forward_opts = forward_opts(opts)
      {target, mirror} = write_stores(config)

      with :ok <- Store.delete(target, key, forward_opts) do
        mirror_delete(config, mirror, key, forward_opts)
      end
    end
  end

  @impl Durex.Store
  @spec read_with_token(String.t(), keyword()) ::
          {:ok, {binary(), Store.token()} | nil} | {:error, term()}
  def read_with_token(key, opts \\ []) do
    with {:ok, config} <- config(opts) do
      forward_opts = forward_opts(opts)
      {preferred, fallback} = read_stores(config)

      case Store.read_with_token(preferred, key, forward_opts) do
        {:ok, nil} when config.fallback_reads ->
          read_fallback_with_token(config, preferred, fallback, key, forward_opts)

        result ->
          result
      end
    end
  end

  @impl Durex.Store
  @spec write_cas(String.t(), binary(), Store.token() | :none, keyword()) ::
          {:ok, Store.token()} | {:error, :conflict | term()}
  def write_cas(key, payload, expected_token, opts \\ []) do
    with {:ok, config} <- config(opts) do
      forward_opts = forward_opts(opts)
      {target, mirror} = write_stores(config)

      with {:ok, new_token} <- Store.write_cas(target, key, payload, expected_token, forward_opts),
           :ok <- maybe_mirror_write(config, mirror, key, payload, forward_opts) do
        {:ok, new_token}
      end
    end
  end

  @impl Durex.Store
  @spec ensure_ready(keyword()) :: :ok | {:error, term()}
  def ensure_ready(opts \\ []) do
    with {:ok, config} <- config(opts) do
      forward_opts = forward_opts(opts)

      with :ok <- Store.ensure_ready(config.primary, forward_opts) do
        check_secondary_ready(config, forward_opts)
      end
    end
  end

  @spec check_secondary_ready(config(), keyword()) :: :ok | {:error, term()}
  defp check_secondary_ready(config, forward_opts) do
    case Store.ensure_ready(config.secondary, forward_opts) do
      :ok ->
        :ok

      {:error, reason} when config.secondary_required ->
        {:error, reason}

      {:error, reason} ->
        Logger.warning("[Durex.Store.Mirror] Secondary store not ready: #{inspect(reason)}")
        :ok
    end
  end

  @spec read_fallback(config(), Store.store_spec(), Store.store_spec(), String.t(), keyword()) ::
          {:ok, binary() | nil} | {:error, term()}
  defp read_fallback(config, preferred, fallback, key, forward_opts) do
    case Store.read(fallback, key, forward_opts) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, binary} ->
        maybe_promote(config, preferred, key, binary, forward_opts)

      {:error, reason} ->
        handle_fallback_error(config, reason)
    end
  end

  @spec read_fallback_with_token(
          config(),
          Store.store_spec(),
          Store.store_spec(),
          String.t(),
          keyword()
        ) :: {:ok, {binary(), Store.token()} | nil} | {:error, term()}
  defp read_fallback_with_token(config, preferred, fallback, key, forward_opts) do
    case read_fallback_entry(fallback, key, forward_opts) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, {binary, token}} ->
        maybe_promote_with_token(config, preferred, key, binary, token, forward_opts)

      {:error, reason} ->
        handle_fallback_error(config, reason)
    end
  end

  @spec read_fallback_entry(Store.store_spec(), String.t(), keyword()) ::
          {:ok, {binary(), Store.token() | nil} | nil} | {:error, term()}
  defp read_fallback_entry(fallback, key, forward_opts) do
    if Store.supports_cas?(fallback) do
      Store.read_with_token(fallback, key, forward_opts)
    else
      case Store.read(fallback, key, forward_opts) do
        {:ok, nil} -> {:ok, nil}
        {:ok, binary} -> {:ok, {binary, nil}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @spec handle_fallback_error(config(), term()) :: {:ok, nil} | {:error, term()}
  defp handle_fallback_error(%{read_preference: :primary, secondary_required: false}, reason) do
    Logger.warning("[Durex.Store.Mirror] Secondary fallback read failed: #{inspect(reason)}")
    {:ok, nil}
  end

  defp handle_fallback_error(_config, reason), do: {:error, reason}

  @spec maybe_promote(config(), Store.store_spec(), String.t(), binary(), keyword()) ::
          {:ok, binary()} | {:error, term()}
  defp maybe_promote(%{promote_on_fallback: false}, _preferred, _key, binary, _opts) do
    {:ok, binary}
  end

  defp maybe_promote(%{promote_on_fallback: true}, preferred, key, binary, opts) do
    if Store.supports_cas?(preferred) do
      promote_with_cas(preferred, key, binary, opts)
    else
      promote_unconditional(preferred, key, binary, opts)
    end
  end

  @spec promote_with_cas(Store.store_spec(), String.t(), binary(), keyword()) ::
          {:ok, binary()} | {:error, term()}
  defp promote_with_cas(preferred, key, binary, opts) do
    case Store.write_cas(preferred, key, binary, :none, opts) do
      {:ok, _token} ->
        {:ok, binary}

      {:error, :conflict} ->
        reread_after_conflict(preferred, key, binary, opts)

      {:error, reason} ->
        Logger.warning("[Durex.Store.Mirror] Fallback promotion failed: #{inspect(reason)}")
        {:ok, binary}
    end
  end

  @spec reread_after_conflict(Store.store_spec(), String.t(), binary(), keyword()) ::
          {:ok, binary()} | {:error, term()}
  defp reread_after_conflict(preferred, key, fallback_binary, opts) do
    case Store.read(preferred, key, opts) do
      {:ok, nil} -> {:ok, fallback_binary}
      {:ok, current} -> {:ok, current}
      {:error, _reason} -> {:ok, fallback_binary}
    end
  end

  @spec promote_unconditional(Store.store_spec(), String.t(), binary(), keyword()) ::
          {:ok, binary()}
  defp promote_unconditional(preferred, key, binary, opts) do
    case Store.write(preferred, key, binary, opts) do
      :ok ->
        {:ok, binary}

      {:error, reason} ->
        Logger.warning("[Durex.Store.Mirror] Fallback promotion failed: #{inspect(reason)}")
        {:ok, binary}
    end
  end

  @spec maybe_promote_with_token(
          config(),
          Store.store_spec(),
          String.t(),
          binary(),
          Store.token() | nil,
          keyword()
        ) :: {:ok, {binary(), Store.token()}} | {:error, term()}
  defp maybe_promote_with_token(
         %{promote_on_fallback: true},
         preferred,
         key,
         binary,
         fallback_token,
         opts
       ) do
    case Store.write_cas(preferred, key, binary, :none, opts) do
      {:ok, token} ->
        {:ok, {binary, token}}

      {:error, :conflict} ->
        Store.read_with_token(preferred, key, opts)

      {:error, reason} ->
        Logger.warning("[Durex.Store.Mirror] Fallback promotion failed: #{inspect(reason)}")
        fallback_token_result(binary, fallback_token)
    end
  end

  defp maybe_promote_with_token(
         %{promote_on_fallback: false},
         _preferred,
         _key,
         binary,
         fallback_token,
         _opts
       ) do
    fallback_token_result(binary, fallback_token)
  end

  @spec fallback_token_result(binary(), Store.token() | nil) ::
          {:ok, {binary(), Store.token()}} | {:error, :cas_not_supported}
  defp fallback_token_result(binary, token) when is_binary(token), do: {:ok, {binary, token}}
  defp fallback_token_result(_binary, nil), do: {:error, :cas_not_supported}

  @spec maybe_mirror_write(config(), Store.store_spec(), String.t(), binary(), keyword()) ::
          :ok | {:error, term()}
  defp maybe_mirror_write(%{mirror_writes: false}, _mirror, _key, _payload, _opts), do: :ok

  defp maybe_mirror_write(config, mirror, key, payload, opts) do
    case Store.write(mirror, key, payload, opts) do
      :ok -> :ok
      {:error, reason} -> handle_mirror_error(config, :write, reason)
    end
  end

  @spec mirror_delete(config(), Store.store_spec(), String.t(), keyword()) ::
          :ok | {:error, term()}
  defp mirror_delete(config, mirror, key, opts) do
    case Store.delete(mirror, key, opts) do
      :ok -> :ok
      {:error, reason} -> handle_mirror_error(config, :delete, reason)
    end
  end

  @spec handle_mirror_error(config(), :write | :delete, term()) :: :ok | {:error, term()}
  defp handle_mirror_error(%{mirror_mode: :required}, _op, reason), do: {:error, reason}

  defp handle_mirror_error(%{mirror_mode: :best_effort}, op, reason) do
    Logger.warning("[Durex.Store.Mirror] Mirror #{op} failed: #{inspect(reason)}")
    :ok
  end

  @spec read_stores(config()) :: {Store.store_spec(), Store.store_spec()}
  defp read_stores(%{read_preference: :primary, primary: p, secondary: s}), do: {p, s}
  defp read_stores(%{read_preference: :secondary, primary: p, secondary: s}), do: {s, p}

  @spec write_stores(config()) :: {Store.store_spec(), Store.store_spec()}
  defp write_stores(%{write_target: :primary, primary: p, secondary: s}), do: {p, s}
  defp write_stores(%{write_target: :secondary, primary: p, secondary: s}), do: {s, p}

  @spec forward_opts(keyword()) :: keyword()
  defp forward_opts(opts), do: Keyword.drop(opts, @config_keys)

  @spec config(keyword()) :: {:ok, config()} | {:error, term()}
  defp config(opts) do
    app_config = Application.get_env(:durex, __MODULE__, [])
    merged = Keyword.merge(app_config, Keyword.take(opts, @config_keys))

    with {:ok, primary} <- validate_store(merged, :primary),
         {:ok, secondary} <- validate_store(merged, :secondary),
         {:ok, read_preference} <- validate_role(merged, :read_preference, :primary),
         {:ok, write_target} <- validate_role(merged, :write_target, :primary),
         {:ok, fallback_reads} <- validate_bool(merged, :fallback_reads, true),
         {:ok, promote_on_fallback} <- validate_bool(merged, :promote_on_fallback, false),
         {:ok, mirror_writes} <- validate_bool(merged, :mirror_writes, true),
         {:ok, mirror_mode} <- validate_mirror_mode(merged, :mirror_mode, :best_effort),
         {:ok, secondary_required} <- validate_bool(merged, :secondary_required, false) do
      {:ok,
       %{
         primary: primary,
         secondary: secondary,
         read_preference: read_preference,
         write_target: write_target,
         fallback_reads: fallback_reads,
         promote_on_fallback: promote_on_fallback,
         mirror_writes: mirror_writes,
         mirror_mode: mirror_mode,
         secondary_required: secondary_required
       }}
    end
  end

  @spec validate_store(keyword(), atom()) ::
          {:ok, Store.store_spec()} | {:error, {:missing_config | :invalid_config, atom()}}
  defp validate_store(config, key) do
    case Keyword.fetch(config, key) do
      {:ok, mod} when is_atom(mod) and not is_nil(mod) ->
        {:ok, mod}

      {:ok, {mod, opts}} when is_atom(mod) and not is_nil(mod) and is_list(opts) ->
        {:ok, {mod, opts}}

      {:ok, _invalid} ->
        {:error, {:invalid_config, key}}

      :error ->
        {:error, {:missing_config, key}}
    end
  end

  @spec validate_role(keyword(), atom(), role()) ::
          {:ok, role()} | {:error, {:invalid_config, atom()}}
  defp validate_role(config, key, default) do
    case Keyword.get(config, key, default) do
      role when role in [:primary, :secondary] -> {:ok, role}
      _other -> {:error, {:invalid_config, key}}
    end
  end

  @spec validate_mirror_mode(keyword(), atom(), mirror_mode()) ::
          {:ok, mirror_mode()} | {:error, {:invalid_config, atom()}}
  defp validate_mirror_mode(config, key, default) do
    case Keyword.get(config, key, default) do
      mode when mode in [:best_effort, :required] -> {:ok, mode}
      _other -> {:error, {:invalid_config, key}}
    end
  end

  @spec validate_bool(keyword(), atom(), boolean()) ::
          {:ok, boolean()} | {:error, {:invalid_config, atom()}}
  defp validate_bool(config, key, default) do
    case Keyword.get(config, key, default) do
      val when is_boolean(val) -> {:ok, val}
      _other -> {:error, {:invalid_config, key}}
    end
  end
end
