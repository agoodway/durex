defmodule Durex.CheckpointError do
  @moduledoc """
  Exception raised when a strict checkpoint or delete operation fails.
  """

  defexception [:module, :key, :operation, :reason, :message]

  @type operation :: :checkpoint | :delete

  @type t :: %__MODULE__{
          module: module(),
          key: String.t() | nil,
          operation: operation(),
          reason: term(),
          message: String.t()
        }

  @impl Exception
  @spec exception(keyword()) :: t()
  def exception(opts) do
    module = Keyword.fetch!(opts, :module)
    key = Keyword.get(opts, :key)
    operation = Keyword.fetch!(opts, :operation)
    reason = Keyword.fetch!(opts, :reason)

    message =
      Keyword.get_lazy(opts, :message, fn ->
        format_message(operation, module, key, reason)
      end)

    %__MODULE__{
      module: module,
      key: key,
      operation: operation,
      reason: reason,
      message: message
    }
  end

  @spec format_message(operation(), module(), String.t() | nil, term()) :: String.t()
  defp format_message(operation, module, nil, reason) do
    "Durex #{operation} failed for #{inspect(module)}: #{inspect(reason)}"
  end

  defp format_message(operation, module, key, reason) do
    "Durex #{operation} failed for #{inspect(module)} (#{key}): #{inspect(reason)}"
  end
end
