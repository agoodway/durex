defmodule Durex.Store.Tigris.Config do
  @moduledoc """
  Validated configuration struct for `Durex.Store.Tigris`.

  Credentials and raw request options are excluded from `Inspect` output so
  secrets cannot leak into logs or crash reports.
  """

  @default_endpoint "https://t3.storage.dev"
  @default_region "auto"
  @default_consistent true
  @default_max_retries 2
  @default_retry_timeout_ms 10_000
  @default_req_options [receive_timeout: 5_000, pool_timeout: 1_000]
  @safe_req_options [
    :adapter,
    :connect_options,
    :receive_timeout,
    :pool_timeout,
    :finch,
    :finch_options
  ]
  @config_keys [
    :bucket,
    :access_key_id,
    :secret_access_key,
    :endpoint,
    :region,
    :prefix,
    :consistent,
    :max_retries,
    :retry_timeout_ms,
    :retry_delay,
    :req_options
  ]

  @derive {Inspect,
           only: [
             :bucket,
             :endpoint,
             :region,
             :prefix,
             :consistent,
             :max_retries,
             :retry_timeout_ms
           ]}

  @enforce_keys [
    :bucket,
    :access_key_id,
    :secret_access_key,
    :endpoint,
    :region,
    :prefix,
    :consistent,
    :max_retries,
    :retry_timeout_ms,
    :retry_delay,
    :req_options
  ]

  defstruct [
    :bucket,
    :access_key_id,
    :secret_access_key,
    :endpoint,
    :region,
    :prefix,
    :consistent,
    :max_retries,
    :retry_timeout_ms,
    :retry_delay,
    :req_options
  ]

  @type retry_delay_fun :: (non_neg_integer() -> non_neg_integer())

  @type t :: %__MODULE__{
          bucket: String.t(),
          access_key_id: String.t(),
          secret_access_key: String.t(),
          endpoint: URI.t(),
          region: String.t(),
          prefix: String.t() | nil,
          consistent: boolean(),
          max_retries: non_neg_integer(),
          retry_timeout_ms: pos_integer(),
          retry_delay: retry_delay_fun() | nil,
          req_options: keyword()
        }

  @doc """
  Returns the configuration keys recognized by `Durex.Store.Tigris`.
  """
  @spec config_keys() :: [atom()]
  def config_keys, do: @config_keys

  @doc """
  Merges base application config with per-module or per-call overrides.
  """
  @spec merge_raw(keyword(), keyword()) :: keyword()
  def merge_raw(base, overrides) do
    base_req = Keyword.get(base, :req_options, [])
    override_req = Keyword.get(overrides, :req_options, [])
    merged = Keyword.merge(base, overrides)

    if is_list(base_req) and is_list(override_req) do
      Keyword.put(merged, :req_options, Keyword.merge(base_req, override_req))
    else
      merged
    end
  end

  @doc """
  Validates a raw keyword configuration into a `%Durex.Store.Tigris.Config{}` struct.
  """
  @spec from_opts(keyword()) :: {:ok, t()} | {:error, term()}
  def from_opts(raw_config) when is_list(raw_config) do
    with {:ok, bucket} <- required(raw_config, :bucket),
         :ok <- validate_bucket(bucket),
         {:ok, access_key_id} <- required(raw_config, :access_key_id),
         {:ok, secret_access_key} <- required(raw_config, :secret_access_key),
         {:ok, region} <- optional_string(raw_config, :region, @default_region),
         {:ok, endpoint} <- endpoint(Keyword.get(raw_config, :endpoint, @default_endpoint)),
         {:ok, consistent} <- validate_boolean(raw_config, :consistent, @default_consistent),
         {:ok, max_retries} <-
           validate_non_neg_integer(raw_config, :max_retries, @default_max_retries),
         {:ok, retry_timeout_ms} <-
           validate_pos_integer(raw_config, :retry_timeout_ms, @default_retry_timeout_ms),
         {:ok, retry_delay} <- validate_retry_delay(raw_config) do
      {:ok,
       %__MODULE__{
         bucket: bucket,
         access_key_id: access_key_id,
         secret_access_key: secret_access_key,
         endpoint: endpoint,
         region: region,
         prefix: normalize_prefix(Keyword.get(raw_config, :prefix)),
         consistent: consistent,
         max_retries: max_retries,
         retry_timeout_ms: retry_timeout_ms,
         retry_delay: retry_delay,
         req_options: req_options(raw_config)
       }}
    end
  end

  @doc """
  Replaces configured credential values in error terms with `"[REDACTED]"`.
  """
  @spec redact_error(term(), t()) :: term()
  def redact_error(error, %__MODULE__{} = config) do
    secrets = Enum.reject([config.access_key_id, config.secret_access_key], &(&1 in [nil, ""]))
    redact_term(error, secrets)
  end

  @spec redact_term(term(), [String.t()]) :: term()
  defp redact_term(term, []), do: term

  defp redact_term(value, secrets) when is_binary(value) do
    Enum.reduce(secrets, value, fn secret, acc ->
      String.replace(acc, secret, "[REDACTED]")
    end)
  end

  defp redact_term(%{__struct__: struct} = value, secrets) do
    value
    |> Map.from_struct()
    |> Map.new(fn {k, v} -> {k, redact_term(v, secrets)} end)
    |> then(&struct(struct, &1))
  end

  defp redact_term(value, secrets) when is_map(value) do
    Map.new(value, fn {k, v} -> {k, redact_term(v, secrets)} end)
  end

  defp redact_term(value, secrets) when is_list(value) do
    Enum.map(value, &redact_term(&1, secrets))
  end

  defp redact_term(value, secrets) when is_tuple(value) do
    value
    |> Tuple.to_list()
    |> Enum.map(&redact_term(&1, secrets))
    |> List.to_tuple()
  end

  defp redact_term(value, _secrets), do: value

  @spec required(keyword(), atom()) :: {:ok, String.t()} | {:error, {:missing_config, atom()}}
  defp required(config, key) do
    case Keyword.get(config, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _value -> {:error, {:missing_config, key}}
    end
  end

  @spec validate_bucket(String.t()) :: :ok | {:error, :invalid_bucket}
  defp validate_bucket(bucket) do
    valid? =
      String.match?(bucket, ~r/^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$/) and
        not String.contains?(bucket, "..") and not Regex.match?(~r/^\d+\.\d+\.\d+\.\d+$/, bucket)

    if valid?, do: :ok, else: {:error, :invalid_bucket}
  end

  @spec optional_string(keyword(), atom(), String.t()) ::
          {:ok, String.t()} | {:error, {:invalid_config, atom()}}
  defp optional_string(config, key, default) do
    case Keyword.get(config, key, default) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _value -> {:error, {:invalid_config, key}}
    end
  end

  @spec validate_boolean(keyword(), atom(), boolean()) ::
          {:ok, boolean()} | {:error, {:invalid_config, atom()}}
  defp validate_boolean(config, key, default) do
    case Keyword.get(config, key, default) do
      value when is_boolean(value) -> {:ok, value}
      _value -> {:error, {:invalid_config, key}}
    end
  end

  @spec validate_non_neg_integer(keyword(), atom(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | {:error, {:invalid_config, atom()}}
  defp validate_non_neg_integer(config, key, default) do
    case Keyword.get(config, key, default) do
      value when is_integer(value) and value >= 0 -> {:ok, value}
      _value -> {:error, {:invalid_config, key}}
    end
  end

  @spec validate_pos_integer(keyword(), atom(), pos_integer()) ::
          {:ok, pos_integer()} | {:error, {:invalid_config, atom()}}
  defp validate_pos_integer(config, key, default) do
    case Keyword.get(config, key, default) do
      value when is_integer(value) and value > 0 -> {:ok, value}
      _value -> {:error, {:invalid_config, key}}
    end
  end

  @spec validate_retry_delay(keyword()) ::
          {:ok, retry_delay_fun() | nil} | {:error, {:invalid_config, :retry_delay}}
  defp validate_retry_delay(config) do
    case Keyword.get(config, :retry_delay) do
      nil -> {:ok, nil}
      fun when is_function(fun, 1) -> {:ok, fun}
      _other -> {:error, {:invalid_config, :retry_delay}}
    end
  end

  @spec req_options(keyword()) :: keyword()
  defp req_options(config) do
    configured_options =
      config
      |> Keyword.get(:req_options, [])
      |> Keyword.take(@safe_req_options)

    Keyword.merge(@default_req_options, configured_options)
  end

  @spec endpoint(term()) :: {:ok, URI.t()} | {:error, :invalid_endpoint}
  defp endpoint(endpoint) when is_binary(endpoint) do
    uri = URI.parse(endpoint)

    if valid_endpoint?(uri) do
      {:ok, %{uri | path: nil}}
    else
      {:error, :invalid_endpoint}
    end
  end

  defp endpoint(_endpoint), do: {:error, :invalid_endpoint}

  @spec valid_endpoint?(URI.t()) :: boolean()
  defp valid_endpoint?(%URI{} = uri) do
    uri.scheme == "https" and is_binary(uri.host) and uri.host != "" and
      uri.userinfo == nil and uri.path in [nil, "", "/"] and uri.query == nil and
      uri.fragment == nil
  end

  @spec normalize_prefix(term()) :: String.t() | nil
  defp normalize_prefix(prefix) when is_binary(prefix) do
    prefix
    |> String.trim()
    |> String.trim("/")
    |> case do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_prefix(_prefix), do: nil
end
