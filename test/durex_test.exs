defmodule DurexTest do
  use ExUnit.Case, async: true

  describe "behaviour" do
    test "defines serialize/1, deserialize/1, checkpoint_key/1 callbacks" do
      callbacks = Durex.behaviour_info(:callbacks)
      assert {:serialize, 1} in callbacks
      assert {:deserialize, 1} in callbacks
      assert {:checkpoint_key, 1} in callbacks
    end

    test "defines optional callbacks" do
      optional = Durex.behaviour_info(:optional_callbacks)
      assert {:restore_conflicted, 3} in optional
      assert {:migrate, 2} in optional
      assert {:after_checkpoint, 2} in optional
      assert {:checkpoint_conflicted, 2} in optional
    end
  end

  defmodule DefaultCallbackServer do
    @moduledoc false
    use GenServer
    use Durex, store: Durex.Store.Redis, interval: 5_000, version: 1

    @impl GenServer
    def init(arg), do: {:ok, arg}
    @impl Durex
    def serialize(state), do: state
    @impl Durex
    def deserialize(data), do: data
    @impl Durex
    def checkpoint_key(_state), do: "test"
  end

  defmodule OverriddenCallbackServer do
    @moduledoc false
    use GenServer
    use Durex, store: Durex.Store.Redis, interval: 5_000, version: 1

    @impl GenServer
    def init(arg), do: {:ok, arg}
    @impl Durex
    def restore_conflicted(:missing_checkpoint, _key, _opts), do: %{recovered: true}
    @impl Durex
    def serialize(state), do: state
    @impl Durex
    def deserialize(data), do: data
    @impl Durex
    def checkpoint_key(_state), do: "test"
  end

  defmodule StructSerializeServer do
    @moduledoc false
    use GenServer
    use Durex, store: Durex.Store.Redis, interval: 5_000, version: 1

    defstruct [:id]

    @impl GenServer
    def init(arg), do: {:ok, arg}
    @impl Durex
    def serialize(state), do: state
    @impl Durex
    def deserialize(data), do: data
    @impl Durex
    def checkpoint_key(state), do: state.id
  end

  defmodule NonMapSerializeServer do
    @moduledoc false
    use GenServer
    use Durex, store: Durex.Store.Redis, interval: 5_000, version: 1

    @impl GenServer
    def init(arg), do: {:ok, arg}
    @impl Durex
    def serialize(_state), do: [:not_a_map]
    @impl Durex
    def deserialize(data), do: data
    @impl Durex
    def checkpoint_key(_state), do: "test"
  end

  describe "default optional callbacks" do
    test "default implementations return expected values" do
      assert DefaultCallbackServer.restore_conflicted(:missing_checkpoint, "key", []) == nil
      assert DefaultCallbackServer.migrate(1, %{}) == nil
      assert DefaultCallbackServer.after_checkpoint(%{}, "key") == :ok
      assert DefaultCallbackServer.checkpoint_conflicted(%{}, "key") == :ok
    end

    test "restore_conflicted/3 can be overridden" do
      assert OverriddenCallbackServer.restore_conflicted(:missing_checkpoint, "key", []) ==
               %{recovered: true}
    end
  end

  describe "serialize/1 validation" do
    test "raises ArgumentError when serialize/1 returns a struct" do
      assert_raise ArgumentError, ~r/must return a plain map, got struct/, fn ->
        Durex.checkpoint(StructSerializeServer, %StructSerializeServer{id: "s1"})
      end
    end

    test "raises ArgumentError when serialize/1 returns a non-map" do
      assert_raise ArgumentError, ~r/must return a plain map, got:/, fn ->
        Durex.checkpoint(NonMapSerializeServer, %{id: "s1"})
      end
    end
  end

  describe "Durex.CheckpointError" do
    test "formats exception message with module, operation, key, and reason" do
      err =
        Durex.CheckpointError.exception(
          module: DefaultCallbackServer,
          key: "durex:app:mod:k1",
          operation: :checkpoint,
          reason: :timeout
        )

      assert Exception.message(err) =~ "checkpoint failed"
      assert Exception.message(err) =~ "durex:app:mod:k1"
      assert Exception.message(err) =~ ":timeout"
    end
  end

  describe "use Durex" do
    test "raises without :store option" do
      assert_raise ArgumentError, ~r/requires :store option/, fn ->
        defmodule NoStore do
          use GenServer
          use Durex
        end
      end
    end

    test "raises with invalid :store option" do
      assert_raise ArgumentError, ~r/expected store to be a module or \{module, keyword\}/, fn ->
        defmodule BadStore do
          use GenServer
          use Durex, store: "not_a_store"
        end
      end
    end

    test "accepts tuple store spec with options" do
      defmodule TupleStoreServer do
        @moduledoc false
        use GenServer
        use Durex, store: {Durex.Store.Redis, connection: :custom_redis}, interval: 5_000

        @impl GenServer
        def init(arg), do: {:ok, arg}
        @impl Durex
        def serialize(state), do: state
        @impl Durex
        def deserialize(data), do: data
        @impl Durex
        def checkpoint_key(_state), do: "test"
      end

      assert TupleStoreServer.__durex_config__()[:store] ==
               {Durex.Store.Redis, connection: :custom_redis}
    end

    test "raises with invalid TTL" do
      assert_raise ArgumentError, ~r/:ttl must be a positive integer/, fn ->
        defmodule BadTTL do
          use GenServer
          use Durex, store: Durex.Store.Redis, ttl: 0
        end
      end
    end

    test "raises with invalid interval" do
      assert_raise ArgumentError, ~r/:interval must be a positive integer/, fn ->
        defmodule BadInterval do
          use GenServer
          use Durex, store: Durex.Store.Redis, interval: -1
        end
      end
    end

    test "raises with invalid version" do
      assert_raise ArgumentError, ~r/:version must be a positive integer/, fn ->
        defmodule BadVersion do
          use GenServer
          use Durex, store: Durex.Store.Redis, version: 0
        end
      end
    end

    test "raises with invalid conflict policy" do
      assert_raise ArgumentError, ~r/:conflict must be :overwrite, :halt, or :stop/, fn ->
        defmodule BadConflict do
          use GenServer
          use Durex, store: Durex.Store.Redis, conflict: :invalid
        end
      end
    end

    test "raises with invalid checkpoint_on_terminate option" do
      assert_raise ArgumentError, ~r/:checkpoint_on_terminate must be a boolean/, fn ->
        defmodule BadCheckpointOnTerminate do
          use GenServer
          use Durex, store: Durex.Store.Redis, checkpoint_on_terminate: :yes
        end
      end
    end
  end
end
