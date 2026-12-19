defmodule ModBoss.EncodeError do
  @moduledoc """
  Returned or raised when there's a problem encoding a mapping.

  When an encode function returns `{:error, reason}`, the reason is wrapped in this struct
  and _returned_. However, if the encode function returns an invalid response, this struct
  will be _raised_ (in which case, `:reason` will be a message describing the problem).

  * `:schema` — the schema module
  * `:name` — the name of the mapping being encoded
  * `:value` — the value that failed to encode
  * `:reason` — the `reason` returned by the encode function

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
    "Failed to encode #{inspect(name)}. #{format_reason(reason)}"
  end

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
