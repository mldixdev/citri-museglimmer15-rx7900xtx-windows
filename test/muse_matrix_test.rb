# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# The prompt projections for AMD's Windows driver against the kernels they
# stand for, on the GPU: the same sums of the same products, whose
# activations only lie in another order. AMD's Windows driver only.
class MuseMatrixTest < Minitest::Test
  VK = Citri::Engine::MuseGlimmer15::RX7900XTX::Compute
  Glimmer = Citri::Engine::MuseGlimmer15::RX7900XTX::MuseGlimmer
  FORMATS = [Glimmer::STRIP_FORMAT, 0].pack('L2')

  def setup
    skip "needs AMD's Windows driver" unless Glimmer.steps?
    @random = Random.new(5)
  end

  def half(value) = [value].pack('e').unpack1('L').then { |b| ((b >> 16) & 0x8000) | ((((b >> 23) & 255) - 112) << 10) | ((b >> 13) & 1023) }

  # Strips of sixteen rows: their codes, then a word of scale and minimum per 256 columns and row.
  def strips(rows, cols)
    Array.new(rows / 16) do
      @random.bytes(cols * 8) + Array.new(cols / 16) { half(@random.rand(0.002..0.02)).then { |scale| scale | (half(-@random.rand(0.02..0.15)) << 16) } }.pack('L*')
    end.join
  end

  # The same activations as Q8 blocks and with sixteen tokens together.
  def activations(tokens, cols)
    blocks = Array.new(tokens) do
      scale = @random.rand(0.01..0.05)
      Array.new(cols / 32) { Array.new(32) { @random.rand(-127..127) }.then { |codes| [scale, codes.pack('c*'), codes.sum] } }
    end
    together = blocks.each_slice(16).map do |rows|
      groups = (0...cols / 256).map do |g|
        (0...16).flat_map { |tile| rows.map { |row| row[8 * g + tile / 2][1][tile % 2 * 16, 16] } }.join + rows.flat_map { |row| row[8 * g, 8].map(&:last) }.pack('l*')
      end
      (groups.join + rows.map { |row| row[0][0] }.pack('e*')).ljust(16 * cols / 32 * 40, "\0")
    end
    [blocks.flatten(1).map { |scale, codes, sum| [scale].pack('e') + codes + [sum].pack('l') }.join, together.join]
  end

  # Runs STEPS ([kernel, parameters, groups]) over INPUTS; returns OUTPUTS as floats.
  def run_steps(steps, inputs, outputs, at, words)
    path = ->(kernel) { File.expand_path("../build/#{kernel}.spv", __dir__) }
    VK.open(words * 4, path.(steps[0][0])) do |context, arena|
      inputs.each { |name, bytes| arena[at[name] * 4, bytes.bytesize] = bytes }
      VK.check(VK.upload(context))
      steps.each_with_index do |(kernel, params, groups), i|
        code = File.binread(path.(kernel))
        VK.check(VK.add_wave32_variant(context, code, code.bytesize, 2, FORMATS))
        VK.record_grid(context, i + 1, params.dup.fill(0, params.size...16).pack('L16'), *groups, 1)
      end
      outputs.each { |name, count| VK.output(context, at[name] * 4, count * 4) }
      VK.check(VK.finish(context))
      VK.check(VK.run_chain([context], 1, 0))
      outputs.map { |name, count| arena[at[name] * 4, count * 4].unpack('e*') }
    end
  end

  def assert_same(rows, cols, tokens: 256, pair: false, tail: 0)
    blocks, together = activations(tokens, cols)
    inputs = { blocks: blocks, together: together, a: strips(rows, cols) }
    inputs[:b] = strips(rows, cols) if pair
    at, words = {}, 64
    inputs.transform_values { |bytes| bytes.bytesize / 4 }.merge(out: tokens * rows, stats: tokens * rows / 16).each { |name, n| at[name] = words; words += (n + 63) / 64 * 64 }
    outputs = { out: tokens * rows }
    outputs[:stats] = tokens * rows / 16 if pair
    params = [0, at[:blocks], at[:out], cols, at[:a], at[:b] || 0, 0, 0, 0, rows, pair ? at[:stats] : 0, pair ? rows / 16 : 0]
    old = run_steps([[pair ? 'muse_matrix_swiglu_64_amd' : 'muse_matrix_int8_64_amd', params, [rows / (pair ? 32 : 64), tokens / 128]]], inputs, outputs, at, words)
    params[1] = at[:together]
    whole = rows - tail
    steps = [[pair ? 'muse_matrix_steps_swiglu_amd' : 'muse_matrix_steps_amd', params, [whole / (pair ? 32 : 64), tokens / 128]]]
    if tail.positive?
      rest = params.dup
      rest[2] += whole
      rest[4] += whole / 16 * (cols / 32 * 66)
      steps << ['muse_matrix_steps_tail_amd', rest, [tail / 64, tokens / 64]]
    end
    new = run_steps(steps, inputs, outputs, at, words)
    old.zip(new) do |a, b|
      refute b.any?(&:nan?)
      largest = a.map(&:abs).max
      assert_operator largest, :>, 1
      assert_operator a.zip(b).map { |x, y| (x - y).abs }.max, :<, largest * 1e-5, "#{rows} by #{cols}"
    end
  end

  def test_a_projection = assert_same(256, 1024)
  def test_gate_and_up = assert_same(256, 768, pair: true)
  def test_the_rows_after_the_whole_workgroups = assert_same(384, 512, tail: 128)
end
