defmodule Durex.Terminator do
  @moduledoc """
  Concurrency-bounded graceful shutdown coordinator for supervised Durex workers.

  Place `Durex.Terminator` **after** the `DynamicSupervisor` (or `Supervisor`)
  whose children you want to drain in your application supervision tree:

      children = [
        {DynamicSupervisor, name: MyApp.SessionSupervisor, strategy: :one_for_one},
        {Durex.Terminator, supervisor: MyApp.SessionSupervisor, max_concurrency: 50}
      ]

  Because supervisors shut down children in reverse start order,
  `Durex.Terminator` terminates first. It snapshots active child processes and
  sends each `{:__durex_sync_and_stop__, :shutdown}` concurrently (bounded by
  `:max_concurrency`). Workers that `use Durex` handle that message by running a
  final checkpoint and stopping cleanly with `:shutdown` — even if they do not
  trap exits. Workers that exceed `:child_timeout_ms` or the overall
  `:total_timeout_ms` budget are force-killed.

  Intended for `:temporary` and `:transient` children (the standard restart
  strategies for dynamically supervised stateful workers).

  ## Options

  - `:supervisor` — registered name or pid of the supervisor to drain (required
    unless `:children` is provided).
  - `:children` — zero-arity function returning a list of child pids (optional
    alternative to `:supervisor`).
  - `:max_concurrency` — maximum number of children drained simultaneously
    (default: `50`).
  - `:child_timeout_ms` — per-child drain timeout in milliseconds
    (default: `10_000`).
  - `:total_timeout_ms` — overall monotonic drain budget in milliseconds
    (default: `55_000`).
  - `:name` — optional GenServer name registration.

  ## Telemetry

  Emits `[:durex, :terminator, :shutdown]` upon completing a drain:
  - Measurements: `%{duration: native_time, total: integer, stopped: integer, timed_out: integer}`
  - Metadata: `%{supervisor: term}`
  """

  use GenServer

  @default_max_concurrency 50
  @default_child_timeout_ms 10_000
  @default_total_timeout_ms 55_000
  @shutdown_headroom_ms 5_000

  @type drain_summary :: %{
          total: non_neg_integer(),
          stopped: non_neg_integer(),
          timed_out: non_neg_integer()
        }

  @doc """
  Builds a child specification with enough shutdown headroom for the configured drain budget.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    total_timeout_ms = Keyword.get(opts, :total_timeout_ms, @default_total_timeout_ms)
    id_key = Keyword.get(opts, :name) || Keyword.get(opts, :supervisor) || __MODULE__

    %{
      id: {__MODULE__, id_key},
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: total_timeout_ms + @shutdown_headroom_ms
    }
  end

  @doc """
  Starts a `Durex.Terminator` process linked to the current process.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    {gen_opts, terminator_opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, terminator_opts, gen_opts)
  end

  @doc """
  Drains a supervisor or list of child pids immediately and returns a summary map.
  """
  @spec drain(Supervisor.supervisor() | [pid()], keyword()) :: drain_summary()
  def drain(target, opts \\ []) do
    max_concurrency = Keyword.get(opts, :max_concurrency, @default_max_concurrency)
    child_timeout_ms = Keyword.get(opts, :child_timeout_ms, @default_child_timeout_ms)
    total_timeout_ms = Keyword.get(opts, :total_timeout_ms, @default_total_timeout_ms)

    {pids, metadata_sup} = resolve_target(target)
    run_drain(pids, metadata_sup, max_concurrency, child_timeout_ms, total_timeout_ms)
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    build_state(opts)
  end

  @impl GenServer
  def terminate(_reason, state) do
    pids = fetch_children(state)

    run_drain(
      pids,
      state.supervisor,
      state.max_concurrency,
      state.child_timeout_ms,
      state.total_timeout_ms
    )

    :ok
  end

  @spec build_state(keyword()) :: {:ok, map()} | {:stop, Exception.t()}
  defp build_state(opts) do
    supervisor = Keyword.get(opts, :supervisor)
    children_fn = Keyword.get(opts, :children)

    with :ok <- validate_target(supervisor, children_fn),
         {:ok, max_concurrency} <-
           validate_pos_int(opts, :max_concurrency, @default_max_concurrency),
         {:ok, child_timeout_ms} <-
           validate_pos_int(opts, :child_timeout_ms, @default_child_timeout_ms),
         {:ok, total_timeout_ms} <-
           validate_pos_int(opts, :total_timeout_ms, @default_total_timeout_ms) do
      {:ok,
       %{
         supervisor: supervisor,
         children_fn: children_fn,
         max_concurrency: max_concurrency,
         child_timeout_ms: child_timeout_ms,
         total_timeout_ms: total_timeout_ms
       }}
    else
      {:error, message} -> {:stop, ArgumentError.exception(message)}
    end
  end

  @spec validate_target(term(), term()) :: :ok | {:error, String.t()}
  defp validate_target(nil, children_fn) when not is_function(children_fn, 0) do
    {:error, "Durex.Terminator requires :supervisor or a 0-arity :children function"}
  end

  defp validate_target(_supervisor, _children_fn), do: :ok

  @spec validate_pos_int(keyword(), atom(), pos_integer()) ::
          {:ok, pos_integer()} | {:error, String.t()}
  defp validate_pos_int(opts, key, default) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) and value >= 1 -> {:ok, value}
      _other -> {:error, ":#{key} must be a positive integer"}
    end
  end

  @spec resolve_target(Supervisor.supervisor() | [pid()]) :: {[pid()], term()}
  defp resolve_target(pids) when is_list(pids) do
    {Enum.filter(pids, &is_pid/1), nil}
  end

  defp resolve_target(supervisor) do
    {supervisor_children(supervisor), supervisor}
  end

  @spec fetch_children(map()) :: [pid()]
  defp fetch_children(%{children_fn: fun}) when is_function(fun, 0) do
    fun.() |> Enum.filter(&is_pid/1)
  end

  defp fetch_children(%{supervisor: supervisor}) do
    supervisor_children(supervisor)
  end

  @spec supervisor_children(Supervisor.supervisor()) :: [pid()]
  defp supervisor_children(supervisor) do
    case locate_supervisor(supervisor) do
      nil ->
        []

      pid ->
        pid
        |> Supervisor.which_children()
        |> Enum.flat_map(&extract_pid/1)
    end
  catch
    :exit, _reason -> []
  end

  @spec locate_supervisor(Supervisor.supervisor()) :: pid() | nil
  defp locate_supervisor(pid) when is_pid(pid) do
    if Process.alive?(pid), do: pid, else: nil
  end

  defp locate_supervisor(name) when is_atom(name), do: Process.whereis(name)
  defp locate_supervisor({:via, mod, name}), do: mod.whereis_name(name)

  defp locate_supervisor({:global, name}),
    do: :global.whereis_name(name) |> normalize_global_pid()

  defp locate_supervisor(_other), do: nil

  @spec normalize_global_pid(pid() | :undefined) :: pid() | nil
  defp normalize_global_pid(:undefined), do: nil
  defp normalize_global_pid(pid) when is_pid(pid), do: pid

  @spec extract_pid(tuple()) :: [pid()]
  defp extract_pid({_id, pid, _type, _modules}) when is_pid(pid), do: [pid]
  defp extract_pid(_other), do: []

  @spec run_drain([pid()], term(), pos_integer(), pos_integer(), pos_integer()) :: drain_summary()
  defp run_drain(pids, supervisor, max_concurrency, child_timeout_ms, total_timeout_ms) do
    start_time = System.monotonic_time()
    deadline = System.monotonic_time(:millisecond) + total_timeout_ms
    live_pids = Enum.filter(pids, &Process.alive?/1)

    results =
      live_pids
      |> Task.async_stream(
        &drain_child(&1, child_timeout_ms, deadline),
        max_concurrency: max_concurrency,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.map(&unwrap_stream_result/1)

    stopped = Enum.count(results, &(&1 == :ok))
    timed_out = Enum.count(results, &(&1 == :timed_out))
    total = length(live_pids)
    duration = System.monotonic_time() - start_time

    :telemetry.execute(
      [:durex, :terminator, :shutdown],
      %{duration: duration, total: total, stopped: stopped, timed_out: timed_out},
      %{supervisor: supervisor}
    )

    %{total: total, stopped: stopped, timed_out: timed_out}
  end

  @spec unwrap_stream_result({:ok, :ok | :timed_out} | {:exit, term()}) :: :ok | :timed_out
  defp unwrap_stream_result({:ok, status}), do: status
  defp unwrap_stream_result({:exit, _reason}), do: :timed_out

  @spec drain_child(pid(), pos_integer(), integer()) :: :ok | :timed_out
  defp drain_child(pid, child_timeout_ms, deadline) do
    ref = Process.monitor(pid)
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)
    wait_ms = min(child_timeout_ms, remaining)

    if wait_ms == 0 do
      kill_and_flush(pid, ref)
    else
      send(pid, {:__durex_sync_and_stop__, :shutdown})
      await_down(pid, ref, wait_ms)
    end
  end

  @spec await_down(pid(), reference(), pos_integer()) :: :ok | :timed_out
  defp await_down(pid, ref, wait_ms) do
    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      wait_ms -> kill_and_flush(pid, ref)
    end
  end

  @spec kill_and_flush(pid(), reference()) :: :timed_out
  defp kill_and_flush(pid, ref) do
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      100 -> Process.demonitor(ref, [:flush])
    end

    :timed_out
  end
end
