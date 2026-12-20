# Changelog

This project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

### Added

- Schema
  - Add the `:if` schema option, allowing mappings to be conditionally supported at runtime
    based on context. Unsupported mappings are short-circuited; they are neither read nor written
    during `ModBoss.read/4` or `ModBoss.write/4`, and they are dropped from `ModBoss.encode/3`.
- Reading and writing
  - Add a `:max_batch` option to `ModBoss.read/4` and `ModBoss.write/4`, which overrides
    the schema's `:max_batch_reads`/`:max_batch_writes` at runtime. Accepts a single
    integer (that applies to all types) or per-type values. Types left out fall back to the
    schema's limits. Values may exceed the schema's limits but not the Modbus protocol limits.
- Introspection
  - Add `ModBoss.mappings/2` for listing the mappings declared in a schema. Returns
    `ModBoss.Mapping` structs (name, type, address range, and whether the mapping is supported
    for the given `:context`), sorted by object type and address.
  - Add `ModBoss.decode/3`, the inverse of `ModBoss.encode/3`. Decodes a map of
    `{type, address}` objects into values keyed by mapping name without actually reading them.
    Works for write-only mappings that define a decode function.
- Telemetry
  - Add `unsupported_names` metadata to `[:modboss, :read, :stop]` /
    `[:modboss, :write, :stop]` events. It contains names of mappings excluded because
    their `:if` condition didn't evaluate to `true` for the provided context.
  - Add `gap_ranges` metadata to `[:modboss, :read, :stop]` events. This is a list of
    `{type, starting_address, address_count}` tuples describing every gap bridged during the read
    in order to reduce the overall number of batches required.
  - Add a `retries` measurement to `[:modboss, :read, :stop]`/`[:modboss, :write, :stop]`
    events indicating the number of `read_func`/`write_func` invocations that were not the
    first attempt for their batch (because the first attempt failed).

### Changed

- Schema
  - `:max_batch_reads`/`:max_batch_writes` schema options now use singular
    object type keys (e.g. `max_batch_reads: [holding_register: 100]`)
    instead of plural ones (e.g. `max_batch_reads: [holding_registers: 100]`).
  - Invalid schema options, including invalid `:max_batch_reads`/`:max_batch_writes` keys or
    values, now fail at compile time instead of being silently ignored.
- Errors
  - When an encode/decode function returns `{:error, reason}`, `ModBoss.read/4` now returns
    `{:error, %ModBoss.DecodeError{}}`, and `ModBoss.write/4` and `ModBoss.encode/3`
    return `{:error, %ModBoss.EncodeError{}}` instead of an error message string.
    Use `Exception.message/1` for the previous message text.
  - When `read_func`/`write_func` returns `{:error, reason}` on its final attempt,
    `ModBoss.read/4` now returns `{:error, %ModBoss.ReadError{}}` and `ModBoss.write/4` returns
    `{:error, %ModBoss.WriteError{}}` instead of the callback's error tuple as-is. The structs
    carry the original `reason` along with the failed batch's object type, starting address,
    address count, and number of attempts. Per-callback telemetry events still report the
    callback's raw result.
  - Encode/decode functions may now return `{:error, reason}` with any `reason`, not just a string.
  - Unknown mapping names and mappings that aren't readable (for `ModBoss.read/4`) or
    writable (for `ModBoss.write/4`) now raise instead of returning an error tuple.
  - Schema bugs in encode/decode functions now raise `ModBoss.EncodeError` or `ModBoss.DecodeError`
    instead of returning an error tuple.
- Introspection
  - `ModBoss.Mapping` is now the public struct returned by `ModBoss.mappings/2`, with only
    `:name`, `:type`, `:addresses`, and `:supported` fields. The struct ModBoss uses internally
    was moved to `ModBoss.Schema.Mapping` and is no longer public.
- Telemetry
  - Rename the `names` metadata to `requested_names` on
    `[:modboss, :read]`/`[:modboss, :write]` events.
  - Rename the `total_attempts` measurement to `callback_invocations`
    on `[:modboss, :read]`/`[:modboss, :write]` events.
  - `batches` now counts the total number of batches the
    operation's addresses were divided into (i.e. the planned batches)
    rather than how many were actually attempted before a partial failure.

### Removed

- Telemetry
  - Drop `names` telemetry on `:read_callback`/`:write_callback` events. These callbacks are
    less focused on mappings and more about addresses.
  - Drop the `objects_requested` and `addresses_read` measurements from
    `[:modboss, :read]`/`[:modboss, :write]` events (per-callback events still report
    `object_type`, `starting_address`, and `address_count` for each batch actually attempted).
  - Drop the `gap_addresses_read`/`largest_gap` measurements from
    `[:modboss, :read, :stop]`/`[:modboss, :read_callback, :stop]` events in favor of the new
    `gap_ranges` metadata on `[:modboss, :read, :stop]`.

### Fixed

- Reading and writing
  - Allow Modbus address reuse across object types. This was previously unblocked at the Schema
    level, but retrieved values weren't properly labeled according to their type, so values for a
    particular address from one object type were incorrectly associated with that address for
    a different object type.
- Telemetry
  - `ModBoss.write/4` now emits `:start` (and `:exception`, or `:start` +
    `:stop` with an error result) telemetry for failure paths that previously
    emitted no telemetry at all—an invalid `:if` callback return value, or an
    encoding failure during write. Planning and encoding now happen inside the
    telemetry span rather than before it.

See `ModBoss.Telemetry` for the full, current event/measurement/metadata contract.

## v0.2.0

### Added

- Add BEAM telemetry support via optional `:telemetry` dependency.
- Enable improved read batching via `:max_gap` option at runtime.
- Add compile time `gap_safe: false` option to flag mappings as ineligible for gap reads.
- Add `:max_attempts` option to automatically retry failed read/write callbacks.
- Support optional 2-arity encode/decode functions which receive
  `%ModBoss.Encoding.Metadata{}` struct as the second argument.
- Add `:context` option to `ModBoss.read/4`, `ModBoss.encode/3`, and `ModBoss.write/4`
  for passing arbitrary contextual info to encode/decode functions and telemetry metadata.
- Add `debug: true` option to `ModBoss.read/4` which returns detailed mapping info
  alongside values.

### Changed

- Rename `modbus_schema` macro to `schema`.
- Swap the order of the 2nd and 3rd arguments to `ModBoss.read/4` and `ModBoss.write/4` to
  better align with Elixir conventions and improve readability of pipelines.

### Fixed

- Return an error tuple when a decode function returns an error (previously would crash
  with a match error).
- Skip decoding of Mapping when `decode: false` is passed to `ModBoss.read/4`. Previously, this
  opt caused us to return the encoded version, but we would still decode under the hood.
  This meant if there was a bug in the decoding logic, `ModBoss.read/4` would fail even if
  `decode: false` had been passed. This fix improves debuggability.

## v0.1.1

### Added

- Add `ModBoss.encode/2` for encoding mappings to objects without actually writing via Modbus.

### Changed

- Don't allow `:all` as an object name in a schema; reserve it as a special keyword for requesting
  all readable registers.

### Removed

- Remove undocumented `ModBoss.read_all/2`. In practice, it seems simpler to use a reserved `:all`
  keyword to read all objects configured as readable.

### Fixed

- Allow address reuse across object types per the Modbus spec.

## v0.1.0

### Initial Release
