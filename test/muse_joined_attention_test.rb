# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# Attention in verification windows on AMD's Windows driver: which kernels
# replace the generic ones, and that every parameter reaches the field its
# kernel declares (a batch of 0 there hangs the GPU). No GPU.
class MuseJoinedAttentionTest < Minitest::Test
  Glimmer = Citri::Engine::MuseGlimmer15::RX7900XTX::MuseGlimmer
  SHADERS = { 'muse_window_attention_amd' => 'muse_window_attention', 'muse_full_attention_amd' => 'muse_full_attention',
              'muse_full_attention8_amd' => 'muse_full_attention', 'muse_merge_attention_amd' => 'muse_merge_attention',
              'muse_merge_attention16_amd' => 'muse_merge_attention' }.freeze
  # Those built with PROMPT, whose fields come first in the source.
  PROMPT_SHADERS = { 'muse_prompt_window_attention_amd' => 'muse_full_attention', 'muse_prompt_full_attention_amd' => 'muse_full_attention',
                     'muse_prompt_merge_attention_amd' => 'muse_merge_attention' }.freeze
  Q, K, V, POS, GATE, OUT, QX, DEPTH, ANCESTORS = (1..9).map { |i| i * 65_536 }

  def setup
    @chosen = Glimmer.method(:steps?)
    steps(true)
  end

  def teardown = Glimmer.define_singleton_method(:steps?, @chosen)
  def steps(value) = Glimmer.define_singleton_method(:steps?) { value }

  def graph(batch, capacity: 65_536, packed: 16)
    Glimmer.allocate.tap do |graph|
      { batch: batch, capacity: capacity, words: 1 << 20, dispatches: [], packed: packed ? { QX => packed } : {}, strides: Hash.new { |_, _| 4096 }.merge(QX => 1280),
        partial_slots: {}, prompt_dispatches: [], variants: {}, norm_units: [], weights: {} }.each { |name, value| graph.instance_variable_set("@#{name}", value) }
      graph.define_singleton_method(:prompt_kernel) { |name, *| name }
      graph.define_singleton_method(:tree_inputs) { [DEPTH, ANCESTORS] }
    end
  end

  # Attention, its merge and the output projection's quantization, as they leave fuse_norm_units.
  def ops(ring:, packed: 16, input: OUT)
    attention = [1, [80, 4], [Q, K, V, 77, POS, 128, 2, 16, 80, 1, ring, ring.zero? ? 0 : 2048]]
    merge = [0, 256, [13, 77, GATE, OUT, 128, POS, 80, 32]]
    unit = [0, 0, input, 0, 0, QX, 0, 0, 4096, 0, 4096, 0, 1280, packed]
    [attention, merge, [:direct, nil, ['muse_norm_scalar_amd', unit.fill(0, 14...16).pack('L16'), 1, 16]]]
  end

  # The dispatches of one attention, each as its kernel, parameters by name, groups and rows.
  def schedule(batch, ring:, packed: 16)
    graph = graph(batch, packed: packed)
    attention, merge, *rest = graph.send(:join_attention, ops(ring: ring, packed: packed))
    assert_empty rest
    graph.instance_variable_set(:@dispatches, [attention])
    graph.send(:prepare_prompt_workspace)
    graph.send(:schedule_prompt_attention, attention[1], attention[2], merge[1], merge[2])
    graph.instance_variable_get(:@prompt_dispatches).map do |kernel, params, groups, rows|
      prompt = PROMPT_SHADERS.key?(kernel)
      source = File.read(File.expand_path("../shaders/#{SHADERS.merge(PROMPT_SHADERS).fetch(kernel)}.comp", __dir__))
      declared = source.scan(/uniform Params \{ uint ([^;]+);/).flatten
      assert_equal prompt || declared.size > 1 ? 2 : 1, declared.size, kernel
      fields = declared.send(prompt ? :first : :last).split(',').map { |field| field.strip.to_sym }
      values = params.unpack('L16')
      assert_equal [0], (values.drop(fields.size) | [0]), "#{kernel} has parameters past its fields"
      [kernel, fields.zip(values).to_h, groups, rows]
    end
  end

  def test_a_window_takes_one_wave_per_head_and_split
    (kernel, params, groups, rows), (merge, joined, merge_groups, merge_rows) = schedule(16, ring: 2560)
    assert_equal ['muse_window_attention_amd', [22, 32], 1], [kernel, groups, rows]
    assert_equal({ q: Q, k: K, v: V, pos: POS, heads: 32, kvheads: 2, splits: 22, ring: 2560, window: 2048, batch: 16, noncausal: 0, depth: DEPTH, ancestors: ANCESTORS },
                 params.except(:partial))
    assert_equal ['muse_merge_attention_amd', 1, 16], [merge, merge_groups, merge_rows]
    assert_equal({ gate: GATE, result: 0, qx: QX, packed: 16, pos: POS, batch: 16, heads: 32, splits: 22, tiles: 6, ring: 2560, window: 2048 }, joined.except(:partial))
    assert_equal params[:partial], joined[:partial]
  end

  def test_a_full_cache_takes_a_group_per_split_and_key_head
    (kernel, params, groups, rows), (merge, joined,) = schedule(16, ring: 0)
    assert_equal ['muse_full_attention_amd', [48, 2], 1], [kernel, groups, rows]
    assert_equal [48, 0, 0, 16], params.values_at(:splits, :ring, :window, :batch)
    assert_equal ['muse_merge_attention16_amd', 48, 0, 0, 0], [merge, *joined.values_at(:splits, :tiles, :ring, :window)]
  end

  # A prompt batch: 32 groups of sixteen rows, in one pass; the merge finds
  # the Q8 input's place from its words per row.
  def test_a_prompt_batch_takes_sixteen_rows_per_workgroup
    { 2560 => ['muse_prompt_window_attention_amd', 3, 2048], 0 => ['muse_prompt_full_attention_amd', 12, 0] }.each do |ring, (name, splits, window)|
      dispatches = schedule(512, ring: ring)
      assert_equal 2, dispatches.size
      (kernel, params, groups, rows), (merge, joined, merge_groups, merge_rows) = dispatches
      assert_equal [name, [splits, 2], 32], [kernel, groups, rows]
      assert_equal({ q: Q, k: K, v: V, pos: POS, heads: 32, kvheads: 2, splits: splits, ring: ring, window: window, batch: 512, noncausal: 0, first: 0 }, params.except(:partial))
      assert_equal ['muse_prompt_merge_attention_amd', 1, 512], [merge, merge_groups, merge_rows]
      assert_equal({ gate: GATE, result: 0, qx: QX, qx_stride: 1280, pos: POS, batch: 512, heads: 32, splits: splits, tiles: 0, ring: ring, window: window, first: 0 }, joined.except(:partial))
      assert_equal params[:partial], joined[:partial]
    end
  end

  # Up to eight rows, a wave takes two heads.
  def test_eight_rows_take_half_the_groups
    [2, 4, 8].each do |rows|
      (window, params, groups,), (_, joined, _, merge_rows) = schedule(rows, ring: 2560, packed: 8)
      assert_equal ['muse_window_attention_amd', [22, 16], rows, 8, rows], [window, groups, params[:batch], joined[:packed], merge_rows]
      (full, _, full_groups,), = schedule(rows, ring: 0, packed: 8)
      assert_equal ['muse_full_attention8_amd', [48, 2]], [full, full_groups]
    end
  end

  # Sixteen rows of FP16 means and logarithms, and shared by schedules of the same shape.
  def test_the_partials_hold_every_head_and_split
    graph = graph(16)
    attention, = graph.send(:join_attention, ops(ring: 2560))
    graph.instance_variable_set(:@dispatches, [attention])
    before = graph.instance_variable_get(:@words)
    graph.send(:prepare_prompt_workspace)
    assert_equal 16 * 32 * (22 * 64 + 24), graph.instance_variable_get(:@words) - before
  end

  def test_other_inputs_keep_the_generic_merge
    unchanged = ->(graph, list) { assert_same list, graph.send(:join_attention, list) }
    unchanged.(graph(16), ops(ring: 2560, packed: 0))        # activations token by token
    unchanged.(graph(16), ops(ring: 2560, input: OUT + 64))  # another vector
    unchanged.(graph(16), ops(ring: 1000))                   # not whole tiles
    unchanged.(graph(512), ops(ring: 2560, packed: 0))
    unchanged.(graph(512), ops(ring: 2576))                  # not whole chunks of a prompt batch
    steps(false)
    unchanged.(graph(16), ops(ring: 2560))
  end

  # The sizes the kernels are written for are the ones the schedule gives them.
  def test_the_kernels_and_the_schedule_agree_on_the_sizes
    define = ->(shader, name) { File.read(File.expand_path("../shaders/#{shader}.comp", __dir__))[/^#define #{name} (\d+)/, 1].to_i }
    assert_equal Glimmer::WINDOW_TILES, define.('muse_window_attention', 'TILES')
    assert_equal Glimmer::MERGED_SPLITS, define.('muse_merge_attention', 'SPLITS')
  end

  # muse_prompt_window.glsl's division of what sixteen prompt rows see.
  def test_the_prompt_splits_cover_a_window_at_any_position
    split = ((2048 + 14) / 32 + 2 + Glimmer::PROMPT_WINDOW_SPLITS - 1) / Glimmer::PROMPT_WINDOW_SPLITS * 32
    source = File.read(File.expand_path('../shaders/muse_prompt_window.glsl', __dir__))
    assert_includes source, 'return ((p.window+14)/32+2+p.splits-1)/p.splits*32;'
    assert_includes source, 'return (first_row+1>p.window ? first_row+1-p.window : 0)/32*32;'
    [*0..40, *2000..2120, 5_000, 70_001].each do |first|
      start = [first + 1 - 2048, 0].max / 32 * 32
      assert_operator first + 15, :<, start + split * Glimmer::PROMPT_WINDOW_SPLITS
    end
  end

  # The most tiles a window can touch fit in its splits, wherever it starts.
  def test_the_splits_cover_a_window_at_any_position
    [1, 2047, 2048, 2049, 5000, 70_001].each do |base|
      16.times do |shift|
        first, last = base + shift, base + shift + 15
        tiles = last / 16 - [first + 1 - 2048, 0].max / 16 + 1
        assert_operator tiles, :<=, 22 * Glimmer::WINDOW_TILES
      end
    end
  end
end
