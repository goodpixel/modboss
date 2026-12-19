defmodule ModBoss.TelemetryTest do
  use ExUnit.Case, async: true
  import ModBoss.CallbackHelpers
  @moduletag :capture_log
  @moduletag :telemetry

  defmodule TestSchema do
    use ModBoss.Schema

    schema do
      holding_register 1, :foo
      holding_register 2, :bar, mode: :r
      holding_register 3, :baz, mode: :w
      holding_register 4, :blah, mode: :rw
      holding_register 10..12, :qux, mode: :rw

      coil 100, :grault, mode: :rw
    end
  end

  # A schema where all addresses are readable, enabling gap bridging
  defmodule GapSchema do
    use ModBoss.Schema

    schema do
      holding_register 1, :alpha, mode: :rw
      holding_register 2, :bravo, mode: :rw
      holding_register 3, :charlie, mode: :rw
      holding_register 4, :delta, mode: :rw
      holding_register 5, :echo, mode: :rw

      holding_register 10, :foxtrot, mode: :rw
      holding_register 11, :golf, mode: :rw
      holding_register 12, :hotel, mode: :rw
    end
  end

  describe "read/4 telemetry" do
    setup do
      attach_many([
        [:modboss, :read, :start],
        [:modboss, :read, :stop],
        [:modboss, :read, :exception],
        [:modboss, :read_callback, :start],
        [:modboss, :read_callback, :stop],
        [:modboss, :read_callback, :exception]
      ])

      device = start_supervised!({Agent, fn -> %{reads: 0, writes: 0, objects: %{}} end})
      %{device: device}
    end

    test "emits :read start and stop spans for a successful read", %{device: device} do
      set_objects(device, %{{:holding_register, 1} => 42})

      {:ok, 42} = ModBoss.read(TestSchema, :foo, read_func(device))

      # Per-operation start
      assert_receive {:telemetry, [:modboss, :read, :start], start_measurements, start_metadata}
      assert is_integer(start_measurements.system_time)
      assert start_metadata.schema == TestSchema
      assert start_metadata.requested_names == [:foo]
      refute Map.has_key?(start_metadata, :unsupported_names)
      refute Map.has_key?(start_metadata, :gap_ranges)
      refute Map.has_key?(start_metadata, :result)

      # Per-operation stop
      assert_receive {:telemetry, [:modboss, :read, :stop], stop_measurements, stop_metadata}
      assert is_integer(stop_measurements.duration)
      assert stop_measurements.duration >= 0
      assert stop_measurements.batches == 1
      assert stop_measurements.callback_invocations == 1
      assert stop_measurements.retries == 0
      assert stop_metadata.schema == TestSchema
      assert stop_metadata.requested_names == [:foo]
      assert stop_metadata.unsupported_names == []
      assert stop_metadata.gap_ranges == []
      assert stop_metadata.result == {:ok, 42}
    end

    test "emits :read_callback start and stop spans for each read callback", %{device: device} do
      set_objects(device, %{{:holding_register, 1} => 42})

      {:ok, 42} = ModBoss.read(TestSchema, :foo, read_func(device))

      # Per-request start
      assert_receive {:telemetry, [:modboss, :read_callback, :start], start_measurements,
                      start_metadata}

      assert is_integer(start_measurements.system_time)
      assert start_metadata.schema == TestSchema
      assert start_metadata.object_type == :holding_register
      assert start_metadata.starting_address == 1
      assert start_metadata.address_count == 1
      assert start_metadata.attempt == 1
      assert start_metadata.max_attempts == 1

      # Per-request stop
      assert_receive {:telemetry, [:modboss, :read_callback, :stop], stop_measurements,
                      stop_metadata}

      assert is_integer(stop_measurements.duration)
      assert stop_measurements.duration >= 0
      assert stop_metadata.schema == TestSchema
      assert stop_metadata.object_type == :holding_register
      assert stop_metadata.starting_address == 1
      assert stop_metadata.address_count == 1
      assert stop_metadata.attempt == 1
      assert stop_metadata.max_attempts == 1
      assert stop_metadata.result == {:ok, 42}
    end

    test "emits aggregated data for the :read event", %{device: device} do
      # holding_register 1 and coil 100 are different types, so they'll be separate requests
      set_objects(device, %{
        {:holding_register, 1} => 10,
        {:holding_register, 2} => 20,
        {:coil, 100} => 1
      })

      {:ok, %{foo: 10, bar: 20, grault: 1}} =
        ModBoss.read(TestSchema, [:foo, :bar, :grault], read_func(device))

      # Callback requests
      assert_receive {:telemetry, [:modboss, :read_callback, :stop], _m1, meta1}
      assert meta1.attempt == 1
      assert_receive {:telemetry, [:modboss, :read_callback, :stop], _m2, meta2}
      assert meta2.attempt == 1

      # Batched reads
      assert_receive {:telemetry, [:modboss, :read, :stop], read_measurements, _stop_metadata}
      assert read_measurements.batches == 2
      assert read_measurements.callback_invocations == 2

      types = Enum.sort([meta1.object_type, meta2.object_type])
      assert types == [:coil, :holding_register]

      # Each callback only includes address count for its batch
      hr_meta = Enum.find([meta1, meta2], &(&1.object_type == :holding_register))
      coil_meta = Enum.find([meta1, meta2], &(&1.object_type == :coil))
      assert hr_meta.address_count == 2
      assert coil_meta.address_count == 1
    end

    test "emits correct counts for multi-address mappings", %{device: device} do
      set_objects(device, %{
        {:holding_register, 10} => 1,
        {:holding_register, 11} => 2,
        {:holding_register, 12} => 3
      })

      {:ok, [1, 2, 3]} = ModBoss.read(TestSchema, :qux, read_func(device))

      assert_receive {:telemetry, [:modboss, :read, :stop], read_measurements, _stop_metadata}
      assert read_measurements.batches == 1
      assert read_measurements.callback_invocations == 1

      assert_receive {:telemetry, [:modboss, :read_callback, :stop], _req_measurements, req_meta}
      assert req_meta.address_count == 3
      assert req_meta.attempt == 1
    end

    test "reports gap ranges when max_gap bridges addresses", %{device: device} do
      # GapSchema: alpha(1), bravo(2), charlie(3), delta(4), echo(5)
      # Request alpha(1) and echo(5) with max_gap: 10
      # Gap addresses: 2, 3, 4 (bravo, charlie, delta — all readable)
      # Should bridge into one request reading addresses 1-5
      set_objects(device, %{
        {:holding_register, 1} => 10,
        {:holding_register, 2} => 20,
        {:holding_register, 3} => 30,
        {:holding_register, 4} => 40,
        {:holding_register, 5} => 50
      })

      {:ok, %{alpha: 10, echo: 50}} =
        ModBoss.read(GapSchema, [:alpha, :echo], read_func(device), max_gap: 10)

      # Per-operation: 1 batch, 1 callback invocation, one gap of 3 bridged addresses
      assert_receive {:telemetry, [:modboss, :read, :stop], stop_measurements, stop_metadata}
      assert stop_measurements.batches == 1
      assert stop_measurements.callback_invocations == 1
      assert stop_metadata.gap_ranges == [{:holding_register, 2, 3}]

      # Per-request: single request spanning addresses 1-5
      assert_receive {:telemetry, [:modboss, :read_callback, :stop], _req_measurements, req_meta}
      assert req_meta.attempt == 1
      assert req_meta.starting_address == 1
      assert req_meta.address_count == 5
    end

    test "reports multiple gaps correctly", %{device: device} do
      # GapSchema: alpha(1), charlie(3), echo(5) with gaps at 2 and 4
      # All addresses are readable so gaps can be bridged
      set_objects(device, %{
        {:holding_register, 1} => 10,
        {:holding_register, 2} => 20,
        {:holding_register, 3} => 30,
        {:holding_register, 4} => 40,
        {:holding_register, 5} => 50
      })

      {:ok, %{alpha: 10, charlie: 30, echo: 50}} =
        ModBoss.read(GapSchema, [:alpha, :charlie, :echo], read_func(device), max_gap: 10)

      assert_receive {:telemetry, [:modboss, :read, :stop], measurements, stop_metadata}
      # Two separate gaps of size 1 each (addr 2 and addr 4)
      assert measurements.batches == 1
      assert measurements.callback_invocations == 1
      assert stop_metadata.gap_ranges == [{:holding_register, 2, 1}, {:holding_register, 4, 1}]

      assert_receive {:telemetry, [:modboss, :read_callback, :stop], _req_measurements, req_meta}
      assert req_meta.attempt == 1
    end

    test "doesn't bridge gaps that don't fit in a batch", %{device: device} do
      # alpha(1) + gap(2-4) + echo(5) is 5 addresses
      # The gap would be allowed by max_gap: 10, but we can't bridge the gap
      # while honoring max_batch: 4, so we shouldn't try.
      set_objects(device, %{
        {:holding_register, 1} => 10,
        {:holding_register, 5} => 50
      })

      {:ok, %{alpha: 10, echo: 50}} =
        ModBoss.read(GapSchema, [:alpha, :echo], read_func(device), max_gap: 10, max_batch: 4)

      assert_receive {:telemetry, [:modboss, :read, :stop], _measurements, stop_metadata}
      assert stop_metadata.gap_ranges == []
    end

    test "doesn't report a gap larger than max_gap" do
      {:ok, _} = ModBoss.read(GapSchema, [:alpha, :echo], zero_read_func(), max_gap: 2)

      assert received_read_requests() == [{:holding_register, 1, 1}, {:holding_register, 5, 1}]
      assert_receive {:telemetry, [:modboss, :read, :stop], _measurements, stop_metadata}
      assert stop_metadata.gap_ranges == []
    end

    test "only reports gaps that fit in the batch along with the mappings before them" do
      # alpha(1) + gap(2) + charlie(3) fills a batch of 3, so the gap at 4 can't be bridged
      {:ok, _} =
        ModBoss.read(GapSchema, [:alpha, :charlie, :echo], zero_read_func(),
          max_gap: 10,
          max_batch: 3
        )

      assert received_read_requests() == [{:holding_register, 1, 3}, {:holding_register, 5, 1}]
      assert_receive {:telemetry, [:modboss, :read, :stop], _measurements, stop_metadata}
      assert stop_metadata.gap_ranges == [{:holding_register, 2, 1}]
    end

    test "doesn't report a gap containing an unsupported mapping" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2, :unsupported, if: fn _ctx -> false end
          holding_register 3, :bar
        end
      end
      """)

      {:ok, _} = ModBoss.read(schema, [:foo, :bar], zero_read_func(), max_gap: 10)

      assert received_read_requests() == [{:holding_register, 1, 1}, {:holding_register, 3, 1}]
      assert_receive {:telemetry, [:modboss, :read, :stop], _measurements, stop_metadata}
      assert stop_metadata.gap_ranges == []
    end

    test "doesn't report a gap containing a requested unsupported mapping" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2, :unsupported, if: fn _ctx -> false end
          holding_register 3, :bar
        end
      end
      """)

      {:ok, _} = ModBoss.read(schema, [:foo, :unsupported, :bar], zero_read_func(), max_gap: 10)

      assert received_read_requests() == [{:holding_register, 1, 1}, {:holding_register, 3, 1}]
      assert_receive {:telemetry, [:modboss, :read, :stop], _measurements, stop_metadata}
      assert stop_metadata.gap_ranges == []
    end

    test "doesn't report a gap containing a `gap_safe: false` mapping" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2, :unsafe, gap_safe: false
          holding_register 3, :bar
        end
      end
      """)

      {:ok, _} = ModBoss.read(schema, [:foo, :bar], zero_read_func(), max_gap: 10)

      assert received_read_requests() == [{:holding_register, 1, 1}, {:holding_register, 3, 1}]
      assert_receive {:telemetry, [:modboss, :read, :stop], _measurements, stop_metadata}
      assert stop_metadata.gap_ranges == []
    end

    test "doesn't report a gap containing a write-only mapping" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2, :write_only, mode: :w
          holding_register 3, :bar
        end
      end
      """)

      {:ok, _} = ModBoss.read(schema, [:foo, :bar], zero_read_func(), max_gap: 10)

      assert received_read_requests() == [{:holding_register, 1, 1}, {:holding_register, 3, 1}]
      assert_receive {:telemetry, [:modboss, :read, :stop], _measurements, stop_metadata}
      assert stop_metadata.gap_ranges == []
    end

    test "doesn't report a gap containing an unmapped address" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2, :filler
          holding_register 4, :bar
        end
      end
      """)

      {:ok, _} = ModBoss.read(schema, [:foo, :bar], zero_read_func(), max_gap: 10)

      assert received_read_requests() == [{:holding_register, 1, 1}, {:holding_register, 4, 1}]
      assert_receive {:telemetry, [:modboss, :read, :stop], _measurements, stop_metadata}
      assert stop_metadata.gap_ranges == []
    end

    test "doesn't merge gap ranges across object types" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          coil 0, :coil_0
          coil 1, :coil_1
          coil 2, :coil_2
          coil 3, :coil_3

          holding_register 0, :hr_0
          holding_register 1, :hr_1
          holding_register 2, :hr_2
          holding_register 3, :hr_3
        end
      end
      """)

      {:ok, _} =
        ModBoss.read(schema, [:coil_0, :coil_2, :hr_1, :hr_3], zero_read_func(), max_gap: 1)

      assert_receive {:telemetry, [:modboss, :read, :stop], _measurements, stop_metadata}
      assert Enum.sort(stop_metadata.gap_ranges) == [{:coil, 1, 1}, {:holding_register, 2, 1}]

      {:ok, _} =
        ModBoss.read(schema, [:hr_0, :hr_2, :coil_1, :coil_3], zero_read_func(), max_gap: 1)

      assert_receive {:telemetry, [:modboss, :read, :stop], _measurements, stop_metadata}
      assert Enum.sort(stop_metadata.gap_ranges) == [{:coil, 2, 1}, {:holding_register, 1, 1}]
    end

    test "reports zero gap ranges without max_gap", %{device: device} do
      set_objects(device, %{
        {:holding_register, 1} => 10,
        {:holding_register, 2} => 20
      })

      {:ok, %{foo: 10, bar: 20}} = ModBoss.read(TestSchema, [:foo, :bar], read_func(device))

      assert_receive {:telemetry, [:modboss, :read, :stop], measurements, stop_metadata}
      assert measurements.callback_invocations == 1
      assert stop_metadata.gap_ranges == []
    end

    test "includes names as a list even for singular reads", %{device: device} do
      set_objects(device, %{{:holding_register, 1} => 42})
      {:ok, 42} = ModBoss.read(TestSchema, :foo, read_func(device))

      assert_receive {:telemetry, [:modboss, :read, :start], _, %{requested_names: [:foo]}}
    end

    test "includes all requested names for plural reads", %{device: device} do
      set_objects(device, %{
        {:holding_register, 1} => 10,
        {:holding_register, 2} => 20
      })

      {:ok, %{foo: 10, bar: 20}} = ModBoss.read(TestSchema, [:foo, :bar], read_func(device))

      assert_receive {:telemetry, [:modboss, :read, :start], _, %{requested_names: names}}
      assert Enum.sort(names) == [:bar, :foo]
    end

    test "emits stop with error result when read_func returns an error", %{device: _device} do
      failing_read_func = fn _type, _addr, _count -> {:error, "connection refused"} end

      assert {:error, %ModBoss.ReadError{reason: "connection refused"} = error} =
               ModBoss.read(TestSchema, :foo, failing_read_func)

      assert_receive {:telemetry, [:modboss, :read, :start], _, _}

      assert_receive {:telemetry, [:modboss, :read, :stop], stop_measurements, read_metadata}
      assert read_metadata.schema == TestSchema
      assert read_metadata.requested_names == [:foo]
      assert read_metadata.result == {:error, error}

      # The plan (1 batch) is still fully known even though the callback failed
      assert stop_measurements.batches == 1
      assert stop_measurements.callback_invocations == 1
      assert stop_measurements.retries == 0

      assert_receive {:telemetry, [:modboss, :read_callback, :start], _, _}
      assert_receive {:telemetry, [:modboss, :read_callback, :stop], _, req_metadata}
      assert req_metadata.attempt == 1
      assert req_metadata.result == {:error, "connection refused"}
    end

    test "reports the full planned batch count on partial read failure", %{device: device} do
      # 4 batches planned:
      # We'll succeed on the 1st and fail on the 2nd — the 3rd and 4th are never attempted.
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :alpha
          holding_register 2..3, :filler_a
          holding_register 4, :bravo

          holding_register 6, :charlie
          holding_register 7..9, :filler_b
          holding_register 10, :delta

          holding_register 12, :echo
          holding_register 13..19, :foxtrot
          holding_register 20, :golf
        end
      end
      """)

      set_objects(device, Enum.into(1..11, %{}, &{{:holding_register, &1}, &1}))

      failing_on_second = fn type, starting_address, count ->
        reads = Agent.get(device, & &1.reads)

        if reads > 0 do
          {:error, "timeout"}
        else
          read_func(device).(type, starting_address, count)
        end
      end

      assert {:error, error} =
               ModBoss.read(
                 schema,
                 [:alpha, :bravo, :charlie, :delta, :echo, :golf],
                 failing_on_second,
                 max_gap: 5
               )

      assert %ModBoss.ReadError{
               object_type: :holding_register,
               starting_address: 6,
               address_count: 5,
               reason: "timeout"
             } = error

      assert_receive {:telemetry, [:modboss, :read, :stop], measurements, metadata}
      assert metadata.result == {:error, error}
      assert metadata.gap_ranges == [{:holding_register, 2, 2}, {:holding_register, 7, 3}]

      # 4 batches were planned...
      assert measurements.batches == 4

      # ...but only 2 were actually attempted (1 succeeded + 1 failed) before the error
      assert measurements.callback_invocations == 2
      assert measurements.retries == 0
    end

    test "retries emit per-attempt callback spans and roll up into callback_invocations/retries",
         %{device: device} do
      # 2 batches (holding_register + coil), each fails once before succeeding
      set_objects(device, %{
        {:holding_register, 1} => 10,
        {:coil, 100} => 1
      })

      flaky_read = flakify(read_func(device), fn -> {:error, "flaky"} end, flakes: 1)

      # Each callback will be attempted twice for a total of 4 attempts in the end…
      {:ok, %{foo: 10, grault: 1}} =
        ModBoss.read(TestSchema, [:foo, :grault], flaky_read, max_attempts: 2)

      # Batch 1: attempt 1 fails, attempt 2 succeeds
      assert_receive {:telemetry, [:modboss, :read_callback, :stop], _, cb1_attempt1}
      assert cb1_attempt1.attempt == 1
      assert cb1_attempt1.max_attempts == 2
      assert cb1_attempt1.result == {:error, "flaky"}

      assert_receive {:telemetry, [:modboss, :read_callback, :stop], _, cb1_attempt2}
      assert cb1_attempt2.attempt == 2
      assert cb1_attempt2.max_attempts == 2
      assert {:ok, _} = cb1_attempt2.result

      # Batch 2: same pattern
      assert_receive {:telemetry, [:modboss, :read_callback, :stop], _, cb2_attempt1}
      assert cb2_attempt1.attempt == 1
      assert cb2_attempt1.max_attempts == 2
      assert {:error, "flaky"} = cb2_attempt1.result

      assert_receive {:telemetry, [:modboss, :read_callback, :stop], _, cb2_attempt2}
      assert cb2_attempt2.attempt == 2
      assert cb2_attempt2.max_attempts == 2
      assert {:ok, _} = cb2_attempt2.result

      # Outer span: 2 batches planned, 4 total invocations, 2 of which were retries
      assert_receive {:telemetry, [:modboss, :read, :stop], measurements, _}
      assert measurements.batches == 2
      assert measurements.callback_invocations == 4
      assert measurements.retries == 2
    end

    test "emits exception event when read_func raises", %{device: _device} do
      boom_func = fn _type, _addr, _count ->
        raise "boom!"
      end

      assert_raise RuntimeError, "boom!", fn ->
        ModBoss.read(TestSchema, :foo, boom_func)
      end

      assert_receive {:telemetry, [:modboss, :read_callback, :start], _, _}
      assert_receive {:telemetry, [:modboss, :read_callback, :exception], measurements, metadata}
      assert is_integer(measurements.duration)
      assert metadata.kind == :error
      assert metadata.attempt == 1
      assert %RuntimeError{message: "boom!"} = metadata.reason
      assert is_list(metadata.stacktrace)

      assert_receive {:telemetry, [:modboss, :read, :start], _, _}
      assert_receive {:telemetry, [:modboss, :read, :exception], measurements, metadata}
      assert is_integer(measurements.duration)
      assert metadata.kind == :error
      assert %RuntimeError{message: "boom!"} = metadata.reason
    end

    test "does not emit events for validation errors (e.g. unknown names)", %{device: device} do
      assert_raise ArgumentError, fn ->
        ModBoss.read(TestSchema, :nonexistent, read_func(device))
      end

      refute_receive {:telemetry, [:modboss, :read, :start], _, _}
      refute_receive {:telemetry, [:modboss, :read_callback, :start], _, _}
    end

    test "includes context in all event metadata when context is provided", %{device: device} do
      set_objects(device, %{{:holding_register, 1} => 42})

      {:ok, 42} =
        ModBoss.read(TestSchema, :foo, read_func(device), context: %{firmware: "2.0"})

      assert_receive {:telemetry, [:modboss, :read, :start], _, start_metadata}
      assert start_metadata.context == %{firmware: "2.0"}

      assert_receive {:telemetry, [:modboss, :read, :stop], _, stop_metadata}
      assert stop_metadata.context == %{firmware: "2.0"}

      assert_receive {:telemetry, [:modboss, :read_callback, :start], _, cb_start_metadata}
      assert cb_start_metadata.context == %{firmware: "2.0"}

      assert_receive {:telemetry, [:modboss, :read_callback, :stop], _, cb_stop_metadata}
      assert cb_stop_metadata.context == %{firmware: "2.0"}
    end

    test "includes context in exception metadata" do
      boom_func = fn _type, _addr, _count -> raise "boom!" end

      assert_raise RuntimeError, "boom!", fn ->
        ModBoss.read(TestSchema, :foo, boom_func, context: %{firmware: "2.0"})
      end

      assert_receive {:telemetry, [:modboss, :read, :exception], _, meta}
      assert meta.context == %{firmware: "2.0"}

      assert_receive {:telemetry, [:modboss, :read_callback, :exception], _, cb_meta}
      assert cb_meta.context == %{firmware: "2.0"}
    end

    test "includes empty context in all event metadata when context is not provided", %{
      device: device
    } do
      set_objects(device, %{{:holding_register, 1} => 42})

      {:ok, 42} = ModBoss.read(TestSchema, :foo, read_func(device))

      assert_receive {:telemetry, [:modboss, :read, :start], _, metadata}
      assert metadata.context == %{}

      assert_receive {:telemetry, [:modboss, :read, :stop], _, stop_metadata}
      assert stop_metadata.context == %{}

      assert_receive {:telemetry, [:modboss, :read_callback, :start], _, cb_metadata}
      assert cb_metadata.context == %{}

      assert_receive {:telemetry, [:modboss, :read_callback, :stop], _, cb_stop_metadata}
      assert cb_stop_metadata.context == %{}
    end

    test "includes unsupported mapping names in stop metadata", %{device: device} do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :always
          holding_register 2, :conditional, if: fn ctx -> ctx.supported end
        end
      end
      """)

      set_objects(device, %{{:holding_register, 1} => 42})

      {:ok, _} =
        ModBoss.read(schema, [:always, :conditional], read_func(device),
          context: %{supported: false}
        )

      # unsupported_names depends on a successful plan, so it's stop-only
      assert_receive {:telemetry, [:modboss, :read, :start], _, start_metadata}
      refute Map.has_key?(start_metadata, :unsupported_names)

      assert_receive {:telemetry, [:modboss, :read, :stop], _, stop_metadata}
      assert stop_metadata.unsupported_names == [:conditional]
    end
  end

  describe "write/3 telemetry" do
    setup do
      attach_many([
        [:modboss, :write, :start],
        [:modboss, :write, :stop],
        [:modboss, :write, :exception],
        [:modboss, :write_callback, :start],
        [:modboss, :write_callback, :stop],
        [:modboss, :write_callback, :exception]
      ])

      device = start_supervised!({Agent, fn -> %{reads: 0, writes: 0, objects: %{}} end})
      %{device: device}
    end

    test "emits :write start and stop spans for a successful write", %{device: device} do
      :ok = ModBoss.write(TestSchema, [baz: 99], write_func(device))

      # Per-operation start — only fields known before planning are present
      assert_receive {:telemetry, [:modboss, :write, :start], start_measurements, start_metadata}
      assert is_integer(start_measurements.system_time)
      assert start_metadata.schema == TestSchema
      assert start_metadata.requested_names == [:baz]
      refute Map.has_key?(start_metadata, :unsupported_names)
      refute Map.has_key?(start_metadata, :result)

      # Per-operation stop
      assert_receive {:telemetry, [:modboss, :write, :stop], stop_measurements, stop_metadata}
      assert is_integer(stop_measurements.duration)
      assert stop_measurements.duration >= 0
      assert stop_measurements.batches == 1
      assert stop_measurements.callback_invocations == 1
      assert stop_measurements.retries == 0
      assert stop_metadata.schema == TestSchema
      assert stop_metadata.requested_names == [:baz]
      assert stop_metadata.unsupported_names == []
      assert stop_metadata.result == :ok
    end

    test "emits :write_callback start and stop spans for each write callback", %{device: device} do
      :ok = ModBoss.write(TestSchema, [baz: 99], write_func(device))

      # Per-request start
      assert_receive {:telemetry, [:modboss, :write_callback, :start], start_measurements,
                      start_metadata}

      assert is_integer(start_measurements.system_time)
      assert start_metadata.schema == TestSchema
      assert start_metadata.object_type == :holding_register
      assert start_metadata.starting_address == 3
      assert start_metadata.address_count == 1

      # Per-request stop
      assert_receive {:telemetry, [:modboss, :write_callback, :stop], stop_measurements,
                      stop_metadata}

      assert is_integer(stop_measurements.duration)
      assert stop_metadata.schema == TestSchema
      assert stop_metadata.object_type == :holding_register
      assert stop_metadata.starting_address == 3
      assert stop_metadata.address_count == 1
      assert stop_metadata.attempt == 1
      assert stop_metadata.result == :ok
    end

    test "emits aggregated data for the :write event", %{device: device} do
      :ok = ModBoss.write(TestSchema, [baz: 1, blah: 1, grault: 1], write_func(device))

      # Callback requests
      assert_receive {:telemetry, [:modboss, :write_callback, :stop], _, meta1}
      assert_receive {:telemetry, [:modboss, :write_callback, :stop], _, meta2}

      assert meta1.attempt == 1
      assert meta2.attempt == 1

      # Batched writes
      assert_receive {:telemetry, [:modboss, :write, :stop], write_measurements, _stop_metadata}
      assert write_measurements.batches == 2
      assert write_measurements.callback_invocations == 2

      types = Enum.sort([meta1.object_type, meta2.object_type])
      assert types == [:coil, :holding_register]

      # baz(3) + blah(4) are batched into one callback spanning 2 addresses
      hr_meta = Enum.find([meta1, meta2], &(&1.object_type == :holding_register))
      assert hr_meta.address_count == 2

      coil_meta = Enum.find([meta1, meta2], &(&1.object_type == :coil))
      assert coil_meta.address_count == 1
    end

    test "emits correct counts for multi-address writes", %{device: device} do
      :ok = ModBoss.write(TestSchema, [qux: [1, 2, 3]], write_func(device))

      assert_receive {:telemetry, [:modboss, :write, :stop], write_measurements, _stop_metadata}
      assert write_measurements.batches == 1
      assert write_measurements.callback_invocations == 1

      assert_receive {:telemetry, [:modboss, :write_callback, :stop], _req_measurements, req_meta}
      assert req_meta.address_count == 3
      assert req_meta.attempt == 1
    end

    test "emits stop with error result when write_func returns an error", %{device: _device} do
      failing_write_func = fn _type, _addr, _values ->
        {:error, "device busy"}
      end

      assert {:error, %ModBoss.WriteError{reason: "device busy"} = error} =
               ModBoss.write(TestSchema, [baz: 1], failing_write_func)

      assert_receive {:telemetry, [:modboss, :write, :start], _, _}

      assert_receive {:telemetry, [:modboss, :write, :stop], stop_measurements, write_metadata}
      assert write_metadata.result == {:error, error}
      assert stop_measurements.batches == 1
      assert stop_measurements.callback_invocations == 1

      assert_receive {:telemetry, [:modboss, :write_callback, :start], _, _}
      assert_receive {:telemetry, [:modboss, :write_callback, :stop], _, req_metadata}
      assert req_metadata.attempt == 1
      assert req_metadata.result == {:error, "device busy"}
    end

    test "reports the full planned batch count on partial write failure", %{device: device} do
      # max_batch_writes: 1 forces each register into its own callback.
      # 3 callbacks planned, succeed on the 1st, fail on the 2nd — the 3rd is skipped.
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema, max_batch_writes: [holding_register: 1]

        schema do
          holding_register 1, :first, mode: :w
          holding_register 2, :second, mode: :w
          holding_register 3, :third, mode: :w
        end
      end
      """)

      failing_on_second = fn type, starting_address, values ->
        writes = Agent.get(device, & &1.writes)

        if writes > 0 do
          {:error, "timeout"}
        else
          write_func(device).(type, starting_address, values)
        end
      end

      assert {:error, error} =
               ModBoss.write(schema, [first: 1, second: 2, third: 3], failing_on_second)

      assert %ModBoss.WriteError{
               object_type: :holding_register,
               starting_address: 2,
               address_count: 1,
               reason: "timeout"
             } = error

      assert_receive {:telemetry, [:modboss, :write, :stop], measurements, metadata}
      assert metadata.result == {:error, error}

      # 3 batches were planned...
      assert measurements.batches == 3

      # ...but only 2 were actually attempted (1 succeeded + 1 failed)
      assert measurements.callback_invocations == 2
      assert measurements.retries == 0
    end

    test "retries emit per-attempt callback spans and roll up into callback_invocations/retries",
         %{device: device} do
      flaky_write = flakify(write_func(device), fn -> {:error, "flaky"} end, flakes: 1)

      :ok = ModBoss.write(TestSchema, [baz: 99], flaky_write, max_attempts: 3)

      assert_receive {:telemetry, [:modboss, :write_callback, :stop], _, attempt1}
      assert attempt1.attempt == 1
      assert attempt1.max_attempts == 3
      assert attempt1.result == {:error, "flaky"}

      assert_receive {:telemetry, [:modboss, :write_callback, :stop], _, attempt2}
      assert attempt2.attempt == 2
      assert attempt2.max_attempts == 3
      assert attempt2.result == :ok

      assert_receive {:telemetry, [:modboss, :write, :stop], measurements, _}
      assert measurements.batches == 1
      assert measurements.callback_invocations == 2
      assert measurements.retries == 1
    end

    test "emits exception event when write_func raises", %{device: _device} do
      kaboom_func = fn _type, _addr, _values ->
        raise "kaboom!"
      end

      assert_raise RuntimeError, "kaboom!", fn ->
        ModBoss.write(TestSchema, [baz: 1], kaboom_func)
      end

      assert_receive {:telemetry, [:modboss, :write_callback, :start], _, _}
      assert_receive {:telemetry, [:modboss, :write_callback, :exception], measurements, metadata}
      assert is_integer(measurements.duration)
      assert metadata.kind == :error
      assert metadata.attempt == 1
      assert %RuntimeError{message: "kaboom!"} = metadata.reason
      assert is_list(metadata.stacktrace)

      assert_receive {:telemetry, [:modboss, :write, :start], _, _}
      assert_receive {:telemetry, [:modboss, :write, :exception], measurements, metadata}
      assert is_integer(measurements.duration)
      assert metadata.kind == :error
      assert %RuntimeError{message: "kaboom!"} = metadata.reason
    end

    test "does not emit events for validation errors (e.g. unknown names)", %{device: device} do
      assert_raise ArgumentError, fn ->
        ModBoss.write(TestSchema, [nonexistent: 1], write_func(device))
      end

      refute_receive {:telemetry, [:modboss, :write, :start], _, _}
      refute_receive {:telemetry, [:modboss, :write_callback, :start], _, _}
    end

    test "emits :write start and exception events when a conditional mapping's `:if` callback returns an invalid value",
         %{device: device} do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :conditional, mode: :w, if: fn _ -> :maybe end
        end
      end
      """)

      assert_raise RuntimeError, ~r/Invalid return from conditional evaluation/, fn ->
        ModBoss.write(schema, %{conditional: 1}, write_func(device))
      end

      assert_receive {:telemetry, [:modboss, :write, :start], _, start_metadata}
      refute Map.has_key?(start_metadata, :unsupported_names)

      assert_receive {:telemetry, [:modboss, :write, :exception], _, metadata}
      assert metadata.kind == :error
    end

    test "emits :write start and stop events when encoding fails", %{device: device} do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :bad_encode, mode: :w, as: :boom
        end

        def encode_boom(_value, _metadata), do: {:error, "nope"}
      end
      """)

      assert {:error, %ModBoss.EncodeError{reason: "nope"} = error} =
               ModBoss.write(schema, %{bad_encode: 1}, write_func(device))

      # Planning succeeds even though encoding (part of execution) fails afterward
      assert_receive {:telemetry, [:modboss, :write, :start], _, start_metadata}
      assert start_metadata.requested_names == [:bad_encode]

      assert_receive {:telemetry, [:modboss, :write, :stop], stop_measurements, metadata}
      assert metadata.result == {:error, error}
      assert metadata.unsupported_names == []

      # The plan (1 batch) is known, but no callback ever ran
      assert stop_measurements.batches == 1
      assert stop_measurements.callback_invocations == 0
      assert stop_measurements.retries == 0
    end

    test "includes context in all event metadata when context is provided", %{device: device} do
      :ok =
        ModBoss.write(TestSchema, [baz: 99], write_func(device), context: %{firmware: "2.0"})

      assert_receive {:telemetry, [:modboss, :write, :start], _, start_metadata}
      assert start_metadata.context == %{firmware: "2.0"}

      assert_receive {:telemetry, [:modboss, :write, :stop], _, stop_metadata}
      assert stop_metadata.context == %{firmware: "2.0"}

      assert_receive {:telemetry, [:modboss, :write_callback, :start], _, cb_start_metadata}
      assert cb_start_metadata.context == %{firmware: "2.0"}

      assert_receive {:telemetry, [:modboss, :write_callback, :stop], _, cb_stop_metadata}
      assert cb_stop_metadata.context == %{firmware: "2.0"}
    end

    test "includes context in exception metadata" do
      kaboom_func = fn _type, _addr, _values -> raise "kaboom!" end

      assert_raise RuntimeError, "kaboom!", fn ->
        ModBoss.write(TestSchema, [baz: 1], kaboom_func, context: %{firmware: "2.0"})
      end

      assert_receive {:telemetry, [:modboss, :write, :exception], _, meta}
      assert meta.context == %{firmware: "2.0"}

      assert_receive {:telemetry, [:modboss, :write_callback, :exception], _, cb_meta}
      assert cb_meta.context == %{firmware: "2.0"}
    end

    test "includes empty context in all event metadata when context is not provided", %{
      device: device
    } do
      :ok = ModBoss.write(TestSchema, [baz: 99], write_func(device))

      assert_receive {:telemetry, [:modboss, :write, :start], _, metadata}
      assert metadata.context == %{}

      assert_receive {:telemetry, [:modboss, :write, :stop], _, stop_metadata}
      assert stop_metadata.context == %{}

      assert_receive {:telemetry, [:modboss, :write_callback, :start], _, cb_metadata}
      assert cb_metadata.context == %{}

      assert_receive {:telemetry, [:modboss, :write_callback, :stop], _, cb_stop_metadata}
      assert cb_stop_metadata.context == %{}
    end

    test "includes unsupported mapping names in stop metadata", %{device: device} do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :always, mode: :w
          holding_register 2, :conditional, mode: :w, if: fn ctx -> ctx.supported end
        end
      end
      """)

      :ok =
        ModBoss.write(schema, %{always: 1, conditional: 99}, write_func(device),
          context: %{supported: false}
        )

      # unsupported_names depends on a successful plan, so it's stop-only
      assert_receive {:telemetry, [:modboss, :write, :start], _, start_metadata}
      refute Map.has_key?(start_metadata, :unsupported_names)

      assert_receive {:telemetry, [:modboss, :write, :stop], _, stop_metadata}
      assert stop_metadata.unsupported_names == [:conditional]
    end
  end

  defp attach_many(events) do
    handler_id = "test-#{inspect(make_ref())}"
    on_exit(fn -> :telemetry.detach(handler_id) end)

    :telemetry.attach_many(handler_id, events, test_handler(self()), nil)
  end

  defp test_handler(test_pid) do
    fn event, measurements, metadata, _config ->
      # Ensure we're only handling telemetry we triggered within our own test,
      # not telemetry triggered by other tests running asynchronously.
      if self() == test_pid do
        send(test_pid, {:telemetry, event, measurements, metadata})
      end
    end
  end

  defp set_objects(device, %{} = values) do
    Agent.update(device, fn state ->
      %{state | objects: Map.merge(state.objects, values)}
    end)
  end

  defp read_func(device) do
    fn type, starting_address, count ->
      range = starting_address..(starting_address + count - 1)
      keys = Enum.map(range, &{type, &1})

      values =
        Agent.get(device, fn state ->
          state.objects
          |> Map.take(keys)
          |> Enum.sort_by(fn {{_type, address}, _value} -> address end)
          |> Enum.map(fn {_key, value} -> value end)
        end)

      Agent.update(device, fn state -> %{state | reads: state.reads + 1} end)

      case values do
        [single_value] -> {:ok, single_value}
        values when is_list(values) -> {:ok, values}
      end
    end
  end

  # Reads 0 from every address
  defp zero_read_func do
    fn
      _type, _starting_address, 1 -> {:ok, 0}
      _type, _starting_address, count -> {:ok, List.duplicate(0, count)}
    end
  end

  # Returns `{object_type, starting_address, address_count}` for each read request made so far
  defp received_read_requests do
    receive do
      {:telemetry, [:modboss, :read_callback, :stop], _measurements, metadata} ->
        request = {metadata.object_type, metadata.starting_address, metadata.address_count}
        [request | received_read_requests()]
    after
      0 -> []
    end
  end

  defp write_func(device) do
    fn type, starting_address, values ->
      objects =
        values
        |> List.wrap()
        |> Enum.with_index(starting_address)
        |> Enum.into(%{}, fn {value, address} -> {{type, address}, value} end)

      Agent.update(device, fn state ->
        updated_objects = Map.merge(state.objects, objects)
        %{state | objects: updated_objects, writes: state.writes + 1}
      end)
    end
  end

  defp unique_module do
    name = "#{__MODULE__}#{System.unique_integer([:positive])}"
    Module.concat([name])
  end
end
