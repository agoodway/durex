defmodule Durex.FeaturesIntegrationTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Durex.CheckpointError
  alias Durex.Store

  defmodule StructStateServer do
    @moduledoc false
    use GenServer
    use Durex, store: Durex.Store.Redis, interval: 5_000, ttl: 60, version: 1

    defstruct [:user_id, counter: 0]

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl GenServer
    def init(opts) do
      state = %__MODULE__{user_id: opts[:user_id], counter: 0}
      state = Durex.start_sync(__MODULE__, state)

      case Durex.maybe_restore(__MODULE__, state) do
        {:ok, nil} -> {:ok, state}
        {:ok, restored} -> {:ok, struct!(state, restored)}
      end
    end

    @impl GenServer
    def handle_call(:get_state, _from, state), do: {:reply, state, state}

    def handle_call({:set_counter, n}, _from, state), do: {:reply, :ok, %{state | counter: n}}

    def handle_call(:sync_info, _from, state), do: {:reply, Durex.sync_info(__MODULE__), state}

    def handle_call(:stop_sync, _from, state), do: {:reply, Durex.stop_sync(__MODULE__), state}

    @impl Durex
    def serialize(%__MODULE__{user_id: id, counter: c}), do: %{user_id: id, counter: c}

    @impl Durex
    def deserialize(data) do
      Map.new(data, fn {k, v} -> {String.to_existing_atom(k), v} end)
    end

    @impl Durex
    def checkpoint_key(%__MODULE__{user_id: id}), do: id
  end

  defmodule DirtyTrackServer do
    @moduledoc false
    use GenServer
    use Durex, store: Durex.Store.Redis, interval: 5_000, ttl: 2, version: 1

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl GenServer
    def init(opts) do
      Process.put(:test_pid, opts[:test_pid])
      state = %{user_id: opts[:user_id], counter: 0}
      {:ok, Durex.start_sync(__MODULE__, state)}
    end

    @impl GenServer
    def handle_call(:get_state, _from, state), do: {:reply, state, state}
    def handle_call({:set_counter, n}, _from, state), do: {:reply, :ok, %{state | counter: n}}

    def handle_call({:checkpoint, opts}, _from, state) do
      {:reply, Durex.checkpoint(__MODULE__, state, opts), state}
    end

    def handle_call(:backdate_last_checkpoint, _from, state) do
      info = Durex.sync_info(__MODULE__)

      Process.put({Durex, __MODULE__}, %{
        info
        | last_checkpoint_at: info.last_checkpoint_at - 1_500
      })

      {:reply, :ok, state}
    end

    @impl Durex
    def after_checkpoint(state, key) do
      if pid = Process.get(:test_pid), do: send(pid, {:after_checkpoint, state.counter, key})
      :ok
    end

    @impl Durex
    def serialize(state), do: Map.take(state, [:user_id, :counter])

    @impl Durex
    def deserialize(data) do
      Map.new(data, fn {k, v} -> {String.to_existing_atom(k), v} end)
    end

    @impl Durex
    def checkpoint_key(state), do: state.user_id
  end

  defmodule MigratingServerV2 do
    @moduledoc false
    use GenServer
    use Durex, store: Durex.Store.Redis, interval: 5_000, version: 2

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl GenServer
    def init(opts) do
      state = %{user_id: opts[:user_id], full_name: "default", count: 0}
      state = Durex.start_sync(__MODULE__, state)

      case Durex.maybe_restore(__MODULE__, state) do
        {:ok, nil} -> {:ok, state}
        {:ok, restored} -> {:ok, Map.merge(state, restored)}
      end
    end

    @impl GenServer
    def handle_call(:get_state, _from, state), do: {:reply, state, state}

    @impl Durex
    def migrate(1, %{"user_id" => id, "name" => name, "count" => count}) do
      %{"user_id" => id, "full_name" => "migrated:" <> name, "count" => count + 1}
    end

    def migrate(_other, _data), do: nil

    @impl Durex
    def serialize(state), do: Map.take(state, [:user_id, :full_name, :count])

    @impl Durex
    def deserialize(data) do
      Map.new(data, fn {k, v} -> {String.to_existing_atom(k), v} end)
    end

    @impl Durex
    def checkpoint_key(state), do: state.user_id
  end

  defmodule ConflictDataServerV2 do
    @moduledoc false
    use GenServer
    use Durex, store: Durex.Store.Redis, interval: 5_000, version: 2

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl GenServer
    def init(opts) do
      state = %{user_id: opts[:user_id], counter: 0}
      state = Durex.start_sync(__MODULE__, state)

      case Durex.maybe_restore(__MODULE__, state) do
        {:ok, nil} -> {:ok, state}
        {:ok, restored} -> {:ok, Map.merge(state, restored)}
      end
    end

    @impl GenServer
    def handle_call(:get_state, _from, state), do: {:reply, state, state}

    @impl Durex
    def restore_conflicted({:version_mismatch, 2, 1}, _key, opts) do
      data = Keyword.fetch!(opts, :data)
      %{counter: data["counter"] * 10}
    end

    def restore_conflicted(_reason, _key, _opts), do: nil

    @impl Durex
    def serialize(state), do: Map.take(state, [:user_id, :counter])

    @impl Durex
    def deserialize(data) do
      Map.new(data, fn {k, v} -> {String.to_existing_atom(k), v} end)
    end

    @impl Durex
    def checkpoint_key(state), do: state.user_id
  end

  defmodule FailingStore do
    @moduledoc false
    @behaviour Durex.Store

    @impl Durex.Store
    def write(_key, _payload, _opts), do: {:error, :econnrefused}
    @impl Durex.Store
    def read(_key), do: {:error, :econnrefused}
    @impl Durex.Store
    def delete(_key), do: {:error, :econnrefused}
  end

  defmodule StrictFailingServer do
    @moduledoc false
    use GenServer
    use Durex, store: Durex.FeaturesIntegrationTest.FailingStore, interval: 5_000, version: 1

    @impl GenServer
    def init(state), do: {:ok, state}

    @impl Durex
    def serialize(state), do: Map.take(state, [:id])
    @impl Durex
    def deserialize(data), do: data
    @impl Durex
    def checkpoint_key(state), do: state.id
  end

  defmodule CasHaltServer do
    @moduledoc false
    use GenServer
    use Durex, store: Durex.Store.Redis, interval: 5_000, version: 1, conflict: :halt

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl GenServer
    def init(opts) do
      Process.put(:test_pid, opts[:test_pid])
      state = %{user_id: opts[:user_id], counter: 0}
      state = Durex.start_sync(__MODULE__, state)

      case Durex.maybe_restore(__MODULE__, state) do
        {:ok, nil} -> {:ok, state}
        {:ok, restored} -> {:ok, Map.merge(state, restored)}
      end
    end

    @impl GenServer
    def handle_call(:get_state, _from, state), do: {:reply, state, state}
    def handle_call(:sync_info, _from, state), do: {:reply, Durex.sync_info(__MODULE__), state}
    def handle_call({:set_counter, n}, _from, state), do: {:reply, :ok, %{state | counter: n}}

    def handle_call(:strict_checkpoint, _from, state) do
      {:reply, Durex.checkpoint(__MODULE__, state, strict: true), state}
    end

    @impl Durex
    def checkpoint_conflicted(_state, key) do
      if pid = Process.get(:test_pid), do: send(pid, {:conflict_cb, key})
      :ok
    end

    @impl Durex
    def serialize(state), do: Map.take(state, [:user_id, :counter])

    @impl Durex
    def deserialize(data) do
      Map.new(data, fn {k, v} -> {String.to_existing_atom(k), v} end)
    end

    @impl Durex
    def checkpoint_key(state), do: state.user_id
  end

  defmodule CasStopServer do
    @moduledoc false
    use GenServer
    use Durex, store: Durex.Store.Redis, interval: 5_000, version: 1, conflict: :stop

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl GenServer
    def init(opts) do
      state = %{user_id: opts[:user_id], counter: 0}
      state = Durex.start_sync(__MODULE__, state)

      case Durex.maybe_restore(__MODULE__, state) do
        {:ok, nil} -> {:ok, state}
        {:ok, restored} -> {:ok, Map.merge(state, restored)}
      end
    end

    @impl GenServer
    def handle_call({:set_counter, n}, _from, state), do: {:reply, :ok, %{state | counter: n}}

    @impl Durex
    def serialize(state), do: Map.take(state, [:user_id, :counter])

    @impl Durex
    def deserialize(data) do
      Map.new(data, fn {k, v} -> {String.to_existing_atom(k), v} end)
    end

    @impl Durex
    def checkpoint_key(state), do: state.user_id
  end

  defmodule AutoTerminateServer do
    @moduledoc false
    use GenServer

    use Durex,
      store: Durex.Store.Redis,
      interval: 60_000,
      version: 1,
      checkpoint_on_terminate: true

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl GenServer
    def init(opts) do
      Process.put(:test_pid, opts[:test_pid])
      state = %{user_id: opts[:user_id], counter: 0}
      state = Durex.start_sync(__MODULE__, state)

      case Durex.maybe_restore(__MODULE__, state) do
        {:ok, nil} -> {:ok, state}
        {:ok, restored} -> {:ok, Map.merge(state, restored)}
      end
    end

    @impl GenServer
    def handle_call(:get_state, _from, state), do: {:reply, state, state}
    def handle_call({:set_counter, n}, _from, state), do: {:reply, :ok, %{state | counter: n}}

    @impl Durex
    def after_checkpoint(_state, _key) do
      if pid = Process.get(:test_pid), do: send(pid, :checkpoint_written)
      :ok
    end

    @impl Durex
    def serialize(state), do: Map.take(state, [:user_id, :counter])

    @impl Durex
    def deserialize(data) do
      Map.new(data, fn {k, v} -> {String.to_existing_atom(k), v} end)
    end

    @impl Durex
    def checkpoint_key(state), do: state.user_id
  end

  setup do
    conn_name = :"durex_features_#{System.unique_integer([:positive])}"
    {:ok, conn} = Redix.start_link(name: conn_name)
    Application.put_env(:durex, Store.Redis, connection: conn_name)
    Application.put_env(:durex, :app_name, :durex_test)

    on_exit(fn ->
      if Process.alive?(conn) do
        {:ok, keys} = Redix.command(conn, ["KEYS", "durex:durex_test:*"])
        if keys != [], do: Redix.command(conn, ["DEL" | keys])
        GenServer.stop(conn)
      end
    end)

    %{conn: conn, conn_name: conn_name}
  end

  describe "struct state support (item 4)" do
    test "supports GenServer struct state without implementing Access" do
      user_id = "struct_#{System.unique_integer([:positive])}"
      {:ok, pid} = StructStateServer.start_link(user_id: user_id)

      state = GenServer.call(pid, :get_state)
      assert %StructStateServer{user_id: ^user_id, counter: 0} = state
      refute Map.has_key?(Map.from_struct(state), :__durex__)

      GenServer.call(pid, {:set_counter, 19})
      send(pid, :__durex_sync__)
      info = GenServer.call(pid, :sync_info)
      assert is_integer(info.last_checkpoint_at)
      assert is_binary(info.last_synced_hash)

      assert :ok = GenServer.call(pid, :stop_sync)
      assert GenServer.call(pid, :sync_info) == nil

      GenServer.stop(pid)

      {:ok, pid2} = StructStateServer.start_link(user_id: user_id)
      assert %StructStateServer{counter: 19} = GenServer.call(pid2, :get_state)
      GenServer.stop(pid2)
    end
  end

  describe "dirty-state skipping and after_checkpoint (items 1 & 3)" do
    test "skips unchanged periodic checkpoints, refreshes on TTL half-life, and fires after_checkpoint only on writes" do
      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:durex, :checkpoint, :write],
          [:durex, :checkpoint, :skipped]
        ])

      user_id = "dirty_#{System.unique_integer([:positive])}"
      {:ok, pid} = DirtyTrackServer.start_link(user_id: user_id, test_pid: self())

      # First periodic sync writes
      send(pid, :__durex_sync__)
      _ = GenServer.call(pid, :get_state)
      assert_received {[:durex, :checkpoint, :write], ^ref, _, %{module: DirtyTrackServer}}
      assert_received {:after_checkpoint, 0, _key}

      # Second periodic sync with unchanged state is skipped
      send(pid, :__durex_sync__)
      _ = GenServer.call(pid, :get_state)

      assert_received {[:durex, :checkpoint, :skipped], ^ref, %{},
                       %{module: DirtyTrackServer, reason: :unchanged}}

      refute_received {[:durex, :checkpoint, :write], ^ref, _, _}
      refute_received {:after_checkpoint, _, _}

      # Force option overrides skip_unchanged
      assert :ok = GenServer.call(pid, {:checkpoint, [skip_unchanged: true, force: true]})
      assert_received {[:durex, :checkpoint, :write], ^ref, _, %{module: DirtyTrackServer}}
      assert_received {:after_checkpoint, 0, _key}

      # TTL half-life elapsed triggers refresh even when state is unchanged
      :ok = GenServer.call(pid, :backdate_last_checkpoint)
      send(pid, :__durex_sync__)
      _ = GenServer.call(pid, :get_state)
      assert_received {[:durex, :checkpoint, :write], ^ref, _, %{module: DirtyTrackServer}}
      assert_received {:after_checkpoint, 0, _key}

      # Mutating state triggers a real write again
      GenServer.call(pid, {:set_counter, 5})
      send(pid, :__durex_sync__)
      _ = GenServer.call(pid, :get_state)
      assert_received {[:durex, :checkpoint, :write], ^ref, _, %{module: DirtyTrackServer}}
      assert_received {:after_checkpoint, 5, _key}

      GenServer.stop(pid)
    end
  end

  describe "schema migrations on version mismatch (item 2)" do
    test "migrates v1 payload via migrate/2 and passes result through deserialize/1", %{
      conn_name: conn_name
    } do
      user_id = "migrate_#{System.unique_integer([:positive])}"
      key = Durex.Key.build(MigratingServerV2, user_id)

      v1 =
        Jason.encode!(%{
          "v" => 1,
          "d" => %{"user_id" => user_id, "name" => "alice", "count" => 4}
        })

      Redix.command!(conn_name, ["SET", key, v1])

      capture_log(fn ->
        {:ok, pid} = MigratingServerV2.start_link(user_id: user_id)
        state = GenServer.call(pid, :get_state)
        assert state.full_name == "migrated:alice"
        assert state.count == 5
        GenServer.stop(pid)
      end)
    end

    test "passes stored data in opts[:data] to restore_conflicted/3 on version mismatch", %{
      conn_name: conn_name
    } do
      user_id = "conflict_data_#{System.unique_integer([:positive])}"
      key = Durex.Key.build(ConflictDataServerV2, user_id)
      v1 = Jason.encode!(%{"v" => 1, "d" => %{"user_id" => user_id, "counter" => 7}})
      Redix.command!(conn_name, ["SET", key, v1])

      capture_log(fn ->
        {:ok, pid} = ConflictDataServerV2.start_link(user_id: user_id)
        state = GenServer.call(pid, :get_state)
        assert state.counter == 70
        GenServer.stop(pid)
      end)
    end
  end

  describe "strict durability boundaries (item 3)" do
    test "checkpoint/3 and delete/3 return errors with strict: true and bang variants raise CheckpointError" do
      state = %{id: "strict_1"}

      capture_log(fn ->
        assert :ok = Durex.checkpoint(StrictFailingServer, state)

        assert {:error, :econnrefused} =
                 Durex.checkpoint(StrictFailingServer, state, strict: true)

        assert_raise CheckpointError, ~r/checkpoint failed.*:econnrefused/, fn ->
          Durex.checkpoint!(StrictFailingServer, state)
        end

        assert :ok = Durex.delete(StrictFailingServer, state)
        assert {:error, :econnrefused} = Durex.delete(StrictFailingServer, state, strict: true)

        assert_raise CheckpointError, ~r/delete failed.*:econnrefused/, fn ->
          Durex.delete!(StrictFailingServer, state)
        end
      end)
    end
  end

  describe "CAS conflict fencing (item 7)" do
    test "conflict: :halt stops periodic sync and notifies checkpoint_conflicted/2", %{
      conn_name: conn_name
    } do
      ref = :telemetry_test.attach_event_handlers(self(), [[:durex, :checkpoint, :conflict]])

      user_id = "cas_halt_#{System.unique_integer([:positive])}"
      {:ok, pid} = CasHaltServer.start_link(user_id: user_id, test_pid: self())

      # Initial write succeeds with :none -> creates token
      assert :ok = GenServer.call(pid, :strict_checkpoint)

      # External writer mutates the key behind our back
      key = Durex.Key.build(CasHaltServer, user_id)
      external = Jason.encode!(%{"v" => 1, "d" => %{"user_id" => user_id, "counter" => 999}})
      Redix.command!(conn_name, ["SET", key, external])

      GenServer.call(pid, {:set_counter, 2})

      log =
        capture_log(fn ->
          send(pid, :__durex_sync__)
          info = GenServer.call(pid, :sync_info)
          assert info.timer_ref == nil
        end)

      assert log =~ "CAS conflict"
      assert Process.alive?(pid)

      assert_received {[:durex, :checkpoint, :conflict], ^ref, %{},
                       %{module: CasHaltServer, key: ^key, policy: :halt}}

      assert_received {:conflict_cb, ^key}

      assert {:error, :conflict} =
               capture_log_result(fn -> GenServer.call(pid, :strict_checkpoint) end)

      GenServer.stop(pid)
    end

    test "conflict: :stop terminates the GenServer on CAS conflict", %{conn_name: conn_name} do
      user_id = "cas_stop_#{System.unique_integer([:positive])}"
      key = Durex.Key.build(CasStopServer, user_id)

      {:ok, pid} = CasStopServer.start_link(user_id: user_id)
      monitor_ref = Process.monitor(pid)
      Process.unlink(pid)

      # External writer creates the key before CasStopServer writes
      external = Jason.encode!(%{"v" => 1, "d" => %{"user_id" => user_id, "counter" => 50}})
      Redix.command!(conn_name, ["SET", key, external])

      GenServer.call(pid, {:set_counter, 1})

      capture_log(fn ->
        send(pid, :__durex_sync__)
        assert_receive {:DOWN, ^monitor_ref, :process, ^pid, {:durex_conflict, ^key}}, 1_000
      end)
    end
  end

  describe "per-module store config and ensure_ready (item 9)" do
    test "uses per-module store options and supports Durex.ensure_ready/2", %{
      conn_name: conn_name
    } do
      Application.delete_env(:durex, Store.Redis)

      mod_name =
        :"Elixir.Durex.FeaturesIntegrationTest.RuntimeStore_#{System.unique_integer([:positive])}"

      {:module, mod, _, _} =
        Module.create(
          mod_name,
          quote do
            use GenServer
            use Durex, store: {Durex.Store.Redis, connection: unquote(conn_name)}, version: 1

            @impl GenServer
            def init(state), do: {:ok, state}
            @impl Durex
            def serialize(state), do: Map.take(state, [:id, :val])
            @impl Durex
            def deserialize(data),
              do: Map.new(data, fn {k, v} -> {String.to_existing_atom(k), v} end)

            @impl Durex
            def checkpoint_key(state), do: state.id
          end,
          Macro.Env.location(__ENV__)
        )

      assert :ok = Durex.ensure_ready(mod)
      assert :ok = Durex.ensure_ready(mod, probe: true)
      assert :ok = Durex.checkpoint!(mod, %{id: "r1", val: 123})
      assert {:ok, %{id: "r1", val: 123}} = Durex.maybe_restore(mod, %{id: "r1", val: 0})
    end
  end

  describe "graceful shutdown ergonomics (item 10)" do
    test "checkpoint_on_terminate: true auto-traps exits and checkpoints on supervisor shutdown" do
      user_id = "auto_term_#{System.unique_integer([:positive])}"

      {:ok, sup} =
        Supervisor.start_link(
          [%{id: :worker, start: {AutoTerminateServer, :start_link, [[user_id: user_id]]}}],
          strategy: :one_for_one
        )

      [{:worker, pid, :worker, _}] = Supervisor.which_children(sup)
      assert Process.info(pid, :trap_exit) == {:trap_exit, true}

      GenServer.call(pid, {:set_counter, 88})
      :ok = Supervisor.stop(sup, :normal)

      {:ok, pid2} = AutoTerminateServer.start_link(user_id: user_id)
      assert GenServer.call(pid2, :get_state).counter == 88
      GenServer.stop(pid2)
    end

    test "sync_and_stop combined with checkpoint_on_terminate avoids duplicate writes" do
      user_id = "no_dup_#{System.unique_integer([:positive])}"
      {:ok, pid} = AutoTerminateServer.start_link(user_id: user_id, test_pid: self())
      ref = Process.monitor(pid)
      Process.unlink(pid)

      GenServer.call(pid, {:set_counter, 33})
      send(pid, {:__durex_sync_and_stop__, :shutdown})
      assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}, 1_000

      assert_received :checkpoint_written
      refute_received :checkpoint_written
    end
  end

  defp capture_log_result(fun) do
    {result, _log} = with_log(fun)
    result
  end
end
