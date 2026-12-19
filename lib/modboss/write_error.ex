defmodule ModBoss.WriteError do
  @moduledoc """
  Returned when `write_func` returns `{:error, reason}` on its final attempt for a batch.

  * `:schema` — the schema module
  * `:object_type` — the object type of the failed batch
  * `:starting_address` — the first address of the failed batch
  * `:address_count` — the number of addresses in the failed batch
  * `:attempts` — the number of times `write_func` was called for the batch
  * `:reason` — the `reason` returned by `write_func`

  Writes are not atomic: batches before the failed one may already have been written.

  Use `Exception.message/1` for a human-readable description.
  """

  @type t :: %__MODULE__{
          schema: module(),
          object_type: ModBoss.Schema.Mapping.object_type(),
          starting_address: ModBoss.Schema.Mapping.address(),
          address_count: pos_integer(),
          attempts: pos_integer(),
          reason: any()
        }

  defexception [:schema, :object_type, :starting_address, :address_count, :attempts, :reason]

  @impl true
  def message(%__MODULE__{} = error) do
    "Failed to write #{error.address_count} #{inspect(error.object_type)} object(s) " <>
      "starting at address #{error.starting_address} after #{error.attempts} attempt(s). " <>
      format_reason(error.reason)
  end

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
