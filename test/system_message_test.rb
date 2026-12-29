require 'minitest/autorun'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# A new chat goes on from the end of the system message that it has in common
# with an earlier one, and the drafter then knows what precedes that end, as if
# it had been read. No GPU.
class SystemMessageTest < Minitest::Test
  Engine = Citri::Engine::MuseGlimmer15::RX7900XTX
  WINDOW = 2048

  class Target
    attr_reader :tokens, :read
    attr_accessor :sampling
    def initialize = (@tokens, @read = [], 0)
    def position = @tokens.size
    def batch = 512
    def state_bytes = 8
    def kv_bytes(tokens) = tokens
    def snapshot = [['target'], position]
    def rewind(position, _) = @tokens.slice!(position..)
    def transfer_kv(*) = nil
    def restore_prefill_images = nil
    def ring_store(*) = nil
    def ring_load(*) = nil

    def prefill(ids, tails:)
      @read += ids.size
      ids.each_slice(batch) do |slice|
        first = position
        @tokens.concat(slice)
        yield first, slice.size
      end
    end
  end

  # Has the features of these positions.
  class Drafter
    attr_reader :positions
    def initialize = @positions = []
    def state_bytes = 8
    def snapshot = [['drafter'], @positions.dup]
    def rewind(snapshot) = @positions = snapshot ? snapshot.last.dup : []
    def inject(position, _, n, **) = @positions |= (position...position+n).to_a
    def flush_injection = nil
    def restore_image = nil
  end

  def cache(share)
    drafter = Drafter.new
    c = Engine::MusePromptCache.allocate
    Citri::PromptCache.instance_method(:initialize).bind_call(c, 1 << 20)
    {target: Target.new, drafter: share ? Engine::ResidentDrafter.new(drafter) : drafter, share_drafter: share,
     draft_model: Struct.new(:metadata).new({'dflash.attention.sliding_window' => WINDOW})}.each { |k, v| c.instance_variable_set(:"@#{k}", v) }
    [c, drafter]
  end

  def test_the_drafter_too_goes_on_from_the_system_message
    sampling = Object.new
    def sampling.for_generation(*) = self
    [true, false].each do |share|
      c, drafter = cache(share)
      [1, 2].each do |chat|
        ids = [0]*3000 + [chat]*300
        capture_io { c.generate(ids, 0, sampling: sampling, seed: 1, reuse: true, system_end: 3000) }
        assert_equal chat == 1 ? 0 : 3000, c.cached_tokens
        assert_empty (3299-WINDOW...3299).to_a - drafter.positions, "chat #{chat}, share #{share}"
      end
      assert_equal 3299+299, c.instance_variable_get(:@target).read
    end
  end
end
