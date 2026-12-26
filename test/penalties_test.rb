require 'minitest/autorun'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# The recent tokens that penalties apply to, which the head's kernel reads.
class PenaltiesTest < Minitest::Test
  Muse = Citri::Engine::MuseGlimmer15::RX7900XTX

  def verifier(history)
    @arena = "\1".b * 4 * (2+Muse::MuseVerifierGraph::MAX_ROWS*Muse::Sampling::HISTORY+1)
    head = Muse::MuseVerifierGraph.allocate
    head.instance_variable_set(:@penalty_input, 2)
    Muse::MuseVerifier.allocate.tap do |target|
      target.instance_variable_set(:@active, [[head, nil, @arena]])
      target.instance_variable_set(:@history, history)
    end
  end

  def test_nothing_is_penalized_for_a_while
    target = verifier([5, 6])
    inside = target.without_penalties { [target.instance_variable_get(:@history), @arena.dup] }
    assert_nil inside.first
    words = inside.last.unpack('L<*')
    assert_equal [0x01010101]*2, words.first(2)
    assert_equal [0xffffffff], words[2...-1].uniq
    assert_equal 0x01010101, words.last
    assert_empty target.instance_variable_get(:@history)
  end

  # Then the head has no such input.
  def test_a_target_without_penalties_stays_so
    target = verifier(nil)
    before = @arena.dup
    assert_equal 1, target.without_penalties { 1 }
    assert_equal before, @arena
    assert_nil target.instance_variable_get(:@history)
  end
end
