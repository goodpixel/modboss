defmodule ModBossTest do
  use ExUnit.Case, async: true
  import ModBoss.CallbackHelpers

  alias ModBoss.EncodeError
  alias ModBoss.DecodeError

  @error_reasons [
    :an_atom,
    42,
    nil,
    [:a, :list],
    {:a, :tuple},
    %{a: :map},
    %ArgumentError{message: "an exception"}
  ]

  @readable_types [:holding_register, :input_register, :coil, :discrete_input]
  @writeable_types [:holding_register, :coil]

  defmodule FakeSchema do
    use ModBoss.Schema

    schema do
      holding_register 1, :foo
      holding_register 2, :bar, mode: :r
      holding_register 3, :baz, mode: :w
      holding_register 10..12, :qux, mode: :rw
      holding_register 13..14, :quux, mode: :rw
      holding_register 15, :corge, mode: :rw
    end
  end

  @initial_state %{
    reads: 0,
    writes: 0,
    objects: %{}
  }

  describe "ModBoss.read/4" do
    test "gap tolerance does not read across unmapped registers" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 3, :baz
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      encode_and_set(device, schema, foo: 11, baz: 33)

      # Even with a large gap tolerance, unmapped address 2 must prevent batching
      {:ok, %{foo: 11, baz: 33}} =
        ModBoss.read(schema, [:foo, :baz], read_func(device), max_gap: 10)

      assert 2 = get_read_count(device)
    end

    test "gap tolerance does not read across write-only registers" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2, :bar, mode: :w
          holding_register 3, :baz
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      encode_and_set(device, schema, foo: 11, baz: 33)

      # Even with a large gap tolerance, we'll need two reads since address 2 is unreadable
      {:ok, %{foo: 11, baz: 33}} =
        ModBoss.read(schema, [:foo, :baz], read_func(device), max_gap: 10)

      assert 2 = get_read_count(device)
    end

    test "gap tolerance does not read across unsupported conditional mappings" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2, :middle, if: fn ctx -> ctx.has_middle end
          holding_register 3, :baz
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, %{{:holding_register, 1} => 11, {:holding_register, 3} => 33})

      # When :middle is unsupported, it should NOT be gap-safe — requires 2 reads
      {:ok, %{foo: 11, baz: 33}} =
        ModBoss.read(schema, [:foo, :baz], read_func(device),
          max_gap: 10,
          context: %{has_middle: false}
        )

      assert 2 = get_read_count(device)
    end

    test "gap tolerance reads across supported conditional mappings" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2, :middle, if: fn ctx -> ctx.has_middle end
          holding_register 3, :baz
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 11,
        {:holding_register, 2} => 22,
        {:holding_register, 3} => 33
      })

      # When :middle is supported, it IS gap-safe — single batched read
      {:ok, %{foo: 11, baz: 33}} =
        ModBoss.read(schema, [:foo, :baz], read_func(device),
          max_gap: 10,
          context: %{has_middle: true}
        )

      assert 1 = get_read_count(device)
    end

    test "gap tolerance does not evaluate `:if` callback for mappings outside the requested range" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2, :bar
          holding_register 3, :baz
          holding_register 4, :qux, if: fn _ -> raise "Shouldn't get here!" end
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 11,
        {:holding_register, 2} => 22,
        {:holding_register, 3} => 33,
        {:holding_register, 4} => 44
      })

      # :qux is outside the range of requested mappings, so its `:if` callback shouln't run
      assert {:ok, %{foo: 11, baz: 33}} =
               ModBoss.read(schema, [:foo, :baz], read_func(device), max_gap: 10)
    end

    test "gap reads do not include the gap mappings in the final results" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2, :bar, gap_safe: true
          holding_register 3, :baz
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 11,
        {:holding_register, 2} => 22,
        {:holding_register, 3} => 33
      })

      assert {:ok, %{foo: 11, baz: 33}} ==
               ModBoss.read(schema, [:foo, :baz], read_func(device), max_gap: 10)

      assert 1 = get_read_count(device)
    end

    test "only evaluates `:if` once for supported mappings" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo, if: fn _ctx ->
            count = Process.get(:foo_if_calls, 0) + 1
            Process.put(:foo_if_calls, count)

            if count <= 1 do
              true
            else
              raise "`:if` re-evaluated for :foo"
            end
          end

          holding_register 2, :bar
          holding_register 3, :baz
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 11,
        {:holding_register, 2} => 22,
        {:holding_register, 3} => 33
      })

      assert {:ok, %{foo: 11, baz: 33}} =
               ModBoss.read(schema, [:foo, :baz], read_func(device), max_gap: 10)
    end

    test "only evaluates `:if` once for unsupported mappings" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo

          holding_register 2, :bar, if: fn _ctx ->
            count = Process.get(:bar_if_calls, 0) + 1
            Process.put(:bar_if_calls, count)

            if count <= 1 do
              {false, :unsupported}
            else
              raise "`:if` re-evaluated for :bar"
            end
          end

          holding_register 3, :baz
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 11,
        {:holding_register, 2} => 22,
        {:holding_register, 3} => 33
      })

      assert {:ok, %{foo: 11, bar: :unsupported, baz: 33}} =
               ModBoss.read(schema, [:foo, :bar, :baz], read_func(device), max_gap: 10)
    end

    test "reads an individual mapping by name, returning a single result" do
      device = start_supervised!({Agent, fn -> @initial_state end})
      encode_and_set(device, FakeSchema, foo: 123)
      {:ok, 123} = ModBoss.read(FakeSchema, :foo, read_func(device))
    end

    test "reads values for mappings that cover multiple address" do
      device = start_supervised!({Agent, fn -> @initial_state end})
      encode_and_set(device, FakeSchema, qux: [10, 11, 12])
      {:ok, [10, 11, 12]} = ModBoss.read(FakeSchema, :qux, read_func(device))
    end

    test "reads multiple (and non-contiguous) mappings by name, returning a map of requested values" do
      device = start_supervised!({Agent, fn -> @initial_state end})
      encode_and_set(device, FakeSchema, foo: :a, bar: :b, baz: :c, qux: [:x, :y, :z])

      assert {:ok, result} = ModBoss.read(FakeSchema, [:foo, :qux], read_func(device))
      assert %{foo: :a, qux: [:x, :y, :z]} == result
    end

    test "raises if any mapping names are unrecognized" do
      assert_raise ArgumentError,
                   "Unknown mapping(s) :foobar, :bazqux for ModBossTest.FakeSchema.",
                   fn ->
                     ModBoss.read(FakeSchema, [:foobar, :bazqux], unreachable_callback())
                   end
    end

    test "raises when a name is repeated" do
      assert_raise ArgumentError, "Duplicate mapping(s) :foo for ModBossTest.FakeSchema.", fn ->
        ModBoss.read(FakeSchema, [:foo, :foo], unreachable_callback())
      end
    end

    Enum.each(@readable_types, fn object_type ->
      test "allows conditional reads of #{object_type} mappings based on the `:if` opt" do
        schema = unique_module()

        Code.compile_string("""
        defmodule #{schema} do
          use ModBoss.Schema

          schema do
            #{unquote(object_type)} 1, :foo
            #{unquote(object_type)} 2, :bar, if: :supported?
            #{unquote(object_type)} 3, :baz
          end

          def supported?(%{include_bar: true}), do: true
          def supported?(%{include_bar: false}), do: false
        end
        """)

        device = start_supervised!({Agent, fn -> @initial_state end})

        set_objects(device, %{
          {unquote(object_type), 1} => 1,
          {unquote(object_type), 2} => 0,
          {unquote(object_type), 3} => 1
        })

        # With condition evaluating to true…
        assert {:ok, %{foo: 1, bar: 0, baz: 1}} =
                 ModBoss.read(
                   schema,
                   [:foo, :bar, :baz],
                   read_func(device),
                   context: %{include_bar: true}
                 )

        # …executes 1 batched read since the supported registers are contiguous.
        assert 1 = get_read_count(device)

        # With condition func evaluating to false…
        assert {:ok, %{foo: 1, bar: nil, baz: 1}} =
                 ModBoss.read(
                   schema,
                   [:foo, :bar, :baz],
                   read_func(device),
                   context: %{include_bar: false}
                 )

        # …executes 2 distinct reads since the supported registers are NOT contiguous.
        assert 2 = get_read_count(device)
      end
    end)

    Enum.each(@readable_types, fn object_type ->
      test "doesn't bork on conditional #{object_type} reads when none of the mappings are supported" do
        schema = unique_module()

        Code.compile_string("""
        defmodule #{schema} do
          use ModBoss.Schema

          schema do
            #{unquote(object_type)} 1, :foo, if: fn _ -> {false, :nope!} end
          end
        end
        """)

        device = start_supervised!({Agent, fn -> @initial_state end})

        set_objects(device, %{{unquote(object_type), 1} => 1})

        assert {:ok, :nope!} = ModBoss.read(schema, :foo, read_func(device))
        assert {:ok, %{foo: :nope!}} = ModBoss.read(schema, [:foo], read_func(device))

        # Shouldn't have actually hit the wire at all!
        assert 0 = get_read_count(device)
      end
    end)

    Enum.each(@readable_types, fn object_type ->
      test "supports various callback formats for conditional #{object_type} mappings" do
        schema = unique_module()

        Code.compile_string("""
        defmodule #{schema} do
          use ModBoss.Schema

          schema do
            #{unquote(object_type)} 1, :supported
            #{unquote(object_type)} 2, :mod_fun, if: {__MODULE__, :supported?}
            #{unquote(object_type)} 3, :fun, if: :supported?
            #{unquote(object_type)} 4, :anon, if: fn ctx -> Version.compare(ctx.version, "2.0.0") in [:gt, :eq] end
          end

          def supported?(ctx) do
            Version.compare(ctx.version, "2.0.0") in [:gt, :eq]
          end
        end
        """)

        device = start_supervised!({Agent, fn -> @initial_state end})

        set_objects(device, %{
          {unquote(object_type), 1} => 0,
          {unquote(object_type), 2} => 1,
          {unquote(object_type), 3} => 0,
          {unquote(object_type), 4} => 1
        })

        # With condition evaluating to true…
        assert {:ok, %{supported: 0, mod_fun: 1, fun: 0, anon: 1}} =
                 ModBoss.read(
                   schema,
                   [:supported, :mod_fun, :fun, :anon],
                   read_func(device),
                   context: %{version: "2.0.0"}
                 )

        # With condition func evaluating to false…
        assert {:ok, %{supported: 0, mod_fun: nil, fun: nil, anon: nil}} =
                 ModBoss.read(
                   schema,
                   [:supported, :mod_fun, :fun, :anon],
                   read_func(device),
                   context: %{version: "1.9.9"}
                 )
      end
    end)

    test "optionally returns custom response for unsupported mappings" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2, :bar, if: :supported?
          holding_register 3, :baz
        end

        def supported?(%{include_bar: true}), do: true
        def supported?(%{include_bar: false}), do: {false, :custom_value}
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 10,
        {:holding_register, 2} => 20,
        {:holding_register, 3} => 30
      })

      # With condition func evaluating to true…
      assert {:ok, %{foo: 10, bar: 20, baz: 30}} =
               ModBoss.read(schema, [:foo, :bar, :baz], read_func(device),
                 context: %{include_bar: true}
               )

      # …single read.
      assert 1 = get_read_count(device)

      # With condition func evaluating to false…
      assert {:ok, %{foo: 10, bar: :custom_value, baz: 30}} =
               ModBoss.read(schema, [:foo, :bar, :baz], read_func(device),
                 context: %{include_bar: false}
               )

      # …two reads.
      assert 2 = get_read_count(device)
    end

    test "raises when a conditional mapping's `:if` callback returns an invalid value" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :conditional, if: fn _ -> :maybe end
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      assert_raise RuntimeError, ~r/Invalid return from conditional evaluation/, fn ->
        ModBoss.read(schema, [:conditional], read_func(device), context: %{})
      end
    end

    test "raises when a conditional mapping's `:if` callback doesn't handle the given context" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :new_feature, if: :supported?
        end

        def supported?(%{firmware_version: v}), do: v >= 2
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      assert_raise RuntimeError, ~r/Conditional evaluation of `:new_feature` failed/, fn ->
        ModBoss.read(schema, :new_feature, read_func(device))
      end
    end

    test "raises unless all mappings are declared readable" do
      assert_raise ArgumentError,
                   "ModBoss Mapping(s) :baz in ModBossTest.FakeSchema are not readable.",
                   fn ->
                     ModBoss.read(FakeSchema, [:bar, :baz], unreachable_callback())
                   end
    end

    test "batches contiguous reads for each type up to the Modbus protocol's maximum" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1..124, :holding_1
          holding_register 125, :holding_125
          holding_register 126, :holding_126

          input_register 201..324, :input_201
          input_register 325, :input_325
          input_register 326, :input_326

          coil 2001..3999, :coil_2001
          coil 4000, :coil_4000
          coil 4001, :coil_4001

          discrete_input 5001..6999, :discrete_input_5001
          discrete_input 7000, :discrete_input_7000
          discrete_input 7001, :discrete_input_7001
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      holding_register_values = for i <- 1..126, into: %{}, do: {{:holding_register, i}, 1}
      input_register_values = for i <- 201..326, into: %{}, do: {{:input_register, i}, 1}
      coil_values = for i <- 2001..4001, into: %{}, do: {{:coil, i}, 1}
      discrete_input_values = for i <- 5001..7001, into: %{}, do: {{:discrete_input, i}, 1}

      all_values =
        %{}
        |> Map.merge(holding_register_values)
        |> Map.merge(input_register_values)
        |> Map.merge(coil_values)
        |> Map.merge(discrete_input_values)

      set_objects(device, all_values)

      single = [:holding_1, :holding_125]
      double = [:holding_1, :holding_125, :holding_126]

      assert {:ok, %{}} = ModBoss.read(schema, single, read_func(device))
      assert 1 = get_read_count(device)

      assert {:ok, %{}} = ModBoss.read(schema, double, read_func(device))
      assert 2 = get_read_count(device)

      single = [:input_201, :input_325]
      double = [:input_201, :input_325, :input_326]

      assert {:ok, %{}} = ModBoss.read(schema, single, read_func(device))
      assert 1 = get_read_count(device)

      assert {:ok, %{}} = ModBoss.read(schema, double, read_func(device))
      assert 2 = get_read_count(device)

      single = [:coil_2001, :coil_4000]
      double = [:coil_2001, :coil_4000, :coil_4001]

      assert {:ok, %{}} = ModBoss.read(schema, single, read_func(device))
      assert 1 = get_read_count(device)

      assert {:ok, %{}} = ModBoss.read(schema, double, read_func(device))
      assert 2 = get_read_count(device)

      single = [:discrete_input_5001, :discrete_input_7000]
      double = [:discrete_input_5001, :discrete_input_7000, :discrete_input_7001]

      assert {:ok, %{}} = ModBoss.read(schema, single, read_func(device))
      assert 1 = get_read_count(device)

      assert {:ok, %{}} = ModBoss.read(schema, double, read_func(device))
      assert 2 = get_read_count(device)
    end

    test "can customize batch sizes per object type" do
      schema = unique_module()
      max_holding_register_reads = Enum.random(1..3)
      max_input_register_reads = Enum.random(1..3)
      max_coil_reads = Enum.random(1..3)
      max_discrete_input_reads = Enum.random(1..3)

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema, max_batch_reads: [
            holding_register: #{max_holding_register_reads},
            input_register: #{max_input_register_reads},
            coil: #{max_coil_reads},
            discrete_input: #{max_discrete_input_reads}
          ]

        schema do
          holding_register 1, :holding_foo
          holding_register 2, :holding_bar
          holding_register 3, :holding_baz
          holding_register 4, :holding_qux

          input_register 5, :input_foo
          input_register 6, :input_bar
          input_register 7, :input_baz
          input_register 8, :input_qux

          coil 9, :coil_foo
          coil 10, :coil_bar
          coil 11, :coil_baz
          coil 12, :coil_qux

          discrete_input 13, :discrete_foo
          discrete_input 14, :discrete_bar
          discrete_input 15, :discrete_baz
          discrete_input 16, :discrete_qux
        end
      end
      """)

      values =
        for type <- [:holding_register, :input_register, :coil, :discrete_input],
            i <- 1..16,
            into: %{},
            do: {{type, i}, 1}

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, values)

      # Holding registers
      holding_registers = [:holding_foo, :holding_bar, :holding_baz, :holding_qux]

      single_read = Enum.take(holding_registers, max_holding_register_reads)
      assert {:ok, _} = ModBoss.read(schema, single_read, read_func(device))
      assert 1 = get_read_count(device)

      double_read = Enum.take(holding_registers, max_holding_register_reads + 1)
      assert {:ok, %{}} = ModBoss.read(schema, double_read, read_func(device))
      assert 2 = get_read_count(device)

      # Input registers
      input_registers = [:input_foo, :input_bar, :input_baz, :input_qux]

      single_read = Enum.take(input_registers, max_input_register_reads)
      assert {:ok, _} = ModBoss.read(schema, single_read, read_func(device))
      assert 1 = get_read_count(device)

      double_read = Enum.take(input_registers, max_input_register_reads + 1)
      assert {:ok, %{}} = ModBoss.read(schema, double_read, read_func(device))
      assert 2 = get_read_count(device)

      # Coils
      coils = [:coil_foo, :coil_bar, :coil_baz, :coil_qux]

      single_read = Enum.take(coils, max_coil_reads)
      assert {:ok, _} = ModBoss.read(schema, single_read, read_func(device))
      assert 1 = get_read_count(device)

      double_read = Enum.take(coils, max_coil_reads + 1)
      assert {:ok, %{}} = ModBoss.read(schema, double_read, read_func(device))
      assert 2 = get_read_count(device)

      # Discrete Inputs
      discrete_inputs = [:discrete_foo, :discrete_bar, :discrete_baz, :discrete_qux]

      single_read = Enum.take(discrete_inputs, max_discrete_input_reads)
      assert {:ok, _} = ModBoss.read(schema, single_read, read_func(device))
      assert 1 = get_read_count(device)

      double_read = Enum.take(discrete_inputs, max_discrete_input_reads + 1)
      assert {:ok, %{}} = ModBoss.read(schema, double_read, read_func(device))
      assert 2 = get_read_count(device)
    end

    test "accepts `:max_batch` scalar to override the compiled batch size for all types" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema, max_batch_reads: [holding_register: 2, coil: 2]

        schema do
          holding_register 1, :holding_1
          holding_register 2, :holding_2
          holding_register 3, :holding_3

          coil 1, :coil_1
          coil 2, :coil_2
          coil 3, :coil_3

          input_register 1, :input_1
          input_register 2, :input_2
          input_register 3, :input_3

          discrete_input 1, :discrete_1
          discrete_input 2, :discrete_2
          discrete_input 3, :discrete_3
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      for type <- @readable_types, i <- 1..3 do
        set_objects(device, %{{type, i} => 1})
      end

      assert {:ok, _} = ModBoss.read(schema, :all, read_func(device))
      assert 6 = get_read_count(device)

      assert {:ok, _} = ModBoss.read(schema, :all, read_func(device), max_batch: 3)
      assert 4 = get_read_count(device)

      assert {:ok, _} = ModBoss.read(schema, :all, read_func(device), max_batch: 1)
      assert 12 = get_read_count(device)
    end

    test "accepts `:max_batch` per type, falling back to the compiled batch size" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema, max_batch_reads: [holding_register: 2, coil: 2]

        schema do
          holding_register 1, :holding_1
          holding_register 2, :holding_2
          holding_register 3, :holding_3

          coil 1, :coil_1
          coil 2, :coil_2
          coil 3, :coil_3
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      for type <- [:holding_register, :coil], i <- 1..3 do
        set_objects(device, %{{type, i} => 1})
      end

      assert {:ok, _} =
               ModBoss.read(schema, :all, read_func(device), max_batch: [holding_register: 3])

      assert 3 = get_read_count(device)

      assert {:ok, _} = ModBoss.read(schema, :all, read_func(device), max_batch: %{coil: 1})
      assert 5 = get_read_count(device)
    end

    test "raises when a mapping exceeds the runtime `:max_batch`" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1..3, :foo
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      assert_raise ArgumentError, ~r/exceeds the max read batch size of 2/, fn ->
        ModBoss.read(schema, :foo, read_func(device), max_batch: 2)
      end
    end

    test "doesn't raise when an unsupported mapping exceeds the max batch size" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2..4, :wide, if: fn _ctx -> false end
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, %{{:holding_register, 1} => 10})

      assert {:ok, %{foo: 10, wide: nil}} =
               ModBoss.read(schema, [:foo, :wide], read_func(device), max_batch: 2)
    end

    test "raises when `:max_batch` is invalid" do
      invalid = [
        0,
        -1,
        1.5,
        "nope",
        [holding_register: 0],
        %{coil: "nope"},
        [holding_registers: 1],
        [holding_register: 1, holding_register: 2],
        126,
        [holding_register: 126],
        [input_register: 126],
        [coil: 2001],
        [discrete_input: 2001]
      ]

      for max_batch <- invalid do
        assert_raise ArgumentError, ~r/Invalid max_batch/, fn ->
          ModBoss.read(FakeSchema, :foo, unreachable_callback(), max_batch: max_batch)
        end
      end
    end

    test "lists the valid types when `:max_batch` has an unrecognized type" do
      assert_raise ArgumentError, ~r/\[:holding_registers\].*:holding_register\b/, fn ->
        ModBoss.read(FakeSchema, :foo, unreachable_callback(), max_batch: [holding_registers: 1])
      end
    end

    test "raises on duplicate opts" do
      assert_raise ArgumentError, ~r/duplicate keys \[:max_batch\]/, fn ->
        ModBoss.read(FakeSchema, :foo, unreachable_callback(), max_batch: 5, max_batch: 1)
      end
    end

    test "raises on unrecognized opts" do
      assert_raise ArgumentError, ~r/unknown keys \[:max_batches\]/, fn ->
        ModBoss.read(FakeSchema, :foo, unreachable_callback(), max_batches: 5)
      end
    end

    test "raises when `:context` isn't a map" do
      assert_raise ArgumentError, ~r/Invalid option \[context: \[a: 1\]\]/, fn ->
        ModBoss.read(FakeSchema, :foo, unreachable_callback(), context: [a: 1])
      end
    end

    test "reads mappings of different object types separately" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1..2, :holding_1

          coil 1, :coil_1
          coil 2, :coil_2

          input_register 1, :input_1

          discrete_input 1, :discrete_1
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 101,
        {:holding_register, 2} => 102,
        {:coil, 1} => 201,
        {:coil, 2} => 202,
        {:input_register, 1} => 301,
        {:discrete_input, 1} => 401
      })

      names = [:holding_1, :coil_1, :coil_2, :input_1, :discrete_1]

      {:ok, %{holding_1: [101, 102], coil_1: 201, coil_2: 202, input_1: 301, discrete_1: 401}} =
        ModBoss.read(schema, names, read_func(device))

      assert 4 == get_read_count(device)
    end

    test "allows the same addresses across different object types" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1..2, :holding_1

          coil 1, :coil_1
          coil 2, :coil_2

          input_register 1, :input_1

          discrete_input 1, :discrete_1
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 101,
        {:holding_register, 2} => 102,
        {:coil, 1} => 201,
        {:coil, 2} => 202,
        {:input_register, 1} => 301,
        {:discrete_input, 1} => 401
      })

      names = [:holding_1, :coil_1, :coil_2, :input_1, :discrete_1]

      {:ok, %{holding_1: [101, 102], coil_1: 201, coil_2: 202, input_1: 301, discrete_1: 401}} =
        ModBoss.read(schema, names, read_func(device))
    end

    test "raises an error if it doesn't get back the expected number of values" do
      device = start_supervised!({Agent, fn -> @initial_state end})
      encode_and_set(device, FakeSchema, foo: 1)

      assert_raise RuntimeError,
                   "Attempted to read 3 values starting from address 10 but received 0 values.",
                   fn ->
                     ModBoss.read(FakeSchema, [:foo, :qux], read_func(device))
                   end
    end

    test "decodes values per the `:as` option" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema
        alias ModBoss.Encoding

        schema do
          # Assumes the function lives in the current module…
          holding_register 1, :yep, as: :boolean
          holding_register 2, :nope, as: :boolean

          # Can explicitly specify the module
          holding_register 3..5, :text, as: {Encoding, :ascii}
        end

        def decode_boolean(0), do: {:ok, false}
        def decode_boolean(1), do: {:ok, true}
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 1,
        {:holding_register, 2} => 0,
        {:holding_register, 3} => 20328,
        {:holding_register, 4} => 8311,
        {:holding_register, 5} => 28535
      })

      assert {:ok, %{yep: true, nope: false, text: "Oh wow"}} =
               ModBoss.read(schema, [:yep, :nope, :text], read_func(device))
    end

    test "supports decode functions with arity 2 (with metadata)" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :temp, as: :scaled
        end

        def decode_scaled(value, metadata) do
          # Use metadata to confirm it flows through
          if metadata.name == :temp do
            {:ok, value * 10}
          else
            {:error, "unexpected name"}
          end
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, %{{:holding_register, 1} => 5})

      assert {:ok, 50} = ModBoss.read(schema, :temp, read_func(device))
    end

    test "supports external decode functions with arity 2 (with metadata)" do
      decoder_module = unique_module()
      schema = unique_module()

      Code.compile_string("""
      defmodule #{decoder_module} do
        def decode_scaled(value, metadata) do
          if metadata.name == :temp do
            {:ok, value * 10}
          else
            {:error, "unexpected name"}
          end
        end
      end
      """)

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :temp, as: {#{decoder_module}, :scaled}
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, %{{:holding_register, 1} => 5})

      assert {:ok, 50} = ModBoss.read(schema, :temp, read_func(device))
    end

    test "supports external decode functions with arity 1 (no metadata)" do
      decoder_module = unique_module()
      schema = unique_module()

      Code.compile_string("""
      defmodule #{decoder_module} do
        def decode_toggle(1), do: {:ok, :on}
        def decode_toggle(0), do: {:ok, :off}
      end
      """)

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :switch, as: {#{decoder_module}, :toggle}
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, %{{:holding_register, 1} => 1})

      assert {:ok, :on} = ModBoss.read(schema, :switch, read_func(device))
    end

    test "raises error when external decode function has both arities" do
      decoder_module = unique_module()
      schema = unique_module()

      Code.compile_string("""
      defmodule #{decoder_module} do
        def decode_toggle(1, _meta), do: {:ok, :on}
        def decode_toggle(1), do: {:ok, :on}
      end
      """)

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :switch, as: {#{decoder_module}, :toggle}
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, %{{:holding_register, 1} => 1})

      assert_raise DecodeError,
                   ~r{Please define #{inspect(decoder_module)}.decode_toggle/1 or decode_toggle/2},
                   fn ->
                     ModBoss.read(schema, :switch, read_func(device))
                   end
    end

    test "raises error when external decode function has neither arity" do
      decoder_module = unique_module()
      schema = unique_module()

      Code.compile_string("""
      defmodule #{decoder_module} do
        # No decode function defined
      end
      """)

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :switch, as: {#{decoder_module}, :toggle}
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, %{{:holding_register, 1} => 1})

      assert_raise DecodeError,
                   ~r{Expected #{inspect(decoder_module)} to define decode_toggle/1 or decode_toggle/2.},
                   fn ->
                     ModBoss.read(schema, :switch, read_func(device))
                   end
    end

    test "context option flows through to decode metadata" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :temp, as: :contextual
        end

        def decode_contextual(value, metadata) do
          case metadata.context do
            %{unit: :celsius} -> {:ok, value}
            %{unit: :fahrenheit} -> {:ok, value * 9 / 5 + 32}
          end
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, %{{:holding_register, 1} => 100})

      assert {:ok, 100} =
               ModBoss.read(schema, :temp, read_func(device), context: %{unit: :celsius})

      assert {:ok, 212.0} =
               ModBoss.read(schema, :temp, read_func(device), context: %{unit: :fahrenheit})
    end

    test "context defaults to an empty map in decode metadata when not provided" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :temp, as: :check_context
        end

        def decode_check_context(value, metadata) do
          {:ok, {value, metadata.context}}
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, %{{:holding_register, 1} => 42})

      assert {:ok, {42, %{}}} = ModBoss.read(schema, :temp, read_func(device))
    end

    test "returns an error if decoding fails" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          # Assumes the function lives in the current module…
          holding_register 1, :yep, as: :boolean
          holding_register 2, :nope, as: :boolean
        end

        def decode_boolean(0), do: {:ok, false}
        def decode_boolean(1), do: {:ok, true}
        def decode_boolean(_), do: {:error, "Invalid value."}
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      # only 1 and 2 are values expected to be decoded, so this will break…
      set_objects(device, %{
        {:holding_register, 1} => 1,
        {:holding_register, 2} => 33
      })

      assert {:error, error} = ModBoss.read(schema, [:yep, :nope], read_func(device))

      assert error == %DecodeError{
               schema: schema,
               name: :nope,
               value: 33,
               reason: "Invalid value."
             }
    end

    test "accepts any error reason from a decode function" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo, as: :thing
        end

        def decode_thing(_value, metadata), do: {:error, metadata.context.reason}
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, %{{:holding_register, 1} => 0})

      for reason <- @error_reasons do
        assert {:error, error} =
                 ModBoss.read(schema, :foo, read_func(device), context: %{reason: reason})

        assert %ModBoss.DecodeError{
                 schema: schema,
                 name: :foo,
                 value: 0,
                 reason: reason
               } == error
      end
    end

    test "raises when a decode function returns something other than an ok/error tuple" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo, as: :thing
        end

        def decode_thing(_value), do: :oops
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, %{{:holding_register, 1} => 0})

      assert_raise DecodeError,
                   "Failed to decode :foo. Expected {:ok, term} or {:error, term}, got :oops.",
                   fn ->
                     ModBoss.read(schema, :foo, read_func(device))
                   end
    end

    test "allows reading of 'raw' values" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :yep, as: :boolean
          holding_register 2, :nope, as: :boolean
          holding_register 3..5, :text, as: {ModBoss.Encoding, :ascii}
        end

        def decode_boolean(0), do: {:ok, false}
        def decode_boolean(1), do: {:ok, true}
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 1,
        {:holding_register, 2} => 0,
        {:holding_register, 3} => 18533,
        {:holding_register, 4} => 27756,
        {:holding_register, 5} => 28416
      })

      assert {:ok, %{yep: true, nope: false, text: "Hello"}} =
               ModBoss.read(schema, [:yep, :nope, :text], read_func(device))

      assert {:ok, %{yep: 1, nope: 0, text: [18533, 27756, 28416]}} =
               ModBoss.read(schema, [:yep, :nope, :text], read_func(device), decode: false)
    end

    test "bypasses (potentially-buggy) decode logic when asked to return raw values" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :yep, as: :boolean
          holding_register 2, :nope, as: :boolean
        end

        def decode_boolean(0), do: raise "bam!"
        def decode_boolean(1), do: raise "kapow!"
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 1,
        {:holding_register, 2} => 0
      })

      assert {:ok, %{yep: 1, nope: 0}} =
               ModBoss.read(schema, [:yep, :nope], read_func(device), decode: false)
    end

    test "fetches all readable mappings if told to read `:all`" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1..2, :foo
          input_register 300, :bar
          coil 400, :baz
          discrete_input 500, :qux
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 10,
        {:holding_register, 2} => 20,
        {:input_register, 300} => 30,
        {:coil, 400} => 0,
        {:discrete_input, 500} => 1
      })

      assert {:ok, result} = ModBoss.read(schema, :all, read_func(device))

      assert %{
               foo: [10, 20],
               bar: 30,
               baz: 0,
               qux: 1
             } == result
    end

    test "includes conditionally unsupported mappings when reading `:all`" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2, :bar, if: fn ctx -> ctx.supported end
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, %{{:holding_register, 1} => 10, {:holding_register, 2} => 20})

      assert {:ok, %{foo: 10, bar: nil}} =
               ModBoss.read(schema, :all, read_func(device), context: %{supported: false})

      assert {:ok, %{foo: 10, bar: 20}} =
               ModBoss.read(schema, :all, read_func(device), context: %{supported: true})
    end

    test "without `:max_gap` opt, makes separate requests for each non-contiguous mapping" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 0..1, :group_1
          holding_register 2..3, :filler
          holding_register 4..5, :group_2
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      values = Enum.into(0..5, %{}, fn i -> {{:holding_register, i}, i} end)
      set_objects(device, values)

      # Should make 2 separate requests since they're not contiguous
      {:ok, _} = ModBoss.read(schema, [:group_1, :group_2], read_func(device))
      assert 2 = get_read_count(device)

      # Should make 1 request if we're okay reading across the gap
      {:ok, _} = ModBoss.read(schema, [:group_1, :group_2], read_func(device), max_gap: 2)
      assert 1 = get_read_count(device)
    end

    test "accepts `:max_gap` scalar to batch reads across (known readable) unrequested mappings" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 0..5, :first_group
          holding_register 6..15, :filler_a
          holding_register 16..23, :second_group
          holding_register 24..34, :filler_b
          holding_register 35..37, :third_group
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      # Set up values for addresses 0-37 (including gaps between requested mappings)
      # The gaps (6-15 and 24-34) are mapped as readable filler, so gap tolerance can bridge them
      values = Enum.into(0..37, %{}, fn i -> {{:holding_register, i}, i} end)

      set_objects(device, values)

      {:ok, result} =
        ModBoss.read(schema, [:first_group, :second_group, :third_group], read_func(device),
          max_gap: 10
        )

      # Should make 2 requests:
      # 1. Addresses 0-23 (combines first_group and second_group with gap of exactly 10)
      # 2. Addresses 35-37 (gap of 11 is too large to combine with previous)
      assert 2 = get_read_count(device)

      # Verify correct values were read
      assert %{
               first_group: [0, 1, 2, 3, 4, 5],
               second_group: [16, 17, 18, 19, 20, 21, 22, 23],
               third_group: [35, 36, 37]
             } = result
    end

    test "also accepts `:max_gap` as keyword list" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 0..5, :first_group
          holding_register 6..15, :filler_a
          holding_register 16..23, :second_group
          holding_register 24..34, :filler_b
          holding_register 35..37, :third_group
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      values = Enum.into(0..37, %{}, fn i -> {{:holding_register, i}, i} end)

      set_objects(device, values)

      {:ok, result} =
        ModBoss.read(schema, [:first_group, :second_group, :third_group], read_func(device),
          max_gap: [holding_register: 10]
        )

      assert 2 = get_read_count(device)

      # Verify correct values were read
      assert %{
               first_group: [0, 1, 2, 3, 4, 5],
               second_group: [16, 17, 18, 19, 20, 21, 22, 23],
               third_group: [35, 36, 37]
             } = result
    end

    test "also accepts `:max_gap` as map" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 0..5, :first_group
          holding_register 6..15, :filler_a
          holding_register 16..23, :second_group
          holding_register 24..34, :filler_b
          holding_register 35..37, :third_group
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      values = Enum.into(0..37, %{}, fn i -> {{:holding_register, i}, i} end)

      set_objects(device, values)

      {:ok, result} =
        ModBoss.read(schema, [:first_group, :second_group, :third_group], read_func(device),
          max_gap: %{holding_register: 10}
        )

      assert 2 = get_read_count(device)

      # Verify correct values were read
      assert %{
               first_group: [0, 1, 2, 3, 4, 5],
               second_group: [16, 17, 18, 19, 20, 21, 22, 23],
               third_group: [35, 36, 37]
             } = result
    end

    test "supports `:max_gap` for all object types" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 0..1, :first_group
          holding_register 2..3, :filler_a
          holding_register 4..5, :second_group

          input_register 0..1, :third_group
          input_register 2..3, :filler_b
          input_register 4..5, :fourth_group

          coil 0..1, :fifth_group
          coil 2..3, :filler_c
          coil 4..5, :sixth_group

          discrete_input 0..1, :seventh_group
          discrete_input 2..3, :filler_d
          discrete_input 4..5, :eighth_group
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      values =
        for type <- [:holding_register, :input_register, :coil, :discrete_input],
            i <- 0..5,
            into: %{},
            do: {{type, i}, i}

      set_objects(device, values)

      # If gaps are allowed, groups of like objects are batched if possible
      {:ok, result} =
        ModBoss.read(
          schema,
          [
            :first_group,
            :second_group,
            :third_group,
            :fourth_group,
            :fifth_group,
            :sixth_group,
            :seventh_group,
            :eighth_group
          ],
          read_func(device),
          max_gap: 2
        )

      assert 4 = get_read_count(device)

      # Verify correct values were read
      assert %{
               first_group: [0, 1],
               second_group: [4, 5],
               third_group: [0, 1],
               fourth_group: [4, 5],
               fifth_group: [0, 1],
               sixth_group: [4, 5],
               seventh_group: [0, 1],
               eighth_group: [4, 5]
             } = result

      # If gaps aren't allowed, every group is read separately
      {:ok, ^result} =
        ModBoss.read(
          schema,
          [
            :first_group,
            :second_group,
            :third_group,
            :fourth_group,
            :fifth_group,
            :sixth_group,
            :seventh_group,
            :eighth_group
          ],
          read_func(device),
          max_gap: 0
        )

      assert 8 = get_read_count(device)
    end

    test "raises when values for `:max_gap` are not positive integers" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 0..1, :first_group
          holding_register 2, :gap
          holding_register 3..4, :second_group
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      values = Enum.into(0..37, %{}, fn i -> {{:holding_register, i}, i} end)

      set_objects(device, values)

      invalid_gaps = [
        holding_register: "nope",
        input_register: 3.14159,
        coil: -1,
        discrete_input: nil
      ]

      # max_gap as a map
      for {key, value} <- invalid_gaps do
        assert_raise ArgumentError, ~r"Invalid max_gap size", fn ->
          ModBoss.read(schema, [:first_group, :second_group], read_func(device),
            max_gap: %{key => value}
          )
        end
      end

      # max_gap as a keyword list
      for {key, value} <- invalid_gaps do
        assert_raise ArgumentError, ~r"Invalid max_gap size", fn ->
          ModBoss.read(schema, [:first_group, :second_group], read_func(device),
            max_gap: [{key, value}]
          )
        end
      end
    end

    test "raises when `:max_gap` is invalid" do
      invalid = [
        -1,
        1.5,
        "nope",
        [:bogus],
        [holding_registers: 1],
        %{holding_registers: 1},
        [holding_register: 1, holding_register: 2]
      ]

      for max_gap <- invalid do
        assert_raise ArgumentError, ~r/Invalid max_gap/, fn ->
          ModBoss.read(FakeSchema, :foo, unreachable_callback(), max_gap: max_gap)
        end
      end
    end

    test "lists the valid types when `:max_gap` has an unrecognized type" do
      assert_raise ArgumentError, ~r/\[:holding_registers\].*:holding_register\b/, fn ->
        ModBoss.read(FakeSchema, :foo, unreachable_callback(), max_gap: [holding_registers: 1])
      end
    end

    test "`gap_safe: false` prevents a mapping's addresses from being included in a gap read" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 0..1, :group_1
          holding_register 2..3, :skip, gap_safe: false
          holding_register 4..5, :group_2
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      values = Enum.into(0..5, %{}, fn i -> {{:holding_register, i}, i} end)
      set_objects(device, values)

      # Even with max_gap: 4, the gap can't be bridged because :latch is gap_safe: false
      {:ok, result} = ModBoss.read(schema, [:group_1, :group_2], read_func(device), max_gap: 4)

      assert 2 = get_read_count(device)
      assert %{group_1: [0, 1], group_2: [4, 5]} = result
    end

    test "gap_safe defaults to true for readable mappings, allowing addresses to be included in a gap read" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 0..1, :group_1
          holding_register 2..3, :filler
          holding_register 4..5, :group_2
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      values = Enum.into(0..5, %{}, fn i -> {{:holding_register, i}, i} end)
      set_objects(device, values)

      # Since `:filler` is readable, it defaults to `gap_safe: true`; this should be a single read…
      {:ok, result} = ModBoss.read(schema, [:group_1, :group_2], read_func(device), max_gap: 2)

      assert 1 = get_read_count(device)
      assert %{group_1: [0, 1], group_2: [4, 5]} = result
    end

    test "gap_safe: false on one mapping in a multi-address gap blocks the entire gap" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 0..1, :group_1
          holding_register 2, :safe_filler
          holding_register 3, :unsafe_filler, gap_safe: false
          holding_register 4..5, :group_2
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      values = Enum.into(0..5, %{}, fn i -> {{:holding_register, i}, i} end)
      set_objects(device, values)

      # The gap spans addresses 2-3. Address 3 is gap_safe: false, so the gap can't be bridged.
      {:ok, result} =
        ModBoss.read(schema, [:group_1, :group_2], read_func(device), max_gap: 4)

      assert 2 = get_read_count(device)
      assert %{group_1: [0, 1], group_2: [4, 5]} = result
    end

    test "gap that would exceed max_batch_reads forces a new chunk" do
      schema = unique_module()

      # max_batch_reads: 6 means we can read at most 6 addresses in one request.
      # group_1 (2 addrs) + gap (3 addrs) + group_2 (2 addrs) = 7, which exceeds 6.
      # So they must be split into two reads (without the gap), even though the gap is allowed.
      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema, max_batch_reads: [holding_register: 6]

        schema do
          holding_register 0..1, :group_1
          holding_register 2..4, :filler
          holding_register 5..6, :group_2
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      values = Enum.into(0..6, %{}, fn i -> {{:holding_register, i}, i} end)
      set_objects(device, values)

      {:ok, result} =
        ModBoss.read(schema, [:group_1, :group_2], reporting_read_func(device), max_gap: 5)

      assert 2 = get_read_count(device)
      assert_received {:read, :holding_register, 0, 2}
      assert_received {:read, :holding_register, 5, 2}
      assert %{group_1: [0, 1], group_2: [5, 6]} = result
    end

    test "bridges a gap when the filled span fits exactly in one batch" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 0..1, :group_1
          holding_register 2..4, :filler
          holding_register 5..6, :group_2
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, Enum.into(0..6, %{}, fn i -> {{:holding_register, i}, i} end))

      {:ok, _result} =
        ModBoss.read(schema, [:group_1, :group_2], reporting_read_func(device),
          max_gap: 3,
          max_batch: 7
        )

      assert 1 = get_read_count(device)
      assert_received {:read, :holding_register, 0, 7}
    end

    test "bridges multiple gaps when the filled span fits exactly in one batch" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 0, :foo
          holding_register 1, :filler_1
          holding_register 2, :bar
          holding_register 3, :filler_2
          holding_register 4, :baz
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, Enum.into(0..4, %{}, fn i -> {{:holding_register, i}, i} end))

      {:ok, _result} =
        ModBoss.read(schema, [:foo, :bar, :baz], reporting_read_func(device),
          max_gap: 1,
          max_batch: 5
        )

      assert 1 = get_read_count(device)
      assert_received {:read, :holding_register, 0, 5}
    end

    test "doesn't raise when an unrequested gap mapping exceeds the max batch size" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2..6, :wide_filler
          holding_register 7, :bar
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, %{{:holding_register, 1} => 10, {:holding_register, 7} => 70})

      assert {:ok, %{foo: 10, bar: 70}} =
               ModBoss.read(schema, [:foo, :bar], reporting_read_func(device),
                 max_gap: 10,
                 max_batch: 4
               )

      assert_received {:read, :holding_register, 1, 1}
      assert_received {:read, :holding_register, 7, 1}
    end

    test "doesn't bridge a gap when it wouldn't fit in the current batch" do
      schema = unique_module()

      # foo + bar fill 2 of the 3 addresses allowed per batch, so the gap and baz don't fit.
      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 0, :foo
          holding_register 1, :bar
          holding_register 2, :filler
          holding_register 3, :baz
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, Enum.into(0..3, %{}, fn i -> {{:holding_register, i}, i} end))

      {:ok, _result} =
        ModBoss.read(schema, [:foo, :bar, :baz], reporting_read_func(device),
          max_gap: 1,
          max_batch: 3
        )

      assert 2 = get_read_count(device)
      assert_received {:read, :holding_register, 0, 2}
      assert_received {:read, :holding_register, 3, 1}
    end

    test "`gap_safe: false` mappings can still be read when explicitly requested" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 0, :safe
          holding_register 1, :latch, gap_safe: false
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      set_objects(device, %{{:holding_register, 0} => 10, {:holding_register, 1} => 20})

      {:ok, result} = ModBoss.read(schema, [:safe, :latch], read_func(device))
      assert %{safe: 10, latch: 20} = result
    end

    test "write-only mappings are not included in gap reads" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 0..1, :group_1
          holding_register 2..3, :write_only, mode: :w
          holding_register 4..5, :group_2
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})
      values = Enum.into(0..5, %{}, fn i -> {{:holding_register, i}, i} end)
      set_objects(device, values)

      # Write-only mapping in the gap means the gap can't be bridged as a single read
      {:ok, result} = ModBoss.read(schema, [:group_1, :group_2], read_func(device), max_gap: 4)

      assert %{group_1: [0, 1], group_2: [4, 5]} = result
      assert 2 = get_read_count(device)
    end

    test "debug mode returns a map of mapping details for a singular read" do
      device = start_supervised!({Agent, fn -> @initial_state end})
      encode_and_set(device, FakeSchema, foo: 123)

      assert {:ok,
              %{
                type: :holding_register,
                address_range: 1..1,
                as: {ModBoss.Encoding, :raw},
                mode: :r,
                gap_safe: true,
                encoded_value: 123,
                value: 123
              }} = ModBoss.read(FakeSchema, :foo, read_func(device), debug: true)
    end

    test "debug mode returns a map of mapping details for a plural read" do
      device = start_supervised!({Agent, fn -> @initial_state end})
      encode_and_set(device, FakeSchema, foo: 11, bar: 22)

      assert {:ok,
              %{
                foo: %{
                  type: :holding_register,
                  address_range: 1..1,
                  as: {ModBoss.Encoding, :raw},
                  mode: :r,
                  gap_safe: true,
                  encoded_value: 11,
                  value: 11
                },
                bar: %{
                  type: :holding_register,
                  address_range: 2..2,
                  as: {ModBoss.Encoding, :raw},
                  mode: :r,
                  gap_safe: true,
                  encoded_value: 22,
                  value: 22
                }
              }} = ModBoss.read(FakeSchema, [:foo, :bar], read_func(device), debug: true)
    end

    test "debug mode with decode: false omits value and includes encoded_value" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :flag, as: :boolean
        end

        def decode_boolean(0), do: {:ok, false}
        def decode_boolean(1), do: {:ok, true}
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 1
      })

      assert {:ok, result} =
               ModBoss.read(schema, :flag, read_func(device), debug: true, decode: false)

      assert %{
               type: :holding_register,
               address_range: 1..1,
               as: {^schema, :boolean},
               mode: :r,
               gap_safe: true,
               encoded_value: 1
             } = result

      refute Map.has_key?(result, :value)
    end

    test "debug mode reports `gap_safe: false` for a mapping that's unsupported for the context" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :conditional, if: fn _ -> false end
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      assert {:ok, %{gap_safe: false}} =
               ModBoss.read(schema, :conditional, read_func(device),
                 debug: true,
                 context: %{supported: false}
               )
    end

    test "debug mode with :all returns a map of all readable mapping details" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :alpha
          holding_register 2, :beta, mode: :w
          input_register 300, :gamma
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 42,
        {:input_register, 300} => 99
      })

      assert {:ok,
              %{
                alpha: %{
                  type: :holding_register,
                  address_range: 1..1,
                  as: {ModBoss.Encoding, :raw},
                  mode: :r,
                  gap_safe: true,
                  encoded_value: 42,
                  value: 42
                },
                gamma: %{
                  type: :input_register,
                  address_range: 300..300,
                  as: {ModBoss.Encoding, :raw},
                  mode: :r,
                  gap_safe: true,
                  encoded_value: 99,
                  value: 99
                }
              }} = ModBoss.read(schema, :all, read_func(device), debug: true)
    end

    test "debug mode shows encoded register values alongside the decoded value" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 10..13, :model_name, as: {ModBoss.Encoding, :ascii}
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 10} => 21587,
        {:holding_register, 11} => 13104,
        {:holding_register, 12} => 12336,
        {:holding_register, 13} => 0
      })

      assert {:ok,
              %{
                type: :holding_register,
                address_range: 10..13,
                as: {ModBoss.Encoding, :ascii},
                mode: :r,
                gap_safe: true,
                encoded_value: [21587, 13104, 12336, 0],
                value: "TS3000"
              }} = ModBoss.read(schema, :model_name, read_func(device), debug: true)
    end

    test "max_attempts retries on error and succeeds" do
      device = start_supervised!({Agent, fn -> @initial_state end})
      encode_and_set(device, FakeSchema, foo: 42)

      flaky_read = flakify(read_func(device), fn -> {:error, "flaky"} end, flakes: 2)

      assert {:ok, 42} = ModBoss.read(FakeSchema, :foo, flaky_read, max_attempts: 3)
    end

    test "max_attempts returns error when all attempts exhausted" do
      device = start_supervised!({Agent, fn -> @initial_state end})
      encode_and_set(device, FakeSchema, foo: 42)

      flaky_read = flakify(read_func(device), fn -> {:error, "flaky"} end, flakes: 2)

      assert {:error, error} = ModBoss.read(FakeSchema, :foo, flaky_read, max_attempts: 2)

      assert error == %ModBoss.ReadError{
               schema: FakeSchema,
               object_type: :holding_register,
               starting_address: 1,
               address_count: 1,
               attempts: 2,
               reason: "flaky"
             }

      assert Exception.message(error) ==
               "Failed to read 1 :holding_register object(s) starting at address 1 after 2 attempt(s). flaky"
    end

    test "max_attempts retries are per-callback, not per-operation" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :alpha
          coil 100, :bravo
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      set_objects(device, %{
        {:holding_register, 1} => 10,
        {:coil, 100} => 1
      })

      flaky_read = flakify(read_func(device), fn -> {:error, "flaky"} end, flakes: 1)

      # This is 2 batches (due to different objects types) that will each fail once
      # before succeeding. This means we'll make 2 attempts for each batch (4 total).
      assert {:ok, %{alpha: 10, bravo: 1}} =
               ModBoss.read(schema, [:alpha, :bravo], flaky_read, max_attempts: 2)
    end

    test "max_attempts does not retry on raise" do
      call_count = start_supervised!({Agent, fn -> 0 end})

      boom_func = fn _type, _addr, _count ->
        Agent.update(call_count, &(&1 + 1))
        raise "boom!"
      end

      assert_raise RuntimeError, "boom!", fn ->
        ModBoss.read(FakeSchema, :foo, boom_func, max_attempts: 3)
      end

      assert Agent.get(call_count, & &1) == 1
    end

    test "max_attempts raises on invalid values" do
      device = start_supervised!({Agent, fn -> @initial_state end})

      assert_raise ArgumentError, fn ->
        ModBoss.read(FakeSchema, :foo, read_func(device), max_attempts: 0)
      end

      assert_raise ArgumentError, fn ->
        ModBoss.read(FakeSchema, :foo, read_func(device), max_attempts: -1)
      end

      assert_raise ArgumentError, fn ->
        ModBoss.read(FakeSchema, :foo, read_func(device), max_attempts: "foo")
      end
    end
  end

  describe "ModBoss.write/4" do
    test "writes objects referenced by human-readable names from map" do
      device = start_supervised!({Agent, fn -> @initial_state end})
      :ok = ModBoss.write(FakeSchema, %{baz: 1, corge: 1234}, write_func(device))
      assert %{{:holding_register, 3} => 1, {:holding_register, 15} => 1234} = get_objects(device)
    end

    test "writes objects referenced by human-readable names from keyword" do
      device = start_supervised!({Agent, fn -> @initial_state end})
      :ok = ModBoss.write(FakeSchema, [baz: 1, corge: 1234], write_func(device))
      assert %{{:holding_register, 3} => 1, {:holding_register, 15} => 1234} = get_objects(device)
    end

    test "raises if any mapping names are unrecognized" do
      assert_raise ArgumentError,
                   "Unknown mapping(s) :foobar, :bazqux for ModBossTest.FakeSchema.",
                   fn ->
                     ModBoss.write(FakeSchema, %{foobar: 1, bazqux: 2}, unreachable_callback())
                   end
    end

    test "raises unless all mappings are declared writable" do
      device = start_supervised!({Agent, fn -> @initial_state end})

      initial_values = %{
        {:holding_register, 1} => 0,
        {:holding_register, 2} => 0,
        {:holding_register, 3} => 0
      }

      set_objects(device, initial_values)

      assert_raise ArgumentError,
                   "ModBoss Mapping(s) :foo, :bar in ModBossTest.FakeSchema are not writable.",
                   fn ->
                     ModBoss.write(FakeSchema, %{foo: 1, bar: 2, baz: 3}, write_func(device))
                   end

      assert get_objects(device) == initial_values

      assert :ok = ModBoss.write(FakeSchema, %{baz: 3}, write_func(device))
      assert get_objects(device) == Map.put(initial_values, {:holding_register, 3}, 3)
    end

    Enum.each(@writeable_types, fn object_type ->
      test "skips writes to unsupported conditional #{object_type} mappings" do
        schema = unique_module()

        Code.compile_string("""
        defmodule #{schema} do
          use ModBoss.Schema

          schema do
            #{unquote(object_type)} 1, :always_writable, mode: :w
            #{unquote(object_type)} 2, :conditional, mode: :w, if: fn ctx -> ctx.supported end
          end
        end
        """)

        device = start_supervised!({Agent, fn -> @initial_state end})

        assert :ok =
                 ModBoss.write(schema, %{always_writable: 1, conditional: 1}, write_func(device),
                   context: %{supported: false}
                 )

        assert %{
                 {unquote(object_type), 1} => 1
               } == get_objects(device)

        assert :ok =
                 ModBoss.write(schema, %{always_writable: 1, conditional: 1}, write_func(device),
                   context: %{supported: true}
                 )

        assert %{
                 {unquote(object_type), 1} => 1,
                 {unquote(object_type), 2} => 1
               } == get_objects(device)
      end
    end)

    test "raises when a conditional write mapping's `:if` callback returns an invalid value" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 2, :conditional, mode: :w, if: fn _ -> :maybe end
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      assert_raise RuntimeError, ~r/Invalid return from conditional evaluation/, fn ->
        ModBoss.write(schema, %{conditional: 4}, write_func(device), context: %{})
      end
    end

    test "raises when a conditional write mapping's `:if` callback doesn't handle the given context" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 2, :new_feature, mode: :w, if: :supported?
        end

        def supported?(%{firmware_version: v}), do: v >= 2
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      assert_raise RuntimeError, ~r/Conditional evaluation of `:new_feature` failed/, fn ->
        ModBoss.write(schema, [new_feature: 4], write_func(device))
      end
    end

    test "treats `{false, custom_value}` as unsupported for conditional write mappings" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :always_writable, mode: :w
          holding_register 2, :conditional, mode: :w, if: fn _ -> {false, :custom_value} end
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      assert :ok =
               ModBoss.write(
                 schema,
                 %{always_writable: 1, conditional: 2},
                 write_func(device)
               )

      assert %{{:holding_register, 1} => 1} = get_objects(device)
      refute Map.has_key?(get_objects(device), {:holding_register, 2})
    end

    test "does not encode values for unsupported conditional mappings" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :always_writable, mode: :w
          holding_register 2, :conditional, mode: :w, as: :scaled, if: fn ctx -> ctx.supported end
        end

        def encode_scaled(value, _metadata) when is_number(value), do: {:ok, value * 10}
        def encode_scaled(_value, _metadata), do: {:error, "must be a number"}
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      assert :ok =
               ModBoss.write(
                 schema,
                 %{always_writable: 1, conditional: :invalid_value},
                 write_func(device),
                 context: %{supported: false}
               )

      assert %{{:holding_register, 1} => 1} = get_objects(device)
      refute Map.has_key?(get_objects(device), {:holding_register, 2})
    end

    test "writes named mappings that span more than one address" do
      device = start_supervised!({Agent, fn -> @initial_state end})
      :ok = ModBoss.write(FakeSchema, %{qux: [0, 10, 20], quux: [-1, -2]}, write_func(device))

      assert %{
               {:holding_register, 10} => 0,
               {:holding_register, 11} => 10,
               {:holding_register, 12} => 20,
               {:holding_register, 13} => -1,
               {:holding_register, 14} => -2
             } = get_objects(device)
    end

    test "encodes values per the `:as` option" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema
        alias ModBoss.Encoding

        schema do
          # Assumes the function lives in the current module…
          holding_register 1, :yep, as: :boolean, mode: :w
          holding_register 2, :nope, as: :boolean, mode: :w

          # Can explicitly specify the module
          holding_register 3..5, :text, as: {Encoding, :ascii}, mode: :w
        end

        def encode_boolean(false), do: {:ok, 0}
        def encode_boolean(true), do: {:ok, 1}
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      :ok = ModBoss.write(schema, %{yep: true, nope: false, text: "Oh wow"}, write_func(device))

      assert %{
               {:holding_register, 1} => 1,
               {:holding_register, 2} => 0,
               {:holding_register, 3} => 20328,
               {:holding_register, 4} => 8311,
               {:holding_register, 5} => 28535
             } = get_objects(device)
    end

    test "context option flows through to encode metadata" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :temp, as: :contextual, mode: :w
        end

        def encode_contextual(value, metadata) do
          case metadata.context do
            %{unit: :celsius} -> {:ok, value}
            %{unit: :fahrenheit} -> {:ok, round((value - 32) * 5 / 9)}
          end
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      :ok = ModBoss.write(schema, %{temp: 212}, write_func(device), context: %{unit: :fahrenheit})
      assert %{{:holding_register, 1} => 100} = get_objects(device)
    end

    test "context defaults to an empty map in encode metadata when not provided" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :temp, as: :check_context, mode: :w
        end

        def encode_check_context(value, metadata) do
          {:ok, {value, metadata.context}}
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      :ok = ModBoss.write(schema, %{temp: 42}, write_func(device))
      assert %{{:holding_register, 1} => {42, %{}}} = get_objects(device)
    end

    test "supports encode functions with arity 2 (with metadata)" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :temp, as: :scaled, mode: :w
        end

        def encode_scaled(value, metadata) do
          if metadata.name == :temp do
            {:ok, value * 10}
          else
            {:error, "unexpected name"}
          end
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      :ok = ModBoss.write(schema, %{temp: 5}, write_func(device))
      assert %{{:holding_register, 1} => 50} = get_objects(device)
    end

    test "supports external encode functions with arity 2 (with metadata)" do
      encoder_module = unique_module()
      schema = unique_module()

      Code.compile_string("""
      defmodule #{encoder_module} do
        def encode_scaled(value, metadata) do
          if metadata.name == :temp do
            {:ok, value * 10}
          else
            {:error, "unexpected name"}
          end
        end
      end
      """)

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :temp, as: {#{encoder_module}, :scaled}, mode: :w
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      :ok = ModBoss.write(schema, %{temp: 5}, write_func(device))
      assert %{{:holding_register, 1} => 50} = get_objects(device)
    end

    test "supports encode functions with arity 1 (no metadata)" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :yep, as: :boolean, mode: :w
          holding_register 2, :nope, as: :boolean, mode: :w
        end

        def encode_boolean(true), do: {:ok, 1}
        def encode_boolean(false), do: {:ok, 0}
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      :ok = ModBoss.write(schema, %{yep: true, nope: false}, write_func(device))

      assert %{
               {:holding_register, 1} => 1,
               {:holding_register, 2} => 0
             } = get_objects(device)
    end

    test "supports external encode functions with arity 1 (no metadata)" do
      encoder_module = unique_module()
      schema = unique_module()

      Code.compile_string("""
      defmodule #{encoder_module} do
        def encode_toggle(:on), do: {:ok, 1}
        def encode_toggle(:off), do: {:ok, 0}
      end
      """)

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :switch, as: {#{encoder_module}, :toggle}, mode: :w
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      :ok = ModBoss.write(schema, %{switch: :on}, write_func(device))

      assert %{{:holding_register, 1} => 1} = get_objects(device)
    end

    test "raises error when external encode function has both arities" do
      encoder_module = unique_module()
      schema = unique_module()

      Code.compile_string("""
      defmodule #{encoder_module} do
        def encode_toggle(:on, _meta), do: {:ok, 1}
        def encode_toggle(:on), do: {:ok, 1}
      end
      """)

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :switch, as: {#{encoder_module}, :toggle}, mode: :w
        end
      end
      """)

      assert_raise EncodeError, ~r{encode_toggle/1 or encode_toggle/2, but not both}, fn ->
        ModBoss.write(schema, %{switch: :on}, unreachable_callback())
      end
    end

    test "raises error when external encode function has neither arity" do
      encoder_module = unique_module()
      schema = unique_module()

      Code.compile_string("""
      defmodule #{encoder_module} do
        # No encode_toggle function defined at all
      end
      """)

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :switch, as: {#{encoder_module}, :toggle}, mode: :w
        end
      end
      """)

      assert_raise EncodeError,
                   "Failed to encode :switch. Expected #{inspect(encoder_module)} to define encode_toggle/1 or encode_toggle/2.",
                   fn ->
                     ModBoss.write(schema, %{switch: :on}, unreachable_callback())
                   end
    end

    test "accepts any error reason from an encode function" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo, as: :thing, mode: :w
        end

        def encode_thing(_value, metadata), do: {:error, metadata.context.error_reason}
      end
      """)

      for reason <- @error_reasons do
        assert {:error, error} =
                 ModBoss.write(schema, [foo: 1], unreachable_callback(),
                   context: %{error_reason: reason}
                 )

        assert error == %EncodeError{schema: schema, name: :foo, value: 1, reason: reason}
      end
    end

    test "raises when an encode function returns something other than an ok/error tuple" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo, as: :thing, mode: :w
        end

        def encode_thing(_value), do: :oops
      end
      """)

      assert_raise EncodeError,
                   "Failed to encode :foo. Expected {:ok, term} or {:error, term}, got :oops.",
                   fn ->
                     ModBoss.write(schema, [foo: 1], unreachable_callback())
                   end
    end

    test "raises an error if the number of values doesn't match the number of mapped addresses" do
      assert_raise EncodeError,
                   "Failed to encode :qux. Encoded value [100, 200] does not match the number of mapped addresses.",
                   fn ->
                     ModBoss.write(FakeSchema, %{qux: [100, 200]}, unreachable_callback())
                   end
    end

    test "batches contiguous writes for each object type up to the Modbus protocol's maximum" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1..122, :holding_1, mode: :w
          holding_register 123, :holding_123, mode: :w
          holding_register 124, :holding_124, mode: :w

          coil 1001..2967, :coil_1001, mode: :w
          coil 2968, :coil_2968, mode: :w
          coil 2969, :coil_2969, mode: :w
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      single_batch = %{holding_1: values(122), holding_123: 1}
      double_double = %{holding_1: values(122), holding_123: 1, holding_124: 1}

      assert :ok = ModBoss.write(schema, single_batch, write_func(device))
      assert 1 = get_write_count(device)

      assert :ok = ModBoss.write(schema, double_double, write_func(device))
      assert 2 = get_write_count(device)

      single_batch = %{coil_1001: values(1967), coil_2968: 1}
      double_batch = %{coil_1001: values(1967), coil_2968: 1, coil_2969: 1}

      assert :ok = ModBoss.write(schema, single_batch, write_func(device))
      assert 1 = get_write_count(device)

      assert :ok = ModBoss.write(schema, double_batch, write_func(device))
      assert 2 = get_write_count(device)
    end

    test "writes mappings of different object types separately" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :holding_1, mode: :w
          holding_register 2, :holding_2, mode: :w

          coil 101, :coil_1, mode: :w
          coil 102, :coil_2, mode: :w
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      values = %{holding_1: 1, holding_2: 2, coil_1: 3, coil_2: 4}
      :ok = ModBoss.write(schema, values, write_func(device))

      assert 2 == get_write_count(device)

      assert %{
               {:holding_register, 1} => 1,
               {:holding_register, 2} => 2,
               {:coil, 101} => 3,
               {:coil, 102} => 4
             } = get_objects(device)
    end

    test "doesn't split writes for a single mapping across batches" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema, max_batch_writes: %{holding_register: 2, coil: 2}

        schema do
          holding_register 1, :holding_foo, mode: :w
          holding_register 2..3, :holding_bar, mode: :w
          holding_register 4, :holding_baz, mode: :w

          coil 9, :coil_foo, mode: :w
          coil 10..11, :coil_bar, mode: :w
          coil 12, :coil_baz, mode: :w
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      assert :ok =
               ModBoss.write(
                 schema,
                 %{
                   holding_foo: 1,
                   holding_bar: [1, 1],
                   holding_baz: 1
                 },
                 write_func(device)
               )

      assert 3 = get_write_count(device)

      assert :ok =
               ModBoss.write(
                 schema,
                 %{
                   coil_foo: 1,
                   coil_bar: [1, 1],
                   coil_baz: 1
                 },
                 write_func(device)
               )

      assert 3 = get_write_count(device)
    end

    test "doesn't batch writes across address gaps" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo, mode: :rw
          holding_register 2, :filler, mode: :rw
          holding_register 3, :bar, mode: :rw
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      :ok = ModBoss.write(schema, %{foo: 10, bar: 50}, write_func(device))

      assert 2 = get_write_count(device)
      assert %{{:holding_register, 1} => 10, {:holding_register, 3} => 50} = get_objects(device)
    end

    test "accepts `:max_batch` scalar to override the compiled batch size for all types" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema, max_batch_writes: [holding_register: 2, coil: 2]

        schema do
          holding_register 1, :holding_1, mode: :w
          holding_register 2, :holding_2, mode: :w
          holding_register 3, :holding_3, mode: :w

          coil 1, :coil_1, mode: :w
          coil 2, :coil_2, mode: :w
          coil 3, :coil_3, mode: :w
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      values = [holding_1: 1, holding_2: 1, holding_3: 1, coil_1: 1, coil_2: 1, coil_3: 1]

      assert :ok = ModBoss.write(schema, values, write_func(device))
      assert 4 = get_write_count(device)

      assert :ok = ModBoss.write(schema, values, write_func(device), max_batch: 3)
      assert 2 = get_write_count(device)

      assert :ok = ModBoss.write(schema, values, write_func(device), max_batch: 1)
      assert 6 = get_write_count(device)
    end

    test "accepts `:max_batch` per type, falling back to the compiled batch size" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema, max_batch_writes: [holding_register: 2, coil: 2]

        schema do
          holding_register 1, :holding_1, mode: :w
          holding_register 2, :holding_2, mode: :w
          holding_register 3, :holding_3, mode: :w

          coil 1, :coil_1, mode: :w
          coil 2, :coil_2, mode: :w
          coil 3, :coil_3, mode: :w
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      values = [holding_1: 1, holding_2: 1, holding_3: 1, coil_1: 1, coil_2: 1, coil_3: 1]

      assert :ok =
               ModBoss.write(schema, values, write_func(device), max_batch: [holding_register: 3])

      assert 3 = get_write_count(device)

      assert :ok = ModBoss.write(schema, values, write_func(device), max_batch: %{coil: 1})
      assert 5 = get_write_count(device)
    end

    test "raises when a mapping exceeds the runtime `:max_batch`" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1..3, :foo, mode: :w
        end
      end
      """)

      device = start_supervised!({Agent, fn -> @initial_state end})

      assert_raise ArgumentError, ~r/exceeds the max write batch size of 2/, fn ->
        ModBoss.write(schema, [foo: [1, 2, 3]], write_func(device), max_batch: 2)
      end
    end

    test "raises when a name is repeated" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo, mode: :w
        end
      end
      """)

      assert_raise ArgumentError, "Duplicate mapping(s) :foo for #{inspect(schema)}.", fn ->
        ModBoss.write(schema, [foo: 1, foo: 2], unreachable_callback())
      end
    end

    test "raises when `:max_batch` is invalid" do
      invalid = [
        0,
        -1,
        1.5,
        "nope",
        [holding_register: 0],
        %{coil: "nope"},
        [input_register: 1],
        [coil: 1, coil: 2],
        124,
        [holding_register: 124],
        [coil: 1969]
      ]

      for max_batch <- invalid do
        assert_raise ArgumentError, ~r/Invalid max_batch/, fn ->
          ModBoss.write(FakeSchema, [baz: 99], unreachable_callback(), max_batch: max_batch)
        end
      end
    end

    test "raises on duplicate opts" do
      assert_raise ArgumentError, ~r/duplicate keys \[:max_attempts\]/, fn ->
        ModBoss.write(FakeSchema, [baz: 99], unreachable_callback(),
          max_attempts: 1,
          max_attempts: 2
        )
      end
    end

    test "raises on unrecognized opts" do
      assert_raise ArgumentError, ~r/unknown keys \[:max_gap\]/, fn ->
        ModBoss.write(FakeSchema, [baz: 99], unreachable_callback(), max_gap: 5)
      end
    end

    test "raises when `:context` isn't a map" do
      assert_raise ArgumentError, ~r/Invalid option \[context: \[a: 1\]\]/, fn ->
        ModBoss.write(FakeSchema, [baz: 99], unreachable_callback(), context: [a: 1])
      end
    end

    test "max_attempts retries on error and succeeds" do
      device = start_supervised!({Agent, fn -> @initial_state end})

      flaky_write = flakify(write_func(device), fn -> {:error, "flaky"} end, flakes: 2)

      :ok = ModBoss.write(FakeSchema, [baz: 99], flaky_write, max_attempts: 3)
      assert %{{:holding_register, 3} => 99} = get_objects(device)
    end

    test "max_attempts returns error when all attempts exhausted" do
      device = start_supervised!({Agent, fn -> @initial_state end})

      flaky_write = flakify(write_func(device), fn -> {:error, "flaky"} end, flakes: 2)

      assert {:error, error} =
               ModBoss.write(FakeSchema, [baz: 99], flaky_write, max_attempts: 2)

      assert error == %ModBoss.WriteError{
               schema: FakeSchema,
               object_type: :holding_register,
               starting_address: 3,
               address_count: 1,
               attempts: 2,
               reason: "flaky"
             }

      assert Exception.message(error) ==
               "Failed to write 1 :holding_register object(s) starting at address 3 after 2 attempt(s). flaky"
    end

    test "max_attempts does not retry on raise" do
      call_count = start_supervised!({Agent, fn -> 0 end})

      kaboom_func = fn _type, _addr, _values ->
        Agent.update(call_count, &(&1 + 1))
        raise "kaboom!"
      end

      assert_raise RuntimeError, "kaboom!", fn ->
        ModBoss.write(FakeSchema, [baz: 99], kaboom_func, max_attempts: 3)
      end

      assert Agent.get(call_count, & &1) == 1
    end

    test "max_attempts raises on invalid values" do
      device = start_supervised!({Agent, fn -> @initial_state end})

      assert_raise ArgumentError, fn ->
        ModBoss.write(FakeSchema, [baz: 99], write_func(device), max_attempts: 0)
      end

      assert_raise ArgumentError, fn ->
        ModBoss.write(FakeSchema, [baz: 99], write_func(device), max_attempts: -1)
      end
    end
  end

  describe "ModBoss.encode/2" do
    test "translates values from a Keyword List per the schema" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema
        alias ModBoss.Encoding

        schema do
          holding_register 1, :foo, as: {Encoding, :boolean}
          holding_register 2, :bar, as: {Encoding, :boolean}
          holding_register 3..4, :baz, as: {Encoding, :ascii}
          input_register 100, :qux
          coil 101, :quux
          discrete_input 102, :corge
        end
      end
      """)

      assert {:ok,
              %{
                {:holding_register, 1} => 1,
                {:holding_register, 2} => 0,
                {:holding_register, 3} => 22383,
                {:holding_register, 4} => 30497,
                {:input_register, 100} => 3,
                {:coil, 101} => 2,
                {:discrete_input, 102} => 1
              }} =
               ModBoss.encode(schema,
                 foo: true,
                 bar: false,
                 baz: "Wow!",
                 qux: 3,
                 quux: 2,
                 corge: 1
               )
    end

    test "translates values from a map per the schema" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema
        alias ModBoss.Encoding

        schema do
          holding_register 1, :foo, as: {Encoding, :boolean}
          holding_register 2, :bar, as: {Encoding, :boolean}
          holding_register 3..4, :baz, as: {Encoding, :ascii}
          input_register 100, :qux
          coil 101, :quux
          discrete_input 102, :corge
        end
      end
      """)

      assert {:ok,
              %{
                {:holding_register, 1} => 1,
                {:holding_register, 2} => 0,
                {:holding_register, 3} => 22383,
                {:holding_register, 4} => 30497,
                {:input_register, 100} => 3,
                {:coil, 101} => 2,
                {:discrete_input, 102} => 1
              }} =
               ModBoss.encode(schema, %{
                 foo: true,
                 bar: false,
                 baz: "Wow!",
                 qux: 3,
                 quux: 2,
                 corge: 1
               })
    end

    test "context option flows through to encode metadata" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :temp, as: :contextual, mode: :rw
        end

        def encode_contextual(value, metadata) do
          case metadata.context do
            %{unit: :fahrenheit} -> {:ok, round((value - 32) * 5 / 9)}
            _ -> {:ok, value}
          end
        end

        def decode_contextual(value), do: {:ok, value}
      end
      """)

      assert {:ok, %{{:holding_register, 1} => 100}} =
               ModBoss.encode(schema, [temp: 212], context: %{unit: :fahrenheit})
    end

    test "raises if any mapping names are unrecognized" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2, :bar
        end
      end
      """)

      assert_raise ArgumentError, "Unknown mapping(s) :baz for #{inspect(schema)}.", fn ->
        ModBoss.encode(schema, %{foo: 1, bar: 2, baz: 3})
      end

      assert {:ok, _encoded_values} = ModBoss.encode(schema, %{foo: 1, bar: 2})
    end

    test "returns an EncodeError when an encode function returns an error" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo, as: :thing, mode: :w
        end

        def encode_thing(_value), do: {:error, "too big"}
      end
      """)

      assert {:error, error} = ModBoss.encode(schema, foo: 1)
      assert error == %EncodeError{schema: schema, name: :foo, value: 1, reason: "too big"}
    end

    test "skips encoding unsupported conditional mappings" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo
          holding_register 2, :bar, mode: :w, if: fn ctx -> ctx.supported end
        end
      end
      """)

      assert {:ok, %{{:holding_register, 1} => 10}} ==
               ModBoss.encode(schema, %{foo: 10, bar: 20}, context: %{supported: false})

      assert {:ok, %{{:holding_register, 1} => 10, {:holding_register, 2} => 20}} ==
               ModBoss.encode(schema, %{foo: 10, bar: 20}, context: %{supported: true})
    end

    test "raises on duplicate opts" do
      assert_raise ArgumentError, ~r/duplicate keys \[:context\]/, fn ->
        ModBoss.encode(FakeSchema, [], context: %{}, context: %{})
      end
    end

    test "raises on unrecognized opts" do
      assert_raise ArgumentError, ~r/unknown keys \[:max_batch\]/, fn ->
        ModBoss.encode(FakeSchema, [], max_batch: 5)
      end
    end

    test "raises when `:context` isn't a map" do
      assert_raise ArgumentError, ~r/Invalid option \[context: \[a: 1\]\]/, fn ->
        ModBoss.encode(FakeSchema, [], context: [a: 1])
      end
    end
  end

  describe "ModBoss.mappings/2" do
    test "returns every mapping, sorted by object type (in Modbus order), then address" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 10..12, :hr_range
          holding_register 2, :hr_single
          input_register 5, :ir
          discrete_input 7, :di
          coil 3, :coil_b
          coil 1, :coil_a
        end
      end
      """)

      assert ModBoss.mappings(schema) == [
               %ModBoss.Mapping{name: :coil_a, type: :coil, addresses: 1..1, supported: true},
               %ModBoss.Mapping{name: :coil_b, type: :coil, addresses: 3..3, supported: true},
               %ModBoss.Mapping{
                 name: :di,
                 type: :discrete_input,
                 addresses: 7..7,
                 supported: true
               },
               %ModBoss.Mapping{
                 name: :ir,
                 type: :input_register,
                 addresses: 5..5,
                 supported: true
               },
               %ModBoss.Mapping{
                 name: :hr_single,
                 type: :holding_register,
                 addresses: 2..2,
                 supported: true
               },
               %ModBoss.Mapping{
                 name: :hr_range,
                 type: :holding_register,
                 addresses: 10..12,
                 supported: true
               }
             ]
    end

    test "evaluates `:if` conditions against `:context` to determine support" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :always
          holding_register 2, :when_enabled, if: fn context -> context.enabled end
          holding_register 3, :never, if: fn _context -> false end
          holding_register 4, :custom_value, if: fn _context -> {false, :n_a} end
        end
      end
      """)

      supported = fn context ->
        schema
        |> ModBoss.mappings(context: context)
        |> Enum.map(&{&1.name, &1.supported})
      end

      assert supported.(%{enabled: true}) == [
               always: true,
               when_enabled: true,
               never: false,
               custom_value: false
             ]

      assert supported.(%{enabled: false}) == [
               always: true,
               when_enabled: false,
               never: false,
               custom_value: false
             ]
    end

    test "evaluates `:if` conditions against an empty context by default" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo, if: fn context -> context == %{} end
        end
      end
      """)

      assert [%ModBoss.Mapping{supported: true}] = ModBoss.mappings(schema)
    end

    test "raises on duplicate opts" do
      assert_raise ArgumentError, ~r/duplicate keys \[:context\]/, fn ->
        ModBoss.mappings(FakeSchema, context: %{}, context: %{})
      end
    end

    test "raises on unrecognized opts" do
      assert_raise ArgumentError, ~r/unknown keys \[:max_gap\]/, fn ->
        ModBoss.mappings(FakeSchema, max_gap: 5)
      end
    end

    test "raises when `:context` isn't a map" do
      assert_raise ArgumentError, ~r/Invalid option \[context: \[a: 1\]\]/, fn ->
        ModBoss.mappings(FakeSchema, context: [a: 1])
      end
    end
  end

  describe "ModBoss.decode/3" do
    test "decodes objects into values keyed by mapping name" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema
        alias ModBoss.Encoding

        schema do
          holding_register 1, :flag, as: {Encoding, :boolean}
          holding_register 2..3, :label, as: {Encoding, :ascii}
          input_register 1, :raw
        end
      end
      """)

      objects = %{
        {:holding_register, 1} => 1,
        {:holding_register, 2} => 18537,
        {:holding_register, 3} => 8448,
        {:input_register, 1} => 42
      }

      assert ModBoss.decode(schema, objects) == {:ok, %{flag: true, label: "Hi!", raw: 42}}
    end

    test "returns an empty map when given no objects" do
      assert ModBoss.decode(FakeSchema, %{}) == {:ok, %{}}
    end

    test "decodes write-only mappings" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :setpoint, as: :tenths, mode: :w
        end

        def encode_tenths(value), do: {:ok, round(value * 10)}
        def decode_tenths(value), do: {:ok, value / 10}
      end
      """)

      assert ModBoss.decode(schema, %{{:holding_register, 1} => 725}) == {:ok, %{setpoint: 72.5}}
    end

    test "passes `:context` to 2-arity decode functions" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo, as: :scaled
        end

        def decode_scaled(value, metadata), do: {:ok, value * metadata.context.scale}
      end
      """)

      assert ModBoss.decode(schema, %{{:holding_register, 1} => 3}, context: %{scale: 10}) ==
               {:ok, %{foo: 30}}
    end

    test "returns unsupported mappings without decoding them, as read/4 does" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo, if: fn context -> context.has_foo end
          holding_register 2, :bar, if: fn _ -> {false, :n_a} end
        end
      end
      """)

      objects = %{{:holding_register, 1} => 1, {:holding_register, 2} => 2}

      assert ModBoss.decode(schema, objects, context: %{has_foo: false}) ==
               {:ok, %{foo: nil, bar: :n_a}}

      assert ModBoss.decode(schema, objects, context: %{has_foo: true}) ==
               {:ok, %{foo: 1, bar: :n_a}}
    end

    test "raises if any objects don't belong to a mapping" do
      objects = %{
        {:holding_register, 1} => 1,
        {:holding_register, 98} => 2,
        {:holding_register, 99} => 3
      }

      assert_raise ArgumentError,
                   "Unknown object(s) {:holding_register, 98}, {:holding_register, 99} for ModBossTest.FakeSchema.",
                   fn -> ModBoss.decode(FakeSchema, objects) end
    end

    test "raises if any objects are malformed" do
      for object <- [
            {:holding_registers, 1},
            {:holding_register, "1"},
            {:holding_register, -1},
            :foo
          ] do
        message =
          "Invalid object #{inspect(object)}. Expected {type, address} where type is one of " <>
            "[:coil, :discrete_input, :input_register, :holding_register] and address is a non-negative integer."

        assert_raise ArgumentError, message, fn -> ModBoss.decode(FakeSchema, %{object => 1}) end
      end
    end

    test "raises if only some of a mapping's objects are provided" do
      objects = %{{:holding_register, 10} => 1}

      assert_raise ArgumentError,
                   "Missing object(s) {:holding_register, 11}, {:holding_register, 12} for mapping :qux in ModBossTest.FakeSchema.",
                   fn -> ModBoss.decode(FakeSchema, objects) end
    end

    test "returns a DecodeError when a decode function returns an error" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo, as: :thing
        end

        def decode_thing(_value), do: {:error, "nope"}
      end
      """)

      assert ModBoss.decode(schema, %{{:holding_register, 1} => 5}) ==
               {:error, %DecodeError{schema: schema, name: :foo, value: 5, reason: "nope"}}
    end

    test "raises a DecodeError for a write-only mapping without a decode function" do
      schema = unique_module()

      Code.compile_string("""
      defmodule #{schema} do
        use ModBoss.Schema

        schema do
          holding_register 1, :foo, as: :thing, mode: :w
        end

        def encode_thing(value), do: {:ok, value}
      end
      """)

      assert_raise DecodeError,
                   "Failed to decode :foo. Expected #{inspect(schema)} to define decode_thing/1 or decode_thing/2.",
                   fn -> ModBoss.decode(schema, %{{:holding_register, 1} => 5}) end
    end

    test "raises on duplicate opts" do
      assert_raise ArgumentError, ~r/duplicate keys \[:context\]/, fn ->
        ModBoss.decode(FakeSchema, %{}, context: %{}, context: %{})
      end
    end

    test "raises on unrecognized opts" do
      assert_raise ArgumentError, ~r/unknown keys \[:decode\]/, fn ->
        ModBoss.decode(FakeSchema, %{}, decode: false)
      end
    end

    test "raises when `:context` isn't a map" do
      assert_raise ArgumentError, ~r/Invalid option \[context: \[a: 1\]\]/, fn ->
        ModBoss.decode(FakeSchema, %{}, context: [a: 1])
      end
    end
  end

  defp encode_and_set(device, schema, values) do
    {:ok, encoded} = ModBoss.encode(schema, values)
    set_objects(device, encoded)
  end

  defp set_objects(device, %{} = values) when is_pid(device) do
    keys = Map.keys(values)

    if not Enum.all?(keys, &match?({type, addr} when is_atom(type) and is_integer(addr), &1)) do
      raise """
      The fake test device expects {type, address} tuple keys.
      Use set_objects/2 with keys like {:holding_register, 1} or use encode_and_set/3.
      """
    end

    Agent.update(device, fn state ->
      updated_objects = Map.merge(state.objects, values)
      %{state | objects: updated_objects}
    end)
  end

  defp get_objects(device) when is_pid(device) do
    Agent.get(device, fn state -> state.objects end)
  end

  # Getting the write count also resets it
  defp get_write_count(device) when is_pid(device) do
    Agent.get_and_update(device, fn state -> {state.writes, %{state | writes: 0}} end)
  end

  # Getting the read count also resets it
  defp get_read_count(device) when is_pid(device) do
    Agent.get_and_update(device, fn state -> {state.reads, %{state | reads: 0}} end)
  end

  defp unreachable_callback do
    fn _type, _starting_address, _count_or_values -> flunk("callback should not be invoked") end
  end

  # Like read_func/1, but also sends each request to the test process
  defp reporting_read_func(device) when is_pid(device) do
    read = read_func(device)

    fn type, starting_address, count ->
      send(self(), {:read, type, starting_address, count})
      read.(type, starting_address, count)
    end
  end

  defp read_func(device) when is_pid(device) do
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

  defp write_func(device) when is_pid(device) do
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

  defp values(count) do
    for _i <- 1..count do
      1
    end
  end

  defp unique_module do
    name = "#{__MODULE__}#{System.unique_integer([:positive])}"
    Module.concat([name])
  end
end
