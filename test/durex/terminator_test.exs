defmodule Durex.TerminatorTest do
  use ExUnit.Case, async: true

  alias Durex.Terminator

  defmodule MemoryStore do
    @moduledoc false
    @behaviour Durex.Store

    @impl Durex.Store
    def write(key, payload, opts \\ []) do
      if delay = Keyword.get(opts, :delay_ms), do: Process.sleep(delay)

      if table = Keyword.get(opts, :table) do
        Agent.update(table, &Map.put(&1, key, payload))
      end

      if tracker = Keyword.get(opts, :tracker) do
        Agent.update(tracker, fn %{current: c, peak: p} ->
          next = c + 1
          %{current: next, peak: max(p, next)}
        end)

        Process.sleep(Keyword.get(opts, :track_sleep_ms, 30))

        Agent.update(tracker, fn %{current: c, peak: p} ->
          %{current: c - 1, peak: p}
        end)
      end

      :ok
    end

    @impl Durex.Store
    def read(key), do: read(key, [])

    @impl Durex.Store
    def read(key, opts) do
      case Keyword.get(opts, :table) do
        nil -> {:ok, nil}
        table -> {:ok, Agent.get(table, &Map.get(&1, key))}
      end
    end

    @impl Durex.Store
    def delete(_key), do: :ok
  end

  defmodule StoreWorker do
    @moduledoc false
    use GenServer, restart: :temporary

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl GenServer
    def init(opts) do
      {:ok, Map.new(opts)}
    end

    @impl GenServer
    def handle_info({:__durex_sync_and_stop__, reason}, %{hang: true} = state) do
      Process.sleep(5_000)
      {:stop, reason, state}
    end

    def handle_info({:__durex_sync_and_stop__, reason}, state) do
      if tracker = state[:tracker] do
        Agent.update(tracker, fn %{current: c, peak: p} ->
          next = c + 1
          %{current: next, peak: max(p, next)}
        end)

        Process.sleep(state[:sleep_ms] || 25)

        Agent.update(tracker, fn %{current: c, peak: p} ->
          %{current: c - 1, peak: p}
        end)
      end

      if table = state[:table] do
        Agent.update(table, &Map.put(&1, state[:id], state[:value]))
      end

      {:stop, reason, state}
    end
  end

  defmodule RealDurexWorker do
    @moduledoc false
    use GenServer, restart: :temporary
    use Durex, store: {Durex.TerminatorTest.MemoryStore, []}, interval: 60_000, version: 1

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl GenServer
    def init(opts) do
      state = %{id: Keyword.fetch!(opts, :id), value: Keyword.get(opts, :value, 0)}
      {:ok, Durex.start_sync(__MODULE__, state)}
    end

    @impl Durex
    def serialize(state), do: %{id: state.id, value: state.value}

    @impl Durex
    def deserialize(data), do: data

    @impl Durex
    def checkpoint_key(state), do: state.id
  end

  describe "supervision tree shutdown" do
    test "drains DynamicSupervisor children cleanly in reverse shutdown order" do
      {:ok, table} = Agent.start_link(fn -> %{} end)
      sup_name = :"dyn_sup_#{System.unique_integer([:positive])}"
      term_name = :"terminator_#{System.unique_integer([:positive])}"

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:durex, :terminator, :shutdown]
        ])

      children = [
        {DynamicSupervisor, name: sup_name, strategy: :one_for_one},
        {Terminator,
         name: term_name,
         supervisor: sup_name,
         max_concurrency: 4,
         child_timeout_ms: 1_000,
         total_timeout_ms: 5_000}
      ]

      {:ok, top_sup} = Supervisor.start_link(children, strategy: :one_for_one)

      pids =
        for i <- 1..5 do
          {:ok, pid} =
            DynamicSupervisor.start_child(
              sup_name,
              {StoreWorker, [id: "w_#{i}", value: i * 10, table: table, sleep_ms: 5]}
            )

          pid
        end

      :ok = Supervisor.stop(top_sup, :normal)

      assert Enum.all?(pids, &(not Process.alive?(&1)))
      saved = Agent.get(table, & &1)

      for i <- 1..5 do
        assert Map.get(saved, "w_#{i}") == i * 10
      end

      assert_received {[:durex, :terminator, :shutdown], ^ref,
                       %{duration: duration, total: 5, stopped: 5, timed_out: 0},
                       %{supervisor: ^sup_name}}

      assert is_integer(duration) and duration >= 0
      Agent.stop(table)
    end

    test "drains real `use Durex` workers without requiring trap_exit" do
      sup_name = :"durex_dyn_sup_#{System.unique_integer([:positive])}"

      children = [
        {DynamicSupervisor, name: sup_name, strategy: :one_for_one},
        {Terminator, supervisor: sup_name, child_timeout_ms: 1_000, total_timeout_ms: 5_000}
      ]

      {:ok, top_sup} = Supervisor.start_link(children, strategy: :one_for_one)
      {:ok, worker_pid} = DynamicSupervisor.start_child(sup_name, {RealDurexWorker, [id: "u1"]})

      assert Process.info(worker_pid, :trap_exit) == {:trap_exit, false}

      :ok = Supervisor.stop(top_sup, :normal)
      refute Process.alive?(worker_pid)
    end
  end

  describe "concurrency and timeout bounds" do
    test "enforces max_concurrency during drain" do
      {:ok, tracker} = Agent.start_link(fn -> %{current: 0, peak: 0} end)
      sup_name = :"conc_sup_#{System.unique_integer([:positive])}"
      {:ok, sup} = DynamicSupervisor.start_link(name: sup_name, strategy: :one_for_one)

      for i <- 1..6 do
        {:ok, _pid} =
          DynamicSupervisor.start_child(
            sup_name,
            {StoreWorker, [id: "c_#{i}", tracker: tracker, sleep_ms: 30]}
          )
      end

      summary =
        Terminator.drain(sup_name,
          max_concurrency: 2,
          child_timeout_ms: 1_000,
          total_timeout_ms: 5_000
        )

      assert summary == %{total: 6, stopped: 6, timed_out: 0}
      %{peak: peak} = Agent.get(tracker, & &1)
      assert peak <= 2

      GenServer.stop(sup)
      Agent.stop(tracker)
    end

    test "force-kills children that exceed child_timeout_ms" do
      sup_name = :"timeout_sup_#{System.unique_integer([:positive])}"
      {:ok, sup} = DynamicSupervisor.start_link(name: sup_name, strategy: :one_for_one)

      {:ok, fast_pid} =
        DynamicSupervisor.start_child(sup_name, {StoreWorker, [id: "fast", sleep_ms: 5]})

      {:ok, hung_pid} =
        DynamicSupervisor.start_child(sup_name, {StoreWorker, [id: "hung", hang: true]})

      summary =
        Terminator.drain(sup_name,
          max_concurrency: 4,
          child_timeout_ms: 60,
          total_timeout_ms: 1_000
        )

      assert summary == %{total: 2, stopped: 1, timed_out: 1}
      refute Process.alive?(fast_pid)
      refute Process.alive?(hung_pid)

      GenServer.stop(sup)
    end

    test "respects overall total_timeout_ms budget" do
      sup_name = :"budget_sup_#{System.unique_integer([:positive])}"
      {:ok, sup} = DynamicSupervisor.start_link(name: sup_name, strategy: :one_for_one)

      pids =
        for i <- 1..3 do
          {:ok, pid} =
            DynamicSupervisor.start_child(sup_name, {StoreWorker, [id: "b_#{i}", hang: true]})

          pid
        end

      start_ms = System.monotonic_time(:millisecond)

      summary =
        Terminator.drain(sup_name,
          max_concurrency: 1,
          child_timeout_ms: 500,
          total_timeout_ms: 80
        )

      elapsed_ms = System.monotonic_time(:millisecond) - start_ms

      assert summary == %{total: 3, stopped: 0, timed_out: 3}
      assert elapsed_ms < 400
      assert Enum.all?(pids, &(not Process.alive?(&1)))

      GenServer.stop(sup)
    end
  end

  describe "child_spec and option validation" do
    test "sets shutdown headroom above total_timeout_ms" do
      spec = Terminator.child_spec(supervisor: :my_sup, total_timeout_ms: 20_000)
      assert spec.shutdown == 25_000
      assert spec.id == {Terminator, :my_sup}
    end

    test "rejects invalid startup options" do
      Process.flag(:trap_exit, true)

      assert {:error, %ArgumentError{}} = Terminator.start_link([])

      assert {:error, %ArgumentError{}} =
               Terminator.start_link(supervisor: :s, max_concurrency: 0)

      assert {:error, %ArgumentError{}} =
               Terminator.start_link(supervisor: :s, child_timeout_ms: 0)

      assert {:error, %ArgumentError{}} =
               Terminator.start_link(supervisor: :s, total_timeout_ms: 0)
    end
  end
end
