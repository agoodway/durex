if Code.ensure_loaded?(EctoEvolver) do
  defmodule Durex.Store.Postgres.Migrations.V01 do
    @moduledoc false
    use EctoEvolver.Version, otp_app: :durex, version: "01", sql_path: "postgres"
  end

  defmodule Durex.Store.Postgres.Migrations.V02 do
    @moduledoc false
    use EctoEvolver.Version, otp_app: :durex, version: "02", sql_path: "postgres"
  end

  defmodule Durex.Store.Postgres.Migration do
    @moduledoc "Versioned checkpoint migrations for the host application's Ecto migrator."
    use EctoEvolver,
      otp_app: :durex,
      default_prefix: "durex",
      versions: [
        Durex.Store.Postgres.Migrations.V01,
        Durex.Store.Postgres.Migrations.V02
      ],
      tracking_object: {:table, "checkpoints"}
  end
end
