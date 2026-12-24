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

  def test_the_steps_refuse_unaligned_activations
    graph = Glimmer.allocate
    graph.instance_variable_set(:@prompt_kernels, { ['muse_verify_int8_amd', 47, 16] => 5, ['muse_verify_int8', 47, 16] => 6 })
    at = ->(kernel, qx) { graph.send(:check_activations, [[kernel, [0, qx].pack('L2').ljust(64, "\0"), 1, 1]]) }
    at.(5, 4096)
    at.(6, 4098)
    assert_equal 'unaligned activations', assert_raises(RuntimeError) { at.(5, 4098) }.message
  end
end
