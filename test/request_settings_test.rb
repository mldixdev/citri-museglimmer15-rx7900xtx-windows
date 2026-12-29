require 'minitest/autorun'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# Requests bring their own sampling settings. The device state is the same for
# all of them: the output head gives the likeliest 64 tokens, of which a request
# takes its top-k, and reads the penalties as an input.
class RequestSettingsTest < Minitest::Test
  M = Citri::Engine::MuseGlimmer15::RX7900XTX

  class Cache < M::MusePromptCache
    def self.build(*, **) = Build.new(4096, false, [], nil, nil)
  end
  Target = Struct.new(:sampling)

  def setup
    @opened, @target = 0, Target.new
    @original = M::MuseVerifier.method(:open)
    test = self
    M::MuseVerifier.define_singleton_method(:open) { |*, **, &block| block.call(test.open) }
    @cache = Cache.new(nil, nil, 4096)
  end

  def teardown = M::MuseVerifier.define_singleton_method(:open, @original)
  def open = (@opened += 1; @target)

  # Agents ask for temperature 0 between two requests of a conversation, and
  # each change took ten seconds while it loaded the model again.
  def test_other_settings_keep_the_device_state
    [{}, {temperature: 0}, {}, {top_k: 5}, {presence_penalty: 0.5}, {repetition_penalty: 1.25}].each do |settings|
      settings = M::Sampling.new(**settings)
      @cache.send(:bind, settings, 0)
      @cache.send(:begin_prompt)
      assert_same settings, @target.sampling
    end
    assert_equal 1, @opened
  end

  # The card is checked before the first request, and the penalties that the
  # server starts with would change the scores of one that computes well.
  def test_the_servers_own_penalties_wait_for_a_request
    @cache.allocate(M::Sampling.new(presence_penalty: 0.5))
    assert_equal [1, nil], [@opened, @target.sampling]
  end

  def test_penalties_apply_to_the_tokens_so_far
    target = M::MuseVerifier.allocate
    target.instance_variable_set(:@tokens, (1..100).to_a)
    target.sampling = M::Sampling.new(presence_penalty: 0.5)
    assert_equal (37..100).to_a, target.instance_variable_get(:@history)
    target.sampling = M::Sampling.new
    assert_nil target.instance_variable_get(:@history)
  end

  def test_a_request_takes_its_top_k_of_the_candidates
    row = (0...M::Sampling::CANDIDATES).flat_map { |i| [100+i, 20.0-i*0.01] }.pack('L<e'*M::Sampling::CANDIDATES)
    take = ->(**settings) { M::Sampling.new(temperature: 1, top_p: 1, **settings).target(row).keys }
    assert_equal [100, 101, 102], take.(top_k: 3)
    assert_equal (100..163).to_a, take.(top_k: 64)
    assert_equal [100], take.(temperature: 0, top_k: 64)
  end
end
