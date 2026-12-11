defmodule Durex.Store.MirrorTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Durex.Store.Mirror

  defmodule MemStore do
    @moduledoc false
    @behaviour Durex.Store

    @impl Durex.Store
    def write(key, payload, opts \\ []) do
      table = Keyword.fetch!(opts, :table)
      maybe_fail(opts, :fail_write, fn -> put_entry(table, key, payload) end)
    end

    @impl Durex.Store
    def read(key), do: read(key, [])

    @impl Durex.Store
    def read(key, opts) do
      table = Keyword.fetch!(opts, :table)

      maybe_fail(opts, :fail_read, fn ->
        case Agent.get(table, &Map.get(&1, key)) do
          nil -> {:ok, nil}
          {payload, _token} -> {:ok, payload}
        end
      end)
    end

    @impl Durex.Store
    def delete(key), do: delete(key, [])

    @impl Durex.Store
    def delete(key, opts) do
      table = Keyword.fetch!(opts, :table)

      maybe_fail(opts, :fail_delete, fn ->
        Agent.update(table, &Map.delete(&1, key))
        :ok
      end)
    end

    @impl Durex.Store
    def read_with_token(key, opts \\ []) do
      table = Keyword.fetch!(opts, :table)

      maybe_fail(opts, :fail_read, fn ->
        case Agent.get(table, &Map.get(&1, key)) do
          nil -> {:ok, nil}
          {payload, token} -> {:ok, {payload, token}}
        end
      end)
    end

    @impl Durex.Store
    def write_cas(key, payload, expected_token, opts \\ []) do
      table = Keyword.fetch!(opts, :table)

      maybe_fail(opts, :fail_write, fn ->
        Agent.get_and_update(table, fn map ->
          current = Map.get(map, key)
          apply_cas(map, key, payload, expected_token, current)
        end)
      end)
    end

    @impl Durex.Store
    def ensure_ready(opts \\ []) do
      if Keyword.get(opts, :fail_ready, false) do
        {:error, :store_unavailable}
      else
        :ok
      end
    end

    defp put_entry(table, key, payload) do
      token = token(payload)
      Agent.update(table, &Map.put(&1, key, {payload, token}))
      :ok
    end

    defp apply_cas(map, key, payload, :none, nil) do
      token = token(payload)
      {{:ok, token}, Map.put(map, key, {payload, token})}
    end

    defp apply_cas(map, _key, _payload, :none, _existing), do: {{:error, :conflict}, map}

    defp apply_cas(map, key, payload, expected, {_old, expected}) do
      token = token(payload)
      {{:ok, token}, Map.put(map, key, {payload, token})}
    end

    defp apply_cas(map, _key, _payload, _expected, _other), do: {{:error, :conflict}, map}

    defp maybe_fail(opts, flag, fun) do
      if Keyword.get(opts, flag, false), do: {:error, flag}, else: fun.()
    end

    defp token(payload) do
      :sha256 |> :crypto.hash(payload) |> Base.encode16(case: :lower)
    end
  end

  defmodule NonCasMemStore do
    @moduledoc false
    @behaviour Durex.Store

    @impl Durex.Store
    def write(key, payload, opts \\ []) do
      table = Keyword.fetch!(opts, :table)
      Agent.update(table, &Map.put(&1, key, payload))
      :ok
    end

    @impl Durex.Store
    def read(key), do: read(key, [])

    @impl Durex.Store
    def read(key, opts) do
      table = Keyword.fetch!(opts, :table)
      {:ok, Agent.get(table, &Map.get(&1, key))}
    end

    @impl Durex.Store
    def delete(key), do: delete(key, [])

    @impl Durex.Store
    def delete(key, opts) do
      table = Keyword.fetch!(opts, :table)
      Agent.update(table, &Map.delete(&1, key))
      :ok
    end
  end

  defmodule RacePromotingStore do
    @moduledoc false
    @behaviour Durex.Store

    @impl Durex.Store
    def write(key, payload, opts \\ []), do: MemStore.write(key, payload, opts)

    @impl Durex.Store
    def read(key), do: MemStore.read(key)

    @impl Durex.Store
    def read(key, opts) do
      table = Keyword.fetch!(opts, :table)

      case Agent.get(table, &Map.get(&1, key)) do
        nil -> {:ok, nil}
        {payload, _token} -> {:ok, payload}
      end
    end

    @impl Durex.Store
    def delete(key), do: MemStore.delete(key)

    @impl Durex.Store
    def delete(key, opts), do: MemStore.delete(key, opts)

    @impl Durex.Store
    def read_with_token(key, opts \\ []), do: MemStore.read_with_token(key, opts)

    @impl Durex.Store
    def write_cas(key, _payload, :none, opts \\ []) do
      table = Keyword.fetch!(opts, :table)
      MemStore.write(key, "concurrent_winner", table: table)
      {:error, :conflict}
    end
  end

  setup do
    previous = Application.fetch_env(:durex, Mirror)
    {:ok, primary_table} = Agent.start_link(fn -> %{} end)
    {:ok, secondary_table} = Agent.start_link(fn -> %{} end)

    on_exit(fn ->
      case previous do
        {:ok, cfg} -> Application.put_env(:durex, Mirror, cfg)
        :error -> Application.delete_env(:durex, Mirror)
      end
    end)

    %{
      primary: {MemStore, [table: primary_table]},
      secondary: {MemStore, [table: secondary_table]},
      primary_table: primary_table,
      secondary_table: secondary_table
    }
  end

  describe "configuration validation" do
    test "returns errors when required stores or options are invalid", %{primary: primary} do
      Application.delete_env(:durex, Mirror)

      assert {:error, {:missing_config, :primary}} = Mirror.read("k1")
      assert {:error, {:missing_config, :secondary}} = Mirror.read("k1", primary: primary)

      assert {:error, {:invalid_config, :read_preference}} =
               Mirror.read("k1", primary: primary, secondary: primary, read_preference: :both)

      assert {:error, {:invalid_config, :mirror_mode}} =
               Mirror.read("k1", primary: primary, secondary: primary, mirror_mode: :async)
    end
  end

  describe "writes and mirroring" do
    test "writes to write_target and mirrors to the other store by default", %{
      primary: primary,
      secondary: secondary,
      primary_table: primary_table,
      secondary_table: secondary_table
    } do
      opts = [primary: primary, secondary: secondary]

      assert :ok = Mirror.write("k1", "payload", opts)
      assert {:ok, "payload"} = MemStore.read("k1", table: primary_table)
      assert {:ok, "payload"} = MemStore.read("k1", table: secondary_table)
    end

    test "skips mirroring when mirror_writes: false", %{
      primary: primary,
      secondary: secondary,
      primary_table: primary_table,
      secondary_table: secondary_table
    } do
      opts = [primary: primary, secondary: secondary, mirror_writes: false]

      assert :ok = Mirror.write("k1", "payload", opts)
      assert {:ok, "payload"} = MemStore.read("k1", table: primary_table)
      assert {:ok, nil} = MemStore.read("k1", table: secondary_table)
    end

    test "honors mirror_mode :best_effort vs :required on mirror write failure", %{
      primary: primary,
      primary_table: primary_table,
      secondary_table: secondary_table
    } do
      failing_secondary = {MemStore, [table: secondary_table, fail_write: true]}

      log =
        capture_log(fn ->
          assert :ok =
                   Mirror.write("k1", "v1",
                     primary: primary,
                     secondary: failing_secondary,
                     mirror_mode: :best_effort
                   )
        end)

      assert log =~ "Mirror write failed"
      assert {:ok, "v1"} = MemStore.read("k1", table: primary_table)

      assert {:error, :fail_write} =
               Mirror.write("k1", "v2",
                 primary: primary,
                 secondary: failing_secondary,
                 mirror_mode: :required
               )
    end

    test "supports write_target: :secondary", %{
      primary: primary,
      secondary: secondary,
      primary_table: primary_table,
      secondary_table: secondary_table
    } do
      opts = [
        primary: primary,
        secondary: secondary,
        write_target: :secondary,
        mirror_writes: false
      ]

      assert :ok = Mirror.write("k1", "only_secondary", opts)
      assert {:ok, nil} = MemStore.read("k1", table: primary_table)
      assert {:ok, "only_secondary"} = MemStore.read("k1", table: secondary_table)
    end
  end

  describe "reads, fallback, and promotion" do
    test "falls back to secondary when primary misses and fallback_reads: true", %{
      primary: primary,
      secondary: secondary,
      secondary_table: secondary_table
    } do
      :ok = MemStore.write("k1", "from_secondary", table: secondary_table)

      assert {:ok, "from_secondary"} =
               Mirror.read("k1", primary: primary, secondary: secondary, fallback_reads: true)

      assert {:ok, nil} =
               Mirror.read("k1", primary: primary, secondary: secondary, fallback_reads: false)
    end

    test "promotes fallback hit to primary when promote_on_fallback: true", %{
      primary: primary,
      secondary: secondary,
      primary_table: primary_table,
      secondary_table: secondary_table
    } do
      :ok = MemStore.write("k1", "old_data", table: secondary_table)

      assert {:ok, "old_data"} =
               Mirror.read("k1",
                 primary: primary,
                 secondary: secondary,
                 promote_on_fallback: true
               )

      assert {:ok, "old_data"} = MemStore.read("k1", table: primary_table)
    end

    test "re-reads primary if create-only CAS promotion hits a concurrent conflict", %{
      secondary: secondary,
      primary_table: primary_table,
      secondary_table: secondary_table
    } do
      :ok = MemStore.write("k1", "stale_secondary", table: secondary_table)
      racy_primary = {RacePromotingStore, [table: primary_table]}

      assert {:ok, "concurrent_winner"} =
               Mirror.read("k1",
                 primary: racy_primary,
                 secondary: secondary,
                 promote_on_fallback: true
               )
    end

    test "promotes unconditionally when preferred store does not support CAS", %{
      secondary: secondary,
      primary_table: primary_table,
      secondary_table: secondary_table
    } do
      :ok = MemStore.write("k1", "fallback_val", table: secondary_table)
      non_cas_primary = {NonCasMemStore, [table: primary_table]}

      assert {:ok, "fallback_val"} =
               Mirror.read("k1",
                 primary: non_cas_primary,
                 secondary: secondary,
                 promote_on_fallback: true
               )

      assert {:ok, "fallback_val"} = NonCasMemStore.read("k1", table: primary_table)
    end

    test "supports read_preference: :secondary", %{
      primary: primary,
      secondary: secondary,
      primary_table: primary_table,
      secondary_table: secondary_table
    } do
      :ok = MemStore.write("k1", "p_val", table: primary_table)
      :ok = MemStore.write("k1", "s_val", table: secondary_table)

      assert {:ok, "s_val"} =
               Mirror.read("k1",
                 primary: primary,
                 secondary: secondary,
                 read_preference: :secondary
               )
    end
  end

  describe "delete/2" do
    test "deletes from both target and mirror stores", %{
      primary: primary,
      secondary: secondary,
      primary_table: primary_table,
      secondary_table: secondary_table
    } do
      opts = [primary: primary, secondary: secondary]
      :ok = Mirror.write("k1", "val", opts)
      :ok = Mirror.delete("k1", opts)

      assert {:ok, nil} = MemStore.read("k1", table: primary_table)
      assert {:ok, nil} = MemStore.read("k1", table: secondary_table)
    end
  end

  describe "CAS operations" do
    test "read_with_token/2 and write_cas/4 fence on write_target and mirror on success", %{
      primary: primary,
      secondary: secondary,
      secondary_table: secondary_table
    } do
      opts = [primary: primary, secondary: secondary]

      assert {:ok, nil} = Mirror.read_with_token("k1", opts)
      assert {:ok, t1} = Mirror.write_cas("k1", "v1", :none, opts)
      assert {:ok, "v1"} = MemStore.read("k1", table: secondary_table)

      assert {:error, :conflict} = Mirror.write_cas("k1", "dup", :none, opts)
      assert {:ok, t2} = Mirror.write_cas("k1", "v2", t1, opts)
      refute t1 == t2
      assert {:ok, {"v2", ^t2}} = Mirror.read_with_token("k1", opts)
      assert {:ok, "v2"} = MemStore.read("k1", table: secondary_table)
    end

    test "read_with_token/2 promotes fallback hit to primary when promote_on_fallback: true", %{
      primary: primary,
      secondary: secondary,
      primary_table: primary_table,
      secondary_table: secondary_table
    } do
      :ok = MemStore.write("k1", "legacy", table: secondary_table)

      opts = [primary: primary, secondary: secondary, promote_on_fallback: true]
      assert {:ok, {"legacy", token}} = Mirror.read_with_token("k1", opts)
      assert {:ok, {"legacy", ^token}} = MemStore.read_with_token("k1", table: primary_table)
      assert {:ok, _t2} = Mirror.write_cas("k1", "updated", token, opts)
    end
  end

  describe "ensure_ready/1" do
    test "honors secondary_required flag", %{primary: primary, secondary_table: secondary_table} do
      failing_secondary = {MemStore, [table: secondary_table, fail_ready: true]}

      log =
        capture_log(fn ->
          assert :ok =
                   Mirror.ensure_ready(
                     primary: primary,
                     secondary: failing_secondary,
                     secondary_required: false
                   )
        end)

      assert log =~ "Secondary store not ready"

      assert {:error, :store_unavailable} =
               Mirror.ensure_ready(
                 primary: primary,
                 secondary: failing_secondary,
                 secondary_required: true
               )
    end
  end
end
