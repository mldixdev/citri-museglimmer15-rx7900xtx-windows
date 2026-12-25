# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# muse_norm_scalar_amd against muse_norm_scalar on the GPU: the same residual
# (their sums add in different orders) and the same codes. AMD's Windows driver only.
class MuseNormTest < Minitest::Test
  VK = Citri::Engine::MuseGlimmer15::RX7900XTX::Compute
  Glimmer = Citri::Engine::MuseGlimmer15::RX7900XTX::MuseGlimmer
  FLOAT = ->(x) { [x].pack('e').unpack1('L') }

  def setup
    skip "needs AMD's Windows driver" unless Glimmer.steps?
  end

  # Runs one unit over ROWS tokens; returns the residuals, codes, block sums and scales.
  def run_unit(kernel, rows, width, branch:, norm:, sum:, quantize:, packed:)
    random = Random.new(rows * width)
    vector = ->(n, scale) { Array.new(n) { random.rand(-scale..scale) }.pack('e*') }
    inputs = { branch: vector.(width * rows, 3.0), post: vector.(width, 1.0), residual: vector.(width * rows, 20.0), weight: vector.(width, 2.0) }
    at, words = {}, 64
    packed = packed ? rows : 0 unless packed.is_a?(Integer)
    codes = packed == rows ? width / 256 * 72 * rows + rows : width / 32 * 10 * rows
    inputs.transform_values { |bytes| bytes.bytesize / 4 }.merge(sum: width * rows, qx: codes).each { |name, n| at[name] = words; words += (n + 63) / 64 * 64 }
    params = [branch ? at[:branch] : 0, branch ? at[:post] : 0, at[:residual], sum ? at[:sum] : 0, norm ? at[:weight] : 0, quantize ? at[:qx] : 0,
              FLOAT.(1e-8), norm ? FLOAT.(1e-5) : 0, width, width, width, width, width / 32 * 10, packed]
    file = File.expand_path("../build/#{kernel}.spv", __dir__)
    VK.open(words * 4, file) do |context, arena|
      inputs.each { |name, bytes| arena[at[name] * 4, bytes.bytesize] = bytes }
      VK.check(VK.upload(context))
      code = File.binread(file)
      VK.check(VK.public_send(Glimmer::WAVE32.include?(kernel) ? :add_wave32_variant : :add_variant, context, code, code.bytesize, 2, [0, 0].pack('L2')))
      VK.record_grid(context, 1, params.fill(0, params.size...16).pack('L16'), 1, rows, 1)
      VK.output(context, at[:sum] * 4, width * rows * 4)
      VK.output(context, at[:qx] * 4, codes * 4)
      VK.check(VK.finish(context))
      VK.check(VK.run_chain([context], 1, 0))
      [sum ? arena[at[:sum] * 4, width * rows * 4].unpack('e*') : [], quantize ? arena[at[:qx] * 4, codes * 4] : '']
    end
  end

  def assert_same(rows, width, **unit)
    (old_sum, old_codes), (new_sum, new_codes) = %w[muse_norm_scalar muse_norm_scalar_amd].map { |kernel| run_unit(kernel, rows, width, **unit) }
    old_sum.zip(new_sum) { |a, b| assert_in_delta a, b, 3e-5 }
    assert_equal old_codes.unpack('L*'), new_codes.unpack('L*')
  end

  def test_a_branch_joins_the_residual_and_becomes_the_next_input
    assert_same 16, 6656, branch: true, norm: true, sum: true, quantize: true, packed: true
    assert_same 1, 6656, branch: true, norm: true, sum: true, quantize: true, packed: false
  end

  # Prompt batches: each sixteen tokens together, from where the first one's
  # blocks would start.
  def test_many_tokens_lie_sixteen_together
    rows, width, stride = 48, 768, 240
    (_, blocks), (_, together) = [0, 16].map { |packed| run_unit('muse_norm_scalar_amd', rows, width, branch: true, norm: true, sum: true, quantize: true, packed: packed) }
    rows.times do |row|
      at, i = row / 16 * 16 * stride, row % 16
      (width / 32).times do |block|
        scale, codes, sum = blocks.byteslice((row * stride + 10 * block) * 4, 40).unpack('La32l')
        group = at + block / 8 * 72 * 16
        2.times { |half| assert_equal codes[half * 16, 16], together.byteslice((group + (block % 8 * 2 + half) * 64 + 4 * i) * 4, 16) }
        assert_equal sum, together.byteslice((group + 1024 + 8 * i + block % 8) * 4, 4).unpack1('l')
        assert_equal scale, together.byteslice((at + width / 256 * 72 * 16 + i) * 4, 4).unpack1('L')
      end
    end
  end

  def test_a_branch_joins_the_residual_alone
    assert_same 5, 6656, branch: true, norm: false, sum: true, quantize: false, packed: false
  end

  def test_a_projection_input
    assert_same 16, 4096, branch: false, norm: false, sum: false, quantize: true, packed: true
    assert_same 3, 8192, branch: false, norm: false, sum: false, quantize: true, packed: false
    assert_same 2, 6656, branch: false, norm: true, sum: false, quantize: true, packed: false
  end
end
