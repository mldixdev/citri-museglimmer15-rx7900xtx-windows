require 'minitest/autorun'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# What a chat goes on from: the system message that it has in common with an
# earlier one, and its own beginning on another day. No GPU.
class ConversationsTest < Minitest::Test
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

  def ask(c, ids, system_end = nil)
    sampling = Object.new
    def sampling.for_generation(*) = self
    capture_io { c.generate(ids, 0, sampling: sampling, seed: 1, reuse: true, system_end: system_end) }
    c.cached_tokens
  end

  # The drafter then knows what precedes the end of the system message, as if it
  # had been read.
  def test_the_drafter_too_goes_on_from_the_system_message
    [true, false].each do |share|
      c, drafter = cache(share)
      [1, 2].each do |chat|
        ids = [0]*3000 + [chat]*300
        ask(c, ids, 3000)
        assert_equal chat == 1 ? 0 : 3000, c.cached_tokens
        assert_empty (3299-WINDOW...3299).to_a - drafter.positions, "chat #{chat}, share #{share}"
      end
      assert_equal 3299+299, c.instance_variable_get(:@target).read
    end
  end

  # The start of a chat, with a day of two tokens in it, and what follows.
  DATE = 34..35
  def chat(day, *rest) = [1]*34 + [20, day] + rest.flatten

  def test_a_long_conversation_keeps_the_date_that_it_began_with
    c, = cache(true)
    long = [3]*20_000
    ask(c, chat(28, long))
    assert_equal chat(28, long, 4, 5), c.with_its_date(chat(29, long, 4, 5), DATE)
    # Also out of the card, and when an answer was read in another way.
    ask(c, chat(29, [6]*100))
    assert_equal chat(28, long[...-9], 7), c.with_its_date(chat(29, long[...-9], 7), DATE)
    # What was read with today's date goes on with that.
    ask(c, chat(29, long, 4))
    assert_equal chat(29, long, 4, 5), c.with_its_date(chat(29, long, 4, 5), DATE)
    assert_equal chat(29, long, 8), c.with_its_date(chat(29, long, 8), DATE)
  end

  # Reading a short one again takes some seconds, and tells it the day.
  def test_other_chats_have_the_date_of_today
    c, = cache(true)
    assert_equal chat(29, 5), c.with_its_date(chat(29, 5), DATE)
    ask(c, chat(28, [3]*16_000))
    [chat(29, [3]*16_000, 4), chat(29, [4]*20_000), [1]*20, [2]*20_000].each { |ids| assert_equal ids, c.with_its_date(ids.dup, DATE) }
  end
end
