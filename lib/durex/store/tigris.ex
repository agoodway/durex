defmodule Durex.Store.Tigris do
  @moduledoc """
  Tigris-backed storage backend for Durex checkpoint payloads.

  The host application owns bucket and credential configuration:

      config :durex, Durex.Store.Tigris,
        bucket: "my-bucket",
        access_key_id: "tid_xxx",
        secret_access_key: "tsec_xxx"

  Any configuration key can also be overridden per module using
  `use Durex, store: {Durex.Store.Tigris, bucket: "other-bucket", prefix: "sessions"}`.

  Requests include `x-tigris-consistent: true` by default for strong
  read-after-write consistency; set `consistent: false` to opt out. Transient
  failures are retried within a bounded budget (`max_retries: 2`,
  `retry_timeout_ms: 10_000`) with fresh AWS SigV4 signatures on each attempt.
  """

  @behaviour Durex.Store

  alias Durex.Store.Tigris.Config

  @compile {:no_warn_undefined,
            [Req, Req.HTTPError, Req.Request, Req.Response, Req.TransportError]}

  @expires_header "x-amz-meta-durex-expires-at"
  @consistent_header "x-tigris-consistent"
  @sigv4_headers [
    "authorization",
    "x-amz-content-sha256",
    "x-amz-date",
    "x-amz-security-token"
  ]
  @transient_statuses [408, 429, 500, 502, 503, 504]
  @transient_transport_reasons [:timeout, :econnrefused, :closed]
  @base_retry_delay_ms 100
  @max_retry_delay_ms 1_000

  @impl Durex.Store
  @spec write(String.t(), binary(), keyword()) :: :ok | {:error, term()}
  def write(key, payload, opts \\ []) do
    headers = ttl_headers(opts)

    with {:ok, response} <- request(:put, key, [body: payload, headers: headers], opts) do
      case response.status do
        status when status in 200..299 -> :ok
        status -> {:error, {:unexpected_status, status}}
      end
    end
  end

  @impl Durex.Store
  @spec read(String.t()) :: {:ok, binary() | nil} | {:error, term()}
  def read(key), do: read(key, [])

  @impl Durex.Store
  @spec read(String.t(), keyword()) :: {:ok, binary() | nil} | {:error, term()}
  def read(key, opts) do
    with {:ok, response} <- request(:get, key, [raw: true, decode_body: false], opts) do
      case response.status do
        status when status in 200..299 -> read_body(response)
        404 -> {:ok, nil}
        status -> {:error, {:unexpected_status, status}}
      end
    end
  end

  @impl Durex.Store
  @spec delete(String.t()) :: :ok | {:error, term()}
  def delete(key), do: delete(key, [])

  @impl Durex.Store
  @spec delete(String.t(), keyword()) :: :ok | {:error, term()}
  def delete(key, opts) do
    with {:ok, response} <- request(:delete, key, [], opts) do
      case response.status do
        status when status in 200..299 -> :ok
        404 -> :ok
        status -> {:error, {:unexpected_status, status}}
      end
    end
  end

  @impl Durex.Store
  @spec read_with_token(String.t(), keyword()) ::
          {:ok, {binary(), Durex.Store.token()} | nil} | {:error, term()}
  def read_with_token(key, opts \\ []) do
    with {:ok, response} <- request(:get, key, [raw: true, decode_body: false], opts) do
      case response.status do
        status when status in 200..299 -> read_body_with_token(response)
        404 -> {:ok, nil}
        status -> {:error, {:unexpected_status, status}}
      end
    end
  end

  @impl Durex.Store
  @spec write_cas(String.t(), binary(), Durex.Store.token() | :none, keyword()) ::
          {:ok, Durex.Store.token()} | {:error, :conflict | term()}
  def write_cas(key, payload, expected_token, opts \\ []) do
    headers = ttl_headers(opts) ++ cas_headers(expected_token)

    with {:ok, response} <- request(:put, key, [body: payload, headers: headers], opts) do
      case response.status do
        status when status in 200..299 -> extract_token(response.headers)
        status when status in [409, 412] -> {:error, :conflict}
        status -> {:error, {:unexpected_status, status}}
      end
    end
  end

  @impl Durex.Store
  @spec ensure_ready(keyword()) :: :ok | {:error, term()}
  def ensure_ready(opts \\ []) do
    req_module = req_module()

    with :ok <- ensure_req(req_module),
         {:ok, config} <- config(opts) do
      if Keyword.get(opts, :probe, false) do
        probe_bucket(req_module, config)
      else
        :ok
      end
    end
  end

  @spec probe_bucket(module(), Config.t()) :: :ok | {:error, term()}
  defp probe_bucket(req_module, config) do
    url = bucket_url(config)

    case execute_request(req_module, config, :head, url, []) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status}} -> {:error, {:unexpected_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec request(:delete | :get | :put, String.t(), keyword(), keyword()) ::
          {:ok, term()} | {:error, term()}
  defp request(method, key, req_opts, call_opts) do
    req_module = req_module()

    with :ok <- ensure_req(req_module),
         {:ok, config} <- config(call_opts),
         {:ok, url} <- object_url(config, key) do
      execute_request(req_module, config, method, url, req_opts)
    end
  end

  @spec execute_request(
          module(),
          Config.t(),
          :delete | :get | :head | :put,
          String.t(),
          keyword()
        ) ::
          {:ok, term()} | {:error, term()}
  defp execute_request(req_module, config, method, url, req_opts) do
    headers = consistency_headers(config) ++ Keyword.get(req_opts, :headers, [])
    deadline = System.monotonic_time(:millisecond) + config.retry_timeout_ms

    options =
      config.req_options
      |> Keyword.merge(req_opts)
      |> Keyword.merge(
        method: method,
        url: url,
        headers: headers,
        aws_sigv4: aws_sigv4(config)
      )
      |> Keyword.merge(retry_options(config, deadline))

    req = build_req(req_module, options)

    case req_module.request(req) do
      {:ok, response} -> {:ok, response}
      {:error, reason} -> {:error, Config.redact_error(reason, config)}
    end
  rescue
    error -> {:error, Config.redact_error(error, config)}
  end

  @spec build_req(module(), keyword()) :: term()
  defp build_req(req_module, options) do
    if function_exported?(req_module, :new, 1) and
         Code.ensure_loaded?(Req.Request) and
         function_exported?(Req.Request, :prepend_request_steps, 2) do
      options
      |> req_module.new()
      |> Req.Request.prepend_request_steps(reset_aws_sigv4_headers: &reset_aws_sigv4_headers/1)
    else
      options
    end
  end

  @spec reset_aws_sigv4_headers(term()) :: term()
  defp reset_aws_sigv4_headers(%{headers: headers} = request) when is_map(headers) do
    %{request | headers: Map.drop(headers, @sigv4_headers)}
  end

  defp reset_aws_sigv4_headers(request), do: request

  @spec retry_options(Config.t(), integer()) :: keyword()
  defp retry_options(%Config{max_retries: 0}, _deadline) do
    [retry: false]
  end

  defp retry_options(%Config{} = config, deadline) do
    [
      retry: fn request, response_or_error ->
        retry_decision(request, response_or_error, config, deadline)
      end,
      max_retries: config.max_retries,
      retry_log_level: false
    ]
  end

  @spec retry_decision(term(), term(), Config.t(), integer()) ::
          false | {:delay, non_neg_integer()}
  defp retry_decision(request, response_or_error, config, deadline) do
    if transient_failure?(response_or_error) do
      retry_count = Req.Request.get_private(request, :req_retry_count, 0)
      delay = retry_delay(config, retry_count)
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining > 0 and delay < remaining do
        {:delay, delay}
      else
        false
      end
    else
      false
    end
  end

  @spec transient_failure?(term()) :: boolean()
  defp transient_failure?(%Req.Response{status: status}) when status in @transient_statuses,
    do: true

  defp transient_failure?(%Req.TransportError{reason: reason})
       when reason in @transient_transport_reasons,
       do: true

  defp transient_failure?(%Req.HTTPError{protocol: :http2, reason: :unprocessed}), do: true
  defp transient_failure?(_other), do: false

  @spec retry_delay(Config.t(), non_neg_integer()) :: non_neg_integer()
  defp retry_delay(%Config{retry_delay: fun}, retry_count) when is_function(fun, 1) do
    fun.(retry_count)
  end

  defp retry_delay(_config, retry_count) do
    min(@base_retry_delay_ms * Integer.pow(2, retry_count), @max_retry_delay_ms)
  end

  @spec req_module() :: module()
  defp req_module do
    Process.get({__MODULE__, :req_module}, Req)
  end

  @spec ensure_req(module()) :: :ok | {:error, :req_not_available}
  defp ensure_req(req_module) do
    if Code.ensure_loaded?(req_module) do
      :ok
    else
      {:error, :req_not_available}
    end
  end

  @spec config(keyword()) :: {:ok, Config.t()} | {:error, term()}
  defp config(opts) do
    app_config = Application.get_env(:durex, __MODULE__, [])
    overrides = Keyword.take(opts, Config.config_keys())
    cache_key = {app_config, overrides}

    case Process.get({__MODULE__, :config_cache}) do
      {^cache_key, %Config{} = cached} ->
        {:ok, cached}

      _miss ->
        merged = Config.merge_raw(app_config, overrides)

        with {:ok, %Config{} = validated} <- Config.from_opts(merged) do
          Process.put({__MODULE__, :config_cache}, {cache_key, validated})
          {:ok, validated}
        end
    end
  end

  @spec bucket_url(Config.t()) :: String.t()
  defp bucket_url(config) do
    host = "#{config.bucket}.#{config.endpoint.host}"
    URI.to_string(%{config.endpoint | host: host, path: "/"})
  end

  @spec object_url(Config.t(), String.t()) :: {:ok, String.t()}
  defp object_url(config, key) do
    path = object_path(config.prefix, key)
    host = "#{config.bucket}.#{config.endpoint.host}"

    {:ok, URI.to_string(%{config.endpoint | host: host, path: path})}
  end

  @spec object_path(String.t() | nil, String.t()) :: String.t()
  defp object_path(prefix, key) do
    segments = prefix_segments(prefix) ++ [key]
    "/" <> Enum.map_join(segments, "/", &encode_path_segment/1)
  end

  @spec prefix_segments(String.t() | nil) :: [String.t()]
  defp prefix_segments(nil), do: []
  defp prefix_segments(prefix), do: String.split(prefix, "/", trim: true)

  @spec encode_path_segment(String.t()) :: String.t()
  defp encode_path_segment(segment) do
    URI.encode(segment, fn char -> URI.char_unreserved?(char) or char == ?: end)
  end

  @spec aws_sigv4(Config.t()) :: keyword()
  defp aws_sigv4(config) do
    [
      access_key_id: config.access_key_id,
      secret_access_key: config.secret_access_key,
      region: config.region,
      service: "s3"
    ]
  end

  @spec consistency_headers(Config.t()) :: [{String.t(), String.t()}]
  defp consistency_headers(%Config{consistent: true}), do: [{@consistent_header, "true"}]
  defp consistency_headers(%Config{consistent: false}), do: []

  @spec cas_headers(Durex.Store.token() | :none) :: [{String.t(), String.t()}]
  defp cas_headers(:none), do: [{"if-none-match", "*"}]
  defp cas_headers(token) when is_binary(token), do: [{"if-match", token}]

  @spec ttl_headers(keyword()) :: [{String.t(), String.t()}]
  defp ttl_headers(opts) do
    case Keyword.get(opts, :ttl) do
      ttl when is_integer(ttl) and ttl > 0 -> [{@expires_header, expires_at(ttl)}]
      _ttl -> []
    end
  end

  @spec expires_at(pos_integer()) :: String.t()
  defp expires_at(ttl) do
    DateTime.utc_now(:second)
    |> DateTime.add(ttl, :second)
    |> DateTime.to_unix()
    |> Integer.to_string()
  end

  @spec read_body(term()) :: {:ok, binary() | nil}
  defp read_body(response) do
    if expired?(response.headers) do
      {:ok, nil}
    else
      {:ok, response.body}
    end
  end

  @spec read_body_with_token(term()) ::
          {:ok, {binary(), Durex.Store.token()} | nil} | {:error, :missing_etag}
  defp read_body_with_token(response) do
    if expired?(response.headers) do
      {:ok, nil}
    else
      with {:ok, etag} <- extract_token(response.headers) do
        {:ok, {response.body, etag}}
      end
    end
  end

  @spec extract_token(map()) :: {:ok, Durex.Store.token()} | {:error, :missing_etag}
  defp extract_token(headers) do
    case find_header(headers, "etag") do
      value when is_binary(value) and value != "" -> {:ok, String.trim(value)}
      _missing -> {:error, :missing_etag}
    end
  end

  @spec expired?(map()) :: boolean()
  defp expired?(headers) do
    case metadata_expires_at(headers) do
      nil -> false
      expires_at -> expires_at <= DateTime.to_unix(DateTime.utc_now(:second))
    end
  end

  @spec metadata_expires_at(map()) :: integer() | nil
  defp metadata_expires_at(headers) do
    headers
    |> find_header(@expires_header)
    |> parse_unix_seconds()
  end

  @spec find_header(map(), String.t()) :: String.t() | nil
  defp find_header(headers, target_name) do
    headers
    |> Enum.find_value([], fn {name, values} ->
      if String.downcase(to_string(name), :ascii) == target_name do
        values
      end
    end)
    |> List.first()
  end

  @spec parse_unix_seconds(String.t() | nil) :: integer() | nil
  defp parse_unix_seconds(nil), do: nil

  defp parse_unix_seconds(value) do
    case Integer.parse(value) do
      {seconds, ""} -> seconds
      _invalid -> nil
    end
  end
end
