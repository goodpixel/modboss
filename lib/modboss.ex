defmodule ModBoss do
  @moduledoc """
  Human-friendly modbus reading, writing, and translation.

  Read and write modbus values by name, with automatic encoding and decoding.

  ## Telemetry

  ModBoss optionally emits telemetry events for reads and writes via the
  [`:telemetry`](https://hex.pm/packages/telemetry) library. See
  `ModBoss.Telemetry` for all event names, measurements, and metadata.
  """

  require ModBoss.Schema.Mapping

  alias ModBoss.DecodeError
  alias ModBoss.EncodeError
  alias ModBoss.ReadError
  alias ModBoss.Schema
  alias ModBoss.Schema.Mapping
  alias ModBoss.WriteError

  @typep mode :: :read | :write
  @typep access :: :readable | :writable | :any

  @type read_func :: (ModBoss.Mapping.object_type(),
                      starting_address :: ModBoss.Mapping.address(),
                      count :: ModBoss.Mapping.count() ->
                        {:ok, raw_value() | [raw_value()]} | {:error, any()})

  @type write_func :: (ModBoss.Mapping.object_type(),
                       starting_address :: ModBoss.Mapping.address(),
                       value_or_values :: raw_value() | [raw_value()] ->
                         :ok | {:error, any()})

  @type values :: [{atom(), any()}] | %{atom() => any()}

  @typedoc "A raw Modbus value: `0..65535` for registers, `0` or `1` for coils and discrete inputs."
  @type raw_value :: non_neg_integer()

  @typedoc "Raw Modbus values keyed by `{type, address}`."
  @type objects :: %{{ModBoss.Mapping.object_type(), ModBoss.Mapping.address()} => raw_value()}

  # Modbus reference-number order (0x, 1x, 3x, 4x)
  @object_types [:coil, :discrete_input, :input_register, :holding_register]
  @object_type_order @object_types |> Enum.with_index() |> Map.new()

  @doc """
  Read from modbus using named mappings.

  This function takes either an atom or a list of atoms representing the mappings to read,
  batches the mappings into contiguous addresses per type, then reads and decodes the values
  before returning them.

  For each batch, `read_func` will be called with the type of modbus object (`:holding_register`,
  `:input_register`, `:coil`, or `:discrete_input`), the starting address for the batch
  to be read, and the count of addresses to read from. It must return either `{:ok, result}`
  or `{:error, reason}`, where `reason` can be any term (see "Errors" below).

  If a single name is requested, the result will be an :ok tuple including the single result
  for that named mapping. If a list of names is requested, the result will be an :ok tuple
  including a map with mapping names as keys and mapping values as results.

  ## Opts
    * `:max_gap` — Allows reading across unrequested gaps to reduce the overall
      number of requests that need to be made. Results from gaps will be
      retrieved and discarded. This value can be specified as a single integer
      (which applies to all types) or per object type. Only readable ModBoss
      mappings will be included in gap reads. To opt a readable mapping out of
      gap reads, specify `gap_safe: false` on that mapping. See the `:gap_safe`
      option in `ModBoss.Schema` for details.
    * `:max_batch` — the maximum number of objects to read in a single request.
      Overrides the schema's `:max_batch_reads` (see "Batch sizes" in
      `ModBoss.Schema`). This value can be specified as a single integer (which
      applies to all types) or per object type. Types left out fall back to the
      schema's limits.
    * `:debug` — if `true`, returns a map of mapping details instead of just the value;
      defaults to `false`
    * `:decode` — if `false`, ModBoss doesn't attempt to decode the retrieved values;
      defaults to `true`. This option can be especially useful if you need insight
      into a particular value that is failing to decode as expected.
    * `:max_attempts` — maximum number of times each `read_func` callback will
      be attempted before giving up. Defaults to `1` (no retries). Only
      `{:error, _}` triggers a retry; exceptions are not retried.
    * `:context` — a map of arbitrary data that will be included in the
      `ModBoss.Encoding.Metadata` struct passed to decode functions (when using
      2-arity decoders) and in telemetry event metadata. Also passed to any
      `:if` callbacks declared in the schema. Defaults to `%{}`.
      Useful for conditionally decoding values based on runtime information
      like firmware version or hardware revision, and for identifying which
      device or connection a request belongs to in telemetry handlers.

  > #### Gaps {: .info}
  >
  > Every Modbus request incurs network round-trip overhead, so fewer, larger reads
  > are often faster than many small ones—even if some of the addresses in between
  > aren't needed.
  >
  > The `:max_gap` option allows you to specify how many unrequested addresses
  > you're willing to include in a single read in order to bridge the gap between
  > requested mappings and reduce the total number of requests.
  > If enabled, **a single request may bridge multiple gaps, each up to that size.**
  >
  > A gap will only be bridged if **every** address within it belongs to a
  > known, gap-safe mapping (`gap_safe: true`, the default for readable mappings).
  > Unmapped addresses and mappings with `gap_safe: false` both prevent a gap
  > from being bridged. Unsupported mappings (as determined by the `:if` option)
  > are not considered gap safe.
  >
  > For example, given this schema:
  >
  >     schema do
  >       holding_register 1, :temp, as: {ModBoss.Encoding, :signed_int}
  >       holding_register 2, :status, as: {ModBoss.Encoding, :unsigned_int}
  >       holding_register 3, :error_count, as: {ModBoss.Encoding, :unsigned_int}, gap_safe: false
  >       holding_register 4, :mode, as: {ModBoss.Encoding, :unsigned_int}
  >       holding_register 5, :humidity, as: {ModBoss.Encoding, :unsigned_int}
  >     end
  >
  > Reading `:temp` and `:humidity` with `max_gap: 5` will **not** batch them
  > into a single request because address 3 (`:error_count`) is not gap-safe.
  > Removing `:error_count` from the schema wouldn't help either—the address
  > would then be unmapped, which also prevents bridging.
  >
  > To see exactly which gaps were bridged for a given read, check the
  > `gap_ranges` telemetry metadata—see `ModBoss.Telemetry` for details.

  ## Errors

  Returns an error tuple when:

    * a decode function returns `{:error, reason}`. In this case, `reason` is
      wrapped in a `ModBoss.DecodeError`.
    * `read_func` returns `{:error, reason}` on its final attempt. In this case,
      `reason` is wrapped in a `ModBoss.ReadError`, along with details about the
      batch that failed.

  Problems with the call itself or with the schema raise instead:

    * `ArgumentError` for invalid opts or for unknown, duplicate, or unreadable mapping names.
    * `ModBoss.DecodeError` for a decode function that isn't defined or that returns an
      invalid response.

  ## Examples

      read_func = fn object_type, starting_address, count ->
        result = custom_read_logic(…)
        {:ok, result}
      end

      # Read one mapping
      ModBoss.read(SchemaModule, :foo, read_func)
      {:ok, 75}

      # Read multiple mappings
      ModBoss.read(SchemaModule, [:foo, :bar, :baz], read_func)
      {:ok, %{foo: 75, bar: "ABC", baz: true}}

      # Read *all* readable mappings
      ModBoss.read(SchemaModule, :all, read_func)
      {:ok, %{foo: 75, bar: "ABC", baz: true, qux: 1024}}

      # Enable reading extra registers to reduce the number of requests
      ModBoss.read(SchemaModule, [:foo, :bar], read_func, max_gap: 10)
      {:ok, %{foo: 75, bar: "ABC"}}

      # …or allow reading across different gap sizes per type
      ModBoss.read(SchemaModule, [:foo, :bar], read_func, max_gap: %{holding_register: 10})
      {:ok, %{foo: 75, bar: "ABC"}}

      # Limit the number of objects read per request
      ModBoss.read(SchemaModule, :all, read_func, max_batch: 10)
      {:ok, %{foo: 75, bar: "ABC", baz: true, qux: 1024}}

      # Get "raw" Modbus values (as returned by `read_func`)
      ModBoss.read(SchemaModule, [:foo, :bar], read_func, decode: false)
      {:ok, %{foo: [75], bar: [16706, 17152]}}
  """
  @spec read(module(), atom() | [atom()], read_func(), keyword()) ::
          {:ok, any()} | {:error, ReadError.t() | DecodeError.t()}
  def read(module, name_or_names, read_func, opts \\ []) do
    {names, opts} = evaluate_read_opts(module, name_or_names, opts)

    mappings = get_mappings!(:readable, module, names)
    do_reads(module, names, mappings, read_func, opts)
  end

  @default_read_opts %{
    max_gap: 0,
    max_attempts: 1,
    decode: true,
    debug: false,
    context: %{}
  }

  defp evaluate_read_opts(module, name_or_names, opts) do
    {names, plurality} =
      case name_or_names do
        :all -> {readable_mappings(module), :plural}
        name when is_atom(name) -> {[name], :singular}
        names when is_list(names) -> {names, :plural}
      end

    opts =
      Keyword.validate!(opts, [:max_gap, :max_batch, :max_attempts, :debug, :decode, :context])

    validated_opts =
      opts
      |> Enum.into(@default_read_opts)
      |> Map.put(:plurality, plurality)
      |> Map.put(:max_gap, normalize_max_gap(opts[:max_gap]))
      |> Map.put(:max_batch, normalize_max_batch(module, :read, opts[:max_batch]))
      |> validate!(:max_attempts)
      |> validate!(:context)

    {names, validated_opts}
  end

  defp readable_mappings(module) do
    module.__modboss_schema__()
    |> Enum.filter(fn {_, mapping} -> Mapping.readable?(mapping) end)
    |> Enum.map(fn {name, _mapping} -> name end)
  end

  if Code.ensure_loaded?(:telemetry) do
    defp do_reads(module, names, mappings, read_func, opts) do
      start_metadata = %{schema: module, requested_names: names, context: opts.context}

      :telemetry.span([:modboss, :read], start_metadata, fn ->
        {result, stats} = read_mappings(module, mappings, read_func, opts)

        stop_measurements = Map.take(stats, [:callback_invocations, :retries, :batches])

        stop_metadata =
          start_metadata
          |> Map.merge(stats.metadata)
          |> Map.put(:result, result)

        {result, stop_measurements, stop_metadata}
      end)
    end
  else
    defp do_reads(module, _names, mappings, read_func, opts) do
      {result, _} = read_mappings(module, mappings, read_func, opts)
      result
    end
  end

  defp read_mappings(module, mappings, read_func, opts) do
    mappings = Enum.map(mappings, &Mapping.evaluate_support(&1, opts.context))

    chunks = chunk_mappings(:read, module, mappings, opts)
    {read_result, stats} = read_chunks(chunks, module, read_func, opts)

    stats =
      Map.merge(stats, %{
        batches: length(chunks),
        metadata: %{
          gap_ranges: gap_ranges(chunks),
          unsupported_names: mappings |> Enum.reject(& &1.supported) |> Enum.map(& &1.name)
        }
      })

    result =
      with {:ok, values} <- read_result,
           {:ok, mappings_with_encoded_vals} <- hydrate_values(mappings, values),
           {:ok, with_decoded_vals} <- maybe_decode(module, mappings_with_encoded_vals, opts) do
        collect_results(with_decoded_vals, opts)
      else
        {:error, _error} = error -> error
      end

    {result, stats}
  end

  defp gap_ranges(chunks) do
    chunks
    |> List.flatten()
    |> Enum.reduce([], fn
      %{requested: true}, acc ->
        acc

      mapping, [{prior, start, count} | rest] when Mapping.is_adjacent(prior, mapping) ->
        [{mapping, start, count + mapping.address_count} | rest]

      mapping, acc ->
        [{mapping, mapping.starting_address, mapping.address_count} | acc]
    end)
    |> Enum.reduce([], fn {mapping, start, count}, acc ->
      [{mapping.type, start, count} | acc]
    end)
  end

  defp bridgeable_gap_mappings(module, prior, next, context) do
    gap_mappings =
      prior
      |> Schema.contiguous_mappings(module)
      |> Stream.map(&Mapping.evaluate_support(&1, context))
      |> Enum.take_while(fn mapping ->
        mapping.gap_safe and mapping.supported and address_after(mapping) <= next.starting_address
      end)

    # Only return mappings if we can completely fill the gap
    case List.last(gap_mappings) do
      nil -> []
      last -> if address_after(last) == next.starting_address, do: gap_mappings, else: []
    end
  end

  defp read_chunks(chunks, module, read_func, opts) do
    initial_stats = %{callback_invocations: 0, retries: 0}
    initial = {{:ok, %{}}, initial_stats}

    Enum.reduce_while(chunks, initial, fn mappings, {{:ok, values}, stats} ->
      [first_mapping | _rest] = mappings
      last_mapping = List.last(mappings)

      starting_address = first_mapping.starting_address
      address_count = address_after(last_mapping) - starting_address

      {result, callback_attempts} =
        read_func
        |> wrap_read_callback(module, opts)
        |> read_batch(first_mapping.type, starting_address, address_count)

      updated_stats = %{
        callback_invocations: stats.callback_invocations + callback_attempts,
        retries: stats.retries + (callback_attempts - 1)
      }

      case result do
        {:ok, batch_values} ->
          {:cont, {{:ok, Map.merge(values, batch_values)}, updated_stats}}

        {:error, reason} ->
          error = %ReadError{
            schema: module,
            object_type: first_mapping.type,
            starting_address: starting_address,
            address_count: address_count,
            attempts: callback_attempts,
            reason: reason
          }

          {:halt, {{:error, error}, updated_stats}}
      end
    end)
  end

  defp address_after(%Mapping{starting_address: start, address_count: length}), do: start + length

  if Code.ensure_loaded?(:telemetry) do
    defp wrap_read_callback(read_func, module, opts) do
      max_attempts = opts.max_attempts

      fn type, starting_address, address_count ->
        metadata = %{
          schema: module,
          object_type: type,
          starting_address: starting_address,
          address_count: address_count,
          context: opts.context
        }

        retry(max_attempts, fn attempt ->
          start_metadata = Map.merge(metadata, %{attempt: attempt, max_attempts: max_attempts})

          :telemetry.span([:modboss, :read_callback], start_metadata, fn ->
            result = read_func.(type, starting_address, address_count)
            stop_measurements = %{}
            stop_metadata = Map.put(start_metadata, :result, result)

            {result, stop_measurements, stop_metadata}
          end)
        end)
      end
    end
  else
    defp wrap_read_callback(read_func, _module, opts) do
      fn type, starting_address, address_count ->
        retry(opts.max_attempts, fn _attempt ->
          read_func.(type, starting_address, address_count)
        end)
      end
    end
  end

  @spec read_batch(fun(), atom(), non_neg_integer(), pos_integer()) ::
          {{:ok, map()} | {:error, any()}, pos_integer()}
  defp read_batch(read_func, type, starting_address, address_count) do
    {raw_result, attempts} = read_func.(type, starting_address, address_count)

    result =
      with {:ok, value_or_values} <- raw_result do
        values = List.wrap(value_or_values)
        value_count = length(values)

        if value_count != address_count do
          raise "Attempted to read #{address_count} values starting from address #{starting_address} but received #{value_count} values."
        end

        batch_results =
          values
          |> Enum.with_index(starting_address)
          |> Enum.into(%{}, fn {value, address} -> {{type, address}, value} end)

        {:ok, batch_results}
      end

    {result, attempts}
  end

  defp hydrate_values(mappings, values) do
    Enum.map(mappings, fn
      %Mapping{supported: true, address_count: 1} = mapping ->
        encoded_value = Map.fetch!(values, {mapping.type, mapping.starting_address})
        %{mapping | encoded_value: encoded_value}

      %Mapping{supported: true, address_count: _plural} = mapping ->
        encoded_values =
          for addr <- Mapping.address_range(mapping) do
            Map.fetch!(values, {mapping.type, addr})
          end

        %{mapping | encoded_value: encoded_values}

      %Mapping{supported: false} = mapping ->
        mapping
    end)
    |> then(&{:ok, &1})
  end

  defp collect_results(mappings, %{debug: true} = opts) do
    field_to_return = if opts.decode, do: :value, else: :encoded_value

    mappings
    |> Enum.map(fn %Mapping{} = mapping ->
      debug_map =
        mapping
        |> Map.take([:type, :as, :encoded_value, :mode, :gap_safe])
        |> Map.put(:address_range, Mapping.address_range(mapping))
        |> maybe_put_value(mapping, field_to_return)

      {mapping.name, debug_map}
    end)
    |> handle_plurality(opts.plurality)
  end

  defp collect_results(mappings, %{debug: false} = opts) do
    field_to_return = if opts.decode, do: :value, else: :encoded_value

    mappings
    |> Enum.map(&{&1.name, Map.fetch!(&1, field_to_return)})
    |> handle_plurality(opts.plurality)
  end

  # If we're not decoding, don't include the `:value` field in the debug output
  defp maybe_put_value(debug_map, mapping, :value), do: Map.put(debug_map, :value, mapping.value)
  defp maybe_put_value(debug_map, _mapping, :encoded_value), do: debug_map

  defp handle_plurality([{_name, value}], :singular), do: {:ok, value}
  defp handle_plurality(values, :plural), do: {:ok, Enum.into(values, %{})}

  @doc """
  Encode values per the mapping without actually writing them.

  This can be useful in test scenarios and enables values to be encoded in bulk without actually
  being written via Modbus.

  Returns a map with keys of the form `{type, address}` and `encoded_value` as values.

  ## Opts
    * `:context` — a map of arbitrary data that will be included in the
      `ModBoss.Encoding.Metadata` struct passed to encode functions (when using
      2-arity encoders) and passed to any `:if` callbacks declared in the schema for
      determining runtime support of particular mappings. Defaults to `%{}`. Mappings
      determined to be unsupported are skipped—neither encoded nor included in the result.

  ## Errors

  Returns `{:error, %ModBoss.EncodeError{}}` when an encode function returns
  `{:error, reason}`. However, when given invalid arguments or when encoding returns an invalid
  response, an error will be raised in the same manner as for `write/4`.

  ## Example

      iex> ModBoss.encode(MyDevice.Schema, foo: "Yay")
      {:ok, %{{:holding_register, 15} => 22881, {:holding_register, 16} => 30976}}
  """
  @spec encode(module(), values(), keyword()) ::
          {:ok, objects()} | {:error, EncodeError.t()}
  def encode(module, values, opts \\ []) when is_atom(module) do
    opts = evaluate_encode_opts(opts)

    mappings =
      get_mappings!(:any, module, get_keys(values))
      |> put_values(values)
      |> Enum.filter(&Mapping.supported?(&1, opts.context))

    with {:ok, mappings} <- encode_mappings(module, mappings, opts.context) do
      {:ok, flatten_encoded_values(mappings)}
    end
  end

  @default_encode_opts %{context: %{}}

  defp evaluate_encode_opts(opts) do
    opts
    |> Keyword.validate!([:context])
    |> Enum.into(@default_encode_opts)
    |> validate!(:context)
  end

  defp flatten_encoded_values(mappings) do
    mappings
    |> Enum.flat_map(fn %Mapping{} = mapping ->
      mapping.encoded_value
      |> List.wrap()
      |> Enum.with_index(mapping.starting_address)
      |> Enum.map(fn {value_for_object, address} ->
        {{mapping.type, address}, value_for_object}
      end)
    end)
    |> Enum.into(%{})
  end

  @doc """
  Decode objects into values per the schema without actually reading them.

  The inverse of `encode/3`: takes a map with keys of the form `{type, address}` and encoded
  values as values and returns a map of mapping names to decoded values. Every mapping
  covered by the given objects is decoded, including write-only mappings (as long as they
  define a decode function). Every address of each of those mappings must be included.

  Mappings that aren't supported for the given context (see the `:if` option in
  `ModBoss.Schema`) aren't decoded. As with `read/4`, their value is `nil` or the custom value
  from their `:if` condition.

  ## Opts
    * `:context` — a map of arbitrary data that will be included in the
      `ModBoss.Encoding.Metadata` struct passed to decode functions (when using
      2-arity decoders) and passed to any `:if` callbacks declared in the schema.
      Defaults to `%{}`.

  ## Errors

  Stops at the first decode function that returns `{:error, reason}` and returns
  `{:error, %ModBoss.DecodeError{}}`.

  Raises a `ModBoss.DecodeError` for a decode function that isn't defined or that returns an
  invalid response.

  ## Example

      iex> ModBoss.decode(MyDevice.Schema, %{{:holding_register, 15} => 22881, {:holding_register, 16} => 30976})
      {:ok, %{foo: "Yay"}}
  """
  @spec decode(module(), objects(), keyword()) ::
          {:ok, %{ModBoss.Mapping.name() => any()}} | {:error, DecodeError.t()}
  def decode(module, objects, opts \\ []) when is_atom(module) and is_map(objects) do
    opts =
      opts
      |> Keyword.validate!([:context])
      |> Enum.into(%{context: %{}})
      |> validate!(:context)

    mappings =
      module
      |> mappings_for_objects!(objects)
      |> Enum.map(&Mapping.evaluate_support(&1, opts.context))
      |> Enum.map(&%{&1 | requested: true})

    {:ok, mappings} = hydrate_values(mappings, objects)

    with {:ok, mappings} <- maybe_decode(module, mappings, %{decode: true, context: opts.context}) do
      {:ok, Map.new(mappings, &{&1.name, &1.value})}
    end
  end

  defp mappings_for_objects!(module, objects) do
    {mappings_by_name, unknown_objects} =
      objects
      |> Map.keys()
      |> Enum.reduce({%{}, []}, fn object, {mappings, unknown} ->
        case mapping_for(module, object) do
          nil -> {mappings, [object | unknown]}
          mapping -> {Map.put(mappings, mapping.name, mapping), unknown}
        end
      end)

    if unknown_objects != [] do
      objects = unknown_objects |> Enum.sort() |> Enum.map_join(", ", &inspect/1)
      raise ArgumentError, "Unknown object(s) #{objects} for #{inspect(module)}."
    end

    mappings = mappings_by_name |> Map.values() |> sort_mappings()

    for mapping <- mappings do
      missing_objects =
        for address <- Mapping.address_range(mapping),
            not Map.has_key?(objects, {mapping.type, address}),
            do: {mapping.type, address}

      if missing_objects != [] do
        objects = Enum.map_join(missing_objects, ", ", &inspect/1)

        raise ArgumentError,
              "Missing object(s) #{objects} for mapping #{inspect(mapping.name)} in #{inspect(module)}."
      end
    end

    mappings
  end

  defp mapping_for(module, {type, address})
       when type in @object_types and is_integer(address) and address >= 0 do
    Schema.mapping_at(module, type, address)
  end

  defp mapping_for(_module, object) do
    raise ArgumentError,
          "Invalid object #{inspect(object)}. Expected {type, address} where type is one of " <>
            "#{inspect(@object_types)} and address is a non-negative integer."
  end

  defp sort_mappings(mappings) do
    Enum.sort_by(mappings, &{Map.fetch!(@object_type_order, &1.type), &1.starting_address})
  end

  @doc """
  List the mappings declared in a schema.

  Returns a `ModBoss.Mapping` for every mapping in the schema sorted by object type
  (`:coil`, `:discrete_input`, `:input_register`, `:holding_register`) and then by
  starting address. Note that any `:if` callbacks in the schema will be evaluated,
  so any required `context` needs to be supplied.

  ## Opts
    * `:context` — a map of arbitrary data passed to any `:if` callbacks declared in the
      schema to determine whether each mapping is supported. Defaults to `%{}`.

  ## Example

      iex> ModBoss.mappings(MyDevice.Schema)
      [
        %ModBoss.Mapping{name: :foo, type: :holding_register, addresses: 1..1, supported: true},
        %ModBoss.Mapping{name: :bar, type: :holding_register, addresses: 2..4, supported: true}
      ]
  """
  @spec mappings(module(), keyword()) :: [ModBoss.Mapping.t()]
  def mappings(module, opts \\ []) when is_atom(module) do
    opts =
      opts
      |> Keyword.validate!([:context])
      |> Enum.into(%{context: %{}})
      |> validate!(:context)

    module.__modboss_schema__()
    |> Map.values()
    |> sort_mappings()
    |> Enum.map(fn mapping ->
      %ModBoss.Mapping{
        name: mapping.name,
        type: mapping.type,
        addresses: Mapping.address_range(mapping),
        supported: Mapping.evaluate_support(mapping, opts.context).supported
      }
    end)
  end

  @doc """
  Write to modbus using named mappings.

  ModBoss automatically encodes your `values`, then batches any encoded values destined for
  contiguous objects—creating separate batches per object type.

  For each batch, `write_func` will be called with the type of object (`:holding_register` or
  `:coil`), the starting address for the batch to be written, and a list of values to write.
  It must return either `:ok` or `{:error, reason}`, where `reason` can be any term (see
  "Errors" below).

  > #### Batch values {: .info}
  >
  > Each batch will contain **either a list or an individual value** based on the number of
  > addresses to be written—so you should be prepared for both.

  > #### Non-atomic writes! {: .warning}
  >
  > While `ModBoss.write/4` has the _feel_ of being atomic, it's important to recognize that it
  > is not! It's fully possible that a write might fail after prior writes within the same call to
  > `ModBoss.write/4` have already succeeded.
  >
  > Within `ModBoss.write/4`, if any call to `write_func` returns an error tuple,
  > the function will immediately abort, and any subsequent writes will be skipped.

  ## Opts
    * `:max_batch` — the maximum number of objects to write in a single request.
      Overrides the schema's `:max_batch_writes` (see "Batch sizes" in
      `ModBoss.Schema`). This value can be specified as a single integer (which
      applies to all types) or per object type (`:holding_register` or `:coil`).
      Types left out fall back to the schema's limits.
    * `:max_attempts` — maximum number of times each `write_func` callback will
      be attempted before giving up. Defaults to `1` (no retries). Only
      `{:error, _}` triggers a retry; exceptions are not retried.
    * `:context` — a map of arbitrary data that will be included in the
      `ModBoss.Encoding.Metadata` struct passed to encode functions (when using
      2-arity encoders) and in telemetry event metadata. Also passed to any
      `:if` callbacks declared in the schema. Defaults to `%{}`.
      Useful for conditionally encoding values based on runtime information
      like firmware version or hardware revision, and for identifying which
      device or connection a request belongs to in telemetry handlers.

  ## Errors

  Returns an error tuple when:

    * an encode function returns `{:error, reason}`. In this case, `reason` is
      wrapped in a `ModBoss.EncodeError`.
    * `write_func` returns `{:error, reason}` on its final attempt. In this case,
      `reason` is wrapped in a `ModBoss.WriteError`, along with details about the
      batch that failed. *Batches before the failed one may already have been written.*

  Problems with the call itself or with the schema raise instead:

    * `ArgumentError` for invalid opts or for unknown, duplicate, or unwritable mapping names.
    * `ModBoss.EncodeError` for an encode function that isn't defined or returns an invalid
      response.

  ## Example

      write_func = fn object_type, starting_address, value_or_values ->
        custom_write_logic(…)
        :ok
      end

      iex> ModBoss.write(MyDevice.Schema, [foo: 75, bar: "ABC"], write_func)
      :ok
  """
  @spec write(module(), values(), write_func(), keyword()) ::
          :ok | {:error, WriteError.t() | EncodeError.t()}
  def write(module, values, write_func, opts \\ [])
      when is_atom(module) and is_function(write_func) do
    names = get_keys(values)
    opts = evaluate_write_opts(module, opts)

    mappings = get_mappings!(:writable, module, names) |> put_values(values)
    do_writes(module, names, mappings, write_func, opts)
  end

  defp get_keys(params) when is_map(params), do: Map.keys(params)
  defp get_keys(params) when is_list(params), do: Keyword.keys(params)

  @default_write_opts %{max_attempts: 1, context: %{}}

  defp evaluate_write_opts(module, opts) do
    opts = Keyword.validate!(opts, [:max_batch, :max_attempts, :context])

    opts
    |> Enum.into(@default_write_opts)
    |> Map.put(:max_batch, normalize_max_batch(module, :write, opts[:max_batch]))
    |> validate!(:max_attempts)
    |> validate!(:context)
  end

  defp put_values(mappings, params) do
    for mapping <- mappings do
      %{mapping | value: params[mapping.name]}
    end
  end

  @spec get_mappings!(access(), module(), list()) :: [Mapping.t()]
  defp get_mappings!(access, module, mapping_names) when is_list(mapping_names) do
    schema = module.__modboss_schema__()

    {mappings, unknown_names} =
      mapping_names
      |> Enum.map(&Map.get(schema, &1, &1))
      |> Enum.split_with(&match?(%Mapping{}, &1))

    duplicate_names = for {name, count} <- Enum.frequencies(mapping_names), count > 1, do: name

    cond do
      Enum.any?(unknown_names) ->
        names = unknown_names |> Enum.map_join(", ", &inspect/1)
        raise ArgumentError, "Unknown mapping(s) #{names} for #{inspect(module)}."

      Enum.any?(duplicate_names) ->
        names = duplicate_names |> Enum.map_join(", ", &inspect/1)
        raise ArgumentError, "Duplicate mapping(s) #{names} for #{inspect(module)}."

      access == :readable and Enum.any?(unreadable(mappings)) ->
        names = unreadable(mappings) |> Enum.map_join(", ", fn %{name: name} -> inspect(name) end)
        raise ArgumentError, "ModBoss Mapping(s) #{names} in #{inspect(module)} are not readable."

      access == :writable and Enum.any?(unwritable(mappings)) ->
        names = unwritable(mappings) |> Enum.map_join(", ", fn %{name: name} -> inspect(name) end)
        raise ArgumentError, "ModBoss Mapping(s) #{names} in #{inspect(module)} are not writable."

      true ->
        Enum.map(mappings, &%{&1 | requested: true})
    end
  end

  defp unreadable(mappings), do: Enum.reject(mappings, &Mapping.readable?/1)
  defp unwritable(mappings), do: Enum.reject(mappings, &Mapping.writable?/1)

  if Code.ensure_loaded?(:telemetry) do
    defp do_writes(module, names, mappings, write_func, opts) do
      start_metadata = %{schema: module, requested_names: names, context: opts.context}

      :telemetry.span([:modboss, :write], start_metadata, fn ->
        {result, stats} = write_mappings(module, mappings, write_func, opts)

        stop_measurements = Map.take(stats, [:callback_invocations, :retries, :batches])

        stop_metadata =
          start_metadata
          |> Map.merge(stats.metadata)
          |> Map.put(:result, result)

        {result, stop_measurements, stop_metadata}
      end)
    end
  else
    defp do_writes(module, _names, mappings, write_func, opts) do
      {result, _} = write_mappings(module, mappings, write_func, opts)
      result
    end
  end

  defp write_mappings(module, mappings, write_func, opts) do
    {supported, unsupported} =
      mappings
      |> Enum.map(&Mapping.evaluate_support(&1, opts.context))
      |> Enum.split_with(& &1.supported)

    chunks = chunk_mappings(:write, module, supported, opts)
    initial_stats = %{callback_invocations: 0, retries: 0}

    {write_result, stats} =
      with {:ok, encoded} <- encode_chunked_mappings(module, chunks, opts.context) do
        write_chunks(encoded, module, write_func, initial_stats, opts)
      else
        {:error, error} -> {{:error, error}, initial_stats}
      end

    stats =
      Map.merge(stats, %{
        batches: length(chunks),
        metadata: %{
          unsupported_names: Enum.map(unsupported, & &1.name)
        }
      })

    {write_result, stats}
  end

  defp write_chunks(chunks, module, write_func, initial_stats, opts) do
    chunks
    |> Enum.reduce_while({:ok, initial_stats}, fn batched_mappings, {:ok, stats} ->
      [first | _rest] = batched_mappings
      values = Enum.flat_map(batched_mappings, &List.wrap(&1.encoded_value))
      address_count = length(values)

      value_or_values =
        case values do
          [single_value] -> single_value
          [_ | _] = multiple_values -> multiple_values
        end

      wrapped_write = wrap_write_callback(write_func, module, address_count, opts)
      {result, attempts} = wrapped_write.(first.type, first.starting_address, value_or_values)

      updated_stats = %{
        callback_invocations: stats.callback_invocations + attempts,
        retries: stats.retries + (attempts - 1)
      }

      case result do
        :ok ->
          {:cont, {:ok, updated_stats}}

        {:error, reason} ->
          error = %WriteError{
            schema: module,
            object_type: first.type,
            starting_address: first.starting_address,
            address_count: address_count,
            attempts: attempts,
            reason: reason
          }

          {:halt, {{:error, error}, updated_stats}}
      end
    end)
  end

  if Code.ensure_loaded?(:telemetry) do
    defp wrap_write_callback(write_func, module, address_count, opts) do
      max_attempts = opts.max_attempts

      fn type, starting_address, value_or_values ->
        metadata = %{
          schema: module,
          object_type: type,
          starting_address: starting_address,
          address_count: address_count,
          context: opts.context
        }

        retry(max_attempts, fn attempt ->
          start_metadata = Map.merge(metadata, %{attempt: attempt, max_attempts: max_attempts})

          :telemetry.span([:modboss, :write_callback], start_metadata, fn ->
            result = write_func.(type, starting_address, value_or_values)
            stop_measurements = %{}
            stop_metadata = Map.put(start_metadata, :result, result)
            {result, stop_measurements, stop_metadata}
          end)
        end)
      end
    end
  else
    defp wrap_write_callback(write_func, _, _, opts) do
      fn type, starting_address, value_or_values ->
        retry(opts.max_attempts, fn _attempt ->
          write_func.(type, starting_address, value_or_values)
        end)
      end
    end
  end

  defp retry(max_attempts, func) do
    Enum.reduce_while(1..max_attempts, nil, fn attempt, _prev ->
      case func.(attempt) do
        {:error, _} = error when attempt < max_attempts -> {:cont, error}
        result -> {:halt, {result, attempt}}
      end
    end)
  end

  defp validate!(%{max_attempts: a} = opts, :max_attempts) when is_integer(a) and a >= 1, do: opts
  defp validate!(%{context: c} = opts, :context) when is_map(c), do: opts

  defp validate!(opts, opt),
    do: raise(ArgumentError, "Invalid option #{inspect([{opt, opts[opt]}])}.")

  @spec chunk_mappings(mode(), module(), [Mapping.t()], map()) :: [[Mapping.t()]]
  defp chunk_mappings(mode, module, mappings, opts) do
    for %Mapping{supported: true} = mapping <- mappings,
        max_chunk = Map.fetch!(opts.max_batch, mapping.type),
        mapping.address_count > max_chunk do
      raise ArgumentError,
            "Modbus mapping #{inspect(mapping.name)} exceeds the max #{mode} batch size of #{max_chunk} objects."
    end

    initial_acc = {_mappings = [], _address_count = 0}

    after_fun = fn
      {[], 0} = acc -> {:cont, acc}
      {mappings, _address_count} -> {:cont, Enum.reverse(mappings), :ignored}
    end

    mappings
    |> Enum.group_by(& &1.type)
    |> Enum.flat_map(fn {type, mappings_for_type} ->
      mappings_for_type
      |> Enum.sort_by(& &1.starting_address)
      |> Enum.chunk_while(initial_acc, chunk_fun(mode, module, type, opts), after_fun)
    end)
  end

  defp chunk_fun(mode, module, type, opts) do
    max_chunk = Map.fetch!(opts.max_batch, type)
    max_gap = if mode == :read, do: Map.fetch!(opts.max_gap, type), else: 0

    fn
      %Mapping{supported: false}, {[], 0} = acc ->
        {:cont, acc}

      %Mapping{supported: false}, {mappings, _} ->
        {:cont, Enum.reverse(mappings), {[], 0}}

      mapping, {[], 0} ->
        {:cont, {[mapping], mapping.address_count}}

      mapping, {[prior | _] = mappings, count} ->
        gap_size = Mapping.gap_size(prior, mapping)
        total = count + gap_size + mapping.address_count

        cond do
          total <= max_chunk and Mapping.is_adjacent(prior, mapping) ->
            {:cont, {[mapping | mappings], total}}

          total <= max_chunk and gap_size <= max_gap ->
            case bridgeable_gap_mappings(module, prior, mapping, opts.context) do
              [] -> {:cont, Enum.reverse(mappings), {[mapping], mapping.address_count}}
              gap_mappings -> {:cont, {[mapping | Enum.reverse(gap_mappings, mappings)], total}}
            end

          true ->
            {:cont, Enum.reverse(mappings), {[mapping], mapping.address_count}}
        end
    end
  end

  @default_max_gap 0

  defp normalize_max_gap(nil), do: new_max_gaps(@default_max_gap)
  defp normalize_max_gap(size) when is_integer(size) and size >= 0, do: new_max_gaps(size)
  defp normalize_max_gap(sizes) when is_map(sizes), do: normalize_max_gap(Map.to_list(sizes))

  defp normalize_max_gap(sizes) when is_list(sizes) do
    if not Keyword.keyword?(sizes) do
      raise ArgumentError, "Invalid max_gap value: #{inspect(sizes)}"
    end

    with {:error, invalid} <- Keyword.validate(sizes, @object_types) do
      raise ArgumentError,
            "Invalid max_gap types #{inspect(invalid)}. Expected each of #{inspect(@object_types)} at most once."
    end

    Enum.into(sizes, new_max_gaps(@default_max_gap), fn
      {type, size} when is_integer(size) and size >= 0 ->
        {type, size}

      {type, value} ->
        raise ArgumentError, "Invalid max_gap size #{inspect(value)} for #{inspect(type)}"
    end)
  end

  defp normalize_max_gap(value),
    do: raise(ArgumentError, "Invalid max_gap value: #{inspect(value)}")

  defp new_max_gaps(size) do
    %{
      holding_register: size,
      input_register: size,
      coil: size,
      discrete_input: size
    }
  end

  defp normalize_max_batch(module, mode, nil), do: module.__max_batch__(mode)

  defp normalize_max_batch(module, mode, size) when is_integer(size) do
    sizes = Map.new(module.__max_batch__(mode), fn {type, _size} -> {type, size} end)
    normalize_max_batch(module, mode, sizes)
  end

  defp normalize_max_batch(module, mode, sizes) do
    case Schema.validate_max_batch(sizes, mode) do
      {:ok, sizes} -> Map.merge(module.__max_batch__(mode), sizes)
      {:error, reason} -> raise ArgumentError, "Invalid max_batch for #{mode}: #{reason}."
    end
  end

  defp encode_chunked_mappings(schema, chunked_mappings, context) do
    Enum.reduce_while(chunked_mappings, {:ok, []}, fn chunk, {:ok, acc} ->
      case encode_mappings(schema, chunk, context) do
        {:ok, chunk} -> {:cont, {:ok, [chunk | acc]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, chunks} -> {:ok, Enum.reverse(chunks)}
      error -> error
    end
  end

  defp encode_mappings(schema, mappings, context) do
    Enum.reduce_while(mappings, {:ok, []}, fn mapping, {:ok, acc} ->
      case encode_value(schema, mapping, context) do
        {:ok, encoded_value} ->
          updated_mapping = %{mapping | encoded_value: encoded_value}
          {:cont, {:ok, [updated_mapping | acc]}}

        {:error, %EncodeError{}} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, mappings} -> {:ok, Enum.reverse(mappings)}
      error -> error
    end
  end

  defp encode_value(schema, %Mapping{} = mapping, context) do
    with {module, function, args} <- get_mfa(:encode, mapping, context),
         {:ok, encoded} <- do_apply(module, function, args),
         :ok <- verify_value_count(mapping, encoded) do
      {:ok, encoded}
    else
      {:error, reason} -> {:error, encode_error(schema, mapping, reason)}
      {:invalid_return, msg} -> raise encode_error(schema, mapping, msg)
      {:undefined_function, msg} -> raise encode_error(schema, mapping, msg)
      {:duplicate_function, msg} -> raise encode_error(schema, mapping, msg)
      {:value_count_mismatch, msg} -> raise encode_error(schema, mapping, msg)
    end
  end

  defp get_mfa(direction, %Mapping{as: {module, as}} = mapping, context) do
    {function, value} =
      case direction do
        :encode -> {String.to_atom("encode_#{as}"), mapping.value}
        :decode -> {String.to_atom("decode_#{as}"), mapping.encoded_value}
      end

    has_arity_1 = exists?(module, function, 1)
    has_arity_2 = exists?(module, function, 2)

    cond do
      has_arity_1 and has_arity_2 ->
        {:duplicate_function,
         "Please define #{inspect(module)}.#{function}/1 or #{function}/2, but not both."}

      has_arity_2 ->
        metadata = ModBoss.Encoding.Metadata.from_mapping(mapping, context)
        {module, function, [value, metadata]}

      has_arity_1 ->
        {module, function, [value]}

      true ->
        {:undefined_function,
         "Expected #{inspect(module)} to define #{function}/1 or #{function}/2."}
    end
  end

  defp do_apply(module, function, args) do
    case apply(module, function, args) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, reason}
      other -> {:invalid_return, "Expected {:ok, term} or {:error, term}, got #{inspect(other)}."}
    end
  end

  defp encode_error(schema, %Mapping{} = mapping, reason) do
    %EncodeError{
      schema: schema,
      name: mapping.name,
      value: mapping.value,
      reason: reason
    }
  end

  @spec maybe_decode(module(), [Mapping.t()], map()) ::
          {:ok, [Mapping.t()]} | {:error, DecodeError.t()}
  defp maybe_decode(_schema, mappings, %{decode: false}), do: {:ok, mappings}

  defp maybe_decode(schema, mappings, %{decode: true} = opts) do
    Enum.reduce_while(mappings, {:ok, []}, fn
      %{requested: true, supported: true} = mapping, {:ok, acc} ->
        case decode_value(schema, mapping, opts.context) do
          {:ok, decoded_value} ->
            updated_mapping = %{mapping | value: decoded_value}
            {:cont, {:ok, [updated_mapping | acc]}}

          {:error, %DecodeError{}} = error ->
            {:halt, error}
        end

      mapping, {:ok, acc} ->
        {:cont, {:ok, [mapping | acc]}}
    end)
  end

  defp decode_value(schema, %Mapping{} = mapping, context) do
    with {module, function, args} <- get_mfa(:decode, mapping, context),
         {:ok, decoded} <- do_apply(module, function, args) do
      {:ok, decoded}
    else
      {:error, reason} -> {:error, decode_error(schema, mapping, reason)}
      {:invalid_return, msg} -> raise decode_error(schema, mapping, msg)
      {:undefined_function, msg} -> raise decode_error(schema, mapping, msg)
      {:duplicate_function, msg} -> raise decode_error(schema, mapping, msg)
    end
  end

  defp decode_error(schema, %Mapping{} = mapping, reason) do
    %DecodeError{
      schema: schema,
      name: mapping.name,
      value: mapping.encoded_value,
      reason: reason
    }
  end

  defp verify_value_count(mapping, encoded) do
    expected_count = mapping.address_count

    case List.wrap(encoded) |> length() do
      ^expected_count ->
        :ok

      _ ->
        {:value_count_mismatch,
         "Encoded value #{inspect(encoded)} does not match the number of mapped addresses."}
    end
  end

  defp exists?(module, function, arity) do
    module
    |> ensure_module_loaded!()
    |> function_exported?(function, arity)
  end

  defp ensure_module_loaded!(module) do
    case Code.ensure_loaded(module) do
      {:module, ^module} -> module
      {:error, reason} -> raise("Unable to load #{inspect(module)}: #{inspect(reason)}.")
    end
  end
end
