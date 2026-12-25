# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# The joined attention of verification windows against the kernels it stands
# for, on the GPU: the merged, gated output agrees with the old partials
# merged here, and the codes are that output's. The buffers start full of
# NaNs, which no unwritten split may pass on. AMD's Windows driver only.
class MuseAttentionTest < Minitest::Test
  VK = Citri::Engine::MuseGlimmer15::RX7900XTX::Compute
  Glimmer = Citri::Engine::MuseGlimmer15::RX7900XTX::MuseGlimmer
  HEADS, KVHEADS, DIM, RING, WINDOW = 32, 2, 128, 2560, 2048
  WIDTH = HEADS * DIM

  def setup
    skip "needs AMD's Windows driver" unless Glimmer.steps?
    @random = Random.new(11)
  end

  def floats(count, scale) = Array.new(count) { @random.rand(-scale..scale) }.pack('e*')

  # Queries whose scores spread over several units: with small ones, every
  # output is about the mean of all values and hides a wrong query.
  QUERY = { true => 6.0, false => 15.0 }.freeze
  # The outputs reach 2. FP16 values built in one step from a code, a scale and
  # an offset are up to 0.005 off the exact ones; a wrong query, about 1.
  TOLERANCE = 1e-2

  # Keys or values: a ring of BF16-like halves, or blocks of 32 (a word of
  # scale and offset, then 4-bit codes). even: the same scale and offset for all.
  def cache(full, slots, even: false)
    return Array.new(slots * KVHEADS * DIM) { (@random.rand(2) << 15) | ((15 - @random.rand(1..6)) << 10) | @random.rand(1024) }.pack('S*') unless full
    # Scales from 1/16 to 1/4, offsets from -8 to -4.
    Array.new(slots * KVHEADS * DIM / 32) do
      [even ? 0x2400 | (0xc800 << 16) : @random.rand(0x2c00..0x3400) | (@random.rand(0xc400..0xc800) << 16)] + Array.new(4) { @random.rand(2**32) }
    end.flatten.pack('L*')
  end

  # Runs STEPS ([kernel, parameters, groups]) over INPUTS; returns the words of OUTPUTS.
  def run_steps(steps, inputs, outputs, at, words)
    path = ->(kernel) { File.expand_path("../build/#{kernel}.spv", __dir__) }
    VK.open(words * 4, path.(steps[0][0])) do |context, arena|
      arena[0, words * 4] = [0x7e007e00].pack('L') * words
      inputs.each { |name, bytes| arena[at[name] * 4, bytes.bytesize] = bytes }
      VK.check(VK.upload(context))
      steps.each_with_index do |(kernel, params, groups), i|
        code = File.binread(path.(kernel))
        VK.check(VK.add_wave32_variant(context, code, code.bytesize, 2, [0, 0].pack('L2')))
        VK.record_grid(context, i + 1, params.dup.fill(0, params.size...16).pack('L16'), *groups)
      end
      outputs.each { |name, count| VK.output(context, at[name] * 4, count * 4) }
      VK.check(VK.finish(context))
      VK.check(VK.run_chain([context], 1, 0))
      outputs.map { |name, count| arena[at[name] * 4, count * 4] }
    end
  end

  # The splits' means under their weights, then the gate.
  def merge(partials, splits, used, gate, rows)
    (0...rows * HEADS).flat_map do |head|
      parts = (0...used).map { |split| (head * splits + split) * (DIM + 2) }
      parts.reject! { |from| partials[from + DIM] == -Float::INFINITY || partials[from + DIM + 1].zero? }
      top = parts.map { |from| partials[from + DIM] }.max
      scales = parts.map { |from| Math.exp(partials[from + DIM] - top) }
      total = parts.zip(scales).sum { |from, scale| partials[from + DIM + 1] * scale }
      (0...DIM).map { |i| parts.zip(scales).sum { |from, scale| partials[from + i] * scale } / total / (1 + Math.exp(-gate[head * DIM + i])) }
    end
  end

  # low: every score lies far below zero.
  def assert_same(position, rows, full: false, tree: false, low: false)
    slots = full ? position + rows + 64 : RING
    parents = Array.new(rows) { |i| i.zero? ? nil : @random.rand([i - 4, 0].max...i) }
    depths, seen = [], []
    parents.each_with_index { |parent, i| depths << (parent ? depths[parent] + 1 : position); seen << ((parent ? seen[parent] : 0) | 1 << i) }
    inputs = { q: floats(rows * WIDTH, QUERY[full]), k: cache(full, slots, even: low), v: cache(full, slots, even: low), pos: (position...position + rows).to_a.pack('L*'),
               depth: depths.pack('L*'), seen: seen.pack('L*'), gate: floats(rows * WIDTH, 3.0) }
    if low
      inputs[:q] = [-256.0].pack('e') * (rows * WIDTH)
      inputs[:k] = inputs[:k].unpack('L*').each_slice(5).flat_map { |scale, *codes| [scale, *codes.map { |code| code | 0x88888888 }] }.pack('L*')
    end
    codes = 72 * WIDTH / 256 * rows + rows
    at, words = {}, 64
    inputs.transform_values { |bytes| bytes.bytesize / 4 }.merge(partial: 16 * HEADS * 64 * (DIM + 2), out: rows * WIDTH, qx: codes)
          .each { |name, count| at[name] = words; words += (count + 63) / 64 * 64 }
    ring, window = full ? [0, 0] : [RING, WINDOW]
    rows_seen = tree ? at.values_at(:depth, :seen) : [0, 0]
    pair = rows <= 8 ? 2 : 1

    old = full ? 48 : 27
    slots_used = full ? position + rows : [position + rows, RING].min
    size = ((slots_used + old - 1) / old + 31) / 32 * 32
    partials, = run_steps([[full ? 'muse_prompt_attention_full_short' : 'muse_prompt_attention_short',
                            [*at.values_at(:q, :k, :v, :partial, :pos), HEADS, KVHEADS, old, 0, ring, window, 0, rows, 0, *rows_seen], [old, 1, 4 / pair]]],
                          inputs, { partial: rows * HEADS * old * (DIM + 2) }, at, words)
    expected = merge(partials.unpack('e*'), old, (slots_used + size - 1) / size, inputs[:gate].unpack('e*'), rows)

    splits = Glimmer.allocate.tap { |graph| graph.instance_variable_set(:@batch, rows) }.send(:joined_splits, [0] * 10 + [ring, window])
    attention = [*at.values_at(:q, :k, :v, :partial, :pos), HEADS, KVHEADS, splits, ring, window, rows, 0, *rows_seen]
    join = [*at.values_at(:partial, :gate, :out, :qx), rows, at[:pos], rows, HEADS, splits, full ? 0 : Glimmer::WINDOW_TILES, ring, window]
    kernels = full ? [pair == 2 ? 'muse_full_attention8_amd' : 'muse_full_attention_amd', 'muse_merge_attention16_amd'] : %w[muse_window_attention_amd muse_merge_attention_amd]
    out, packed = run_steps([[kernels[0], attention, [splits, 1, full ? KVHEADS : HEADS / pair]], [kernels[1], join, [1, rows, 1]]],
                            inputs, { out: rows * WIDTH, qx: codes }, at, words)
    out = out.unpack('e*')
    label = "#{full ? 'full cache' : 'window'}, #{rows} rows at #{position}#{', tree' if tree}"
    refute out.any?(&:nan?), "#{label}: NaN"
    assert_operator out.zip(expected).map { |a, b| (a - b).abs }.max, :<, TOLERANCE, label
    scales = packed.byteslice((codes - rows) * 4, rows * 4).unpack('e*')
    rows.times do |row|
      values = out[row * WIDTH, WIDTH]
      assert_in_delta values.map(&:abs).max / 127, scales[row], scales[row] * 1e-3, label
      (WIDTH / 16).times do |sixteen|
        got = packed.byteslice((sixteen / 16 * 72 * rows + sixteen % 16 * 4 * rows + 4 * row) * 4, 16).unpack('c*')
        got.zip(values[sixteen * 16, 16]) { |code, value| assert_in_delta value / scales[row], code, 0.51, label }
      end
    end
  end

  # A prompt batch of ROWS, of which the last PADDING repeat the last position,
  # in passes that share the partials' memory.
  def assert_same_prompt(position, rows, padding: 0, passes: [rows], full: true)
    positions = Array.new(rows) { |row| position + [row, rows - padding - 1].min }
    slots, stride = full ? positions.last + 65 : RING, 10 * WIDTH / 32
    inputs = { q: floats(rows * WIDTH, QUERY[full]), k: cache(full, slots), v: cache(full, slots), pos: positions.pack('L*'), gate: floats(rows * WIDTH, 3.0) }
    ring, window = full ? [0, 0] : [RING, WINDOW]
    old, splits = full ? [8, Glimmer::PROMPT_SPLITS] : [1, Glimmer::PROMPT_WINDOW_SPLITS]
    at, words = {}, 64
    inputs.transform_values { |bytes| bytes.bytesize / 4 }.merge(partial: rows * HEADS * [old * (DIM + 2), splits * 64 + (splits + 3) / 4 * 4].max, out: rows * WIDTH, qx: rows * stride)
          .each { |name, count| at[name] = words; words += (count + 63) / 64 * 64 }
    size = full ? ((positions.last + old) / old + 31) / 32 * 32 : 1 << 20
    partials, = run_steps([[full ? 'muse_prompt_attention_full' : 'muse_prompt_attention',
                            [*at.values_at(:q, :k, :v, :partial, :pos), HEADS, KVHEADS, old, full ? 0 : RING, ring, window, 0, rows], [old, rows / 16, 4]]],
                          inputs, { partial: rows * HEADS * old * (DIM + 2) }, at, words)
    partials, gates = partials.unpack('e*'), inputs[:gate].unpack('e*')
    # Each row merges the splits up to its own position.
    expected = positions.each_with_index.flat_map do |at_row, row|
      merge(partials[row * HEADS * old * (DIM + 2), HEADS * old * (DIM + 2)], old, at_row / size + 1, gates[row * WIDTH, WIDTH], 1)
    end

    first = 0
    steps = passes.flat_map do |count|
      attention = [*at.values_at(:q, :k, :v, :partial, :pos), HEADS, KVHEADS, splits, ring, window, rows, 0, first]
      join = [*at.values_at(:partial, :gate, :out, :qx), stride, at[:pos], rows, HEADS, splits, 0, ring, window, first]
      first += count
      [[full ? 'muse_prompt_full_attention_amd' : 'muse_prompt_window_attention_amd', attention, [splits, count / 16, KVHEADS]], ['muse_prompt_merge_attention_amd', join, [1, count, 1]]]
    end
    out, blocks = run_steps(steps, inputs, { out: rows * WIDTH, qx: rows * stride }, at, words)
    out = out.unpack('e*')
    label = "#{full ? 'full cache' : 'window'}, prompt, #{rows} rows at #{position}, passes of #{passes}"
    refute out.any?(&:nan?), "#{label}: NaN"
    assert_operator out.zip(expected).map { |a, b| (a - b).abs }.max, :<, TOLERANCE, label
    # Each sixteen rows' codes, sums and scales, from where the first one's blocks would start.
    rows.times do |row|
      values, from, place = out[row * WIDTH, WIDTH], row / 16 * 16 * stride, row % 16
      scale = blocks.byteslice((from + WIDTH / 256 * 72 * 16 + place) * 4, 4).unpack1('e')
      assert_in_delta values.map(&:abs).max / 127, scale, scale * 1e-3, label
      values.each_slice(16).with_index do |sixteen, i|
        codes = blocks.byteslice((from + i / 16 * 72 * 16 + i % 16 * 64 + 4 * place) * 4, 16).unpack('c*')
        codes.zip(sixteen) { |code, value| assert_in_delta value / scale, code, 0.51, label }
        (@sum ||= []) << codes.sum
        assert_equal @sum.pop + @sum.pop, blocks.byteslice((from + i / 16 * 72 * 16 + 1024 + 8 * place + i / 2 % 8) * 4, 4).unpack1('l'), label if i.odd?
      end
    end
  end

  # From an empty cache; where the batch's first rows see fewer splits than
  # the last ones; padded; and in passes, the second one shorter.
  def test_a_prompt_batch
    assert_same_prompt(0, 64)
    assert_same_prompt(350, 128)
    assert_same_prompt(1_530, 64, padding: 27)
    assert_same_prompt(700, 48, passes: [32, 16])
  end

  # From an empty window, while it fills, once the rows leave its start
  # behind, and across the ring's end; padded; and in passes.
  def test_a_prompt_batch_over_a_window
    [0, 1_000, 2_020, 2_500, 5_003].each { |position| assert_same_prompt(position, 64, full: false) }
    assert_same_prompt(7_665, 128, full: false, padding: 27)
    assert_same_prompt(2_040, 48, full: false, passes: [32, 16])
  end

  # From an empty cache, across the ring's end, and where the first rows see
  # nothing of a split that the last ones do (760: a split starts at 768).
  def test_a_window
    [0, 40, 760, 2_554, 5_000].each { |position| assert_same(position, 16) }
    assert_same(760, 16, tree: true)
    [2, 5, 8].each { |rows| assert_same(765, rows) }
  end

  def test_a_full_cache
    [0, 20, 700, 1_530].each { |position| assert_same(position, 16, full: true) }
    assert_same(700, 16, full: true, tree: true)
    assert_same(700, 16, full: true, low: true)
    [2, 5, 8].each { |rows| assert_same(1_530, rows, full: true) }
  end
end
