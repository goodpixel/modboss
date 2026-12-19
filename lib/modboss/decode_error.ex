defmodule ModBoss.DecodeError do
  @moduledoc """
  Returned or raised when there's a problem decoding a mapping.

  When a decode function returns `{:error, reason}`, the reason is wrapped in this struct
  and _returned_. However, if the decode function returns an invalid response, this struct
  will be _raised_ (in which case, `:reason` will be a message describing the problem).

  * `:schema` — the schema module
  * `:name` — the name of the mapping being decoded
  * `:value` — the raw value (or list of values) that failed to decode
  * `:reason` — the `reason` returned by the decode function

  Use `Exception.message/1` for a human-readable description.
  """

  @type t :: %__MODULE__{
          schema: module(),
          name: ModBoss.Schema.Mapping.name(),
          value: any(),
          reason: any()
        }

  defexception [:schema, :name, :value, :reason]

  @impl true
  def message(%__MODULE__{name: name, reason: reason}) do
    "Failed to decode #{inspect(name)}. #{format_reason(reason)}"
  end

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
