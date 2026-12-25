# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# Which kernel verification and the drafter's block get for each number of
# rows, and what the kernels arranged for AMD's Windows driver need. No GPU.
class MuseStepsTest < Minitest::Test
  M = Citri::Engine::MuseGlimmer15::RX7900XTX
  Glimmer = M::MuseGlimmer
  STRIPS = Glimmer::STRIP_FORMAT
  QX = 4096

  # One projection of `rows` outputs for `batch` tokens: its kernel and workgroups.
  def schedule(batch, rows, steps:, packed: true, pair: false)
    graph = Glimmer.allocate
    graph.instance_variable_set(:@batch, batch)
    graph.instance_variable_set(:@packed, packed ? { QX => [batch, 2].max } : {})
    graph.instance_variable_set(:@peak_of, {})
    graph.instance_variable_set(:@fused_stats, {})
    graph.instance_variable_set(:@verify_peaks, { rows => 900 })
    graph.instance_variable_set(:@prompt_dispatches, [])
    args = [0, QX, 8192, 6656, 0, pair ? 64 : 0, 0, 0, 0, rows, 0, 0, 0, 0, 0, 0]
    stats = [26, args[2], 0, 0, 0, 0, 77]
    graph.define_singleton_method(:prompt_kernel) { |name, _| name }
    graph.define_singleton_method(:prompt_operations) { [[1000, 1, args], [0, 1, stats]] }
    chosen = Glimmer.method(:steps?)
    Glimmer.define_singleton_method(:steps?) { steps }
    graph.send(:schedule_verify_projection, STRIPS, pair ? STRIPS : 0, args)
    graph.instance_variable_get(:@prompt_dispatches).map { |name, _, groups, *| [name, groups] }
  ensure
    Glimmer.define_singleton_method(:steps?, chosen) if chosen
  end

  def test_sixteen_rows_run_in_steps_on_amds_windows_driver
    assert_equal [['muse_verify_int8_amd', 6656/32]], schedule(16, 6656, steps: true)
    assert_equal [['muse_verify_swiglu_amd', 19968/16]], schedule(16, 19968, steps: true, pair: true)
  end

  def test_other_drivers_keep_their_kernels
    assert_equal [['muse_verify_int8', 6656/16]], schedule(16, 6656, steps: false)
    assert_equal [['muse_verify_swiglu', 19968/8]], schedule(16, 19968, steps: false, pair: true)
    assert_equal [['muse_rows8', 6656/32]], schedule(8, 6656, steps: false)
  end

  # The steps need the tokens' activations together.
  def test_activations_token_by_token_keep_the_old_kernels
    assert_equal [['muse_verify_int8', 6656/16]], schedule(16, 6656, steps: true, packed: false)
    assert_equal [['muse_verify_swiglu', 19968/8]], schedule(16, 19968, steps: true, packed: false, pair: true)
  end

  def test_eight_rows_run_in_steps_except_gate_and_up
    assert_equal [['muse_rows8_amd', 6656/32]], schedule(8, 6656, steps: true)
    assert_equal [['muse_rows_swiglu8', 19968/32]], schedule(8, 19968, steps: true, pair: true)
  end

  # One projection of a prompt batch of 512 tokens.
  def schedule_prompt(rows, steps:, packed: true, pair: false)
    graph = Glimmer.allocate
    args = [0, QX, 8192, 6656, 640, pair ? 64 : 0, 0, 0, 0, rows, 0, 0, 0, 0, 0, 0]
    stats = [26, args[2], 0, 0, 0, 0, 77]
    { batch: 512, packed: packed ? { QX => 16 } : {}, fused_stats: {}, swiglu_stats: { rows => 900 }, strides: { 900 => rows/16 },
      variants: { [STRIPS, pair ? STRIPS : 0] => 1000 }, prompt_dispatches: [] }.each { |name, value| graph.instance_variable_set("@#{name}", value) }
    graph.define_singleton_method(:prompt_kernel) { |name, _| name }
    graph.define_singleton_method(:prompt_operations) { [[1000, 1, args], [0, 1, stats]] }
    chosen = %i[steps? driver].to_h { |name| [name, Glimmer.method(name)] }
    Glimmer.define_singleton_method(:steps?) { steps }
    Glimmer.define_singleton_method(:driver) { [Glimmer::AMD_ID, 0] }
    graph.send(:schedule_projection, 1000, 1, args)
    graph.instance_variable_get(:@prompt_dispatches).map { |name, params, groups, count| [name, groups, count, params.unpack('L16')[2], params.unpack('L16')[4]] }
  ensure
    chosen&.each { |name, method| Glimmer.define_singleton_method(name, method) }
  end

  # 416 workgroups leave 32 for a fifth turn of the 96 compute units: their
  # rows go in 64 of half the size.
  def test_prompt_projections_run_in_steps_on_amds_windows_driver
    assert_equal [['muse_matrix_steps_amd', 96, 4, 8192, 640], ['muse_matrix_steps_tail_amd', 8, 8, 8192 + 6144, 640 + 384*208*66]], schedule_prompt(6656, steps: true)
    assert_equal [['muse_matrix_steps_amd', 64, 4, 8192, 640]], schedule_prompt(4096, steps: true)
    assert_equal [['muse_matrix_steps_amd', 4, 4, 8192, 640]], schedule_prompt(256, steps: true)
    assert_equal [['muse_matrix_steps_swiglu_amd', 624, 4, 8192, 640]], schedule_prompt(19968, steps: true, pair: true)
  end

  def test_prompt_projections_without_steps_or_with_activations_token_by_token
    [[false, true], [true, false]].each do |steps, packed|
      assert_equal [['muse_matrix_int8_64_amd', 104, 4, 8192, 640]], schedule_prompt(6656, steps: steps, packed: packed)
      assert_equal [['muse_matrix_swiglu_64_amd', 624, 4, 8192, 640]], schedule_prompt(19968, steps: steps, packed: packed, pair: true)
    end
  end

  # A norm unit's four generic ops as one dispatch, for a window of ROWS tokens
  # or, with one, for a decode step: its kernel.
  def norm_kernel(rows, steps:)
    graph = Glimmer.allocate
    first, last = [2, 208, [64]], [0, 26, [33]]
    graph.instance_variable_set(:@norm_units, [[first, last, 4, [64, 128, 192, 256, 320, 384, 1, 2, 6656]]])
    graph.instance_variable_set(:@strides, [64, 192, 256, 384].to_h { |at| [at, 6656] })
    graph.instance_variable_set(:@packed, { 384 => rows })
    graph.define_singleton_method(:prompt_kernel) { |name, *| name }
    chosen = Glimmer.method(:steps?)
    Glimmer.define_singleton_method(:steps?) { steps }
    op, = graph.send(:fuse_norm_units, [first, [0, 1, [12]], [0, 26, [26]], last], rows: rows)
    op[0] == :direct ? op[2][0] : op[0]
  ensure
    Glimmer.define_singleton_method(:steps?, chosen) if chosen
  end

  def test_norm_units_take_one_lane_per_block_on_amds_windows_driver
    [1, 8, 16, 512].each do |rows|
      assert_equal 'muse_norm_scalar_amd', norm_kernel(rows, steps: true)
      assert_equal 'muse_norm_scalar', norm_kernel(rows, steps: false)
    end
  end

  # Kernels without format constants too: with 64 threads the reductions of
  # muse_norm_scalar_amd miss half of the row.
  def test_every_kernel_for_waves_of_32_threads_loads_with_them
    graph = Glimmer.allocate
    Glimmer::WAVE32.each do |name|
      [nil, [47, 16]].each { |formats| assert_equal :add_wave32_variant, graph.send(:prompt_loader, name, formats).first, name }
    end
    assert_equal [:add_variant, []], graph.send(:prompt_loader, 'muse_norm_scalar', nil)
    # The sources that count on 32 threads: they name the size in their guards.
    sources = Dir[File.expand_path('../shaders/muse_{norm_blocks,merge_attention,window_attention,full_attention,rows_steps,verify_steps}.comp', __dir__)].map { |path| File.basename(path) }
    rules = File.read(File.expand_path('../ext/citri/engine/museglimmer15/rx7900xtx/shaders.mk', __dir__)).scan(%r{^build/(\w+)\.spv: shaders/(\w+\.comp)})
    assert_equal 6, sources.size
    rules.each { |kernel, source| assert_includes Glimmer::WAVE32, kernel if sources.include?(source) }
    assert_equal [:add_variant, [27, 0]], graph.send(:prompt_loader, 'decode_muse_prompt', [27, 0])
  end

  # muse_norm_scalar_amd loads its operands in vectors of four words.
  def test_reservations_start_on_whole_vectors
    graph = Glimmer.allocate
    graph.instance_variable_set(:@words, 5)
    assert_equal [8, 12, 20, 24], [1, 7, 2, 64].map { |words| graph.send(:reserve, words) }
  end

  def test_the_steps_refuse_unaligned_activations
    graph = Glimmer.allocate
    graph.instance_variable_set(:@prompt_kernels, { ['muse_verify_int8_amd', 47, 16] => 5, ['muse_verify_int8', 47, 16] => 6 })
    at = ->(kernel, qx) { graph.send(:check_activations, [[kernel, [0, qx].pack('L2').ljust(64, "\0"), 1, 1]]) }
    at.(5, 4096)
    at.(6, 4098)
    assert_equal 'unaligned activations', assert_raises(RuntimeError) { at.(5, 4098) }.message
  end

  # The attention and norm kernels load more than one operand that way.
  def test_the_vector_kernels_refuse_any_unaligned_operand
    { 'muse_norm_scalar_amd' => 5, 'muse_window_attention_amd' => 4, 'muse_full_attention8_amd' => 4, 'muse_merge_attention16_amd' => 4 }.each do |kernel, operands|
      graph = Glimmer.allocate
      graph.instance_variable_set(:@prompt_kernels, { [kernel, [0, 0], nil] => 5 })
      check = ->(words) { graph.send(:check_activations, [[5, words.fill(0, words.size...16).pack('L16'), 1, 1]]) }
      check.([64]*operands)
      operands.times { |i| assert_raises(RuntimeError, "#{kernel}, operand #{i}") { check.([64]*i + [66] + [64]*(operands-i-1)) } }
    end
  end
end
