defmodule ModBoss.Mapping do
  @moduledoc """
  A mapping declared in a ModBoss schema, as returned by `ModBoss.mappings/2`.

  * `:name` — the mapping name (e.g. `:outdoor_temp`)
  * `:type` — the object type (`:coil`, `:discrete_input`, `:input_register`, or
    `:holding_register`)
  * `:addresses` — the range of addresses the mapping covers (e.g. `10..12`).
  * `:supported` — whether the mapping is supported for the given context (see the `:if`
    option in `ModBoss.Schema`)
  """

  @type name() :: atom()
  @type object_type() :: :coil | :discrete_input | :input_register | :holding_register
  @type address() :: non_neg_integer()
  @type count() :: pos_integer()

  @type t() :: %__MODULE__{
          name: name(),
          type: object_type(),
          addresses: Range.t(),
          supported: boolean()
        }

  defstruct [:name, :type, :addresses, :supported]
end
